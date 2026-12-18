use super::*;

pub(super) const DEFAULT_SDK_PATH: &str = "/usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so";
pub(super) const DEFAULT_HELPER_ENV_FILE: &str = "/root/.atrust-lite/helper.env";
pub(super) const DEFAULT_CONNECTED_SIGNAL_FILE: &str = "/root/.atrust-lite/connected.request";
pub(super) const DEFAULT_CORE_AGENT_LOG: &str = "/root/.atrust-lite/core-agent.log";
pub(super) const DEFAULT_SDK_API_LOG: &str = "/home/sangfor/.aTrust/logs/SdkApi.log";
pub(super) const DEFAULT_VPN_ROOT: &str = "/usr/share/sangfor/aTrust";
pub(super) const DEFAULT_VPN_BIN: &str = "/usr/share/sangfor/aTrust/resources/bin";
pub(super) const DEFAULT_SOCKS_GATE_STATE_FILE: &str = "/root/.atrust-lite/socks-gate.state";
pub(super) const DEFAULT_STATE_DIR: &str = "/root/.atrust-lite";
#[derive(Clone)]
pub(super) struct Config {
    pub(super) socks_connect_timeout_seconds: u64,
    pub(super) web_ui: bool,
    pub(super) alert_url: String,
    pub(super) alert_token: String,
    pub(super) alert_cooldown: u64,
    pub(super) agent_arena: String,
    pub(super) agent_mmap_threshold: String,
    pub(super) agent_trim_threshold: String,
    pub(super) agent_top_pad: String,
    pub(super) agent_malloc_trim_interval: String,
    pub(super) trim_enabled: bool,
    pub(super) trim_file_mb: u64,
    pub(super) trim_total_mb: u64,
    pub(super) sdk_path: String,
    pub(super) helper_env_file: String,
    pub(super) socks_gate_self_manage: bool,
    pub(super) primary_dns: String,
    pub(super) secondary_dns: String,
    pub(super) dns_facade: DnsFacadeConfig,
    pub(super) xtunnel_gomemlimit: String,
    pub(super) xtunnel_gogc: String,
    pub(super) xtunnel_arena: String,
    pub(super) xtunnel_no_watchdog: bool,
    pub(super) bind_addr: String,
    pub(super) port: u16,
    pub(super) connected_signal_file: String,
    pub(super) vpn_root: String,
    pub(super) vpn_bin: String,
    pub(super) socks_bind: String,
    pub(super) socks_gate_state_file: String,
    pub(super) socks_port: u16,
    pub(super) socks_max_clients: usize,
    pub(super) socks_handshake_timeout_seconds: u64,
    pub(super) socks_io_timeout_seconds: u64,
    pub(super) socks_fallback_dns: String,
    pub(super) socks_fallback_tls_name: String,
    pub(super) socks_fallback_domains: String,
    pub(super) sdk_api_log: String,
    pub(super) pending_sms_ttl_seconds: i64,
    pub(super) vpn_tun: String,
    pub(super) watchdog_interval_seconds: u64,
    pub(super) health_failure_threshold: u32,
    pub(super) health_probe_timeout_seconds: u64,
    pub(super) health_dns_probe_host: String,
    pub(super) health_dns_query_bin: String,
    pub(super) health_dns_upstream_host: String,
    pub(super) health_dns_upstream_port: u16,
    pub(super) health_socks_probe_host: String,
    pub(super) health_socks_probe_port: u16,
    pub(super) health_socks_proxy_host: String,
    pub(super) keepalive_urls: String,
    pub(super) keepalive_interval_seconds: u64,
    pub(super) keepalive_timeout_seconds: u64,
}

pub(super) fn helper_values_checked(path: &str) -> io::Result<Vec<(String, String)>> {
    if path.is_empty() {
        return Ok(Vec::new());
    }
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(err) => return Err(err),
    };
    Ok(text
        .lines()
        .filter_map(|line| {
            let (key, value) = line.trim().split_once('=')?;
            Some((key.trim().to_owned(), trim_env_value(value)))
        })
        .collect())
}

pub(super) fn helper_values(path: &str) -> Vec<(String, String)> {
    helper_values_checked(path).unwrap_or_default()
}

#[derive(Clone, Default)]
pub(super) struct AuthCredentials {
    pub(super) server: String,
    pub(super) username: String,
    pub(super) password: String,
    pub(super) domain: String,
    pub(super) token: String,
    pub(super) helper_require_token: bool,
}
impl AuthCredentials {
    pub(super) fn try_load(path: &str) -> io::Result<Self> {
        let mut auth = Self {
            server: env_value("ATRUST_SERVER", ""),
            domain: env_value("ATRUST_DOMAIN", ""),
            helper_require_token: env_flag_enabled("ATRUST_HELPER_REQUIRE_TOKEN", false),
            ..Self::default()
        };
        for (key, value) in helper_values_checked(path)? {
            match key.as_str() {
                "ATRUST_SERVER" => auth.server = value,
                "ATRUST_DOMAIN" => auth.domain = value,
                "ATRUST_HELPER_TOKEN" => auth.token = value,
                "ATRUST_USERNAME" => auth.username = value,
                "ATRUST_PASSWORD" => auth.password = value,
                "ATRUST_HELPER_REQUIRE_TOKEN" => auth.helper_require_token |= flag_enabled(&value),
                _ => {}
            }
        }
        auth.token = env_value("ATRUST_HELPER_TOKEN", &auth.token);
        auth.username = env_value("ATRUST_USERNAME", &auth.username);
        auth.password = env_value("ATRUST_PASSWORD", &auth.password);
        Ok(auth)
    }
    pub(super) fn load(path: &str) -> Self {
        Self::try_load(path).unwrap_or_else(|_| Self {
            helper_require_token: true,
            ..Self::default()
        })
    }
}

impl Config {
    pub(super) fn load() -> Self {
        let state_dir = env_value("ATRUST_STATE_DIR", DEFAULT_STATE_DIR);
        let state_path = |default: &str| default.replacen(DEFAULT_STATE_DIR, &state_dir, 1);
        let mut cfg = Self {
            socks_connect_timeout_seconds: env_value("ATRUST_SOCKS_CONNECT_TIMEOUT_SECONDS", "10")
                .parse()
                .unwrap_or(10),
            web_ui: env_flag_enabled("ATRUST_HELPER_WEB_UI", true),
            alert_url: env_value("ATRUST_ALERT_WEBHOOK_URL", ""),
            alert_token: env_value("ATRUST_ALERT_WEBHOOK_TOKEN", ""),
            alert_cooldown: env_value("ATRUST_ALERT_COOLDOWN_SECONDS", "900")
                .parse()
                .unwrap_or(900),
            agent_arena: env_value("ATRUST_AGENT_MALLOC_ARENA_MAX", "2"),
            agent_mmap_threshold: env_value("ATRUST_AGENT_MALLOC_MMAP_THRESHOLD", ""),
            agent_trim_threshold: env_value("ATRUST_AGENT_MALLOC_TRIM_THRESHOLD", ""),
            agent_top_pad: env_value("ATRUST_AGENT_MALLOC_TOP_PAD", ""),
            agent_malloc_trim_interval: env_value("ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS", ""),
            trim_enabled: env_flag_enabled("ATRUST_LOG_TRIM_ENABLED", false),
            trim_file_mb: env_value("ATRUST_LOG_TRIM_MAX_FILE_MB", "8")
                .parse()
                .unwrap_or(8),
            trim_total_mb: env_value("ATRUST_LOG_TRIM_MAX_TOTAL_MB", "32")
                .parse()
                .unwrap_or(32),
            socks_gate_self_manage: env_flag_enabled("ATRUST_SOCKS_GATE_SELF_MANAGE", false),
            primary_dns: env_value("ATRUST_BOOTSTRAP_DNS_PRIMARY", "223.5.5.5"),
            secondary_dns: env_value("ATRUST_BOOTSTRAP_DNS_SECONDARY", "119.29.29.29"),
            dns_facade: DnsFacadeConfig::load(),
            xtunnel_gomemlimit: env_value("ATRUST_XTUNNEL_GOMEMLIMIT", ""),
            xtunnel_gogc: env_value("ATRUST_XTUNNEL_GOGC", ""),
            xtunnel_arena: env_value("ATRUST_XTUNNEL_MALLOC_ARENA_MAX", ""),
            xtunnel_no_watchdog: env_flag_enabled("ATRUST_XTUNNEL_NO_WATCHDOG", false),
            sdk_path: env_value("ATRUST_SDK_LIB", DEFAULT_SDK_PATH),
            helper_env_file: env_value(
                "ATRUST_HELPER_ENV_FILE",
                &state_path(DEFAULT_HELPER_ENV_FILE),
            ),
            bind_addr: env_value("ATRUST_HELPER_BIND", "0.0.0.0"),
            port: env_value("ATRUST_HELPER_PORT", "54680")
                .parse()
                .unwrap_or(54680),
            connected_signal_file: env_value(
                "ATRUST_CONNECTED_SIGNAL_FILE",
                &state_path(DEFAULT_CONNECTED_SIGNAL_FILE),
            ),
            vpn_root: env_value("VPN_ROOT", DEFAULT_VPN_ROOT),
            vpn_bin: env_value("VPN_BIN", DEFAULT_VPN_BIN),
            socks_bind: env_value("ATRUST_SOCKS_BIND", "0.0.0.0"),
            socks_gate_state_file: env_value(
                "ATRUST_SOCKS_GATE_STATE_FILE",
                &state_path(DEFAULT_SOCKS_GATE_STATE_FILE),
            ),
            socks_port: env_value("ATRUST_SOCKS_PORT", "1080")
                .parse()
                .unwrap_or(1080),
            socks_max_clients: env_value("ATRUST_SOCKS_MAX_CLIENTS", "256")
                .parse()
                .unwrap_or(256),
            socks_handshake_timeout_seconds: env_value(
                "ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS",
                "10",
            )
            .parse()
            .unwrap_or(10),
            socks_io_timeout_seconds: env_value("ATRUST_SOCKS_IO_TIMEOUT_SECONDS", "660")
                .parse()
                .unwrap_or(660),
            socks_fallback_dns: env_value("ATRUST_SOCKS_FALLBACK_DNS", ""),
            socks_fallback_tls_name: env_value("ATRUST_SOCKS_FALLBACK_TLS_NAME", ""),
            socks_fallback_domains: env_value("ATRUST_SOCKS_FALLBACK_DOMAINS", ""),
            sdk_api_log: env_value("ATRUST_SDK_API_LOG", DEFAULT_SDK_API_LOG),
            pending_sms_ttl_seconds: env_value("ATRUST_PENDING_SMS_TTL_SECONDS", "300")
                .parse()
                .unwrap_or(300),
            vpn_tun: env_value("VPN_TUN", "utun7"),
            watchdog_interval_seconds: env_value("ATRUST_WATCHDOG_INTERVAL_SECONDS", "30")
                .parse()
                .unwrap_or(30),
            health_failure_threshold: env_value("ATRUST_HEALTH_FAILURE_THRESHOLD", "3")
                .parse()
                .unwrap_or(3),
            health_probe_timeout_seconds: env_value("ATRUST_HEALTH_PROBE_TIMEOUT_SECONDS", "5")
                .parse()
                .unwrap_or(5),
            health_dns_probe_host: env_value("ATRUST_HEALTH_DNS_PROBE_HOST", ""),
            health_dns_query_bin: env_value(
                "ATRUST_HEALTH_DNS_QUERY_BIN",
                "/opt/atrust-lite/atrust-dns-query",
            ),
            health_dns_upstream_host: env_value("ATRUST_HEALTH_DNS_UPSTREAM_HOST", "198.18.255.1"),
            health_dns_upstream_port: env_value("ATRUST_HEALTH_DNS_UPSTREAM_PORT", "53")
                .parse()
                .unwrap_or(53),
            health_socks_probe_host: env_value("ATRUST_HEALTH_SOCKS_PROBE_HOST", ""),
            health_socks_probe_port: env_value("ATRUST_HEALTH_SOCKS_PROBE_PORT", "443")
                .parse()
                .unwrap_or(443),
            health_socks_proxy_host: env_value("ATRUST_HEALTH_SOCKS_PROXY_HOST", "127.0.0.1"),
            keepalive_urls: env_value("ATRUST_KEEPALIVE_URLS", ""),
            keepalive_interval_seconds: env_value("ATRUST_KEEPALIVE_INTERVAL_SECONDS", "0")
                .parse()
                .unwrap_or(0),
            keepalive_timeout_seconds: env_value("ATRUST_KEEPALIVE_TIMEOUT_SECONDS", "8")
                .parse()
                .unwrap_or(8),
        };
        for (key, value) in helper_values(&cfg.helper_env_file) {
            cfg.set_startup_value(&key, value);
        }
        cfg
    }

    pub(super) fn set_startup_value(&mut self, key: &str, value: String) {
        match key {
            "ATRUST_SOCKS_CONNECT_TIMEOUT_SECONDS" => {
                self.socks_connect_timeout_seconds = value.parse().unwrap_or(10)
            }
            "ATRUST_HELPER_WEB_UI" => self.web_ui = flag_enabled(&value),
            "ATRUST_ALERT_WEBHOOK_URL" => self.alert_url = value,
            "ATRUST_ALERT_WEBHOOK_TOKEN" => self.alert_token = value,
            "ATRUST_ALERT_COOLDOWN_SECONDS" => self.alert_cooldown = value.parse().unwrap_or(900),
            "ATRUST_AGENT_MALLOC_ARENA_MAX" => self.agent_arena = value,
            "ATRUST_AGENT_MALLOC_MMAP_THRESHOLD" => self.agent_mmap_threshold = value,
            "ATRUST_AGENT_MALLOC_TRIM_THRESHOLD" => self.agent_trim_threshold = value,
            "ATRUST_AGENT_MALLOC_TOP_PAD" => self.agent_top_pad = value,
            "ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS" => self.agent_malloc_trim_interval = value,
            "ATRUST_LOG_TRIM_ENABLED" => self.trim_enabled = flag_enabled(&value),
            "ATRUST_LOG_TRIM_MAX_FILE_MB" => self.trim_file_mb = value.parse().unwrap_or(8),
            "ATRUST_LOG_TRIM_MAX_TOTAL_MB" => self.trim_total_mb = value.parse().unwrap_or(32),
            "ATRUST_SDK_LIB" => self.sdk_path = value,
            "ATRUST_HELPER_BIND" => self.bind_addr = value,
            "ATRUST_HELPER_PORT" => self.port = value.parse().unwrap_or(54680),
            "ATRUST_SOCKS_GATE_SELF_MANAGE" => self.socks_gate_self_manage |= flag_enabled(&value),
            "ATRUST_BOOTSTRAP_DNS_PRIMARY" => self.primary_dns = value,
            "ATRUST_BOOTSTRAP_DNS_SECONDARY" => self.secondary_dns = value,
            "ATRUST_XTUNNEL_GOMEMLIMIT" => self.xtunnel_gomemlimit = value,
            "ATRUST_XTUNNEL_GOGC" => self.xtunnel_gogc = value,
            "ATRUST_XTUNNEL_MALLOC_ARENA_MAX" => self.xtunnel_arena = value,
            "ATRUST_XTUNNEL_NO_WATCHDOG" => self.xtunnel_no_watchdog = flag_enabled(&value),
            key if key.starts_with("ATRUST_DNS_FACADE_") => self.dns_facade.set(key, value),
            "ATRUST_CONNECTED_SIGNAL_FILE" => self.connected_signal_file = value,
            "VPN_ROOT" => self.vpn_root = value,
            "VPN_BIN" => self.vpn_bin = value,
            "VPN_TUN" => self.vpn_tun = value,
            "ATRUST_SOCKS_BIND" => self.socks_bind = value,
            "ATRUST_SOCKS_PORT" => self.socks_port = value.parse().unwrap_or(1080),
            "ATRUST_SOCKS_GATE_STATE_FILE" => self.socks_gate_state_file = value,
            "ATRUST_SOCKS_MAX_CLIENTS" => self.socks_max_clients = value.parse().unwrap_or(256),
            "ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS" => {
                self.socks_handshake_timeout_seconds = value.parse().unwrap_or(10)
            }
            "ATRUST_SOCKS_IO_TIMEOUT_SECONDS" => {
                self.socks_io_timeout_seconds = value.parse().unwrap_or(660)
            }
            "ATRUST_SOCKS_FALLBACK_DNS" => self.socks_fallback_dns = value,
            "ATRUST_SOCKS_FALLBACK_TLS_NAME" => self.socks_fallback_tls_name = value,
            "ATRUST_SOCKS_FALLBACK_DOMAINS" => self.socks_fallback_domains = value,
            "ATRUST_SDK_API_LOG" => self.sdk_api_log = value,
            "ATRUST_PENDING_SMS_TTL_SECONDS" => {
                self.pending_sms_ttl_seconds = value.parse().unwrap_or(300)
            }
            "ATRUST_WATCHDOG_INTERVAL_SECONDS" => {
                self.watchdog_interval_seconds = value.parse().unwrap_or(30)
            }
            "ATRUST_HEALTH_FAILURE_THRESHOLD" => {
                self.health_failure_threshold = value.parse().unwrap_or(3)
            }
            "ATRUST_HEALTH_PROBE_TIMEOUT_SECONDS" => {
                self.health_probe_timeout_seconds = value.parse().unwrap_or(5)
            }
            "ATRUST_HEALTH_DNS_PROBE_HOST" => self.health_dns_probe_host = value,
            "ATRUST_HEALTH_DNS_QUERY_BIN" => self.health_dns_query_bin = value,
            "ATRUST_HEALTH_DNS_UPSTREAM_HOST" => self.health_dns_upstream_host = value,
            "ATRUST_HEALTH_DNS_UPSTREAM_PORT" => {
                self.health_dns_upstream_port = value.parse().unwrap_or(53)
            }
            "ATRUST_HEALTH_SOCKS_PROBE_HOST" => self.health_socks_probe_host = value,
            "ATRUST_HEALTH_SOCKS_PROBE_PORT" => {
                self.health_socks_probe_port = value.parse().unwrap_or(443)
            }
            "ATRUST_HEALTH_SOCKS_PROXY_HOST" => self.health_socks_proxy_host = value,
            "ATRUST_KEEPALIVE_URLS" => self.keepalive_urls = value,
            "ATRUST_KEEPALIVE_INTERVAL_SECONDS" => {
                self.keepalive_interval_seconds = value.parse().unwrap_or(0)
            }
            "ATRUST_KEEPALIVE_TIMEOUT_SECONDS" => {
                self.keepalive_timeout_seconds = value.parse().unwrap_or(8)
            }
            _ => {}
        }
    }

    pub(super) fn library_path(&self) -> String {
        format!(
            "{}:{}:{}/resources/lib",
            self.vpn_root, self.vpn_bin, self.vpn_root
        )
    }

    pub(super) fn keepalive_urls(&self) -> Vec<String> {
        self.keepalive_urls
            .split(|ch: char| ch == ',' || ch.is_ascii_whitespace())
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_string)
            .collect()
    }

    pub(super) fn socks_dns_fallback(&self) -> SocksDnsFallback {
        SocksDnsFallback {
            resolver: self.socks_fallback_dns.trim().to_string(),
            tls_name: self.socks_fallback_tls_name.trim().to_string(),
            domains: self
                .socks_fallback_domains
                .split(|ch: char| ch == ',' || ch.is_ascii_whitespace())
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(|value| value.trim_start_matches('.').to_ascii_lowercase())
                .collect(),
        }
    }
}

pub(super) fn env_value(name: &str, fallback: &str) -> String {
    env::var(name)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| fallback.to_string())
}

pub(super) fn trim_env_value(value: &str) -> String {
    let mut out = value.trim().to_string();
    if out.len() >= 2 {
        let bytes = out.as_bytes();
        if (bytes[0] == b'\'' && bytes[out.len() - 1] == b'\'')
            || (bytes[0] == b'"' && bytes[out.len() - 1] == b'"')
        {
            out = out[1..out.len() - 1].to_string();
        }
    }
    out
}

pub(super) fn flag_enabled(value: &str) -> bool {
    !matches!(
        value.trim().to_ascii_lowercase().as_str(),
        "" | "0" | "false" | "no" | "off"
    )
}

pub(super) fn env_flag_enabled(name: &str, fallback: bool) -> bool {
    match env::var(name) {
        Ok(value) if !value.is_empty() => flag_enabled(&value),
        _ => fallback,
    }
}
