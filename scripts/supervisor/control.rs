//! The control thread owns sockets only. No SDK handle or lifecycle lock crosses this boundary.
use super::*;

pub(super) static OPERATION_IN_FLIGHT: AtomicBool = AtomicBool::new(false);
struct Permit;
impl Permit {
    fn acquire() -> Option<Self> {
        OPERATION_IN_FLIGHT
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .ok()
            .map(|_| Self)
    }
}
impl Drop for Permit {
    fn drop(&mut self) {
        OPERATION_IN_FLIGHT.store(false, Ordering::Release);
    }
}

pub(super) enum Operation {
    Refresh,
    Connect,
    Disconnect,
    Sms(String),
}
pub(super) struct Request {
    id: u64,
    op: Operation,
    auth: AuthCredentials,
    _permit: Option<Permit>,
}
struct Channel<T> {
    tx: mpsc::SyncSender<T>,
    wake: Arc<Wake>,
}
impl<T> Channel<T> {
    fn send(&self, value: T) -> bool {
        if self.tx.try_send(value).is_err() {
            return false;
        }
        self.wake.notify();
        true
    }
}
fn channel<T>() -> io::Result<(Channel<T>, mpsc::Receiver<T>)> {
    let (tx, rx) = mpsc::sync_channel(16);
    Ok((
        Channel {
            tx,
            wake: Arc::new(Wake::new()?),
        },
        rx,
    ))
}
type Snapshot = Arc<RwLock<StatusSnapshot>>;
pub(super) struct Control {
    requests: mpsc::Receiver<Request>,
    wake: Arc<Wake>,
    replies: Channel<(u64, String)>,
    snapshot: Snapshot,
    pub credentials: Arc<RwLock<AuthCredentials>>,
    thread: JoinHandle<()>,
}
impl Control {
    pub fn start(listener: TcpListener, cfg: &Config, status: StatusSnapshot) -> io::Result<Self> {
        listener.set_nonblocking(true)?;
        let (commands, requests) = channel()?;
        let (replies, rx) = channel()?;
        let wake = commands.wake.clone();
        let response_wake = replies.wake.clone();
        let snapshot = Arc::new(RwLock::new(status));
        let credentials = Arc::new(RwLock::new(AuthCredentials::load(&cfg.helper_env_file)));
        let mut server = Http {
            commands,
            credentials: credentials.clone(),
            snapshot: snapshot.clone(),
            path: cfg.helper_env_file.clone(),
            ui: cfg.web_ui,
            sms: VecDeque::new(),
        };
        let thread = thread::Builder::new()
            .name("helper-http".into())
            .spawn(move || {
                if server.run(listener, rx, response_wake).is_err() {
                    handle_signal(SIGTERM);
                }
            })?;
        Ok(Self {
            requests,
            wake,
            replies,
            snapshot,
            credentials,
            thread,
        })
    }
    pub fn wait(&self, deadline: Instant) {
        let mut fds = [
            PollFd::new(WAKE_EVENTFD.load(Ordering::SeqCst), IN),
            PollFd::new(self.wake.fd(), IN),
        ];
        let _ = poll_wait(&mut fds, Some(deadline));
        self.wake.drain();
    }
    pub fn publish(&self, s: &mut Supervisor) {
        let snapshot = s.snapshot();
        let status = snapshot.lifecycle();
        metrics::publish(s);
        *self.snapshot.write().unwrap() = snapshot;
        s.alerts
            .update(&s.cfg, status, s.health_failures, s.keepalive_failures);
    }
    pub fn process_one(&self, s: &mut Supervisor) -> bool {
        let Ok(request) = self.requests.try_recv() else {
            return false;
        };
        s.auth = request.auth;
        let body = match request.op {
            Operation::Refresh => {
                s.live_probe(false);
                None
            }
            Operation::Connect => Some(s.connect_json()),
            Operation::Disconnect => Some(s.disconnect_json()),
            Operation::Sms(code) => Some(s.submit_sms_json(&code)),
        };
        self.publish(s);
        let body = body.unwrap_or_else(|| self.snapshot.read().unwrap().json());
        // The permit travels with the request, including while the HTTP peer is gone.
        // Release only after the new snapshot is visible and before waking the writer.
        drop(request._permit);
        self.replies.send((request.id, body));
        true
    }
    pub fn join(self) {
        let _ = self.thread.join();
    }
}

const MAX_BYTES: usize = 16 * 1024;
const DEADLINE: Duration = Duration::from_secs(5);
const JSON: &str = "application/json; charset=utf-8";
const HTML: &str = "text/html; charset=utf-8";
const METRICS: &str = "text/plain; version=0.0.4; charset=utf-8";
fn response(status: u16, kind: &str, body: &str) -> Vec<u8> {
    let label = match status {
        200 => "OK",
        401 => "Unauthorized",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Payload Too Large",
        429 => "Too Many Requests",
        503 => "Service Unavailable",
        _ => "Bad Request",
    };
    let extra = if kind == HTML {
        "X-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'\r\n"
    } else {
        ""
    };
    format!("HTTP/1.1 {status} {label}\r\nContent-Type: {kind}\r\nCache-Control: no-store\r\n{extra}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).into_bytes()
}
fn error(status: u16, message: &str) -> Option<Vec<u8>> {
    Some(response(
        status,
        JSON,
        &format!("{{\"error\":\"{message}\"}}"),
    ))
}
struct Http {
    commands: Channel<Request>,
    credentials: Arc<RwLock<AuthCredentials>>,
    snapshot: Snapshot,
    path: String,
    ui: bool,
    sms: VecDeque<Instant>,
}
impl Http {
    fn route(&mut self, id: u64, bytes: &[u8]) -> Option<Vec<u8>> {
        let auth = match AuthCredentials::try_load(&self.path) {
            Ok(auth) => {
                *self.credentials.write().unwrap() = auth.clone();
                auth
            }
            Err(_) => AuthCredentials {
                helper_require_token: true,
                ..AuthCredentials::default()
            },
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return error(400, "invalid request");
        };
        let mut first = text
            .lines()
            .next()
            .unwrap_or_default()
            .split_ascii_whitespace();
        let route = (
            first.next().unwrap_or_default(),
            first.next().unwrap_or_default(),
        );
        if self.ui && matches!(route, ("GET", "/" | "/ui")) {
            return Some(response(200, HTML, include_str!("control_ui.html")));
        }
        if !(route == ("GET", "/healthz") && !auth.helper_require_token)
            && !authorized(text, &auth.token, auth.helper_require_token)
        {
            return error(401, "unauthorized");
        }
        let op = match route {
            ("GET", "/healthz") => return Some(response(200, JSON, "{\"status\":\"ok\"}")),
            ("GET", "/status") => {
                return Some(response(200, JSON, &self.snapshot.read().unwrap().json()))
            }
            ("GET", "/metrics") => return Some(response(200, METRICS, &metrics::render())),
            ("GET", "/status?refresh=1") => Operation::Refresh,
            ("POST", "/connect") => Operation::Connect,
            ("POST", "/disconnect") => Operation::Disconnect,
            ("POST", "/submit-sms") => Operation::Sms(extract_sms_code(request_body(bytes))),
            _ => return error(404, "not found"),
        };
        let permit = if matches!(op, Operation::Refresh) {
            None
        } else {
            let Some(permit) = Permit::acquire() else {
                return error(409, "operation in progress");
            };
            if matches!(op, Operation::Sms(_)) {
                let now = Instant::now();
                while self
                    .sms
                    .front()
                    .is_some_and(|t| now.duration_since(*t) >= Duration::from_secs(60))
                {
                    self.sms.pop_front();
                }
                if self.sms.len() >= 5 {
                    return error(429, "rate limit exceeded");
                }
                self.sms.push_back(now);
            }
            Some(permit)
        };
        if !self.commands.send(Request {
            id,
            op,
            auth,
            _permit: permit,
        }) {
            return error(503, "busy");
        }
        None
    }
    fn run(
        &mut self,
        listener: TcpListener,
        replies: mpsc::Receiver<(u64, String)>,
        wake: Arc<Wake>,
    ) -> io::Result<()> {
        let mut clients = Vec::<Client>::new();
        let mut next = 0;
        while !TERMINATE.load(Ordering::SeqCst) {
            let mut fds = vec![
                PollFd::new(WAKE_EVENTFD.load(Ordering::SeqCst), IN),
                PollFd::new(wake.fd(), IN),
                PollFd::new(
                    if clients.len() < 16 {
                        listener.as_raw_fd()
                    } else {
                        -1
                    },
                    IN,
                ),
            ];
            let deadline = clients.iter().filter_map(|c| c.deadline).min();
            fds.extend(clients.iter().map(|c| {
                PollFd::new(
                    c.stream.as_raw_fd(),
                    match c.state {
                        State::Read => IN,
                        State::Waiting => 0,
                        State::Write(_) => OUT,
                    },
                )
            }));
            match poll_wait(&mut fds, deadline) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                r => r?,
            }
            if fds[0].revents != 0 {
                break;
            }
            if fds[1].revents != 0 {
                wake.drain();
                while let Ok((id, body)) = replies.try_recv() {
                    if let Some(c) = clients.iter_mut().find(|c| c.id == id) {
                        c.respond(response(200, JSON, &body));
                    }
                }
            }
            for i in (0..clients.len()).rev() {
                let client = &mut clients[i];
                let events = fds[i + 3].revents;
                if client.deadline.is_some_and(|d| Instant::now() >= d)
                    || (events != 0 && !client.drive(self))
                {
                    clients.swap_remove(i);
                }
            }
            if fds[2].revents != 0 {
                for _ in clients.len()..16 {
                    let Ok((stream, _)) = listener.accept() else {
                        break;
                    };
                    if stream.set_nonblocking(true).is_err() {
                        continue;
                    }
                    next += 1;
                    clients.push(Client {
                        id: next,
                        stream,
                        state: State::Read,
                        deadline: Some(Instant::now() + DEADLINE),
                        bytes: Vec::new(),
                    });
                }
            }
        }
        Ok(())
    }
}
enum State {
    Read,
    Waiting,
    Write(usize),
}
struct Client {
    id: u64,
    stream: TcpStream,
    state: State,
    deadline: Option<Instant>,
    bytes: Vec<u8>,
}
impl Client {
    fn respond(&mut self, bytes: Vec<u8>) {
        self.state = State::Write(0);
        self.bytes = bytes;
        self.deadline = Some(Instant::now() + DEADLINE);
    }
    fn drive(&mut self, server: &mut Http) -> bool {
        match self.state {
            State::Waiting => false, // POLLERR/HUP, not a new request
            State::Write(ref mut offset) => match self.stream.write(&self.bytes[*offset..]) {
                Ok(0) => false,
                Ok(n) => {
                    *offset += n;
                    *offset < self.bytes.len()
                }
                Err(e) => e.kind() == io::ErrorKind::WouldBlock,
            },
            State::Read => {
                let mut buf = [0; 4096];
                match self.stream.read(&mut buf) {
                    Ok(0) => return false,
                    Ok(n) => self.bytes.extend_from_slice(&buf[..n]),
                    Err(e) => return e.kind() == io::ErrorKind::WouldBlock,
                }
                let result = match request_size(&self.bytes) {
                    Err(status) => error(status, "invalid request size"),
                    Ok(None) => return true,
                    Ok(Some(len)) => server.route(self.id, &self.bytes[..len]),
                };
                if let Some(bytes) = result {
                    self.respond(bytes)
                } else {
                    self.state = State::Waiting;
                    self.deadline = None;
                    self.bytes = Vec::new();
                }
                true
            }
        }
    }
}
fn request_size(bytes: &[u8]) -> Result<Option<usize>, u16> {
    if bytes.len() > MAX_BYTES {
        return Err(413);
    }
    let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") else {
        return Ok(None);
    };
    let mut size = None;
    for line in std::str::from_utf8(&bytes[..end])
        .map_err(|_| 400u16)?
        .lines()
        .skip(1)
    {
        let (field, value) = line.split_once(':').ok_or(400u16)?;
        if field.eq_ignore_ascii_case("transfer-encoding") {
            return Err(400);
        }
        if field.eq_ignore_ascii_case("content-length") {
            if size.is_some() {
                return Err(400);
            }
            size = Some(value.trim().parse::<usize>().map_err(|_| 400u16)?);
        }
    }
    let n = (end + 4).saturating_add(size.unwrap_or(0));
    if n > MAX_BYTES {
        return Err(413);
    }
    Ok((bytes.len() >= n).then_some(n))
}

pub(super) fn authorized(request: &str, token: &str, helper_require_token: bool) -> bool {
    if token.trim().is_empty() {
        return !helper_require_token;
    }
    for line in request.lines().take_while(|line| !line.is_empty()) {
        let (name, value) = match line.split_once(':') {
            Some(pair) => pair,
            None => continue,
        };
        if name.eq_ignore_ascii_case("authorization") {
            return value.trim() == format!("Bearer {}", token);
        }
    }
    false
}

fn request_body(request: &[u8]) -> &str {
    let start = request
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .map(|pos| pos + 4)
        .unwrap_or(request.len());
    std::str::from_utf8(&request[start..]).unwrap_or("")
}

fn extract_sms_code(body: &str) -> String {
    for field in ["smsCode", "code"] {
        let Some(pos) = body.find(field) else {
            continue;
        };
        let code: String = body[pos..]
            .chars()
            .skip_while(|ch| !ch.is_ascii_digit())
            .take_while(|ch| ch.is_ascii_digit())
            .collect();
        if !code.is_empty() {
            return code;
        }
    }
    String::new()
}

pub(super) struct StatusSnapshot {
    status: Status,
    started: Instant,
    pending_sms_expires_at: Option<u64>,
    pending_sms_ttl_disabled: bool,
    gate_open: bool,
    probes_enabled: bool,
    proxy_enabled: bool,
    data_plane_healthy: bool,
    data_plane_last_error: String,
    data_plane_last_checked: u64,
    data_plane_last_ok: u64,
    health_failures: u32,
    recovery_attempts: u32,
    keepalive_enabled: bool,
    keepalive_last_run: u64,
    keepalive_last_ok: u64,
    keepalive_last_error: String,
    keepalive_duration: u64,
    keepalive_failures: u32,
    keepalive_interval_seconds: u64,
    facade_enabled: bool,
    facade_running: bool,
    facade_bind: String,
    facade_port: u16,
    socks_max_clients: usize,
    socks_handshake_timeout_seconds: u64,
    socks_io_timeout_seconds: u64,
}
impl StatusSnapshot {
    pub fn from_supervisor(s: &Supervisor) -> Self {
        Self {
            status: Status {
                pending_sms: s.pending_sms(),
                ..s.status.clone()
            },
            started: s.started,
            pending_sms_expires_at: s
                .sdk
                .as_ref()
                .and_then(|sdk| sdk.pending_sms_since)
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|t| {
                    t.as_secs()
                        .saturating_add(s.cfg.pending_sms_ttl_seconds.max(0) as u64)
                }),
            pending_sms_ttl_disabled: s.cfg.pending_sms_ttl_seconds <= 0,
            gate_open: SOCKS_GATE_OPEN.load(Ordering::SeqCst),
            probes_enabled: s.data_plane_probe_enabled(),
            proxy_enabled: env_flag_enabled("ATRUST_ENABLE_SOCKS_PROXY", true),
            data_plane_healthy: s.data_plane_healthy,
            data_plane_last_error: s.data_plane_last_error.clone(),
            data_plane_last_checked: s.data_plane_last_checked,
            data_plane_last_ok: s.data_plane_last_ok,
            health_failures: s.health_failures,
            recovery_attempts: s.recovery_attempts,
            keepalive_enabled: s.keepalive_enabled(),
            keepalive_last_run: s.keepalive_last_run,
            keepalive_last_ok: s.keepalive_last_ok,
            keepalive_last_error: s.keepalive_last_error.clone(),
            keepalive_duration: s.keepalive_duration,
            keepalive_failures: s.keepalive_failures,
            keepalive_interval_seconds: s.cfg.keepalive_interval_seconds,
            facade_enabled: s.cfg.dns_facade.enabled(),
            facade_running: s
                .reactor
                .as_ref()
                .is_some_and(|r| r.running() && r.facade.is_some()),
            facade_bind: s.cfg.dns_facade.bind.clone(),
            facade_port: s.cfg.dns_facade.port,
            socks_max_clients: s.cfg.socks_max_clients,
            socks_handshake_timeout_seconds: s.cfg.socks_handshake_timeout_seconds,
            socks_io_timeout_seconds: s.cfg.socks_io_timeout_seconds,
        }
    }
    fn lifecycle(&self) -> &'static str {
        if !self.status.connected {
            "disconnected"
        } else if (self.probes_enabled && !self.data_plane_healthy)
            || (self.proxy_enabled && !self.gate_open)
        {
            "degraded"
        } else {
            "connected"
        }
    }
    fn remaining(&self, now: u64) -> i64 {
        if self.pending_sms_ttl_disabled || !self.status.pending_sms {
            return -1;
        }
        self.pending_sms_expires_at
            .map_or(-1, |t| t.saturating_sub(now) as i64)
    }
    pub fn json(&self) -> String {
        let status = &self.status;
        let gate_open = self.gate_open;
        let probes_enabled = self.probes_enabled;
        let ttl = self.remaining(unix_time());
        let (memory, peak) = metrics::memory();
        let data_plane_status = if !probes_enabled {
            "disabled"
        } else if !status.connected {
            "down"
        } else if self.data_plane_last_checked == 0 {
            "unknown"
        } else if self.data_plane_healthy {
            "healthy"
        } else {
            "unhealthy"
        };
        let lifecycle_status = self.lifecycle();
        let usable_connected = lifecycle_status == "connected";
        let message = if lifecycle_status == "degraded" {
            "aTrust SDK connected but data plane is unhealthy"
        } else if status.connected {
            "aTrust connected"
        } else {
            "aTrust disconnected"
        };
        format!(
            "{{\"status\":\"{}\",\"message\":\"{}\",\"sdkCode\":{},\"connected\":{},\
             \"sdkConnected\":{},\"pendingSms\":{},\"pendingSmsExpiresIn\":{},\
             \"userStatus\":{},\"tunnelStatus\":{},\
             \"dataPlane\":{{\"enabled\":{},\"status\":\"{}\",\"healthy\":{},\
             \"lastChecked\":{},\"lastOk\":{},\"failureCount\":{},\"lastError\":\"{}\"}},\
             \"keepAlive\":{{\"enabled\":{},\"intervalSeconds\":{},\"lastRun\":{},\
             \"lastOk\":{},\"lastError\":\"{}\",\"consecutiveFailures\":{},\"lastDurationMs\":{}}},\
             \"uptimeSeconds\":{},\"cgroupMemoryBytes\":{},\"cgroupMemoryPeakBytes\":{},\"recoveryAttempts\":{},\"socksGate\":\"{}\",\
             \"dnsFacade\":{{\"enabled\":{},\"running\":{},\"bind\":\"{}\",\"port\":{}}},\
             \"socks\":{{\"activeClients\":{},\"maxClients\":{},\
             \"handshakeTimeoutSeconds\":{},\"ioTimeoutSeconds\":{}}}}}",
            lifecycle_status,
            message,
            status.sdk_code,
            json_bool(usable_connected),
            json_bool(status.connected),
            json_bool(status.pending_sms),
            ttl,
            status.user_status,
            status.tunnel_status,
            json_bool(probes_enabled),
            data_plane_status,
            json_bool(data_plane_status == "healthy" || data_plane_status == "disabled"),
            self.data_plane_last_checked,
            self.data_plane_last_ok,
            self.health_failures,
            json_escape(&self.data_plane_last_error),
            json_bool(self.keepalive_enabled),
            self.keepalive_interval_seconds,
            self.keepalive_last_run,
            self.keepalive_last_ok,
            json_escape(&self.keepalive_last_error),
            self.keepalive_failures,
            self.keepalive_duration,
            self.started.elapsed().as_secs(),
            memory,peak,self.recovery_attempts,
            if gate_open { "open" } else { "closed" },
            self.facade_enabled,
            self.facade_running,
            json_escape(&self.facade_bind),
            self.facade_port,
            ACTIVE_SOCKS_CLIENTS.load(Ordering::SeqCst),
            self.socks_max_clients,
            self.socks_handshake_timeout_seconds,
            self.socks_io_timeout_seconds
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn headers_limits_and_bearer_policy() {
        assert!(!authorized("", "", true));
        assert!(authorized("", "", false));
        assert!(!authorized("\r\nAuthorization: Bearer test", "test", true));
        assert!(authorized("Authorization: Bearer test", "test", true));
        assert!(!authorized("", "test", false));
        assert_eq!(
            request_size(b"POST / HTTP/1.1\r\nContent-Length: 16384\r\n\r\n"),
            Err(413)
        );
        assert_eq!(
            request_size(b"POST / HTTP/1.1\r\nContent-Length: 3\r\n\r\na"),
            Ok(None)
        );
        assert_eq!(
            request_size(b"POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"),
            Err(400)
        );
    }
    #[test]
    fn http_stays_live_during_mutation_and_reloads_credentials() {
        let _guard = GLOBAL_TEST.lock().unwrap();
        let path = env::temp_dir().join(format!("atrust-http-{}", std::process::id()));
        let mut cfg = test_config();
        cfg.helper_env_file = path.to_string_lossy().into_owned();
        fs::write(&path,"ATRUST_HELPER_TOKEN=one\nATRUST_SERVER=private.example\nATRUST_USERNAME=alice\nATRUST_PASSWORD=never_expose\nATRUST_DOMAIN=example\n").unwrap();
        let mut s = Supervisor::new(cfg).unwrap();
        let mut snapshot = s.snapshot();
        snapshot.status.pending_sms = true;
        snapshot.pending_sms_expires_at = Some(100);
        snapshot.pending_sms_ttl_disabled = false;
        assert_eq!(snapshot.remaining(90), 10);
        assert_eq!(snapshot.remaining(101), 0);
        snapshot.pending_sms_ttl_disabled = true;
        assert_eq!(snapshot.remaining(90), -1);
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let addr = listener.local_addr().unwrap();
        let wake = Wake::new().unwrap();
        WAKE_EVENTFD.store(wake.fd(), Ordering::SeqCst);
        let control = Control::start(listener, &s.cfg, s.snapshot()).unwrap();
        let timeout = Duration::from_secs(3);
        let send = |route: &str, token: &str| {
            let mut c = TcpStream::connect_timeout(&addr, timeout).unwrap();
            c.set_read_timeout(Some(timeout)).unwrap();
            write!(
                c,
                "{route} HTTP/1.1\r\nAuthorization: Bearer {token}\r\nContent-Length: 0\r\n\r\n"
            )
            .unwrap();
            c
        };
        let read = |mut c: TcpStream| {
            let mut text = String::new();
            c.read_to_string(&mut text).unwrap();
            text
        };
        let get = |route: &str, token: &str| read(send(route, token));
        let blocked = send("POST /connect", "one");
        let executing = control.requests.recv_timeout(timeout).unwrap();
        assert_eq!(executing.auth.username, "alice");
        for route in ["POST /connect", "POST /submit-sms", "POST /disconnect"] {
            let result = get(route, "one");
            assert!(result.starts_with("HTTP/1.1 409 Conflict"));
            assert!(result.ends_with("{\"error\":\"operation in progress\"}"));
        }
        assert!(get("GET /healthz", "").starts_with("HTTP/1.1 200"));
        let ui = get("GET /ui", "");
        assert!(ui.contains("X-Frame-Options: DENY"));
        assert!(ui.contains("Content-Security-Policy:"));
        assert!(ui.contains("text/html; charset=utf-8"));
        assert!(get("GET /metrics", "").starts_with("HTTP/1.1 401"));
        let metrics = get("GET /metrics", "one");
        assert!(metrics.contains("text/plain; version=0.0.4; charset=utf-8"));
        assert!(metrics.contains("atrust_dns_latency_seconds_bucket"));
        let status = get("GET /status", "one");
        assert!(status.contains("pendingSmsExpiresIn"));
        assert!(status.contains("cgroupMemoryPeakBytes"));
        for text in [&status, &ui, &metrics] {
            assert!(!text.contains("never_expose") && !text.contains("private.example"));
        }
        fs::write(
            &path,
            "ATRUST_HELPER_TOKEN=two\nATRUST_HELPER_REQUIRE_TOKEN=1\nATRUST_HELPER_PORT=1\n",
        )
        .unwrap();
        assert!(get("GET /healthz", "").starts_with("HTTP/1.1 401"));
        assert!(get("GET /status", "one").starts_with("HTTP/1.1 401"));
        assert!(get("GET /status", "two").starts_with("HTTP/1.1 200"));
        let fresh = control.credentials.read().unwrap().clone();
        assert!(
            fresh.username.is_empty()
                && fresh.password.is_empty()
                && fresh.server.is_empty()
                && fresh.domain.is_empty()
        );
        assert!(control.replies.send((executing.id, "{}".into())));
        drop(executing);
        assert!(read(blocked).ends_with("{}"));
        control.wake.drain();
        for i in 1..=5 {
            let c = send("POST /submit-sms", "two");
            control.wait(Instant::now() + timeout);
            assert!(OPERATION_IN_FLIGHT.load(Ordering::Acquire));
            s.health_failures = i;
            assert!(control.process_one(&mut s));
            assert!(read(c).contains("missing-server"));
            assert!(get("GET /status", "two").contains(&format!("\"failureCount\":{i}")));
        }
        assert!(get("POST /submit-sms", "two").starts_with("HTTP/1.1 429 Too Many Requests"));
        let refresh = send("GET /status?refresh=1", "two");
        control.wait(Instant::now() + timeout);
        assert!(!OPERATION_IN_FLIGHT.load(Ordering::Acquire));
        assert!(control.process_one(&mut s));
        assert!(read(refresh).contains("\"failureCount\":5"));
        fs::write(&path, "ATRUST_HELPER_REQUIRE_TOKEN=1\n").unwrap();
        assert!(get("GET /status", "two").starts_with("HTTP/1.1 401"));
        fs::remove_file(&path).unwrap();
        fs::create_dir(&path).unwrap();
        assert!(AuthCredentials::try_load(&s.cfg.helper_env_file).is_err());
        let failed = AuthCredentials::load(&s.cfg.helper_env_file);
        assert!(failed.helper_require_token && failed.token.is_empty());
        assert!(get("GET /status", "").starts_with("HTTP/1.1 401"));
        assert!(get("POST /disconnect", "").starts_with("HTTP/1.1 401"));
        fs::remove_dir(&path).unwrap();
        handle_signal(SIGTERM);
        control.join();
        WAKE_EVENTFD.store(-1, Ordering::SeqCst);
        TERMINATE.store(false, Ordering::SeqCst);
    }
}
