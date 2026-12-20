use std::collections::{HashMap, VecDeque};
use std::env;
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::mem;
use std::net::{
    IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpListener, TcpStream, ToSocketAddrs,
    UdpSocket,
};
use std::os::raw::{c_char, c_int, c_long, c_uchar, c_void};
use std::os::unix::io::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::atomic::{AtomicI32, AtomicU64};
use std::sync::Arc;
use std::sync::{mpsc, OnceLock, RwLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[path = "supervisor/config.rs"]
mod config;
#[path = "supervisor/control.rs"]
mod control;
#[path = "supervisor/dns.rs"]
mod dns;
#[path = "supervisor/metrics.rs"]
mod metrics;
#[path = "supervisor/reactor.rs"]
mod reactor;
#[path = "supervisor/sdk.rs"]
mod sdk;
#[path = "supervisor/sys_linux.rs"]
mod sys_linux;
#[path = "supervisor/tls.rs"]
mod tls;
use config::*;
use control::*;
use dns::*;
use reactor::*;
use sdk::*;
use sys_linux::*;
use tls::*;

static TUNNEL_GENERATION: AtomicU64 = AtomicU64::new(0);
static TERMINATE: AtomicBool = AtomicBool::new(false);
static ACTIVE_SOCKS_CLIENTS: AtomicUsize = AtomicUsize::new(0);
static SOCKS_GATE_OPEN: AtomicBool = AtomicBool::new(false);

fn recovery_delay(attempts: u32) -> Duration {
    Duration::from_secs(match attempts % 3 {
        0 if attempts == 0 => 10,
        1 => 30,
        2 => 60,
        _ => 300,
    })
}
fn jitter(seconds: u64) -> Duration {
    let factor = 850 + (random_u16().unwrap_or(150) % 301) as u64;
    Duration::from_millis(seconds.saturating_mul(factor))
}
fn keepalive_error(index: usize, error: &str) -> String {
    let category = if error.starts_with("TLS handshake") {
        "TLS handshake failed"
    } else if error.starts_with("TLS") {
        "TLS failed"
    } else if error.starts_with("SOCKS") {
        "SOCKS failed"
    } else if error.starts_with("keepalive target") {
        "invalid target"
    } else {
        "HTTP failed"
    };
    format!("keepalive target #{} {}", index + 1, category)
}

struct Supervisor {
    cfg: Config,
    sdk: Option<Sdk>,
    auth: AuthCredentials,
    status: Status,
    reactor: Option<Reactor>,
    started: Instant,
    recovery_attempts: u32,
    recovery_due: Option<Instant>,
    keepalive_failures: u32,
    keepalive_duration: u64,
    alerts: metrics::Alerts,
    last_trim: Instant,
    last_watchdog: Instant,
    next_keepalive: Instant,
    health_failures: u32,
    data_plane_healthy: bool,
    data_plane_last_error: String,
    data_plane_last_checked: u64,
    data_plane_last_ok: u64,
    keepalive_last_run: u64,
    keepalive_last_ok: u64,
    keepalive_last_error: String,
}

impl Supervisor {
    fn new(cfg: Config) -> Result<Self, String> {
        let supervisor = Self {
            auth: AuthCredentials::load(&cfg.helper_env_file),
            next_keepalive: Instant::now() + jitter(cfg.keepalive_interval_seconds),
            cfg,
            sdk: None,
            status: Status::default(),
            reactor: None,
            started: Instant::now(),
            recovery_attempts: 0,
            recovery_due: None,
            keepalive_failures: 0,
            keepalive_duration: 0,
            alerts: metrics::Alerts::default(),
            last_trim: Instant::now(),
            last_watchdog: Instant::now(),
            health_failures: 0,
            data_plane_healthy: false,
            data_plane_last_error: String::new(),
            data_plane_last_checked: 0,
            data_plane_last_ok: 0,
            keepalive_last_run: 0,
            keepalive_last_ok: 0,
            keepalive_last_error: String::new(),
        };
        supervisor.set_socks_gate(false)?;
        Ok(supervisor)
    }

    fn sdk_mut(&mut self) -> Result<&mut Sdk, String> {
        if self.sdk.is_none() {
            self.sdk = Some(Sdk::load(&self.cfg.sdk_path)?);
        }
        Ok(self.sdk.as_mut().expect("sdk loaded"))
    }

    fn pending_sms(&self) -> bool {
        self.sdk
            .as_ref()
            .map(|sdk| sdk.pending_sms)
            .unwrap_or(false)
    }

    fn pending_sms_time_remaining(&mut self) -> i64 {
        match self.sdk.as_mut() {
            Some(sdk) => sdk.pending_sms_time_remaining(&self.cfg),
            None => -1,
        }
    }

    fn mark_pending_sms(&mut self) {
        if let Ok(sdk) = self.sdk_mut() {
            sdk.mark_pending_sms();
        }
    }

    fn clear_pending_sms(&mut self) {
        if let Some(sdk) = self.sdk.as_mut() {
            sdk.clear_pending_sms();
        }
    }

    fn data_plane_probe_enabled(&self) -> bool {
        !self.cfg.health_dns_probe_host.is_empty() || !self.cfg.health_socks_probe_host.is_empty()
    }

    fn keepalive_enabled(&self) -> bool {
        self.cfg.keepalive_interval_seconds > 0 && !self.cfg.keepalive_urls().is_empty()
    }

    fn invalidate_tunnel(&self) {
        SOCKS_GATE_OPEN.store(false, Ordering::SeqCst);
        TUNNEL_GENERATION.fetch_add(1, Ordering::AcqRel);
        if let Some(reactor) = &self.reactor {
            reactor.notify()
        }
    }
    fn live_probe(&mut self, periodic: bool) {
        let status = self.sdk_status();
        if status.connected {
            let _ = self.refresh_socks_gate(periodic);
        }
    }
    fn record_probe(
        &mut self,
        result: Result<(), &'static str>,
        periodic: bool,
        ready: bool,
    ) -> Result<(), String> {
        self.data_plane_last_checked = unix_time();
        let result = if !ready {
            Err(result.err().unwrap_or("tunnel unavailable"))
        } else {
            result.and_then(|()| self.set_socks_gate(true).map_err(|_| "SOCKS gate failed"))
        };
        self.data_plane_healthy = result.is_ok();
        if self.data_plane_healthy {
            self.data_plane_last_error.clear();
            self.data_plane_last_ok = self.data_plane_last_checked;
            self.health_failures = 0;
            self.recovery_attempts = 0;
            self.recovery_due = None;
            return Ok(());
        }
        let err = result.err().unwrap_or("tunnel unavailable");
        self.data_plane_last_error = err.to_owned();
        if periodic {
            self.health_failures = self.health_failures.saturating_add(1);
        }
        let threshold = self.health_failures >= self.cfg.health_failure_threshold.max(1);
        if !ready || threshold || !SOCKS_GATE_OPEN.load(Ordering::SeqCst) {
            self.close_socks_gate();
        }
        if periodic && threshold && self.recovery_due.is_none() {
            self.recovery_due = Some(Instant::now() + recovery_delay(self.recovery_attempts));
        }
        Err(err.into())
    }
    fn refresh_socks_gate(&mut self, periodic: bool) -> Result<(), String> {
        let ready = self.status.connected && self.tunnel_device_ready();
        if !ready {
            return self.record_probe(Err("tunnel unavailable"), periodic, false);
        }
        if matches!(self.ensure_socks_proxy(), "disabled" | "failed") {
            return self.record_probe(Err("SOCKS unavailable"), periodic, false);
        }
        ensure_socks_fallback_dns_allow(&self.cfg.socks_dns_fallback());
        let result = self.check_data_plane();
        self.record_probe(result, periodic, self.tunnel_device_ready())
    }
    fn hard_reset_runtime(&mut self, reason: &str) {
        eprintln!("data-plane health hard reset: {}", reason);
        self.reset_socks_proxy();
        self.stop_xtunnel();
        self.stop_core();
        if let Some(sdk) = self.sdk.as_mut() {
            sdk.reset_session();
        }
        self.sdk = None;
        self.clear_pending_sms();
        self.health_failures = 0;
        self.data_plane_healthy = false;
        self.status = Status::default();
        self.recovery_due = None;
        self.data_plane_last_error = "runtime reset".into();
        self.data_plane_last_checked = unix_time();
    }

    fn end_sdk_session(&mut self) {
        if let Some(sdk) = &mut self.sdk {
            sdk.reset_session();
        }
        self.recovery_due = None;
        self.health_failures = 0;
        self.keepalive_failures = 0;
        self.keepalive_last_error.clear();
    }

    fn expire_pending_sms_if_needed(&mut self) -> bool {
        if self.pending_sms_time_remaining() != 0 {
            return false;
        }
        self.end_sdk_session();
        self.status = Status::default();
        self.reset_socks_proxy();
        self.stop_xtunnel();
        self.stop_core();
        true
    }

    fn sdk_status(&mut self) -> Status {
        let status = self.query_sdk_status();
        if self.status.connected != status.connected {
            self.invalidate_tunnel();
        }
        if !status.connected {
            self.close_socks_gate();
            self.data_plane_healthy = false;
        }
        self.status = status.clone();
        status
    }

    fn query_sdk_status(&mut self) -> Status {
        self.expire_pending_sms_if_needed();
        if !self.atrust_runtime_active() {
            return Status::idle(self.pending_sms());
        }
        let server = self.auth.server.clone();
        match self.sdk_mut() {
            Ok(sdk) => sdk.status(&server),
            Err(_) => Status {
                sdk_code: -1,
                ..Status::idle(false)
            },
        }
    }

    fn connect_json(&mut self) -> String {
        if self.auth.server.is_empty() {
            return failed_json("aTrust server is not configured", "missing-server", 0);
        }
        if self.auth.username.is_empty() || self.auth.password.is_empty() {
            return failed_json(
                "aTrust credentials are not configured",
                "missing-credentials",
                0,
            );
        }
        if self.ensure_core_started() == "failed" {
            return failed_json("aTrust core failed to start", "core-start-failed", 0);
        }
        if self.sdk_mut().is_err() {
            return failed_json("aTrust SDK load failed", "sdk-load-failed", 0);
        }
        self.wait_for_core_ready();
        if TERMINATE.load(Ordering::SeqCst) {
            return failed_json("stopping", "shutdown", 0);
        }
        let current = self.sdk_status();
        if current.connected {
            let _ = self.refresh_socks_gate(false);
            if self.data_plane_healthy {
                self.signal_connected_hook();
            }
            return self.snapshot().json();
        }
        if self.pending_sms() {
            let ttl = self.pending_sms_time_remaining();
            return format!(
                "{{\"status\":\"sms_required\",\"message\":\"SMS verification code already pending\",\
                 \"blocker\":\"sms-code-required\",\"sdkCode\":{},\"nextAuth\":{},\
                 \"pendingSms\":true,\"pendingSmsExpiresIn\":{}}}",
                current.sdk_code, AUTH_SMS, ttl
            );
        }

        self.invalidate_tunnel();
        self.recovery_due = None;
        let server = self.auth.server.clone();
        let init = self.sdk_mut().map_or(-1, |sdk| sdk.prepare_login(&server));
        if init != 0 {
            return failed_json(
                "aTrust SDK initialization failed",
                "sdk-initial-failed",
                init,
            );
        }
        let mut candidates = Vec::new();
        if self.auth.username.contains('@') {
            candidates.push(self.auth.username.clone());
        } else if !self.auth.domain.is_empty() {
            candidates.push(format!("{}@{}", self.auth.username, self.auth.domain));
            candidates.push(self.auth.username.clone());
        } else {
            candidates.push(self.auth.username.clone());
        }

        let mut last_code = 0;
        let mut last_next_auth = 0;
        for (index, candidate) in candidates.iter().enumerate() {
            if TERMINATE.load(Ordering::SeqCst) {
                return failed_json("stopping", "shutdown", 0);
            }
            let candidate_c = match CString::new(candidate.as_str()) {
                Ok(value) => value,
                Err(_) => continue,
            };
            let password_c = match CString::new(self.auth.password.as_str()) {
                Ok(value) => value,
                Err(_) => {
                    return failed_json(
                        "aTrust credentials are not configured",
                        "invalid-credentials",
                        0,
                    )
                }
            };
            let sdk_offset = file_size(&self.cfg.sdk_api_log);
            let core_offset = file_size(DEFAULT_CORE_AGENT_LOG);
            let (code, next_auth) = match self.sdk_mut() {
                Ok(sdk) => sdk.password_login(&candidate_c, &password_c),
                Err(_) => return failed_json("aTrust SDK load failed", "sdk-load-failed", 0),
            };
            last_code = code;
            last_next_auth = next_auth;
            if code == 0 && next_auth == AUTH_SMS {
                let sms_code = match self.sdk_mut() {
                    Ok(sdk) => sdk.request_sms(),
                    Err(_) => return failed_json("aTrust SDK load failed", "sdk-load-failed", 0),
                };
                if sms_code == 0 || self.sms_log_success_since(sdk_offset, core_offset) {
                    self.mark_pending_sms();
                    let ttl = self.pending_sms_time_remaining();
                    return format!(
                        "{{\"status\":\"sms_required\",\"message\":\"SMS verification code sent\",\
                         \"blocker\":\"sms-code-required\",\"sdkCode\":{},\"nextAuth\":{},\
                         \"pendingSms\":true,\"pendingSmsExpiresIn\":{},\
                         \"auth\":{{\"sdkCode\":{},\"nextAuth\":{},\"candidate\":{}}}}}",
                        sms_code, AUTH_SMS, ttl, code, next_auth, index
                    );
                }
                return failed_json(
                    "aTrust SDK failed to request SMS verification code",
                    "sms-fetch-failed",
                    sms_code,
                );
            }
            if code == 0 && next_auth == AUTH_OK {
                let xtunnel = self.ensure_xtunnel_started();
                let connected = self.wait_for_connected();
                if connected.connected {
                    let socks = match self.finish_login(connected.sdk_code) {
                        Ok(socks) => socks,
                        Err(response) => return response,
                    };
                    return format!(
                        "{{\"status\":\"connected\",\"message\":\"aTrust connected\",\"sdkCode\":{},\
                         \"connected\":true,\"pendingSms\":false,\"userStatus\":{},\"tunnelStatus\":{},\
                         \"xtunnel\":{{\"status\":\"{}\"}},\"socks\":{{\"status\":\"{}\"}}}}",
                        connected.sdk_code, connected.user_status, connected.tunnel_status, xtunnel, socks
                    );
                }
                return format!(
                    "{{\"status\":\"failed\",\"message\":\"aTrust password login returned OK but tunnel did not connect\",\
                     \"connected\":false,\"userStatus\":{},\"tunnelStatus\":{},\"xtunnel\":{{\"status\":\"{}\"}}}}",
                    connected.user_status, connected.tunnel_status, xtunnel
                );
            }
            if self.sms_log_success_since(sdk_offset, core_offset) {
                self.mark_pending_sms();
                let ttl = self.pending_sms_time_remaining();
                return format!(
                    "{{\"status\":\"sms_required\",\"message\":\"SMS verification code sent\",\
                     \"blocker\":\"sms-code-required\",\"sdkCode\":{},\"nextAuth\":{},\
                     \"pendingSms\":true,\"pendingSmsExpiresIn\":{},\
                     \"auth\":{{\"sdkCode\":{},\"nextAuth\":{},\"candidate\":{},\
                     \"source\":\"core-log\"}}}}",
                    code, AUTH_SMS, ttl, code, next_auth, index
                );
            }
        }
        format!(
            "{{\"status\":\"failed\",\"message\":\"aTrust password login failed\",\
             \"error\":\"password-login-failed\",\"sdkCode\":{},\"nextAuth\":{}}}",
            last_code, last_next_auth
        )
    }

    fn submit_sms_json(&mut self, code: &str) -> String {
        if self.auth.server.is_empty() {
            return failed_json("aTrust server is not configured", "missing-server", 0);
        }
        if code.len() < 4 || code.len() > 8 || !code.chars().all(|ch| ch.is_ascii_digit()) {
            return failed_json("SMS code must be 4 to 8 digits", "invalid-sms-code", 0);
        }
        let current = self.sdk_status();
        if current.connected {
            let _ = self.refresh_socks_gate(false);
            if self.data_plane_healthy {
                self.signal_connected_hook();
            }
            return self.snapshot().json();
        }
        if !self.pending_sms() && !contains_process("aTrustAgent --plugin plugins/aTrustCore") {
            return format!(
                "{{\"status\":\"blocked\",\"message\":\"aTrust SMS session expired; request a new SMS code\",\
                 \"blocker\":\"sms-session-expired\",\"sdkCode\":{},\"connected\":false,\
                 \"pendingSms\":false,\"userStatus\":{},\"tunnelStatus\":{}}}",
                current.sdk_code, current.user_status, current.tunnel_status
            );
        }
        if !self.pending_sms() {
            self.mark_pending_sms();
        }
        if self.ensure_core_started() == "failed" {
            return failed_json("aTrust core failed to start", "core-start-failed", 0);
        }
        let code_c = match CString::new(code) {
            Ok(value) => value,
            Err(_) => return failed_json("SMS code must be 4 to 8 digits", "invalid-sms-code", 0),
        };
        let sdk_offset = file_size(&self.cfg.sdk_api_log);
        let core_offset = file_size(DEFAULT_CORE_AGENT_LOG);
        let (sdk_code, next_auth) = match self.sdk_mut() {
            Ok(sdk) => sdk.sms_login(&code_c),
            Err(_) => return failed_json("aTrust SDK load failed", "sdk-load-failed", 0),
        };
        if sdk_code != 0 {
            if self.sms_auth_success_since(sdk_offset, core_offset) {
                let xtunnel = self.ensure_xtunnel_started();
                let connected = self.wait_for_connected();
                if connected.connected {
                    let socks = match self.finish_login(sdk_code) {
                        Ok(socks) => socks,
                        Err(response) => return response,
                    };
                    return format!(
                        "{{\"status\":\"connected\",\"message\":\"aTrust connected\",\"sdkCode\":{},\
                         \"connected\":true,\"pendingSms\":false,\"userStatus\":{},\"tunnelStatus\":{},\
                         \"xtunnel\":{{\"status\":\"{}\"}},\"socks\":{{\"status\":\"{}\"}},\
                         \"auth\":{{\"source\":\"core-log\"}}}}",
                        sdk_code, connected.user_status, connected.tunnel_status, xtunnel, socks
                    );
                }
                return format!(
                    "{{\"status\":\"failed\",\"message\":\"aTrust SMS verification succeeded but tunnel did not connect\",\
                     \"connected\":false,\"userStatus\":{},\"tunnelStatus\":{},\"xtunnel\":{{\"status\":\"{}\"}},\
                     \"auth\":{{\"source\":\"core-log\"}}}}",
                    connected.user_status, connected.tunnel_status, xtunnel
                );
            }
            let ttl = self.pending_sms_time_remaining();
            return format!(
                "{{\"status\":\"failed\",\"message\":\"aTrust SMS verification failed\",\
                 \"error\":\"sms-login-failed\",\"sdkCode\":{},\"nextAuth\":{},\
                 \"pendingSms\":true,\"pendingSmsExpiresIn\":{}}}",
                sdk_code, next_auth, ttl
            );
        }
        if next_auth == AUTH_OK {
            let xtunnel = self.ensure_xtunnel_started();
            let connected = self.wait_for_connected();
            if connected.connected {
                let socks = match self.finish_login(connected.sdk_code) {
                    Ok(socks) => socks,
                    Err(response) => return response,
                };
                return format!(
                    "{{\"status\":\"connected\",\"message\":\"aTrust connected\",\"sdkCode\":{},\
                     \"connected\":true,\"pendingSms\":false,\"userStatus\":{},\"tunnelStatus\":{},\
                     \"xtunnel\":{{\"status\":\"{}\"}},\"socks\":{{\"status\":\"{}\"}}}}",
                    connected.sdk_code,
                    connected.user_status,
                    connected.tunnel_status,
                    xtunnel,
                    socks
                );
            }
            return format!(
                "{{\"status\":\"failed\",\"message\":\"aTrust SMS verification succeeded but tunnel did not connect\",\
                 \"connected\":false,\"userStatus\":{},\"tunnelStatus\":{},\"xtunnel\":{{\"status\":\"{}\"}}}}",
                connected.user_status, connected.tunnel_status, xtunnel
            );
        }
        if next_auth == AUTH_SMS {
            self.mark_pending_sms();
            let ttl = self.pending_sms_time_remaining();
            return format!(
                "{{\"status\":\"sms_required\",\"message\":\"aTrust still requires SMS verification\",\
                 \"blocker\":\"sms-code-required\",\"sdkCode\":{},\"nextAuth\":{},\
                 \"pendingSms\":true,\"pendingSmsExpiresIn\":{}}}",
                sdk_code, next_auth, ttl
            );
        }
        format!(
            "{{\"status\":\"blocked\",\"message\":\"aTrust requires an unsupported secondary authentication method\",\
             \"blocker\":\"unsupported-secondary-auth\",\"sdkCode\":{},\"nextAuth\":{}}}",
            sdk_code, next_auth
        )
    }

    fn finish_login(&mut self, sdk_code: i32) -> Result<&'static str, String> {
        self.clear_pending_sms();
        let socks = self.ensure_socks_proxy();
        if let Err(err) = self.refresh_socks_gate(false) {
            eprintln!("data-plane health failed immediately after login: {}", err);
            if socks != "disabled" || self.cfg.socks_gate_self_manage {
                return Err(failed_json("SOCKS gate closed", "gate-closed", sdk_code));
            }
        }
        self.signal_connected_hook();
        Ok(socks)
    }

    fn disconnect_json(&mut self) -> String {
        self.invalidate_tunnel();
        self.recovery_due = None;
        self.close_socks_gate();
        let before = self.sdk_status();
        if !before.connected
            && !contains_process("aTrustAgent --plugin plugins/aTrustCore")
            && !contains_process("aTrustXtunnel-64")
        {
            self.end_sdk_session();
            self.reset_socks_proxy();
            return format!(
                "{{\"status\":\"disconnected\",\"message\":\"aTrust disconnected\",\
                 \"sdkCode\":{},\"connected\":false,\"pendingSms\":false,\
                 \"userStatus\":{},\"tunnelStatus\":{},\
                 \"core\":{{\"status\":\"not-running\"}},\"xtunnel\":{{\"status\":\"not-running\"}}}}",
                before.sdk_code, before.user_status, before.tunnel_status
            );
        }
        let server = self.auth.server.clone();
        let init = match self.sdk_mut() {
            Ok(sdk) => sdk.ensure_initial(&server),
            Err(_) => return failed_json("aTrust SDK load failed", "sdk-load-failed", 0),
        };
        if init != 0 {
            return failed_json(
                "aTrust SDK initialization failed",
                "sdk-initial-failed",
                init,
            );
        }
        let code = match self.sdk_mut() {
            Ok(sdk) => sdk.logout(),
            Err(_) => return failed_json("aTrust SDK load failed", "sdk-load-failed", 0),
        };
        if code != 0 {
            return failed_json("aTrust logout failed", "logout-failed", code);
        }
        for _ in 0..8 {
            if TERMINATE.load(Ordering::SeqCst) {
                break;
            }
            let current = self.sdk_status();
            if !current.connected {
                self.end_sdk_session();
                let xtunnel = self.stop_xtunnel();
                let core = self.stop_core();
                self.reset_socks_proxy();
                return format!(
                    "{{\"status\":\"disconnected\",\"message\":\"aTrust disconnected\",\
                     \"sdkCode\":{},\"connected\":false,\"pendingSms\":false,\
                     \"userStatus\":{},\"tunnelStatus\":{},\
                     \"core\":{{\"status\":\"{}\"}},\"xtunnel\":{{\"status\":\"{}\"}}}}",
                    code, current.user_status, current.tunnel_status, core, xtunnel
                );
            }
            lifecycle_delay(Duration::from_secs(1));
        }
        self.hard_reset_runtime("disconnect could not verify SDK logout");
        format!(
            "{{\"status\":\"disconnected\",\"message\":\"aTrust runtime was force reset after logout verification failed\",\
             \"sdkCode\":{},\"connected\":false,\"pendingSms\":false,\
             \"userStatus\":0,\"tunnelStatus\":0,\
             \"core\":{{\"status\":\"force-reset\"}},\"xtunnel\":{{\"status\":\"force-reset\"}}}}",
            code
        )
    }

    fn ensure_core_started(&self) -> &'static str {
        if TERMINATE.load(Ordering::SeqCst) {
            return "failed";
        }
        if !env_flag_enabled("ATRUST_ON_DEMAND_CORE", true) {
            return "disabled";
        }
        if contains_process("aTrustAgent --plugin plugins/aTrustCore") {
            return "already-running";
        }
        let agent = format!("{}/aTrustAgent", self.cfg.vpn_bin);
        if !Path::new(&agent).exists() {
            return "failed";
        }
        let null = open_null();
        let mut cmd = Command::new(agent);
        if !self.cfg.agent_arena.is_empty() {
            cmd.env("MALLOC_ARENA_MAX", &self.cfg.agent_arena);
        }
        if !self.cfg.agent_mmap_threshold.is_empty() {
            cmd.env("MALLOC_MMAP_THRESHOLD_", &self.cfg.agent_mmap_threshold);
        }
        if !self.cfg.agent_trim_threshold.is_empty() {
            cmd.env("MALLOC_TRIM_THRESHOLD_", &self.cfg.agent_trim_threshold);
        }
        if !self.cfg.agent_top_pad.is_empty() {
            cmd.env("MALLOC_TOP_PAD_", &self.cfg.agent_top_pad);
        }
        let mut agent_preload = child_ld_preload();
        if !self.cfg.agent_malloc_trim_interval.is_empty()
            && Path::new("/opt/atrust-lite/libmalloc_trim.so").exists()
        {
            if !agent_preload.is_empty() {
                agent_preload.push(':');
            }
            agent_preload.push_str("/opt/atrust-lite/libmalloc_trim.so");
            cmd.env(
                "ATRUST_MALLOC_TRIM_INTERVAL_SECONDS",
                &self.cfg.agent_malloc_trim_interval,
            );
        }
        cmd.arg("--plugin")
            .arg("plugins/aTrustCore")
            .arg("--enable-http")
            .arg("--enable-event-center")
            .stdin(null)
            .stdout(open_log(DEFAULT_CORE_AGENT_LOG))
            .stderr(open_log(DEFAULT_CORE_AGENT_LOG))
            .env("FAKE_LOGIN", "sangfor")
            .env("LD_PRELOAD", agent_preload)
            .env("LD_LIBRARY_PATH", self.cfg.library_path());
        unsafe {
            cmd.pre_exec(|| {
                setsid();
                Ok(())
            });
        }
        if cmd.spawn().is_err() {
            return "failed";
        }
        for _ in 0..20 {
            if TERMINATE.load(Ordering::SeqCst) {
                return "failed";
            }
            if contains_process("aTrustAgent --plugin plugins/aTrustCore") {
                return "started";
            }
            lifecycle_delay(Duration::from_millis(500));
        }
        "failed"
    }

    fn stop_core(&self) -> &'static str {
        if !env_flag_enabled("ATRUST_STOP_CORE_ON_DISCONNECT", true) {
            return "disabled";
        }
        if !contains_process("aTrustAgent --plugin plugins/aTrustCore") {
            return "not-running";
        }
        kill_matching_processes("aTrustAgent --plugin plugins/aTrustCore");
        "stopped"
    }

    fn ensure_xtunnel_started(&self) -> &'static str {
        if TERMINATE.load(Ordering::SeqCst) {
            return "failed";
        }
        if !env_flag_enabled("ATRUST_ON_DEMAND_XTUNNEL", true) {
            return "disabled";
        }
        if contains_process("aTrustXtunnel-64") {
            return "already-running";
        }
        let xtunnel = format!("{}/aTrustXtunnel-64", self.cfg.vpn_bin);
        if !Path::new(&xtunnel).exists() {
            return "failed";
        }
        let null = open_null();
        let mut cmd = Command::new(xtunnel);
        if !self.cfg.xtunnel_gomemlimit.is_empty() {
            cmd.env("GOMEMLIMIT", &self.cfg.xtunnel_gomemlimit);
        }
        if !self.cfg.xtunnel_gogc.is_empty() {
            cmd.env("GOGC", &self.cfg.xtunnel_gogc);
        }
        if !self.cfg.xtunnel_arena.is_empty() {
            cmd.env("MALLOC_ARENA_MAX", &self.cfg.xtunnel_arena);
        }
        if self.cfg.xtunnel_no_watchdog {
            cmd.env("GO_DEBUG_MODE", "1");
        }
        cmd.stdin(null)
            .stdout(open_log("/root/.atrust-lite/xtunnel.log"))
            .stderr(open_log("/root/.atrust-lite/xtunnel.log"))
            .env("FAKE_LOGIN", "sangfor")
            .env("LD_PRELOAD", child_ld_preload())
            .env("LD_LIBRARY_PATH", self.cfg.library_path());
        unsafe {
            cmd.pre_exec(|| {
                setsid();
                Ok(())
            });
        }
        if cmd.spawn().is_err() {
            return "failed";
        }
        for _ in 0..10 {
            if TERMINATE.load(Ordering::SeqCst) {
                return "failed";
            }
            if contains_process("aTrustXtunnel-64") {
                return "started";
            }
            lifecycle_delay(Duration::from_millis(500));
        }
        "failed"
    }

    fn stop_xtunnel(&self) -> &'static str {
        if !env_flag_enabled("ATRUST_STOP_XTUNNEL_ON_DISCONNECT", true) {
            return "disabled";
        }
        if !contains_process("aTrustXtunnel-64") {
            return "not-running";
        }
        kill_matching_processes("aTrustXtunnel-64");
        "stopped"
    }

    fn ensure_socks_proxy(&mut self) -> &'static str {
        if !env_flag_enabled("ATRUST_ENABLE_SOCKS_PROXY", true) {
            self.close_socks_gate();
            return "disabled";
        }
        if self
            .reactor
            .as_ref()
            .is_some_and(|r| r.running() && r.socks.is_some())
        {
            return "already-running";
        }
        kill_matching_processes("/opt/atrust-lite/microsocks");
        kill_matching_processes("/usr/bin/microsocks");
        if self.reactor.is_none() {
            self.reactor = Reactor::start(&self.cfg).ok();
        }
        if let Some(reactor) = self.reactor.as_mut() {
            if TcpListener::bind((self.cfg.socks_bind.as_str(), self.cfg.socks_port))
                .and_then(|l| reactor.listen(Some(l)))
                .is_ok()
            {
                return "started";
            }
        }
        self.close_socks_gate();
        "failed"
    }
    fn close_socks_gate(&self) {
        if let Err(err) = self.set_socks_gate(false) {
            eprintln!("SOCKS gate close failed: {}", err);
        }
    }

    fn set_socks_gate(&self, open: bool) -> Result<(), String> {
        if open {
            let result = self.sync_socks_rule(true).and_then(|_| {
                if TERMINATE.load(Ordering::SeqCst) {
                    return Err("supervisor is stopping".into());
                }
                self.write_socks_gate_state("open")
            });
            if let Err(err) = result {
                self.close_socks_gate();
                return Err(err);
            }
            SOCKS_GATE_OPEN.store(true, Ordering::SeqCst);
            Ok(())
        } else {
            SOCKS_GATE_OPEN.store(false, Ordering::SeqCst);
            if let Some(r) = &self.reactor {
                r.notify();
            }
            let rule = self.sync_socks_rule(false);
            let state = self.write_socks_gate_state("closed");
            rule.and(state)
        }
    }

    fn sync_socks_rule(&self, open: bool) -> Result<(), String> {
        if !self.cfg.socks_gate_self_manage {
            return Ok(());
        }
        let port = self.cfg.socks_port.to_string();
        let rule = [
            "!",
            "-i",
            "lo",
            "-p",
            "tcp",
            "-m",
            "tcp",
            "--dport",
            &port,
            "-j",
            "REJECT",
            "--reject-with",
            "tcp-reset",
        ];
        let run = |op: &str| {
            Command::new("iptables")
                .args([op, "INPUT"])
                .args(rule)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .ok()
                .and_then(|s| s.code())
        };
        // Remove duplicates, but never mistake a failed check for an absent rule.
        for _ in 0..64 {
            match run("-C") {
                Some(0) if !open => return Ok(()),
                Some(0) if run("-D") == Some(0) => continue,
                Some(1) if open && command_ok("iptables", &["-S", "INPUT"]) => return Ok(()),
                Some(1) if !open && run("-I") == Some(0) => continue,
                _ => break,
            }
        }
        Err(format!(
            "cannot enforce SOCKS INPUT rule for port {} (open={})",
            port, open
        ))
    }

    fn reset_socks_proxy(&mut self) {
        self.invalidate_tunnel();
        self.close_socks_gate();
        if let Some(r) = &mut self.reactor {
            if r.socks.is_some() {
                let _ = r.listen(None);
            }
        }
        kill_matching_processes("/opt/atrust-lite/microsocks");
        kill_matching_processes("/usr/bin/microsocks");
    }
    fn write_socks_gate_state(&self, state: &str) -> Result<(), String> {
        if self.cfg.socks_gate_state_file.is_empty()
            || fs::read_to_string(&self.cfg.socks_gate_state_file)
                .map(|current| current.trim() == state)
                .unwrap_or(false)
        {
            return Ok(());
        }
        if let Some(parent) = Path::new(&self.cfg.socks_gate_state_file).parent() {
            let _ = fs::create_dir_all(parent);
        }
        let tmp = format!(
            "{}.tmp.{}",
            self.cfg.socks_gate_state_file,
            std::process::id()
        );
        fs::write(&tmp, format!("{}\n", state))
            .and_then(|_| fs::rename(tmp, &self.cfg.socks_gate_state_file))
            .map_err(|err| format!("write SOCKS gate state: {}", err))
    }

    fn signal_connected_hook(&self) {
        if self.cfg.connected_signal_file.is_empty() {
            return;
        }
        if let Some(parent) = Path::new(&self.cfg.connected_signal_file).parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(mut file) = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.cfg.connected_signal_file)
        {
            let _ = writeln!(file, "{} connected", unix_time());
        }
    }

    fn wait_for_connected(&mut self) -> Status {
        for _ in 0..12 {
            if TERMINATE.load(Ordering::SeqCst) {
                return Status::idle(false);
            }
            let current = self.sdk_status();
            if current.connected {
                dedupe_atrust_dns_rule();
                return current;
            }
            lifecycle_delay(Duration::from_secs(1));
        }
        let status = self.sdk_status();
        if status.connected {
            dedupe_atrust_dns_rule();
        }
        status
    }

    fn wait_for_core_ready(&mut self) {
        for _ in 0..8 {
            if TERMINATE.load(Ordering::SeqCst) {
                return;
            }
            let current = self.sdk_status();
            if current.sdk_code == 0 && (current.user_status != 0 || current.tunnel_status != 0) {
                return;
            }
            lifecycle_delay(Duration::from_millis(500));
        }
    }

    fn atrust_runtime_active(&self) -> bool {
        self.pending_sms()
            || contains_process("aTrustAgent --plugin plugins/aTrustCore")
            || contains_process("aTrustXtunnel-64")
    }

    fn watchdog_tick_if_due(&mut self) -> bool {
        if self.cfg.watchdog_interval_seconds == 0
            || self.last_watchdog.elapsed().as_secs() < self.cfg.watchdog_interval_seconds.max(5)
        {
            return false;
        }
        self.last_watchdog = Instant::now();
        self.live_probe(true);
        if !self.status.connected && !self.pending_sms() && self.recovery_due.is_none() {
            self.health_failures = 0;
            if self.reactor.as_ref().is_some_and(|r| r.socks.is_some())
                || self.atrust_runtime_active()
            {
                self.end_sdk_session();
                self.reset_socks_proxy();
                self.stop_xtunnel();
                self.stop_core();
            }
        }
        true
    }
    fn recover_if_due(&mut self) -> bool {
        if !self.recovery_due.is_some_and(|t| Instant::now() >= t) || self.pending_sms() {
            return false;
        }
        self.recovery_attempts = self.recovery_attempts.saturating_add(1);
        self.reset_socks_proxy();
        self.stop_xtunnel();
        lifecycle_delay(Duration::from_secs(2));
        if TERMINATE.load(Ordering::SeqCst) {
            return true;
        }
        self.ensure_xtunnel_started();
        if self.wait_for_connected().connected {
            let _ = self.refresh_socks_gate(false);
        }
        if self.recovery_attempts > 0 {
            self.recovery_due = Some(Instant::now() + recovery_delay(self.recovery_attempts));
        }
        true
    }
    fn check_data_plane(&self) -> Result<(), &'static str> {
        if !self.cfg.health_dns_probe_host.is_empty() {
            self.probe_atrust_dns(&self.cfg.health_dns_probe_host)
                .map_err(|_| "DNS probe failed")?;
        }
        if !self.cfg.health_socks_probe_host.is_empty() {
            self.probe_socks_connect(
                &self.cfg.health_socks_probe_host,
                self.cfg.health_socks_probe_port,
            )
            .map_err(|_| "SOCKS probe failed")?;
        }
        Ok(())
    }
    fn keepalive_tick_if_due(&mut self) -> bool {
        if !self.status.connected
            || !self.data_plane_healthy
            || Instant::now() < self.next_keepalive
            || !self.keepalive_enabled()
        {
            return false;
        }
        let start = Instant::now();
        self.keepalive_last_run = unix_time();
        match self.run_keepalive_requests() {
            Ok(()) => {
                self.keepalive_last_ok = unix_time();
                self.keepalive_last_error.clear();
                self.keepalive_failures = 0;
            }
            Err(err) => {
                self.keepalive_last_error = err;
                self.keepalive_failures = self.keepalive_failures.saturating_add(1);
            }
        }
        let elapsed = start.elapsed();
        self.keepalive_duration = elapsed.as_millis() as u64;
        metrics::KEEPALIVE_TIME.observe(elapsed);
        self.next_keepalive = Instant::now() + jitter(self.cfg.keepalive_interval_seconds);
        true
    }
    fn run_keepalive_requests(&self) -> Result<(), String> {
        let urls = self.cfg.keepalive_urls();
        let mut failures = Vec::new();
        for (index, url) in urls.into_iter().enumerate() {
            if TERMINATE.load(Ordering::SeqCst) {
                return Err("supervisor is stopping".to_string());
            }
            match self.run_keepalive_request(&url) {
                Ok(()) => return Ok(()),
                Err(err) => failures.push(keepalive_error(index, &err)),
            }
        }
        Err(failures.join("; "))
    }

    fn run_keepalive_request(&self, url: &str) -> Result<(), String> {
        let target = parse_keepalive_target(url)?;
        let mut stream = self.open_socks_tunnel_with_timeout(
            &target.host,
            target.port,
            self.cfg.keepalive_timeout_seconds,
        )?;
        let request = target.request();
        if target.tls {
            return SharedTlsContext::get()?.send_request(
                &stream,
                &target.host,
                request.as_bytes(),
            );
        }

        stream
            .write_all(request.as_bytes())
            .map_err(|err| format!("HTTP keepalive request write failed: {}", err))?;
        let mut response = [0u8; 4096];
        let count = stream
            .read(&mut response)
            .map_err(|err| format!("HTTP keepalive response read failed: {}", err))?;
        validate_http_response(&response[..count])
    }

    fn probe_atrust_dns(&self, host: &str) -> Result<(), String> {
        let upstream = dns_endpoint(
            &self.cfg.health_dns_upstream_host,
            self.cfg.health_dns_upstream_port,
        )
        .map_err(|err| format!("DNS probe upstream: {}", err))?;
        let timeout = Duration::from_secs(self.cfg.health_probe_timeout_seconds.max(1));
        let (rcode, addresses, _) = query_dns_udp(host, upstream, timeout)?;
        if rcode != 0 {
            return Err(format!("DNS probe returned rcode {}", rcode));
        }
        if addresses.is_empty() {
            return Err(format!("DNS probe for {} returned no IPv4 address", host));
        }
        Ok(())
    }

    fn probe_socks_connect(&self, host: &str, port: u16) -> Result<(), String> {
        self.probe_socks_connect_with_timeout(host, port, self.cfg.health_probe_timeout_seconds)
    }

    fn probe_socks_connect_with_timeout(
        &self,
        host: &str,
        port: u16,
        timeout_seconds: u64,
    ) -> Result<(), String> {
        self.open_socks_tunnel_with_timeout(host, port, timeout_seconds)
            .map(|_| ())
    }

    fn open_socks_tunnel_with_timeout(
        &self,
        host: &str,
        port: u16,
        timeout_seconds: u64,
    ) -> Result<TcpStream, String> {
        let proxy = format!(
            "{}:{}",
            self.cfg.health_socks_proxy_host, self.cfg.socks_port
        );
        let timeout = Duration::from_secs(timeout_seconds.max(1));
        let mut last_err = None;
        for addr in proxy
            .to_socket_addrs()
            .map_err(|err| format!("SOCKS probe proxy address {} failed: {}", proxy, err))?
        {
            match TcpStream::connect_timeout(&addr, timeout) {
                Ok(mut stream) => {
                    let _ = stream.set_read_timeout(Some(timeout));
                    let _ = stream.set_write_timeout(Some(timeout));
                    stream
                        .write_all(&[0x05, 0x01, 0x00])
                        .map_err(|err| format!("SOCKS probe greeting write failed: {}", err))?;
                    let mut greeting = [0u8; 2];
                    stream
                        .read_exact(&mut greeting)
                        .map_err(|err| format!("SOCKS probe greeting read failed: {}", err))?;
                    if greeting != [0x05, 0x00] {
                        return Err(format!("SOCKS probe rejected method: {:02x?}", greeting));
                    }
                    let host_bytes = host.as_bytes();
                    if host_bytes.len() > u8::MAX as usize {
                        return Err(format!("SOCKS probe host is too long: {}", host));
                    }
                    let mut request = Vec::with_capacity(7 + host_bytes.len());
                    request.extend_from_slice(&[0x05, 0x01, 0x00, 0x03, host_bytes.len() as u8]);
                    request.extend_from_slice(host_bytes);
                    request.extend_from_slice(&port.to_be_bytes());
                    stream
                        .write_all(&request)
                        .map_err(|err| format!("SOCKS probe request write failed: {}", err))?;
                    let mut reply = [0u8; 10];
                    stream
                        .read_exact(&mut reply)
                        .map_err(|err| format!("SOCKS probe reply read failed: {}", err))?;
                    if reply[0] == 0x05 && reply[1] == 0x00 {
                        return Ok(stream);
                    }
                    return Err(format!(
                        "SOCKS probe connect to {}:{} returned code {}",
                        host, port, reply[1]
                    ));
                }
                Err(err) => last_err = Some(err),
            }
        }
        Err(format!(
            "SOCKS probe could not connect to proxy {}: {}",
            proxy,
            last_err
                .map(|err| err.to_string())
                .unwrap_or_else(|| "no proxy address".to_string())
        ))
    }

    fn tunnel_device_ready(&self) -> bool {
        if !contains_process("aTrustXtunnel-64") {
            return false;
        }
        Path::new(&format!("/sys/class/net/{}", self.cfg.vpn_tun)).exists()
    }

    fn sms_log_success_since(&self, sdk_offset: u64, core_offset: u64) -> bool {
        sms_log_success_in_file_since(&self.cfg.sdk_api_log, sdk_offset)
            || sms_log_success_in_file_since(DEFAULT_CORE_AGENT_LOG, core_offset)
    }

    fn sms_auth_success_since(&self, sdk_offset: u64, core_offset: u64) -> bool {
        sms_auth_success_in_file_since(&self.cfg.sdk_api_log, sdk_offset)
            || sms_auth_success_in_file_since(DEFAULT_CORE_AGENT_LOG, core_offset)
    }

    fn snapshot(&self) -> StatusSnapshot {
        StatusSnapshot::from_supervisor(self)
    }
    fn trim_logs_if_needed(&mut self) {
        if self.cfg.trim_enabled && self.last_trim.elapsed().as_secs() >= 120 {
            self.last_trim = Instant::now();
            metrics::trim_logs(&self.cfg, self.pending_sms());
        }
    }
    fn serve_forever(&mut self) -> i32 {
        if let Err(e) = self.serve() {
            eprintln!("supervisor failed: {e}");
            return 1;
        }
        self.cleanup();
        0
    }
    fn serve(&mut self) -> io::Result<()> {
        if self.cfg.dns_facade.self_redirect {
            clear_dns_redirect();
        }
        let listener = TcpListener::bind((self.cfg.bind_addr.as_str(), self.cfg.port))?;
        let reactor = Reactor::start(&self.cfg)?;
        if reactor.facade.is_some() {
            if let Some(ip) = self
                .cfg
                .dns_facade
                .redirect_ip(&self.cfg.primary_dns, reactor.upstream)
            {
                install_dns_redirect(ip, self.cfg.dns_facade.port);
            }
        }
        self.reactor = Some(reactor);
        let control = Control::start(listener, &self.cfg, self.snapshot())?;
        self.live_probe(false);
        control.publish(self);
        while !TERMINATE.load(Ordering::SeqCst) {
            if self.reactor.as_ref().is_some_and(|r| !r.running()) {
                handle_signal(SIGTERM);
                break;
            }
            self.auth = control.credentials.read().unwrap().clone();
            if self.expire_pending_sms_if_needed() {
                control.publish(self);
            }
            if self.watchdog_tick_if_due() {
                control.publish(self);
            }
            if self.recover_if_due() {
                control.publish(self);
            }
            if self.keepalive_tick_if_due() {
                control.publish(self);
            }
            self.trim_logs_if_needed();
            reap_children();
            if control.process_one(self) {
                continue;
            }
            let mut deadline = Instant::now() + Duration::from_secs(1); // PID 1 child reap cadence
            if let Some(due) = self.recovery_due.filter(|_| !self.pending_sms()) {
                deadline = deadline.min(due);
            }
            if self.status.connected && self.data_plane_healthy && self.keepalive_enabled() {
                deadline = deadline.min(self.next_keepalive);
            }
            control.wait(deadline);
        }
        control.join();
        Ok(())
    }
    fn cleanup(&mut self) {
        self.reset_socks_proxy();
        self.reactor.take();
        if self.cfg.dns_facade.self_redirect {
            clear_dns_redirect();
        }
        let children = || {
            ["aTrustXtunnel-64", "aTrustAgent"]
                .into_iter()
                .flat_map(|name| process_ids_matching(name, true))
        };
        for pid in children() {
            unsafe {
                kill(pid, SIGTERM);
            }
        }
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            reap_children();
            if children().next().is_none() {
                break;
            }
            let _ = poll_wait(&mut [], Some(Instant::now() + Duration::from_millis(50)));
        }
        for pid in children() {
            unsafe {
                kill(pid, SIGKILL);
            }
        }
        reap_children();
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let mode = args.get(1).map(|s| s.as_str()).unwrap_or("run");
    if matches!(mode, "run" | "serve") {
        Wake::new().expect("shutdown eventfd").install_shutdown();
        unsafe {
            signal(SIGTERM, handle_signal);
            signal(SIGINT, handle_signal);
        }
    }

    let cfg = Config::load();
    if mode == "run" {
        configure_runtime_from_env(&cfg);
    }

    let mut supervisor = match Supervisor::new(cfg) {
        Ok(supervisor) => supervisor,
        Err(err) => {
            eprintln!("{}", err);
            std::process::exit(2);
        }
    };

    let exit_code = match mode {
        "run" | "serve" => supervisor.serve_forever(),
        "status" => {
            supervisor.live_probe(false);
            println!("{}", supervisor.snapshot().json());
            0
        }
        "connect" => {
            println!("{}", supervisor.connect_json());
            0
        }
        "disconnect" => {
            println!("{}", supervisor.disconnect_json());
            0
        }
        other => {
            eprintln!("unsupported mode {}", other);
            2
        }
    };
    std::process::exit(exit_code);
}

fn json_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if ch < ' ' => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out
}

fn failed_json(message: &str, error: &str, sdk_code: i32) -> String {
    format!(
        "{{\"status\":\"failed\",\"message\":\"{}\",\"error\":\"{}\",\"sdkCode\":{}}}",
        message, error, sdk_code
    )
}

fn json_bool(value: bool) -> &'static str {
    if value {
        "true"
    } else {
        "false"
    }
}

fn file_size(path: &str) -> u64 {
    fs::metadata(path).map(|m| m.len()).unwrap_or(0)
}

fn sms_log_success_in_file_since(path: &str, offset: u64) -> bool {
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(_) => return false,
    };
    if offset > 0 {
        use std::io::Seek;
        let _ = file.seek(std::io::SeekFrom::Start(offset));
    }
    let mut buffer = String::new();
    let _ = file.take(65536).read_to_string(&mut buffer);
    buffer.contains("SMS message sent successfully")
        || buffer.contains("Your verification code is still valid")
        || buffer.contains("\"code\":75500401")
}

fn sms_auth_success_in_file_since(path: &str, offset: u64) -> bool {
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(_) => return false,
    };
    if offset > 0 {
        use std::io::Seek;
        let _ = file.seek(std::io::SeekFrom::Start(offset));
    }
    let mut buffer = String::new();
    let _ = file.take(65536).read_to_string(&mut buffer);
    buffer.contains("SMS authentication succeeded") || buffer.contains("\"isOnline\":true")
}

fn unix_time() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[cfg(test)]
static GLOBAL_TEST: std::sync::Mutex<()> = std::sync::Mutex::new(());
#[cfg(test)]
fn test_config() -> Config {
    let mut cfg = Config::load();
    cfg.sdk_path = "/nonexistent/atrust-test-sdk".into();
    cfg.socks_gate_self_manage = false;
    cfg.socks_gate_state_file.clear();
    cfg.socks_bind = "127.0.0.1".into();
    cfg.socks_port = 0;
    cfg.dns_facade.bind = "127.0.0.1".into();
    cfg.dns_facade.port = 0;
    cfg.dns_facade.upstream_host = "127.0.0.1".into();
    cfg.dns_facade.allowed_clients = vec!["127.0.0.1".into()];
    cfg.dns_facade.domains = vec!["example.test".into()];
    cfg.dns_facade.timeout_ms = 1500;
    cfg.dns_facade.max_workers = 64;
    cfg.dns_facade.ttl = 5;
    cfg.dns_facade.allow_fake_ip = false;
    cfg.vpn_tun = "lo".into();
    cfg.web_ui = true;
    cfg.alert_url.clear();
    cfg
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn threshold_initial_gate_and_recovery_schedule() {
        let _guard = GLOBAL_TEST.lock().unwrap();
        let mut cfg = test_config();
        cfg.health_failure_threshold = 3;
        let mut s = Supervisor::new(cfg).unwrap();
        assert!(s.record_probe(Err("probe failed"), false, true).is_err());
        assert!(!SOCKS_GATE_OPEN.load(Ordering::SeqCst));
        assert_eq!(s.health_failures, 0);
        s.record_probe(Ok(()), false, true).unwrap();
        for periodic in [true, false, false, true] {
            assert!(s.record_probe(Err("probe failed"), periodic, true).is_err());
            assert!(SOCKS_GATE_OPEN.load(Ordering::SeqCst));
        }
        assert_eq!(s.health_failures, 2);
        assert!(s.record_probe(Err("probe failed"), true, true).is_err());
        assert!(!SOCKS_GATE_OPEN.load(Ordering::SeqCst));
        assert!(s.recovery_due.is_some());
        assert_eq!(
            [0, 1, 2, 3].map(|i| recovery_delay(i).as_secs()),
            [10, 30, 60, 300]
        );
        s.recovery_attempts = 2;
        let _ = s.record_probe(Err("still down"), false, true);
        assert_eq!(s.recovery_attempts, 2);
        s.record_probe(Ok(()), false, true).unwrap();
        assert_eq!(s.recovery_attempts, 0);
        assert!(s.recovery_due.is_none());
        assert!(s.record_probe(Err("device gone"), false, false).is_err());
        assert!(!SOCKS_GATE_OPEN.load(Ordering::SeqCst));
    }
    #[test]
    fn sanitized_errors_and_jitter() {
        for raw in [
            "TLS handshake failed 192.0.2.1",
            "SOCKS https://example.test/private",
            "invalid HTTP status line: secret",
        ] {
            let error = keepalive_error(0, raw);
            assert!(error.starts_with("keepalive target #1 "));
            assert!(!error.contains('.') && !error.contains('/') && !error.contains("secret"));
        }
        for _ in 0..100 {
            assert!((85000..=115000).contains(&jitter(100).as_millis()));
        }
    }
    #[test]
    fn idle_sigterm_wakes_all_waiters() {
        let _guard = GLOBAL_TEST.lock().unwrap();
        let event = Wake::new().unwrap();
        let fd = event.fd();
        WAKE_EVENTFD.store(fd, Ordering::SeqCst);
        let barrier = Arc::new(std::sync::Barrier::new(4));
        let mut workers = Vec::new();
        for n in 0..3 {
            let start = barrier.clone();
            workers.push(thread::spawn(move || {
                let ep = Epoll::new().unwrap();
                ep.interest(fd, 99, 0, IN).unwrap();
                let deadline = Instant::now() + Duration::from_secs(5);
                start.wait();
                match n {
                    0 => assert_eq!(
                        ep.wait(&mut [Event::default(); 1], Some(deadline)).unwrap(),
                        1
                    ),
                    1 => {
                        let mut fds = [PollFd::new(fd, IN)];
                        poll_wait(&mut fds, Some(deadline)).unwrap();
                        assert_ne!(fds[0].revents, 0)
                    }
                    _ => lifecycle_delay(Duration::from_secs(5)),
                }
            }));
        }
        barrier.wait();
        let now = Instant::now();
        handle_signal(SIGTERM);
        for worker in workers {
            worker.join().unwrap();
        }
        assert!(TERMINATE.swap(false, Ordering::SeqCst));
        WAKE_EVENTFD.store(-1, Ordering::SeqCst);
        assert!(now.elapsed() < Duration::from_secs(1));
    }
    #[test]
    fn socks_capacity_accepts_normal_clients_below_limit() {
        assert!(socks_client_allowed(127, 128, false));
        assert!(!socks_client_allowed(128, 128, false));
    }

    #[test]
    fn socks_capacity_reserves_loopback_probe_access() {
        assert!(socks_client_allowed(128, 128, true));
        assert!(socks_client_allowed(512, 128, true));
    }

    #[test]
    fn zero_socks_capacity_limit_is_unbounded() {
        assert!(socks_client_allowed(usize::MAX, 0, false));
    }

    #[test]
    fn socks_dns_fallback_requires_an_allowlisted_domain() {
        let fallback = SocksDnsFallback {
            resolver: "198.51.100.53:853".to_string(),
            tls_name: "dns.example.net".to_string(),
            domains: vec!["corp.example".to_string(), "internal.example".to_string()],
        };
        assert!(fallback.matches("app.corp.example"));
        assert!(fallback.matches("CORP.EXAMPLE."));
        assert!(!fallback.matches("notcorp.example"));
        assert!(!fallback.matches("example.com"));
        assert!(!fallback.matches("10.203.0.113"));
        assert_eq!(
            fallback.ipv4_endpoint(),
            Some((std::net::Ipv4Addr::new(198, 51, 100, 53), 853))
        );
        let disabled = SocksDnsFallback {
            resolver: "198.51.100.53:853".to_string(),
            tls_name: String::new(),
            domains: vec!["corp.example".to_string()],
        };
        assert_eq!(disabled.ipv4_endpoint(), None);
    }

    #[test]
    fn dns_query_and_compressed_a_response_round_trip() {
        let id = 0x4a31;
        let host = "app.example.test";
        let query = build_dns_a_query(host, id).unwrap();
        assert_eq!(&query[0..2], &id.to_be_bytes());
        assert!(build_dns_a_query("bad..example", id).is_err());

        let mut response = query;
        response[2..4].copy_from_slice(&0x8180u16.to_be_bytes());
        response[6..8].copy_from_slice(&1u16.to_be_bytes());
        response.extend_from_slice(&[
            0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3c, 0x00, 0x04, 10, 203, 0, 113,
        ]);
        assert_eq!(
            parse_dns_a_response(&response, id, host).unwrap(),
            vec![std::net::Ipv4Addr::new(10, 203, 0, 113)]
        );
        assert!(parse_dns_a_response(&response, id.wrapping_add(1), host).is_err());
    }

    #[test]
    fn keepalive_urls_map_to_http_requests() {
        let https = parse_keepalive_target("https://internal.example/path").unwrap();
        assert!(https.tls);
        assert_eq!(https.host, "internal.example");
        assert_eq!(https.port, 443);
        assert_eq!(https.path, "/path");
        assert!(https.request().starts_with("GET /path HTTP/1.1\r\n"));

        let http =
            parse_keepalive_target("http://internal.example:8080/health?full=1#local").unwrap();
        assert!(!http.tls);
        assert_eq!(http.port, 8080);
        assert_eq!(http.host_header, "internal.example:8080");
        assert_eq!(http.path, "/health?full=1");
    }

    #[test]
    fn keepalive_urls_support_bracketed_ipv6() {
        let target = parse_keepalive_target("https://[2001:db8::1]:8443/").unwrap();
        assert_eq!(target.host, "2001:db8::1");
        assert_eq!(target.port, 8443);
        assert_eq!(target.host_header, "[2001:db8::1]:8443");
    }

    #[test]
    fn keepalive_targets_reject_unsafe_or_ambiguous_authorities() {
        assert!(parse_keepalive_target("ftp://internal.example/").is_err());
        assert!(parse_keepalive_target("https://user@internal.example/").is_err());
        assert!(parse_keepalive_target("https://2001:db8::1/").is_err());
        assert!(parse_keepalive_target("https://internal.example:0/").is_err());
        assert!(parse_keepalive_target("https://internal.example/a b").is_err());
    }

    #[test]
    fn keepalive_requires_a_real_http_response() {
        assert!(validate_http_response(b"HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n").is_ok());
        assert!(validate_http_response(b"").is_err());
        assert!(validate_http_response(b"not-http\r\n").is_err());
    }
}
