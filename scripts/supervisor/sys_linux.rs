use super::*;
use std::os::fd::{FromRawFd, IntoRawFd};

pub(super) const IN: u32 = 1;
pub(super) const OUT: u32 = 4;
const CLOEXEC: i32 = 0x80000;
const NONBLOCK: i32 = 0x800;

#[cfg_attr(target_arch = "x86_64", repr(C, packed))]
#[cfg_attr(not(target_arch = "x86_64"), repr(C))]
#[derive(Clone, Copy, Default)]
pub(super) struct Event {
    pub events: u32,
    pub token: u64,
}
#[repr(C)]
pub(super) struct PollFd {
    fd: i32,
    events: i16,
    pub revents: i16,
}
impl PollFd {
    pub fn new(fd: i32, events: u32) -> Self {
        Self {
            fd,
            events: events as i16,
            revents: 0,
        }
    }
}
extern "C" {
    fn eventfd(initial: u32, flags: i32) -> i32;
    fn write(fd: i32, buf: *const c_void, count: usize) -> isize;
    fn poll(fds: *mut PollFd, count: usize, timeout: i32) -> i32;
    fn epoll_create1(flags: i32) -> i32;
    fn epoll_ctl(ep: i32, op: i32, fd: i32, event: *mut Event) -> i32;
    fn epoll_wait(ep: i32, events: *mut Event, n: i32, timeout: i32) -> i32;
    fn socket(domain: i32, kind: i32, protocol: i32) -> i32;
    fn connect(fd: i32, addr: *const c_void, len: u32) -> i32;
    fn getrandom(buf: *mut c_void, len: usize, flags: u32) -> isize;
}
fn checked(rc: i32) -> io::Result<i32> {
    if rc < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(rc)
    }
}
pub(super) fn random_u16() -> io::Result<u16> {
    let mut bytes = [0u8; 2];
    if unsafe { getrandom(bytes.as_mut_ptr().cast(), 2, 1) } != 2 {
        return Err(io::Error::last_os_error());
    }
    Ok(u16::from_ne_bytes(bytes))
}

pub(super) struct Wake(File);
impl Wake {
    pub fn new() -> io::Result<Self> {
        Ok(Self(unsafe {
            File::from_raw_fd(checked(eventfd(0, NONBLOCK | CLOEXEC))?)
        }))
    }
    pub fn fd(&self) -> i32 {
        self.0.as_raw_fd()
    }
    pub fn notify(&self) {
        signal_fd(self.fd())
    }
    pub fn drain(&self) {
        let _ = (&self.0).read(&mut [0; 8]);
    }
    // Never drain the termination event. Level readiness wakes all waiters, even
    // if SIGTERM arrived between the atomic check and entry to poll/epoll_wait.
    pub fn install_shutdown(self) {
        WAKE_EVENTFD.store(self.0.into_raw_fd(), Ordering::SeqCst);
    }
}
pub(super) static WAKE_EVENTFD: AtomicI32 = AtomicI32::new(-1);
fn signal_fd(fd: i32) {
    if fd >= 0 {
        unsafe {
            write(fd, (&1u64 as *const u64).cast(), 8);
        }
    }
}
pub(super) extern "C" fn handle_signal(_: c_int) {
    TERMINATE.store(true, Ordering::SeqCst);
    SOCKS_GATE_OPEN.store(false, Ordering::SeqCst);
    signal_fd(WAKE_EVENTFD.load(Ordering::SeqCst));
}
fn milliseconds(deadline: Option<Instant>) -> i32 {
    deadline.map_or(-1, |d| {
        let dt = d.saturating_duration_since(Instant::now());
        (dt.as_millis() + u128::from(dt.subsec_nanos() % 1_000_000 != 0)).min(i32::MAX as u128)
            as i32
    })
}
pub(super) fn poll_wait(fds: &mut [PollFd], deadline: Option<Instant>) -> io::Result<()> {
    checked(unsafe { poll(fds.as_mut_ptr(), fds.len(), milliseconds(deadline)) }).map(|_| ())
}
pub(super) fn lifecycle_delay(delay: Duration) {
    let end = Instant::now() + delay;
    while !TERMINATE.load(Ordering::SeqCst) && Instant::now() < end {
        let mut fds = [PollFd::new(WAKE_EVENTFD.load(Ordering::SeqCst), IN)];
        if poll_wait(&mut fds, Some(end)).is_ok() {
            break;
        }
    }
}

pub(super) struct Epoll(File);
impl Epoll {
    pub fn new() -> io::Result<Self> {
        Ok(Self(unsafe {
            File::from_raw_fd(checked(epoll_create1(CLOEXEC))?)
        }))
    }
    pub fn interest(&self, fd: i32, token: u64, previous: u32, events: u32) -> io::Result<()> {
        if events == previous {
            return Ok(());
        }
        let op = if previous == 0 {
            1
        } else if events == 0 {
            2
        } else {
            3
        };
        checked(unsafe { epoll_ctl(self.0.as_raw_fd(), op, fd, &mut Event { events, token }) })
            .map(|_| ())
    }
    pub fn wait(&self, events: &mut [Event], deadline: Option<Instant>) -> io::Result<usize> {
        checked(unsafe {
            epoll_wait(
                self.0.as_raw_fd(),
                events.as_mut_ptr(),
                events.len() as i32,
                milliseconds(deadline),
            )
        })
        .map(|n| n as usize)
    }
}

pub(super) fn start_connect(addr: SocketAddr) -> io::Result<TcpStream> {
    // Linux sockaddr_in and sockaddr_in6: native family, network port and address.
    let (family, len) = if addr.is_ipv4() { (2, 16) } else { (10, 28) };
    let mut raw = [0u8; 28];
    raw[..2].copy_from_slice(&(family as u16).to_ne_bytes());
    raw[2..4].copy_from_slice(&addr.port().to_be_bytes());
    match addr.ip() {
        IpAddr::V4(ip) => raw[4..8].copy_from_slice(&ip.octets()),
        IpAddr::V6(ip) => raw[8..24].copy_from_slice(&ip.octets()),
    }
    let fd = checked(unsafe { socket(family, 1 | NONBLOCK | CLOEXEC, 0) })?;
    let stream = unsafe { TcpStream::from_raw_fd(fd) };
    if unsafe { connect(fd, raw.as_ptr().cast(), len) } != 0 {
        let err = io::Error::last_os_error();
        if err.raw_os_error() != Some(115) {
            return Err(err);
        } // EINPROGRESS
    }
    Ok(stream)
}

pub(super) const RTLD_NOW: c_int = 2;
pub(super) const RTLD_GLOBAL: c_int = 0x100;
pub(super) const SIGTERM: c_int = 15;
pub(super) const SIGINT: c_int = 2;
pub(super) const SIGKILL: c_int = 9;
pub(super) const WNOHANG: c_int = 1;
#[link(name = "dl")]
extern "C" {
    pub(super) fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    pub(super) fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    pub(super) fn dlerror() -> *const c_char;
    pub(super) fn dlclose(handle: *mut c_void) -> c_int;
}

extern "C" {
    pub(super) fn setsid() -> c_int;
    pub(super) fn kill(pid: c_int, sig: c_int) -> c_int;
    pub(super) fn waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int;
    pub(super) fn signal(signum: c_int, handler: extern "C" fn(c_int)) -> usize;
}

pub(super) fn configure_runtime_from_env(cfg: &Config) {
    let _ = fs::create_dir_all(env_value("ATRUST_STATE_DIR", DEFAULT_STATE_DIR));
    let _ = fs::create_dir_all("/run");
    env::set_var("ATRUST_HELPER_ENV_FILE", &cfg.helper_env_file);
    env::set_var("ATRUST_CONNECTED_SIGNAL_FILE", &cfg.connected_signal_file);
    env::set_var("ATRUST_SOCKS_GATE_STATE_FILE", &cfg.socks_gate_state_file);
    env::set_var("VPN_TUN", &cfg.vpn_tun);
    env::set_var("SANGFOR_ROOT", "/usr/share/sangfor");
    env::set_var("VPN_ROOT", &cfg.vpn_root);
    env::set_var("VPN_RESOURCES", format!("{}/resources", cfg.vpn_root));
    env::set_var("VPN_BIN", &cfg.vpn_bin);
    env::set_var("VPN_CONF", format!("{}/resources/conf", cfg.vpn_root));
    let current_ld = env::var("LD_LIBRARY_PATH").unwrap_or_default();
    let mut library_path = cfg.library_path();
    if !current_ld.is_empty() && current_ld != library_path {
        library_path.push(':');
        library_path.push_str(&current_ld);
    }
    env::set_var("LD_LIBRARY_PATH", library_path);

    configure_resolver_from_env(cfg);
    configure_hosts_from_env();
    let detect = "/usr/local/bin/detect-iptables.sh";
    if env_flag_enabled("ATRUST_AUTO_DETECT_IPTABLES", false) && Path::new(detect).exists() {
        if !command_ok(detect, &[]) {
            eprintln!("iptables auto-detection failed");
        }
    }
    configure_vpn_iptables_for_tun(&cfg.vpn_tun);
    ensure_socks_fallback_dns_allow(&cfg.socks_dns_fallback());
}

pub(super) fn clear_dns_redirect() {
    if let Some(rules) = command_output("iptables", &["-t", "nat", "-S", "OUTPUT"]) {
        for line in rules
            .lines()
            .filter(|l| l.starts_with("-A OUTPUT ") && l.ends_with(" -j ATRUST_DNS_FACADE"))
        {
            let mut args = vec!["-t", "nat", "-D"];
            args.extend(line.split_whitespace().skip(1));
            command_ok("iptables", &args);
        }
    }
    command_ok("iptables", &["-t", "nat", "-F", "ATRUST_DNS_FACADE"]);
}

pub(super) fn install_dns_redirect(ip: Ipv4Addr, port: u16) {
    const CHAIN: &str = "ATRUST_DNS_FACADE";
    command_ok("iptables", &["-t", "nat", "-N", CHAIN]);
    for protocol in ["udp", "tcp"] {
        if !command_ok(
            "iptables",
            &[
                "-t",
                "nat",
                "-A",
                CHAIN,
                "-p",
                protocol,
                "--dport",
                "53",
                "-j",
                "DNAT",
                "--to-destination",
                &format!("{}:{}", ip, port),
            ],
        ) {
            eprintln!("cannot install DNS facade DNAT for {}", protocol);
            clear_dns_redirect();
            return;
        }
    }
    if !command_ok(
        "iptables",
        &[
            "-t",
            "nat",
            "-I",
            "OUTPUT",
            "1",
            "-d",
            &format!("{}/32", ip),
            "-j",
            CHAIN,
        ],
    ) {
        eprintln!("cannot install DNS facade OUTPUT jump");
    }
}

pub(super) fn configure_resolver_from_env(cfg: &Config) {
    let content = format!(
        "nameserver {}\nnameserver {}\noptions ndots:1 timeout:1 attempts:1\n",
        cfg.primary_dns, cfg.secondary_dns
    );
    let _ = fs::write("/etc/resolv.conf", content);
}

pub(super) fn configure_hosts_from_env() {
    replace_hosts_block(
        "# atrust-lite-static-hosts begin",
        "# atrust-lite-static-hosts end",
        &env_value("ATRUST_STATIC_HOSTS", ""),
    );
    replace_hosts_block(
        "# atrust-lite-bootstrap begin",
        "# atrust-lite-bootstrap end",
        &env_value("ATRUST_BOOTSTRAP_HOSTS", ""),
    );
}

pub(super) fn configure_vpn_iptables_for_tun(vpn_tun: &str) {
    command_ok("iptables", &["-t", "nat", "-N", "SANGFOR_OUTPUT"]);
    ensure_command_rule(
        "iptables",
        &[
            "-t",
            "nat",
            "-C",
            "POSTROUTING",
            "-o",
            vpn_tun,
            "-j",
            "MASQUERADE",
        ],
        &[
            "-t",
            "nat",
            "-A",
            "POSTROUTING",
            "-o",
            vpn_tun,
            "-j",
            "MASQUERADE",
        ],
    );
    ensure_command_rule(
        "iptables",
        &["-t", "nat", "-C", "PREROUTING", "-j", "SANGFOR_OUTPUT"],
        &["-t", "nat", "-A", "PREROUTING", "-j", "SANGFOR_OUTPUT"],
    );
    ensure_command_rule(
        "iptables",
        &[
            "-C",
            "INPUT",
            "-m",
            "state",
            "--state",
            "ESTABLISHED,RELATED",
            "-j",
            "ACCEPT",
        ],
        &[
            "-A",
            "INPUT",
            "-m",
            "state",
            "--state",
            "ESTABLISHED,RELATED",
            "-j",
            "ACCEPT",
        ],
    );
    ensure_command_rule(
        "iptables",
        &["-C", "INPUT", "-i", vpn_tun, "-p", "tcp", "-j", "DROP"],
        &["-A", "INPUT", "-i", vpn_tun, "-p", "tcp", "-j", "DROP"],
    );
    configure_policy_route_for_tun(vpn_tun);
    dedupe_atrust_dns_rule();
}

pub(super) fn configure_policy_route_for_tun(vpn_tun: &str) {
    command_ok("ip", &["route", "flush", "table", "2"]);
    if let Some(routes) = command_output("ip", &["route", "show"]) {
        for line in routes.lines() {
            let mut args: Vec<&str> = vec!["route", "add"];
            args.extend(line.split_whitespace());
            args.extend(["table", "2"]);
            command_ok("ip", &args);
        }
    }
    if !ip_rule_exists(&format!("iif {} lookup 2", vpn_tun)) {
        command_ok("ip", &["rule", "add", "iif", vpn_tun, "table", "2"]);
    }
    command_ok(
        "ip",
        &["rule", "del", "iif", "lo", "sport", "4440", "table", "2"],
    );
    command_ok(
        "ip",
        &["rule", "add", "iif", "lo", "sport", "4440", "table", "2"],
    );
}

pub(super) fn ip_rule_exists(needle: &str) -> bool {
    command_output("ip", &["rule", "show"])
        .map(|rules| rules.lines().any(|line| line.contains(needle)))
        .unwrap_or(false)
}

pub(super) fn dedupe_atrust_dns_rule() {
    let save = match command_output("iptables-save", &[]) {
        Some(save) => save,
        None => return,
    };
    if !save.contains(":ATRUST_BLOCK_DNS") {
        return;
    }
    while command_ok("iptables", &["-D", "OUTPUT", "-j", "ATRUST_BLOCK_DNS"]) {}
    command_ok("iptables", &["-I", "OUTPUT", "1", "-j", "ATRUST_BLOCK_DNS"]);
}

pub(super) fn ensure_socks_fallback_dns_allow(fallback: &SocksDnsFallback) {
    let Some((ip, port)) = fallback.ipv4_endpoint() else {
        return;
    };
    let dst = format!("{}/32", ip);
    let port_str = port.to_string();
    let rule = [
        "-d",
        dst.as_str(),
        "-p",
        "tcp",
        "-m",
        "tcp",
        "--dport",
        port_str.as_str(),
        "-j",
        "ACCEPT",
    ];
    let mut del = vec!["-D", "OUTPUT"];
    del.extend_from_slice(&rule);
    while command_ok("iptables", &del) {}
    let mut ins = vec!["-I", "OUTPUT", "1"];
    ins.extend_from_slice(&rule);
    command_ok("iptables", &ins);
}

pub(super) fn dl_error() -> String {
    let ptr = unsafe { dlerror() };
    if ptr.is_null() {
        return "unknown dlerror".to_string();
    }
    unsafe { std::ffi::CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

pub(super) fn load_symbol<T: Copy>(handle: *mut c_void, name: &str) -> Result<T, String> {
    let c_name = CString::new(name).map_err(|_| format!("invalid symbol name {}", name))?;
    let symbol = unsafe { dlsym(handle, c_name.as_ptr()) };
    if symbol.is_null() {
        return Err(format!("missing dynamic symbol {}: {}", name, dl_error()));
    }
    Ok(unsafe { mem::transmute_copy(&symbol) })
}

pub(super) fn contains_process(needle: &str) -> bool {
    process_ids_matching(needle, false).next().is_some()
}

pub(super) fn kill_matching_processes(needle: &str) {
    let pids: Vec<i32> = process_ids_matching(needle, true).collect();
    for pid in pids {
        unsafe {
            kill(pid, SIGTERM);
        }
    }
}

pub(super) fn process_ids_matching(
    needle: &str,
    skip_self: bool,
) -> impl Iterator<Item = i32> + '_ {
    let self_pid = std::process::id() as i32;
    let entries = fs::read_dir("/proc").into_iter().flatten();
    entries.filter_map(move |entry| {
        let entry = entry.ok()?;
        let pid: i32 = entry.file_name().to_string_lossy().parse().ok()?;
        if pid <= 1 || (skip_self && pid == self_pid) {
            return None;
        }
        let mut cmdline = fs::read(format!("/proc/{}/cmdline", pid)).ok()?;
        if cmdline.is_empty() {
            return None;
        }
        for byte in &mut cmdline {
            if *byte == 0 {
                *byte = b' ';
            }
        }
        let cmdline = String::from_utf8_lossy(&cmdline);
        let executable = cmdline.split_whitespace().next()?;
        let expected = needle.split_whitespace().next()?;
        if Path::new(executable).file_name() == Path::new(expected).file_name()
            && cmdline.contains(needle)
        {
            Some(pid)
        } else {
            None
        }
    })
}

pub(super) fn open_log(path: &str) -> Stdio {
    if let Some(parent) = Path::new(path).parent() {
        let _ = fs::create_dir_all(parent);
    }
    OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .map(Stdio::from)
        .unwrap_or_else(|_| Stdio::null())
}

pub(super) fn open_null() -> Stdio {
    File::open("/dev/null")
        .map(Stdio::from)
        .unwrap_or_else(|_| Stdio::null())
}

pub(super) fn child_ld_preload() -> String {
    if env::var("FAKE_HWADDR")
        .ok()
        .filter(|v| !v.is_empty())
        .is_some()
    {
        "/usr/local/lib/fake-hwaddr.so /usr/local/lib/fake-getlogin.so".to_string()
    } else {
        "/usr/local/lib/fake-getlogin.so".to_string()
    }
}

pub(super) fn replace_hosts_block(begin: &str, end: &str, content: &str) {
    let current = fs::read_to_string("/etc/hosts").unwrap_or_default();
    let mut output = Vec::new();
    let mut skip = false;
    for line in current.lines() {
        if line.contains(begin) {
            skip = true;
            continue;
        }
        if line.contains(end) {
            skip = false;
            continue;
        }
        if !skip {
            output.push(line.to_string());
        }
    }
    if !content.trim().is_empty() {
        output.push(begin.to_string());
        for item in content.replace(',', "\n").lines() {
            let item = item.trim();
            if !item.is_empty() {
                output.push(item.to_string());
            }
        }
        output.push(end.to_string());
    }
    let _ = fs::write("/etc/hosts", format!("{}\n", output.join("\n")));
}

pub(super) fn command_ok(program: &str, args: &[&str]) -> bool {
    Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

pub(super) fn command_output(program: &str, args: &[&str]) -> Option<String> {
    let output = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).into_owned())
}

pub(super) fn ensure_command_rule(program: &str, check: &[&str], add: &[&str]) {
    if !command_ok(program, check) {
        command_ok(program, add);
    }
}

pub(super) fn reap_children() {
    loop {
        let mut status = 0;
        let pid = unsafe { waitpid(-1, &mut status, WNOHANG) };
        if pid <= 0 {
            break;
        }
    }
}
