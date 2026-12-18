//! One level-triggered epoll loop. Tokens are connection identities, never reusable fds.
use super::*;
use std::sync::Mutex;

const STOP: u64 = 1;
const WAKE: u64 = 2;
const UPSTREAM: u64 = 3;
const UDP: u64 = 4;
const TCP: u64 = 5;
const SOCKS: u64 = 6;
const RING: usize = 16 * 1024;
const FRAME_TIMEOUT: Duration = Duration::from_secs(3);

pub(super) fn socks_client_allowed(active: usize, max: usize, loopback: bool) -> bool {
    max == 0 || active < max || loopback
}
fn permitted(loopback: bool, generation: u64) -> bool {
    !TERMINATE.load(Ordering::SeqCst)
        && generation == TUNNEL_GENERATION.load(Ordering::Acquire)
        && (loopback || SOCKS_GATE_OPEN.load(Ordering::Acquire))
}

enum Action {
    Listen(Option<TcpListener>, mpsc::Sender<io::Result<()>>),
    Stop,
}
pub(super) struct Reactor {
    wake: Arc<Wake>,
    commands: mpsc::Sender<Action>,
    thread: Option<JoinHandle<()>>,
    pub facade: Option<SocketAddr>,
    pub upstream: SocketAddr,
    pub socks: Option<SocketAddr>,
}
impl Reactor {
    pub fn start(cfg: &Config) -> io::Result<Self> {
        let (commands, rx) = mpsc::channel();
        let wake = Arc::new(Wake::new()?);
        let mut engine = Engine::new(cfg, rx, wake.clone())?;
        let facade = engine
            .facade
            .as_ref()
            .and_then(|(udp, _)| udp.local_addr().ok());
        let upstream = engine.dns.upstream;
        let thread = thread::Builder::new()
            .name("data-plane".into())
            .spawn(move || {
                if let Err(e) = engine.run() {
                    eprintln!("reactor failed: {e}");
                    SOCKS_GATE_OPEN.store(false, Ordering::SeqCst);
                }
            })?;
        Ok(Self {
            wake,
            commands,
            thread: Some(thread),
            facade,
            upstream,
            socks: None,
        })
    }
    pub fn running(&self) -> bool {
        self.thread.as_ref().is_some_and(|h| !h.is_finished())
    }
    pub fn notify(&self) {
        self.wake.notify()
    }
    pub fn listen(&mut self, listener: Option<TcpListener>) -> io::Result<()> {
        let address = listener.as_ref().map(TcpListener::local_addr).transpose()?;
        let (tx, rx) = mpsc::channel();
        self.commands
            .send(Action::Listen(listener, tx))
            .map_err(|_| io::ErrorKind::BrokenPipe)?;
        self.notify();
        rx.recv().map_err(|_| io::ErrorKind::BrokenPipe)??;
        self.socks = address;
        Ok(())
    }
}
impl Drop for Reactor {
    fn drop(&mut self) {
        let _ = self.commands.send(Action::Stop);
        self.notify();
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

struct Job {
    id: u64,
    generation: u64,
    host: String,
    deadline: Instant,
}
struct DotResult {
    id: u64,
    generation: u64,
    addresses: Vec<Ipv4Addr>,
}
struct DotPool {
    tx: mpsc::SyncSender<Job>,
    rx: mpsc::Receiver<DotResult>,
}
impl DotPool {
    fn new(fallback: &SocksDnsFallback, wake: &Arc<Wake>) -> io::Result<Self> {
        let (tx, jobs) = mpsc::sync_channel::<Job>(32);
        let jobs = Arc::new(Mutex::new(jobs));
        let (results, rx) = mpsc::channel();
        for _ in 0..2 {
            let (jobs, results, wake, fallback) = (
                jobs.clone(),
                results.clone(),
                wake.clone(),
                fallback.clone(),
            );
            thread::Builder::new()
                .name("dns-tls".into())
                .spawn(move || loop {
                    let job = jobs.lock().unwrap().recv();
                    let Ok(job) = job else { break };
                    if job.generation != TUNNEL_GENERATION.load(Ordering::Acquire)
                        || Instant::now() >= job.deadline
                        || TERMINATE.load(Ordering::SeqCst)
                    {
                        continue;
                    }
                    let addresses =
                        query_ipv4_over_tls(&fallback.resolver, &fallback.tls_name, &job.host)
                            .unwrap_or_default();
                    if results
                        .send(DotResult {
                            id: job.id,
                            generation: job.generation,
                            addresses,
                        })
                        .is_err()
                    {
                        break;
                    }
                    wake.notify();
                })?;
        }
        Ok(Self { tx, rx })
    }
}

struct End {
    stream: TcpStream,
    interest: u32,
    eof: bool,
    fin_sent: bool,
    output: VecDeque<u8>,
}
impl End {
    fn new(stream: TcpStream) -> Self {
        Self {
            stream,
            interest: 0,
            eof: false,
            fin_sent: false,
            output: VecDeque::new(),
        }
    }
    fn arm(&mut self, ep: &Epoll, key: u64, mut mask: u32) -> io::Result<()> {
        if !self.output.is_empty() {
            mask |= OUT
        }
        ep.interest(self.stream.as_raw_fd(), key, self.interest, mask)?;
        self.interest = mask;
        Ok(())
    }
    fn flush(&mut self) -> io::Result<bool> {
        let mut progress = false;
        while !self.output.is_empty() {
            match self.stream.write(self.output.as_slices().0) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(n) => {
                    self.output.drain(..n);
                    progress = true;
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) => return Err(e),
            }
        }
        Ok(progress)
    }
    fn read_interest(&self, other: &Self) -> u32 {
        if !self.eof && other.output.len() < RING {
            IN
        } else {
            0
        }
    }
    fn pump(&mut self, other: &mut Self) -> io::Result<bool> {
        let mut progress = other.flush()?;
        if self.read_interest(other) != 0 {
            let mut bytes = [0; RING];
            match self.stream.read(&mut bytes[..RING - other.output.len()]) {
                Ok(0) => self.eof = true,
                Ok(n) => {
                    other.output.extend(&bytes[..n]);
                    other.flush()?;
                    progress = true
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
                Err(e) => return Err(e),
            }
        }
        if self.eof && other.output.is_empty() && !self.fin_sent {
            other.stream.shutdown(Shutdown::Write)?;
            self.fin_sent = true;
            progress = true;
        }
        Ok(progress)
    }
}
#[derive(PartialEq, Eq, Clone, Copy)]
enum Phase {
    Hello,
    Request,
    Lookup,
    Dot,
    Connecting,
    Relay,
    Closing,
    Frame,
    Waiting,
}
struct Session {
    id: u64,
    generation: u64,
    peer: IpAddr,
    socks: bool,
    phase: Phase,
    deadline: Instant,
    client: End,
    remote: Option<End>,
    input: Vec<u8>,
    host: String,
    port: u16,
    targets: VecDeque<IpAddr>,
}
impl Drop for Session {
    fn drop(&mut self) {
        if self.socks {
            ACTIVE_SOCKS_CLIENTS.fetch_sub(1, Ordering::Relaxed);
        }
    }
}
impl Session {
    fn valid(&self) -> bool {
        if self.socks {
            permitted(self.peer.is_loopback(), self.generation)
        } else {
            self.generation == TUNNEL_GENERATION.load(Ordering::Acquire)
        }
    }
    fn arm(&mut self, ep: &Epoll) -> io::Result<()> {
        let mut mask = match self.phase {
            Phase::Hello | Phase::Request | Phase::Frame => IN,
            _ => 0,
        };
        if let Some(remote) = self.remote.as_mut() {
            let events = if self.phase == Phase::Connecting {
                OUT
            } else {
                mask = self.client.read_interest(remote);
                remote.read_interest(&self.client)
            };
            remote.arm(ep, self.id + 1, events)?;
        }
        self.client.arm(ep, self.id, mask)
    }
    fn reply(&mut self, code: u8) {
        self.client.output.extend([5, code, 0, 1, 0, 0, 0, 0, 0, 0]);
        if code != 0 {
            self.close_after_write();
        }
    }
    fn close_after_write(&mut self) {
        self.remote = None;
        self.phase = Phase::Closing;
        self.deadline = Instant::now() + FRAME_TIMEOUT;
    }
    // Read exactly the missing bytes: a pipelined application payload remains in the kernel.
    fn fill(&mut self, size: usize) -> io::Result<bool> {
        let mut buf = [0; 4096];
        while self.input.len() < size {
            let len = (size - self.input.len()).min(buf.len());
            match self.client.stream.read(&mut buf[..len]) {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(n) => self.input.extend_from_slice(&buf[..n]),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(false),
                Err(e) => return Err(e),
            }
        }
        Ok(true)
    }
    fn handshake(&mut self) -> io::Result<bool> {
        if self.phase == Phase::Hello {
            if !self.fill(2)? || !self.fill(2 + self.input[1] as usize)? {
                return Ok(false);
            }
            if self.input[0] != 5 || !self.input[2..].contains(&0) {
                self.client.output.extend([5, 255]);
                self.close_after_write();
                return Ok(false);
            }
            self.client.output.extend([5, 0]);
            self.input.clear();
            self.phase = Phase::Request;
        }
        if !self.fill(4)? {
            return Ok(false);
        }
        if self.input[..3] != [5, 1, 0] {
            self.reply(7);
            return Ok(false);
        }
        let end = match self.input[3] {
            1 => 8,
            4 => 20,
            3 => {
                if !self.fill(5)? {
                    return Ok(false);
                }
                5 + self.input[4] as usize
            }
            _ => {
                self.reply(8);
                return Ok(false);
            }
        };
        if !self.fill(end + 2)? {
            return Ok(false);
        }
        self.host = match self.input[3] {
            1 => Ipv4Addr::from(<[u8; 4]>::try_from(&self.input[4..end]).unwrap()).to_string(),
            4 => Ipv6Addr::from(<[u8; 16]>::try_from(&self.input[4..end]).unwrap()).to_string(),
            _ => String::from_utf8_lossy(&self.input[5..end]).into_owned(),
        };
        self.port = u16::from_be_bytes([self.input[end], self.input[end + 1]]);
        self.input.clear();
        Ok(true)
    }
    fn dial(&mut self, mut code: u8) {
        self.remote = None;
        while let Some(ip) = self.targets.pop_front() {
            if !self.valid() {
                self.reply(2);
                return;
            }
            if Instant::now() >= self.deadline {
                self.reply(6);
                return;
            }
            match start_connect(SocketAddr::new(ip, self.port)) {
                Ok(stream) => {
                    self.remote = Some(End::new(stream));
                    self.phase = Phase::Connecting;
                    return;
                }
                Err(e) => code = error_code(&e),
            }
        }
        self.reply(code)
    }
}
fn error_code(e: &io::Error) -> u8 {
    match e.kind() {
        io::ErrorKind::PermissionDenied => 2,
        io::ErrorKind::AddrNotAvailable => 4,
        io::ErrorKind::ConnectionRefused => 5,
        io::ErrorKind::TimedOut => 6,
        _ => 1,
    }
}

enum Destination {
    Udp(SocketAddr),
    Tcp(u64),
}
enum Waiter {
    Socks(u64),
    Facade(Destination, Vec<u8>),
}
struct Engine {
    ep: Epoll,
    commands: mpsc::Receiver<Action>,
    wake: Arc<Wake>,
    generation: u64,
    listener: Option<TcpListener>,
    facade: Option<(UdpSocket, TcpListener)>,
    cfg: DnsFacadeConfig,
    tun: String,
    dns: DnsEngine<Waiter>,
    hosts: Hosts,
    dot: DotPool,
    fallback: SocksDnsFallback,
    sessions: HashMap<u64, Session>,
    next: u64,
    max_clients: usize,
    handshake: Duration,
    connect: Duration,
    idle: Duration,
}
impl Engine {
    fn new(cfg: &Config, commands: mpsc::Receiver<Action>, wake: Arc<Wake>) -> io::Result<Self> {
        let ep = Epoll::new()?;
        let shutdown = WAKE_EVENTFD.load(Ordering::SeqCst);
        if shutdown >= 0 {
            ep.interest(shutdown, STOP, 0, IN)?;
        }
        ep.interest(wake.fd(), WAKE, 0, IN)?;
        let dc = &cfg.dns_facade;
        let dns = DnsEngine::new(dc)?;
        ep.interest(dns.socket.as_raw_fd(), UPSTREAM, 0, IN)?;
        let bind = || -> io::Result<_> {
            let udp = UdpSocket::bind((dc.bind.as_str(), dc.port))?;
            let tcp = TcpListener::bind(udp.local_addr()?)?;
            udp.set_nonblocking(true)?;
            tcp.set_nonblocking(true)?;
            ep.interest(udp.as_raw_fd(), UDP, 0, IN)?;
            ep.interest(tcp.as_raw_fd(), TCP, 0, IN)?;
            Ok((udp, tcp))
        };
        let facade = if dc.enabled() {
            bind()
                .map_err(|e| eprintln!("DNS facade unavailable: {e}"))
                .ok()
        } else {
            None
        };
        let fallback = cfg.socks_dns_fallback();
        let dot = DotPool::new(&fallback, &wake)?;
        Ok(Self {
            ep,
            commands,
            wake,
            generation: TUNNEL_GENERATION.load(Ordering::Acquire),
            listener: None,
            facade,
            cfg: dc.clone(),
            tun: cfg.vpn_tun.clone(),
            dns,
            hosts: Hosts::default(),
            dot,
            fallback,
            sessions: HashMap::new(),
            next: 10,
            max_clients: cfg.socks_max_clients,
            handshake: Duration::from_secs(cfg.socks_handshake_timeout_seconds.max(1)),
            connect: Duration::from_secs(match cfg.socks_connect_timeout_seconds {
                0 => 10,
                n => n,
            }),
            idle: Duration::from_secs(cfg.socks_io_timeout_seconds.max(1)),
        })
    }
    fn sync_generation(&mut self) -> io::Result<()> {
        let generation = TUNNEL_GENERATION.load(Ordering::Acquire);
        if self.generation == generation {
            return Ok(());
        }
        self.generation = generation;
        // Keep incomplete facade frames and waiting clients (to send SERVFAIL),
        // but never flush an old reply already queued for a slow TCP reader.
        self.sessions.retain(|_, s| {
            if s.socks || s.phase == Phase::Closing {
                return false;
            }
            s.generation = generation;
            true
        });
        // Bind before dropping the old socket so late datagrams cannot match a reused txid.
        let dns = DnsEngine::new(&self.cfg)?;
        self.ep.interest(dns.socket.as_raw_fd(), UPSTREAM, 0, IN)?;
        for waiter in mem::replace(&mut self.dns, dns).cancel() {
            if let Waiter::Facade(dest, packet) = waiter {
                self.respond(dest, dns_response(&packet, packet.len(), 2, &[], 0));
            }
        }
        Ok(())
    }
    fn run(&mut self) -> io::Result<()> {
        let mut events = [Event::default(); 128];
        let mut buf = [0; 65535];
        while !TERMINATE.load(Ordering::SeqCst) {
            self.sync_generation()?;
            let now = Instant::now();
            for result in self.dns.expire(now) {
                self.complete(result)
            }
            let mut deadline = self.dns.deadline();
            self.sessions.retain(|_, s| {
                if !s.valid() {
                    return false;
                }
                if s.deadline <= now {
                    if matches!(s.phase, Phase::Connecting | Phase::Lookup | Phase::Dot) {
                        s.reply(6);
                        if s.arm(&self.ep).is_err() {
                            return false;
                        }
                    } else {
                        return false;
                    }
                }
                deadline = Some(deadline.map_or(s.deadline, |d| d.min(s.deadline)));
                true
            });
            let n = match self.ep.wait(&mut events, deadline) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                other => other?,
            };
            for event in &events[..n] {
                if TERMINATE.load(Ordering::SeqCst) {
                    return Ok(());
                }
                self.sync_generation()?;
                match event.token {
                    STOP => return Ok(()),
                    WAKE => {
                        if !self.woken()? {
                            return Ok(());
                        }
                    }
                    SOCKS => self.accept(true),
                    TCP => self.accept(false),
                    UDP => {
                        for _ in 0..64 {
                            let Some((socket, _)) = &self.facade else {
                                break;
                            };
                            let Ok((n, peer)) = socket.recv_from(&mut buf) else {
                                break;
                            };
                            self.facade_query(Destination::Udp(peer), peer.ip(), &buf[..n]);
                        }
                    }
                    UPSTREAM => {
                        for result in self.dns.receive(&mut buf) {
                            self.complete(result)
                        }
                    }
                    key => self.ready(key),
                }
            }
        }
        Ok(())
    }
    fn woken(&mut self) -> io::Result<bool> {
        self.wake.drain();
        while let Ok(cmd) = self.commands.try_recv() {
            match cmd {
                Action::Stop => return Ok(false),
                Action::Listen(listener, reply) => {
                    self.listener = None;
                    self.sessions.retain(|_, s| !s.socks);
                    let result = if let Some(l) = listener {
                        l.set_nonblocking(true)
                            .and_then(|_| self.ep.interest(l.as_raw_fd(), SOCKS, 0, IN))
                            .map(|_| self.listener = Some(l))
                    } else {
                        Ok(())
                    };
                    let _ = reply.send(result);
                }
            }
        }
        while let Ok(done) = self.dot.rx.try_recv() {
            self.dot_done(done)
        }
        Ok(true)
    }
    fn accept(&mut self, socks: bool) {
        for _ in 0..32 {
            let listener = if socks {
                self.listener.as_ref()
            } else {
                self.facade.as_ref().map(|p| &p.1)
            };
            let Some(listener) = listener else { break };
            let Ok((stream, peer)) = listener.accept() else {
                break;
            };
            if stream.set_nonblocking(true).is_err() {
                continue;
            }
            if socks {
                let local = peer.ip().is_loopback();
                if !permitted(local, self.generation)
                    || !socks_client_allowed(
                        ACTIVE_SOCKS_CLIENTS.load(Ordering::Relaxed),
                        self.max_clients,
                        local,
                    )
                {
                    continue;
                }
                ACTIVE_SOCKS_CLIENTS.fetch_add(1, Ordering::Relaxed);
            } else if self.sessions.values().filter(|s| !s.socks).count() >= 128 {
                continue;
            }
            self.next += 2;
            self.store(Session {
                id: self.next,
                generation: self.generation,
                peer: peer.ip(),
                socks,
                phase: if socks { Phase::Hello } else { Phase::Frame },
                deadline: Instant::now() + if socks { self.handshake } else { FRAME_TIMEOUT },
                client: End::new(stream),
                remote: None,
                input: Vec::new(),
                host: String::new(),
                port: 0,
                targets: VecDeque::new(),
            });
        }
    }
    fn store(&mut self, mut s: Session) {
        if s.valid() && s.arm(&self.ep).is_ok() {
            self.sessions.insert(s.id, s);
        }
    }
    fn ready(&mut self, key: u64) {
        let Some(mut s) = self.sessions.remove(&(key & !1)) else {
            return;
        };
        if !s.valid() {
            return;
        }
        if s.deadline <= Instant::now() {
            self.sessions.insert(s.id, s);
            return;
        }
        if s.phase != Phase::Relay && s.client.flush().is_err() {
            return;
        }
        match s.phase {
            Phase::Frame => {
                let Ok(header) = s.fill(2) else { return };
                if header {
                    let len = u16::from_be_bytes([s.input[0], s.input[1]]) as usize;
                    match s.fill(len + 2) {
                        Ok(true) => {
                            let input = mem::take(&mut s.input);
                            let (id, peer) = (s.id, s.peer);
                            s.phase = Phase::Waiting;
                            s.deadline = Instant::now()
                                + Duration::from_millis(self.cfg.timeout_ms)
                                + FRAME_TIMEOUT;
                            self.store(s);
                            self.facade_query(Destination::Tcp(id), peer, &input[2..]);
                            return;
                        }
                        Err(_) => return,
                        _ => {}
                    }
                }
            }
            Phase::Hello | Phase::Request => match s.handshake() {
                Err(_) => return,
                Ok(false) => {}
                Ok(true) => {
                    if !s.valid() {
                        return;
                    }
                    s.deadline = Instant::now() + self.connect;
                    if let Some(ips) = self.hosts.lookup(&s.host) {
                        s.targets = ips.into();
                        s.dial(4)
                    } else {
                        let host = s.host.clone();
                        let id = s.id;
                        s.phase = Phase::Lookup;
                        self.store(s);
                        self.submit(&host, Waiter::Socks(id));
                        return;
                    }
                }
            },
            Phase::Connecting if key == s.id + 1 => {
                let stream = &s.remote.as_ref().unwrap().stream;
                match stream.take_error() {
                    Ok(None) => {
                        if !s.valid() {
                            return;
                        }
                        let _ = stream.set_nodelay(true);
                        s.reply(0);
                        s.phase = Phase::Relay;
                        s.deadline = Instant::now() + self.idle;
                    }
                    Ok(Some(err)) | Err(err) => s.dial(error_code(&err)),
                }
            }
            Phase::Relay => {
                let remote = s.remote.as_mut().unwrap();
                let (Ok(a), Ok(b)) = (s.client.pump(remote), remote.pump(&mut s.client)) else {
                    return;
                };
                if s.client.fin_sent && remote.fin_sent {
                    return;
                }
                if a || b {
                    s.deadline = Instant::now() + self.idle;
                }
            }
            Phase::Closing if s.client.output.is_empty() => return,
            _ => {}
        }
        self.store(s)
    }
    fn facade_query(&mut self, dest: Destination, peer: IpAddr, packet: &[u8]) {
        match self.cfg.question(packet, peer, &self.tun) {
            Ok((host, end)) => self.submit(&host, Waiter::Facade(dest, packet[..end].to_vec())),
            Err(reply) => self.respond(dest, reply),
        }
    }
    fn respond(&mut self, dest: Destination, reply: Vec<u8>) {
        match dest {
            Destination::Udp(addr) => {
                if let Some((udp, _)) = &self.facade {
                    let _ = udp.send_to(&reply, addr);
                }
            }
            Destination::Tcp(id) => {
                if let Some(mut s) = self.sessions.remove(&id) {
                    let Ok(len) = u16::try_from(reply.len()) else {
                        return;
                    };
                    s.client.output.extend(len.to_be_bytes());
                    s.client.output.extend(reply);
                    s.close_after_write();
                    self.store(s);
                }
            }
        }
    }
    fn submit(&mut self, host: &str, waiter: Waiter) {
        if let Some(result) = self.dns.submit(host, waiter) {
            self.complete(result)
        }
    }
    fn complete(&mut self, result: Completion<Waiter>) {
        for waiter in result.waiters {
            if self.generation != TUNNEL_GENERATION.load(Ordering::Acquire) {
                return;
            }
            match waiter {
                Waiter::Facade(dest, packet) => {
                    self.respond(dest, self.cfg.reply(&packet, &result.answer))
                }
                Waiter::Socks(id) => {
                    // A timed-out lookup may still be flushing its SOCKS failure reply.
                    if !self
                        .sessions
                        .get(&id)
                        .is_some_and(|s| s.phase == Phase::Lookup && s.valid())
                    {
                        continue;
                    }
                    let mut s = self.sessions.remove(&id).unwrap();
                    s.targets = usable(&result.answer.1);
                    if !s.targets.is_empty() {
                        s.dial(4)
                    } else if !result.overloaded
                        && self.fallback.matches(&s.host)
                        && self
                            .dot
                            .tx
                            .try_send(Job {
                                id,
                                generation: s.generation,
                                host: s.host.clone(),
                                deadline: s.deadline,
                            })
                            .is_ok()
                    {
                        s.phase = Phase::Dot;
                    } else {
                        s.reply(4)
                    }
                    self.store(s)
                }
            }
        }
    }
    fn dot_done(&mut self, done: DotResult) {
        if done.generation != self.generation
            || done.generation != TUNNEL_GENERATION.load(Ordering::Acquire)
        {
            return;
        }
        if !self
            .sessions
            .get(&done.id)
            .is_some_and(|s| s.phase == Phase::Dot && s.valid())
        {
            return;
        }
        let mut s = self.sessions.remove(&done.id).unwrap();
        s.targets = usable(&done.addresses);
        s.dial(4);
        self.store(s)
    }
}
fn usable(ips: &[Ipv4Addr]) -> VecDeque<IpAddr> {
    ips.iter()
        .filter(|ip| !ip.is_unspecified() && !ip.is_multicast() && !ip.is_broadcast())
        .copied()
        .map(IpAddr::V4)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    const LOCAL: (Ipv4Addr, u16) = (Ipv4Addr::LOCALHOST, 0);
    const LIMIT: Duration = Duration::from_secs(3);
    fn connect(addr: SocketAddr) -> TcpStream {
        let s = TcpStream::connect_timeout(&addr, LIMIT).unwrap();
        s.set_read_timeout(Some(LIMIT)).unwrap();
        s.set_write_timeout(Some(LIMIT)).unwrap();
        s
    }
    fn listen(cfg: &Config) -> Reactor {
        let mut r = Reactor::start(cfg).unwrap();
        r.listen(Some(TcpListener::bind(LOCAL).unwrap())).unwrap();
        r
    }
    fn request(proxy: SocketAddr, host: &str, port: u16) -> TcpStream {
        let mut s = connect(proxy);
        s.write_all(&[5, 1]).unwrap();
        s.write_all(&[0]).unwrap();
        let mut hello = [0; 2];
        s.read_exact(&mut hello).unwrap();
        assert_eq!(hello, [5, 0]);
        let mut req = vec![5, 1, 0, 3, host.len() as u8];
        req.extend_from_slice(host.as_bytes());
        req.extend(port.to_be_bytes());
        s.write_all(&req).unwrap();
        s
    }
    fn success(s: &mut TcpStream) {
        let mut reply = [0; 10];
        s.read_exact(&mut reply).unwrap();
        assert_eq!(reply[..2], [5, 0]);
    }
    fn closed(s: &mut TcpStream) {
        match s.read(&mut [0]) {
            Ok(0) => {}
            Err(e) if e.kind() == io::ErrorKind::ConnectionReset => {}
            n => panic!("expected close, got {n:?}"),
        }
    }
    #[test]
    fn gate_rechecked_mid_handshake_and_stale_dot_cannot_dial() {
        let _guard = GLOBAL_TEST.lock().unwrap();
        let cfg = test_config();
        let (_tx, rx) = mpsc::channel();
        let mut engine = Engine::new(&cfg, rx, Arc::new(Wake::new().unwrap())).unwrap();
        let listener = TcpListener::bind(LOCAL).unwrap();
        listener.set_nonblocking(true).unwrap();
        let proxy = listener.local_addr().unwrap();
        engine.listener = Some(listener);
        SOCKS_GATE_OPEN.store(true, Ordering::SeqCst);
        let mut c = connect(proxy);
        engine.accept(true);
        let id = engine.next;
        // Exercise the non-loopback policy without requiring a second network interface.
        engine.sessions.get_mut(&id).unwrap().peer = "192.0.2.1".parse().unwrap();
        c.write_all(&[5, 1, 0]).unwrap();
        engine.ready(id);
        engine.ready(id);
        let mut hello = [0; 2];
        c.read_exact(&mut hello).unwrap();
        assert_eq!(hello, [5, 0]);
        SOCKS_GATE_OPEN.store(false, Ordering::SeqCst);
        c.write_all(&[5, 1, 0, 1, 127, 0, 0, 1, 0, 80]).unwrap();
        engine.ready(id);
        assert!(!engine.sessions.contains_key(&id));
        closed(&mut c);
        let mut pending = connect(proxy);
        engine.accept(true);
        let id = engine.next;
        engine.sessions.get_mut(&id).unwrap().phase = Phase::Dot;
        let generation = TUNNEL_GENERATION.fetch_add(1, Ordering::AcqRel);
        engine.dot_done(DotResult {
            id,
            generation,
            addresses: vec![Ipv4Addr::LOCALHOST],
        });
        assert!(engine.sessions[&id].remote.is_none());
        engine.sync_generation().unwrap();
        closed(&mut pending);
    }
    #[test]
    fn epoll_socks_half_close_and_generation_fence() {
        let _guard = GLOBAL_TEST.lock().unwrap();
        let cfg = test_config();
        let r = listen(&cfg);
        let proxy = r.socks.unwrap();
        let server = TcpListener::bind(LOCAL).unwrap();
        let port = server.local_addr().unwrap().port();
        SOCKS_GATE_OPEN.store(false, Ordering::SeqCst);
        let generation = TUNNEL_GENERATION.load(Ordering::Acquire);
        assert!(!permitted(false, generation));
        assert!(permitted(true, generation));
        let mut client = request(proxy, "127.0.0.1", port);
        success(&mut client);
        let (mut remote, _) = server.accept().unwrap();
        remote.set_read_timeout(Some(LIMIT)).unwrap();
        let payload = vec![42; RING * 5 + 7];
        client.write_all(&payload).unwrap();
        client.shutdown(Shutdown::Write).unwrap();
        let mut received = Vec::new();
        remote.read_to_end(&mut received).unwrap();
        assert_eq!(received, payload);
        remote.write_all(b"after fin").unwrap();
        remote.shutdown(Shutdown::Write).unwrap();
        let mut back = String::new();
        client.read_to_string(&mut back).unwrap();
        assert_eq!(back, "after fin");
        let mut stale = request(proxy, "127.0.0.1", port);
        success(&mut stale);
        let mut pending = connect(proxy);
        pending.write_all(&[5, 1, 0]).unwrap();
        pending.read_exact(&mut [0; 2]).unwrap();
        TUNNEL_GENERATION.fetch_add(1, Ordering::AcqRel);
        r.notify();
        assert!(!permitted(true, generation));
        closed(&mut stale);
        closed(&mut pending);
    }
    #[test]
    fn shared_tunnel_first_then_allowlisted_dot_only_on_nodata() {
        let _guard = GLOBAL_TEST.lock().unwrap();
        let mut cfg = test_config();
        let upstream = UdpSocket::bind(LOCAL).unwrap();
        upstream.set_read_timeout(Some(LIMIT)).unwrap();
        let dot = TcpListener::bind(LOCAL).unwrap();
        dot.set_nonblocking(true).unwrap();
        cfg.socks_fallback_dns = dot.local_addr().unwrap().to_string();
        cfg.socks_fallback_tls_name = "dns.example.test".into();
        cfg.socks_fallback_domains = "example.test".into();
        cfg.dns_facade.upstream_port = upstream.local_addr().unwrap().port();
        cfg.dns_facade.port = TcpListener::bind(LOCAL)
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let r = listen(&cfg);
        let proxy = r.socks.unwrap();
        let facade = r.facade.unwrap();
        let server = TcpListener::bind(LOCAL).unwrap();
        let port = server.local_addr().unwrap().port();
        let mut client = request(proxy, "App.Example.Test", port);
        let mut buf = [0; 512];
        let (n, peer) = upstream.recv_from(&mut buf).unwrap();
        assert_eq!(dns_question(&buf[..n]).unwrap().0, "app.example.test");
        assert!(dot.accept().is_err());
        upstream
            .send_to(
                &dns_response(&buf[..n], n, 0, &[Ipv4Addr::LOCALHOST], 10),
                peer,
            )
            .unwrap();
        success(&mut client);
        assert!(dot.accept().is_err());
        // The cached public/loopback answer is valid for SOCKS, not for facade.
        assert_eq!(
            query_dns_udp("app.example.test", facade, LIMIT).unwrap(),
            (0, vec![], 0)
        );
        let mut denied = request(proxy, "other.test", port);
        let (n, peer) = upstream.recv_from(&mut buf).unwrap();
        upstream
            .send_to(&dns_response(&buf[..n], n, 0, &[], 0), peer)
            .unwrap();
        let mut error = [0; 10];
        denied.read_exact(&mut error).unwrap();
        assert_eq!(error[1], 4);
        assert!(dot.accept().is_err());
        let mut fallback = request(proxy, "nodata.example.test", port);
        let (n, peer) = upstream.recv_from(&mut buf).unwrap();
        assert!(dot.accept().is_err());
        upstream
            .send_to(&dns_response(&buf[..n], n, 0, &[], 0), peer)
            .unwrap();
        let mut fds = [PollFd::new(dot.as_raw_fd(), IN)];
        poll_wait(&mut fds, Some(Instant::now() + LIMIT)).unwrap();
        let (hold, _) = dot.accept().unwrap();
        let mut old = request(proxy, "old.example.test", port);
        let (n, peer) = upstream.recv_from(&mut buf).unwrap();
        TUNNEL_GENERATION.fetch_add(1, Ordering::AcqRel);
        r.notify();
        closed(&mut old);
        closed(&mut client);
        drop(hold);
        // Static musl may fail dlopen before the generation changes, but never connect a stale target.
        if fallback.read_exact(&mut error).is_ok() {
            assert_ne!(error[1], 0)
        }
        upstream
            .send_to(
                &dns_response(&buf[..n], n, 0, &[Ipv4Addr::LOCALHOST], 5),
                peer,
            )
            .unwrap();
        let mut fresh = request(proxy, "app.example.test", port);
        let (n, new_peer) = upstream.recv_from(&mut buf).unwrap();
        assert_ne!(new_peer, peer);
        upstream
            .send_to(
                &dns_response(&buf[..n], n, 0, &[Ipv4Addr::LOCALHOST], 5),
                new_peer,
            )
            .unwrap();
        success(&mut fresh);
        assert_eq!(
            query_dns_udp("notexample.test", facade, LIMIT).unwrap().0,
            5
        );
    }
    #[test]
    fn facade_udp_and_tcp_stay_available_while_idle() {
        let _guard = GLOBAL_TEST.lock().unwrap();
        let mut cfg = test_config();
        cfg.vpn_tun = "no-such-device".into();
        cfg.dns_facade.port = TcpListener::bind(LOCAL)
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let r = Reactor::start(&cfg).unwrap();
        let addr = r.facade.unwrap();
        assert_eq!(
            query_dns_udp("example.test", addr, LIMIT).unwrap(),
            (0, vec![], 0)
        );
        let mut client = connect(addr);
        let q = build_dns_a_query("example.test", 7).unwrap();
        client.write_all(&(q.len() as u16).to_be_bytes()).unwrap();
        client.write_all(&q).unwrap();
        let mut len = [0; 2];
        client.read_exact(&mut len).unwrap();
        let mut reply = vec![0; u16::from_be_bytes(len) as usize];
        client.read_exact(&mut reply).unwrap();
        assert_eq!(
            parse_dns_reply(&reply, 7, "example.test").unwrap(),
            (0, vec![], 0)
        );
    }
}
