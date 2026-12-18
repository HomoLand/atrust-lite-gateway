use super::*;
use std::fmt::Write as _;

const LIMITS: [u64; 8] = [1, 5, 10, 50, 100, 500, 1000, 5000];
pub(super) struct Histogram {
    bins: [AtomicU64; 9],
    micros: AtomicU64,
}
impl Histogram {
    const fn new() -> Self {
        Self {
            bins: [const { AtomicU64::new(0) }; 9],
            micros: AtomicU64::new(0),
        }
    }
    pub fn observe(&self, dt: Duration) {
        self.micros
            .fetch_add(dt.as_micros() as u64, Ordering::Relaxed);
        let bin = LIMITS.partition_point(|&ms| dt > Duration::from_millis(ms));
        self.bins[bin].fetch_add(1, Ordering::Relaxed);
    }
    fn render(&self, out: &mut String, name: &str) {
        let _ = writeln!(out, "# TYPE {name} histogram");
        let mut total = 0;
        for (i, bin) in self.bins.iter().enumerate() {
            total += bin.load(Ordering::Relaxed);
            let le = LIMITS
                .get(i)
                .map_or_else(|| "+Inf".into(), |ms| (*ms as f64 / 1000.).to_string());
            let _ = writeln!(out, "{name}_bucket{{le=\"{le}\"}} {total}");
        }
        let _ = writeln!(
            out,
            "{name}_count {total}\n{name}_sum {}",
            self.micros.load(Ordering::Relaxed) as f64 / 1e6
        );
    }
}
pub(super) static DNS_TIME: Histogram = Histogram::new();
pub(super) static KEEPALIVE_TIME: Histogram = Histogram::new();
pub(super) static DNS_HITS: AtomicU64 = AtomicU64::new(0);
pub(super) static DNS_REJECTS: AtomicU64 = AtomicU64::new(0);
static HEALTH_FAILURES: AtomicU64 = AtomicU64::new(0);
static RECOVERY_ATTEMPTS: AtomicU64 = AtomicU64::new(0);
static KEEPALIVE_FAILURES: AtomicU64 = AtomicU64::new(0);
pub(super) fn publish(s: &Supervisor) {
    HEALTH_FAILURES.store(s.health_failures.into(), Ordering::Relaxed);
    RECOVERY_ATTEMPTS.store(s.recovery_attempts.into(), Ordering::Relaxed);
    KEEPALIVE_FAILURES.store(s.keepalive_failures.into(), Ordering::Relaxed);
}
pub(super) fn memory() -> (u64, u64) {
    let read = |name: &str| {
        fs::read_to_string(format!("/sys/fs/cgroup/memory.{name}"))
            .ok()
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0)
    };
    (read("current"), read("peak"))
}
pub(super) fn render() -> String {
    let status = fs::read_to_string("/proc/self/status").unwrap_or_default();
    let field = |key: &str| {
        status
            .lines()
            .find_map(|line| {
                line.strip_prefix(key)?
                    .split_whitespace()
                    .next()?
                    .parse::<u64>()
                    .ok()
            })
            .unwrap_or(0)
    };
    let fds = fs::read_dir("/proc/self/fd").map_or(0, Iterator::count);
    let (current, peak) = memory();
    let mut out = String::new();
    for (key, value) in [
        (
            "socks_active_clients",
            ACTIVE_SOCKS_CLIENTS.load(Ordering::Relaxed) as u64,
        ),
        (
            "socks_gate_open",
            SOCKS_GATE_OPEN.load(Ordering::Relaxed) as u64,
        ),
        ("health_failures", HEALTH_FAILURES.load(Ordering::Relaxed)),
        (
            "recovery_attempts",
            RECOVERY_ATTEMPTS.load(Ordering::Relaxed),
        ),
        (
            "keepalive_consecutive_failures",
            KEEPALIVE_FAILURES.load(Ordering::Relaxed),
        ),
        ("dns_cache_hits_total", DNS_HITS.load(Ordering::Relaxed)),
        ("dns_rejected_total", DNS_REJECTS.load(Ordering::Relaxed)),
        ("process_resident_memory_bytes", field("VmRSS:") * 1024),
        ("process_threads", field("Threads:")),
        ("process_open_fds", fds as u64),
        ("cgroup_memory_bytes", current),
        ("cgroup_memory_peak_bytes", peak),
    ] {
        let _ = writeln!(out, "atrust_{key} {value}");
    }
    DNS_TIME.render(&mut out, "atrust_dns_latency_seconds");
    KEEPALIVE_TIME.render(&mut out, "atrust_keepalive_latency_seconds");
    out
}

#[derive(Default)]
pub(super) struct Alerts {
    previous: Option<&'static str>,
    sent: HashMap<&'static str, Instant>,
}
impl Alerts {
    pub fn update(&mut self, cfg: &Config, status: &'static str, failures: u32, keepalive: u32) {
        if cfg.alert_url.is_empty() {
            return;
        }
        let event = match status {
            "connected" if keepalive > 0 => "keepalive_failing",
            "connected" => "recovered",
            _ => status,
        };
        let Some(previous) = self.previous.replace(event) else {
            return;
        };
        if previous == event
            || self
                .sent
                .get(event)
                .is_some_and(|t| t.elapsed().as_secs() < cfg.alert_cooldown)
        {
            return;
        }
        let count = if event == "keepalive_failing" {
            keepalive
        } else {
            failures
        };
        let body = format!(
            "{{\"event\":\"{event}\",\"status\":\"{status}\",\"timestamp\":{},\"failureCount\":{count}}}",
            unix_time()
        );
        self.sent.insert(event, Instant::now());
        let (url, token) = (cfg.alert_url.clone(), cfg.alert_token.clone());
        let _ = thread::Builder::new().name("alert".into()).spawn(move || {
            let _ = post(&url, &token, &body);
        });
    }
}
fn post(url: &str, token: &str, body: &str) -> Option<()> {
    let target = parse_keepalive_target(url).ok()?;
    if token.chars().any(char::is_control) {
        return None;
    }
    let auth = if token.is_empty() {
        String::new()
    } else {
        format!("Authorization: Bearer {token}\r\n")
    };
    let request = format!(
        "POST {} HTTP/1.1\r\nHost: {}\r\n{auth}Content-Type: application/json\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
        target.path,
        target.host_header,
        body.len()
    );
    let timeout = Duration::from_secs(5);
    let mut stream = (target.host.as_str(), target.port)
        .to_socket_addrs()
        .ok()?
        .take(2)
        .find_map(|a| TcpStream::connect_timeout(&a, timeout).ok())?;
    stream.set_read_timeout(Some(timeout)).ok()?;
    stream.set_write_timeout(Some(timeout)).ok()?;
    if target.tls {
        SharedTlsContext::get()
            .ok()?
            .send_request(&stream, &target.host, request.as_bytes())
            .ok()
    } else {
        stream.write_all(request.as_bytes()).ok()
    }
}

// Bound both enumeration and deletion. Never follow links, truncate live logs,
// or touch the SDK's SMS evidence during a pending challenge.
pub(super) fn trim_logs(cfg: &Config, pending: bool) {
    let mut dirs = vec![Path::new(DEFAULT_CORE_AGENT_LOG).parent().unwrap()];
    if let Some(dir) = Path::new(&cfg.sdk_api_log)
        .parent()
        .filter(|p| p.is_absolute() && p.parent().is_some())
    {
        if !dirs.contains(&dir) {
            dirs.push(dir)
        }
    }
    trim_dirs(cfg, pending, &dirs);
}
fn trim_dirs(cfg: &Config, pending: bool, dirs: &[&Path]) {
    use std::os::unix::fs::MetadataExt;
    let mut files = Vec::new();
    let mut total = 0u64;
    for dir in dirs {
        for entry in fs::read_dir(dir).into_iter().flatten().take(1024).flatten() {
            let path = entry.path();
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if !name.contains(".log") {
                continue;
            }
            let Ok(meta) = path.symlink_metadata() else {
                continue;
            };
            if !meta.is_file() || meta.nlink() != 1 {
                continue;
            }
            total = total.saturating_add(meta.len());
            if pending
                && (path == Path::new(&cfg.sdk_api_log)
                    || matches!(&*name, "SdkApi.log" | "aTrustSDKApi.log" | "core-agent.log"))
            {
                continue;
            }
            files.push((meta.mtime(), path, meta.len(), (meta.dev(), meta.ino())));
        }
    }
    let single = cfg.trim_file_mb.saturating_mul(1 << 20);
    let limit = cfg.trim_total_mb.saturating_mul(1 << 20);
    if total <= limit && files.iter().all(|f| f.2 <= single) {
        return;
    }
    let mut open = std::collections::HashSet::new();
    let Ok(proc) = fs::read_dir("/proc") else {
        return;
    };
    let mut budget = 65536;
    for process in proc
        .flatten()
        .filter(|p| p.file_name().to_string_lossy().parse::<u32>().is_ok())
    {
        let fds = match fs::read_dir(process.path().join("fd")) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(_) => return,
        };
        for fd in fds.flatten() {
            if budget == 0 {
                return;
            }
            budget -= 1;
            match fs::metadata(fd.path()) {
                Ok(meta) => {
                    open.insert((meta.dev(), meta.ino()));
                }
                Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
                Err(_) => return,
            }
        }
    }
    files.sort_by_key(|f| (f.2 <= single, f.0));
    let mut removed = 0;
    for (_, path, size, key) in files {
        if removed >= 32 || (size <= single && total <= limit) {
            break;
        }
        if open.contains(&key) {
            continue;
        }
        let Ok(meta) = path.symlink_metadata() else {
            continue;
        };
        if (meta.dev(), meta.ino()) == key && meta.len() == size && fs::remove_file(path).is_ok() {
            total = total.saturating_sub(size);
            removed += 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn webhook_only_on_edges_and_body_has_no_targets() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let mut cfg = test_config();
        cfg.alert_url = format!("http://{}/test-path", listener.local_addr().unwrap());
        cfg.alert_token = "test-token".into();
        cfg.alert_cooldown = 900;
        let mut alerts = Alerts::default();
        alerts.update(&cfg, "connected", 0, 0);
        assert!(alerts.sent.is_empty());
        for n in 1..=3 {
            alerts.update(&cfg, "connected", 0, n);
        }
        let mut fds = [PollFd::new(listener.as_raw_fd(), IN)];
        poll_wait(&mut fds, Some(Instant::now() + Duration::from_secs(3))).unwrap();
        assert_ne!(fds[0].revents, 0);
        let (mut client, _) = listener.accept().unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut req = String::new();
        client.read_to_string(&mut req).unwrap();
        let (headers, body) = req.split_once("\r\n\r\n").unwrap();
        assert!(headers.contains("Authorization: Bearer test-token"));
        let timestamp = body
            .strip_prefix(
                "{\"event\":\"keepalive_failing\",\"status\":\"connected\",\"timestamp\":",
            )
            .unwrap()
            .strip_suffix(",\"failureCount\":1}")
            .unwrap();
        assert!(timestamp.parse::<u64>().is_ok());
        let sent = alerts.sent["keepalive_failing"];
        alerts.previous = Some("recovered");
        alerts.update(&cfg, "connected", 0, 1);
        assert_eq!(alerts.sent["keepalive_failing"], sent);
    }
    #[test]
    fn pending_sms_logs_are_protected() {
        let mut cfg = test_config();
        cfg.trim_file_mb = 1;
        cfg.trim_total_mb = 32;
        let dir = env::temp_dir().join(format!("atrust-trim-test-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let files = [
            "core-agent.log",
            "aTrustSDKApi.log",
            "open.log",
            "closed.log.1",
        ]
        .map(|s| dir.join(s));
        for f in &files {
            File::create(f).unwrap().set_len(2 << 20).unwrap();
        }
        let held = File::open(&files[2]).unwrap();
        trim_dirs(&cfg, true, &[&dir]);
        assert!(files[..3].iter().all(|f| f.exists()));
        // Non-root procfs restrictions intentionally make pruning fail closed.
        if fs::read_dir("/proc/1/fd").is_ok() {
            assert!(!files[3].exists())
        }
        drop(held);
        fs::remove_dir_all(dir).unwrap();
    }
}
