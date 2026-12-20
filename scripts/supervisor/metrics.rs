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

#[cfg(any(target_arch = "arm", target_arch = "aarch64"))]
const O_NOFOLLOW: i32 = 0o100000;
#[cfg(not(any(target_arch = "arm", target_arch = "aarch64")))]
const O_NOFOLLOW: i32 = 0o400000;

extern "C" {
    fn geteuid() -> u32;
}

fn is_shared_tmp_dir(path: &Path) -> bool {
    matches!(path.to_str(), Some("/tmp" | "/var/tmp"))
}

struct TrimCandidate {
    mtime: i64,
    path: std::path::PathBuf,
    logical: u64,
    allocated: u64,
    key: (u64, u64),
    shared_tmp: bool,
}

// Bound enumeration, deletion, and in-place truncation. Never follow symlinks,
// touch another user's files in /tmp, or alter SDK SMS evidence during a pending challenge.
pub(super) fn trim_logs(cfg: &Config, pending: bool) {
    use std::path::PathBuf;
    let mut dirs: Vec<PathBuf> = Vec::new();
    let mut extra_files: Vec<PathBuf> = Vec::new();
    let mut push_dir = |dir: PathBuf| {
        if dir.is_absolute()
            && dir.parent().is_some()
            && !is_shared_tmp_dir(&dir)
            && !dirs.contains(&dir)
        {
            dirs.push(dir);
        }
    };
    if let Some(dir) = Path::new(DEFAULT_CORE_AGENT_LOG).parent() {
        push_dir(dir.to_path_buf());
    }
    if let Some(dir) = Path::new(&cfg.helper_env_file).parent() {
        push_dir(dir.to_path_buf());
    }
    let sdk_log = PathBuf::from(&cfg.sdk_api_log);
    if let Some(dir) = sdk_log.parent() {
        if is_shared_tmp_dir(dir) {
            extra_files.push(sdk_log);
        } else {
            push_dir(dir.to_path_buf());
        }
    }
    let home_logs = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| PathBuf::from("/root"))
        .join(".aTrust")
        .join("logs");
    push_dir(home_logs);
    for fallback in ["/tmp/SdkApi.log", "/tmp/aTrustSDKApi.log"] {
        let path = PathBuf::from(fallback);
        if !extra_files.contains(&path) {
            extra_files.push(path);
        }
    }
    let dir_refs: Vec<&Path> = dirs.iter().map(PathBuf::as_path).collect();
    let file_refs: Vec<&Path> = extra_files.iter().map(PathBuf::as_path).collect();
    trim_paths(cfg, pending, &dir_refs, &file_refs);
}

#[cfg(test)]
fn trim_dirs(cfg: &Config, pending: bool, dirs: &[&Path]) {
    trim_paths(cfg, pending, dirs, &[]);
}

fn trim_paths(cfg: &Config, pending: bool, dirs: &[&Path], extra_files: &[&Path]) {
    use std::cmp::Reverse;
    use std::collections::HashSet;
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let euid = unsafe { geteuid() };
    let mut seen = HashSet::new();
    let mut files = Vec::new();
    let mut total_logical = 0u64;
    let mut total_alloc = 0u64;
    let mut collect_file = |path: std::path::PathBuf, shared_tmp: bool| {
        let Some(name) = path.file_name().map(|n| n.to_string_lossy().into_owned()) else {
            return;
        };
        if !name.contains(".log") {
            return;
        }
        let Ok(meta) = path.symlink_metadata() else {
            return;
        };
        if !meta.is_file() || meta.nlink() != 1 {
            return;
        }
        if shared_tmp && meta.uid() != euid {
            return;
        }
        let key = (meta.dev(), meta.ino());
        if !seen.insert(key) {
            return;
        }
        let logical = meta.len();
        let allocated = meta.blocks().saturating_mul(512);
        total_logical = total_logical.saturating_add(logical);
        total_alloc = total_alloc.saturating_add(allocated);
        if pending
            && (path == Path::new(&cfg.sdk_api_log)
                || matches!(
                    name.as_str(),
                    "SdkApi.log" | "aTrustSDKApi.log" | "core-agent.log"
                ))
        {
            return;
        }
        files.push(TrimCandidate {
            mtime: meta.mtime(),
            path,
            logical,
            allocated,
            key,
            shared_tmp,
        });
    };

    for dir in dirs {
        let mut subdirs = Vec::new();
        for entry in fs::read_dir(dir).into_iter().flatten().take(1024).flatten() {
            let path = entry.path();
            let Ok(meta) = path.symlink_metadata() else {
                continue;
            };
            if meta.is_dir() {
                if subdirs.len() < 32 {
                    subdirs.push(path);
                }
            } else if meta.is_file() {
                collect_file(path, false);
            }
        }
        for subdir in subdirs {
            for entry in fs::read_dir(subdir)
                .into_iter()
                .flatten()
                .take(1024)
                .flatten()
            {
                collect_file(entry.path(), false);
            }
        }
    }
    for file in extra_files {
        let shared_tmp = file.parent().is_some_and(is_shared_tmp_dir);
        collect_file((*file).to_path_buf(), shared_tmp);
    }

    let single = cfg.trim_file_mb.saturating_mul(1 << 20);
    let limit = cfg.trim_total_mb.saturating_mul(1 << 20);
    if total_logical <= limit
        && total_alloc <= limit
        && files
            .iter()
            .all(|f| f.logical <= single && f.allocated <= single)
    {
        return;
    }

    let mut open = HashSet::new();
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

    // Pass 1: remove closed rotated/stale logs first.
    let (mut open_files, mut closed_files): (Vec<_>, Vec<_>) =
        files.into_iter().partition(|f| open.contains(&f.key));
    closed_files.sort_by_key(|f| (f.logical <= single && f.allocated <= single, f.mtime));
    let mut removed = 0;
    for f in closed_files {
        if removed >= 32
            || (f.logical <= single
                && f.allocated <= single
                && total_logical <= limit
                && total_alloc <= limit)
        {
            break;
        }
        let Ok(meta) = f.path.symlink_metadata() else {
            continue;
        };
        if (meta.dev(), meta.ino()) == f.key
            && meta.len() == f.logical
            && (!f.shared_tmp || meta.uid() == euid)
            && fs::remove_file(&f.path).is_ok()
        {
            total_logical = total_logical.saturating_sub(f.logical);
            total_alloc = total_alloc.saturating_sub(f.allocated);
            removed += 1;
        }
    }

    // Pass 2: truncate live open logs in-place based on real allocated blocks so
    // growing tmpfs/disk logs stay bounded without breaking open file descriptors
    // or spin-truncating sparse files written without O_APPEND.
    open_files.retain(|f| f.allocated > 0);
    open_files.sort_by_key(|f| (f.allocated <= single, Reverse(f.allocated), f.mtime));
    let mut truncated = 0;
    for f in open_files {
        if truncated >= 32 || (f.allocated <= single && total_alloc <= limit) {
            break;
        }
        let Ok(file) = OpenOptions::new()
            .write(true)
            .custom_flags(O_NOFOLLOW)
            .open(&f.path)
        else {
            continue;
        };
        let Ok(meta) = file.metadata() else {
            continue;
        };
        if !meta.is_file()
            || meta.nlink() != 1
            || (meta.dev(), meta.ino()) != f.key
            || (f.shared_tmp && meta.uid() != euid)
        {
            continue;
        }
        if file.set_len(0).is_ok() {
            total_alloc = total_alloc.saturating_sub(f.allocated);
            total_logical = total_logical.saturating_sub(f.logical);
            truncated += 1;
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
    #[test]
    fn nested_open_logs_truncate_in_place_and_skip_symlinks() {
        use std::os::unix::fs::symlink;
        let mut cfg = test_config();
        cfg.trim_file_mb = 1;
        cfg.trim_total_mb = 2;
        let base = env::temp_dir().join(format!("atrust-trim-nested-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let dir = base.join("logs");
        let xtunnel = dir.join("xtunnel");
        let outside = base.join("outside");
        fs::create_dir_all(&xtunnel).unwrap();
        fs::create_dir_all(&outside).unwrap();

        let payload = vec![b'x'; (1 << 20) + 4096];
        let small = vec![b'y'; 800 << 10];
        let nested_open = xtunnel.join("tcpAccess.log");
        let nested_closed = xtunnel.join("rotated.1.log");
        let root_open_a = dir.join("aTrustCore.log");
        let root_open_b = dir.join("aTrustHttpServer.log");
        let root_open_c = dir.join("aTrustError.log");
        let protected_open = dir.join("core-agent.log");
        let outside_file = outside.join("keep.log");

        fs::write(&nested_open, &payload).unwrap();
        fs::write(&nested_closed, &payload).unwrap();
        fs::write(&root_open_a, &small).unwrap();
        fs::write(&root_open_b, &small).unwrap();
        fs::write(&root_open_c, &small).unwrap();
        fs::write(&protected_open, &payload).unwrap();
        fs::write(&outside_file, &payload).unwrap();
        symlink(&outside, dir.join("linked_dir")).unwrap();
        symlink(&outside_file, dir.join("linked.log")).unwrap();

        let mut held_nested = OpenOptions::new().append(true).open(&nested_open).unwrap();
        let held_a = OpenOptions::new().append(true).open(&root_open_a).unwrap();
        let held_b = OpenOptions::new().append(true).open(&root_open_b).unwrap();
        let held_c = OpenOptions::new().append(true).open(&root_open_c).unwrap();
        let held_protected = OpenOptions::new()
            .append(true)
            .open(&protected_open)
            .unwrap();

        // While SMS is pending, core-agent.log must not be truncated even with real bytes.
        trim_dirs(&cfg, true, &[&dir]);
        if fs::read_dir("/proc/1/fd").is_ok() {
            assert!(!nested_closed.exists());
            assert!(nested_open.exists());
            assert_eq!(fs::metadata(&nested_open).unwrap().len(), 0);
            assert_eq!(fs::metadata(&protected_open).unwrap().len(), payload.len() as u64);
            assert_eq!(fs::metadata(&outside_file).unwrap().len(), payload.len() as u64);
            // Live writer can continue appending after in-place truncation.
            held_nested.write_all(b"after-trim\n").unwrap();
            assert_eq!(fs::metadata(&nested_open).unwrap().len(), 11);
        }

        // Once SMS is no longer pending, core-agent.log (> single) is truncated in-place too,
        // and total across the three 800 KiB open files drops within the 2 MiB budget.
        trim_dirs(&cfg, false, &[&dir]);
        if fs::read_dir("/proc/1/fd").is_ok() {
            assert_eq!(fs::metadata(&protected_open).unwrap().len(), 0);
            let remaining: u64 = [&root_open_a, &root_open_b, &root_open_c]
                .iter()
                .map(|p| fs::metadata(p).unwrap().len())
                .sum();
            assert!(remaining <= 2 << 20, "remaining open logs exceeded 2 MiB: {remaining}");
            assert_eq!(fs::metadata(&outside_file).unwrap().len(), payload.len() as u64);
        }

        drop((held_nested, held_a, held_b, held_c, held_protected));
        fs::remove_dir_all(base).unwrap();
    }
}
