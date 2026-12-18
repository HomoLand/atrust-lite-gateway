use super::*;

pub(super) type RawAnswer = (u16, Vec<Ipv4Addr>, u32);
#[derive(Clone, Hash, PartialEq, Eq)]
struct Key(SocketAddr, String, u16);
struct Entry {
    answer: RawAnswer,
    received: Instant,
    used: u64,
}
#[derive(Default)]
struct Cache {
    entries: HashMap<Key, Entry>,
    clock: u64,
}
impl Cache {
    fn get(&mut self, key: &Key, now: Instant, cap: u32) -> Option<RawAnswer> {
        let entry = self.entries.get_mut(key)?;
        let age = now.saturating_duration_since(entry.received).as_secs();
        let ttl = entry.answer.2.min(cap);
        if age >= ttl as u64 {
            self.entries.remove(key);
            return None;
        }
        self.clock += 1;
        entry.used = self.clock;
        Some((entry.answer.0, entry.answer.1.clone(), ttl - age as u32))
    }
    fn insert(&mut self, key: Key, answer: &RawAnswer, now: Instant) {
        if answer.2 == 0 || !matches!(answer.0, 0 | 3) {
            return;
        }
        if self.entries.len() >= 1024 && !self.entries.contains_key(&key) {
            let oldest = self
                .entries
                .iter()
                .min_by_key(|(_, e)| e.used)
                .unwrap()
                .0
                .clone();
            self.entries.remove(&oldest);
        }
        self.clock += 1;
        self.entries.insert(
            key,
            Entry {
                answer: answer.clone(),
                received: now,
                used: self.clock,
            },
        );
    }
}
struct Flight<W> {
    id: u16,
    started: Instant,
    waiters: Vec<W>,
}
pub(super) struct Completion<W> {
    pub waiters: Vec<W>,
    pub answer: RawAnswer,
    pub overloaded: bool,
}
// Only tunnel UDP replies can reach finish()/Cache. DoT never enters this type.
pub(super) struct DnsEngine<W> {
    pub socket: UdpSocket,
    pub upstream: SocketAddr,
    flights: HashMap<Key, Flight<W>>,
    ids: HashMap<u16, Key>,
    cache: Cache,
    timeout: Duration,
    cap: usize,
    ttl: u32,
}
impl<W> DnsEngine<W> {
    pub fn new(cfg: &DnsFacadeConfig) -> io::Result<Self> {
        let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))?;
        socket.set_nonblocking(true)?;
        Ok(Self {
            socket,
            upstream: dns_endpoint(&cfg.upstream_host, cfg.upstream_port)?,
            flights: HashMap::new(),
            ids: HashMap::new(),
            cache: Cache::default(),
            timeout: Duration::from_millis(cfg.timeout_ms.max(1)),
            cap: cfg.max_workers,
            ttl: cfg.ttl,
        })
    }
    pub fn submit(&mut self, host: &str, waiter: W) -> Option<Completion<W>> {
        let key = Key(
            self.upstream,
            host.trim_end_matches('.').to_ascii_lowercase(),
            1,
        );
        let now = Instant::now();
        if let Some(answer) = self.cache.get(&key, now, self.ttl) {
            metrics::DNS_HITS.fetch_add(1, Ordering::Relaxed);
            return Some(Completion {
                waiters: vec![waiter],
                answer,
                overloaded: false,
            });
        }
        let busy = if let Some(f) = self.flights.get_mut(&key) {
            if f.waiters.len() < 64 {
                f.waiters.push(waiter);
                return None;
            }
            true
        } else {
            self.flights.len() >= self.cap
        };
        if busy {
            metrics::DNS_REJECTS.fetch_add(1, Ordering::Relaxed);
        } else if let Some(id) = self.send(&key) {
            self.ids.insert(id, key.clone());
            self.flights.insert(
                key,
                Flight {
                    id,
                    started: now,
                    waiters: vec![waiter],
                },
            );
            return None;
        }
        Some(Completion {
            waiters: vec![waiter],
            answer: (2, vec![], 0),
            overloaded: busy,
        })
    }
    fn send(&self, key: &Key) -> Option<u16> {
        let mut id = random_u16().ok()?;
        for _ in 0..=u16::MAX {
            if !self.ids.contains_key(&id) {
                let query = build_dns_a_query(&key.1, id).ok()?;
                self.socket.send_to(&query, key.0).ok()?;
                return Some(id);
            }
            id = id.wrapping_add(1);
        }
        None
    }
    fn finish(&mut self, key: Key, mut answer: RawAnswer) -> Completion<W> {
        let flight = self.flights.remove(&key).unwrap();
        self.ids.remove(&flight.id);
        metrics::DNS_TIME.observe(flight.started.elapsed());
        if self.ttl > 0 {
            self.cache.insert(key, &answer, Instant::now());
        }
        answer.2 = answer.2.min(self.ttl);
        Completion {
            waiters: flight.waiters,
            answer,
            overloaded: false,
        }
    }
    pub fn receive(&mut self, buf: &mut [u8]) -> Vec<Completion<W>> {
        let mut results = Vec::new();
        for _ in 0..64 {
            let Ok((len, peer)) = self.socket.recv_from(buf) else {
                break;
            };
            let Ok(id) = dns_u16(&buf[..len], 0) else {
                continue;
            };
            let Some(key) = self.ids.get(&id).cloned() else {
                continue;
            };
            if peer != key.0 {
                continue;
            }
            if let Ok(answer) = parse_dns_reply(&buf[..len], id, &key.1) {
                results.push(self.finish(key, answer));
            }
        }
        results
    }
    pub fn deadline(&self) -> Option<Instant> {
        self.flights
            .values()
            .map(|f| f.started + self.timeout)
            .min()
    }
    pub fn expire(&mut self, now: Instant) -> Vec<Completion<W>> {
        let keys: Vec<_> = self
            .flights
            .iter()
            .filter(|(_, f)| f.started + self.timeout <= now)
            .map(|(k, _)| k.clone())
            .collect();
        keys.into_iter()
            .map(|key| self.finish(key, (2, vec![], 0)))
            .collect()
    }
    pub fn cancel(self) -> impl Iterator<Item = W> {
        self.flights.into_values().flat_map(|f| f.waiters)
    }
}

impl DnsFacadeConfig {
    // Reject before touching any shared cache or in-flight key.
    pub fn question(
        &self,
        packet: &[u8],
        peer: IpAddr,
        tun: &str,
    ) -> Result<(String, usize), Vec<u8>> {
        if !self.allowed_clients.is_empty() && !self.allowed_clients.contains(&peer.to_string()) {
            return Err(dns_response(packet, 0, 5, &[], 0));
        }
        let (name, kind, class, end) = match dns_question(packet) {
            Ok(q) if packet[2] & 0xfa == 0 => q,
            _ => return Err(dns_response(packet, 0, 1, &[], 0)),
        };
        let host = name.to_ascii_lowercase();
        if class != 1
            || !self
                .domains
                .iter()
                .any(|d| host == *d || host.ends_with(&format!(".{d}")))
        {
            return Err(dns_response(packet, end, 5, &[], 0));
        }
        if kind != 1 || !Path::new("/sys/class/net").join(tun).exists() {
            return Err(dns_response(packet, end, 0, &[], 0));
        }
        Ok((host, end))
    }
    pub fn reply(&self, packet: &[u8], answer: &RawAnswer) -> Vec<u8> {
        dns_response(
            packet,
            packet.len(),
            answer.0,
            &self.filter(&answer.1),
            answer.2.min(self.ttl),
        )
    }
}

#[derive(Default)]
pub(super) struct Hosts {
    mtime: Option<SystemTime>,
    names: HashMap<String, Vec<IpAddr>>,
}
impl Hosts {
    pub fn lookup(&mut self, host: &str) -> Option<Vec<IpAddr>> {
        self.lookup_at(host, Path::new("/etc/hosts"))
    }
    fn lookup_at(&mut self, host: &str, path: &Path) -> Option<Vec<IpAddr>> {
        if let Ok(ip) = host.parse() {
            return Some(vec![ip]);
        }
        let stamp = fs::metadata(path).and_then(|m| m.modified()).ok();
        if self.mtime != stamp {
            self.names.clear();
            self.mtime = None;
            if let Ok(text) = fs::read_to_string(path) {
                for line in text.lines() {
                    let mut parts = line.split('#').next().unwrap().split_ascii_whitespace();
                    let Some(ip) = parts.next().and_then(|s| s.parse::<IpAddr>().ok()) else {
                        continue;
                    };
                    for name in parts {
                        self.names
                            .entry(name.trim_end_matches('.').to_ascii_lowercase())
                            .or_default()
                            .push(ip);
                    }
                }
                self.mtime = stamp;
            }
        }
        self.names
            .get(&host.trim_end_matches('.').to_ascii_lowercase())
            .cloned()
    }
}

#[derive(Clone)]
pub(super) struct SocksDnsFallback {
    pub(super) resolver: String,
    pub(super) tls_name: String,
    pub(super) domains: Vec<String>,
}

impl SocksDnsFallback {
    pub(super) fn matches(&self, host: &str) -> bool {
        if self.resolver.is_empty()
            || self.tls_name.is_empty()
            || self.domains.is_empty()
            || host.parse::<std::net::IpAddr>().is_ok()
        {
            return false;
        }
        let host = host.trim_end_matches('.').to_ascii_lowercase();
        self.domains
            .iter()
            .any(|domain| host == *domain || host.ends_with(&format!(".{}", domain)))
    }

    pub(super) fn ipv4_endpoint(&self) -> Option<(Ipv4Addr, u16)> {
        if self.resolver.is_empty() || self.tls_name.is_empty() || self.domains.is_empty() {
            return None;
        }
        match self.resolver.parse::<SocketAddr>().ok()? {
            SocketAddr::V4(addr) if addr.port() > 0 => Some((*addr.ip(), addr.port())),
            _ => None,
        }
    }
}

pub(super) fn build_dns_a_query(host: &str, id: u16) -> Result<Vec<u8>, String> {
    let host = host.trim_end_matches('.');
    if host.is_empty() || host.len() > 253 {
        return Err("DNS name is empty or too long".to_string());
    }
    let mut query = Vec::with_capacity(host.len() + 18);
    query.extend_from_slice(&id.to_be_bytes());
    query.extend_from_slice(&0x0100u16.to_be_bytes());
    query.extend_from_slice(&1u16.to_be_bytes());
    query.extend_from_slice(&0u16.to_be_bytes());
    query.extend_from_slice(&0u16.to_be_bytes());
    query.extend_from_slice(&0u16.to_be_bytes());
    for label in host.split('.') {
        if label.is_empty() || label.len() > 63 || !label.is_ascii() {
            return Err("DNS name contains an invalid label".to_string());
        }
        query.push(label.len() as u8);
        query.extend_from_slice(label.as_bytes());
    }
    query.push(0);
    query.extend_from_slice(&1u16.to_be_bytes());
    query.extend_from_slice(&1u16.to_be_bytes());
    Ok(query)
}

pub(super) fn dns_name(packet: &[u8], mut offset: usize) -> Result<(String, usize), String> {
    let mut name = String::new();
    let mut end = None;
    let mut limit = offset;
    for _ in 0..128 {
        let len = *packet.get(offset).ok_or("truncated DNS name")? as usize;
        if len == 0 {
            return Ok((name, end.unwrap_or(offset + 1)));
        }
        if len & 0xc0 == 0xc0 {
            let target = (dns_u16(packet, offset)? & 0x3fff) as usize;
            // A pointer must refer to an earlier name, never itself or the header.
            if target < 12 || target >= limit {
                return Err("invalid DNS compression pointer".into());
            }
            end.get_or_insert(offset + 2);
            limit = target;
            offset = target;
            continue;
        }
        if len > 63 {
            return Err("invalid DNS label type".into());
        }
        offset += 1;
        let label = packet
            .get(offset..offset + len)
            .ok_or("truncated DNS label")?;
        if !label.is_ascii() || label.contains(&b'.') || label.contains(&0) {
            return Err("invalid DNS label".into());
        }
        if !name.is_empty() {
            name.push('.');
        }
        name.push_str(std::str::from_utf8(label).map_err(|_| "invalid DNS name")?);
        if name.len() > 253 {
            return Err("oversized DNS name".into());
        }
        offset += len;
    }
    Err("too many DNS labels".into())
}

pub(super) fn dns_question(packet: &[u8]) -> Result<(String, u16, u16, usize), String> {
    if dns_u16(packet, 4)? != 1 {
        return Err("expected one DNS question".into());
    }
    let (name, pos) = dns_name(packet, 12)?;
    Ok((
        name,
        dns_u16(packet, pos)?,
        dns_u16(packet, pos + 2)?,
        pos + 4,
    ))
}

pub(super) fn dns_u16(packet: &[u8], offset: usize) -> Result<u16, String> {
    let bytes = packet
        .get(offset..offset + 2)
        .ok_or_else(|| "DNS field is truncated".to_string())?;
    Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
}

pub(super) fn parse_dns_reply(
    packet: &[u8],
    expected_id: u16,
    host: &str,
) -> Result<RawAnswer, String> {
    if packet.len() < 12 {
        return Err("DNS response is shorter than its header".to_string());
    }
    if dns_u16(packet, 0)? != expected_id {
        return Err("DNS response ID does not match the query".to_string());
    }
    let flags = dns_u16(packet, 2)?;
    if flags & 0xfa00 != 0x8000 {
        return Err("invalid or truncated DNS response".into());
    }
    let (name, qtype, class, mut offset) = dns_question(packet)?;
    if qtype != 1 || class != 1 || !name.eq_ignore_ascii_case(host.trim_end_matches('.')) {
        return Err("DNS response question mismatch".into());
    }
    let rcode = flags & 15;
    let answers = dns_u16(packet, 6)? as usize;
    let records = answers + dns_u16(packet, 8)? as usize + dns_u16(packet, 10)? as usize;
    let mut addresses = Vec::new();
    let mut ttl = u32::MAX;
    for index in 0..records {
        offset = dns_name(packet, offset)?.1;
        let record_type = dns_u16(packet, offset)?;
        let class = dns_u16(packet, offset + 2)?;
        let data_length = dns_u16(packet, offset + 8)? as usize;
        if index < answers {
            ttl = ttl.min(u32::from_be_bytes(
                packet[offset + 4..offset + 8].try_into().unwrap(),
            ));
        }
        offset = offset
            .checked_add(10)
            .ok_or_else(|| "DNS answer offset overflow".to_string())?;
        let data = packet
            .get(offset..offset + data_length)
            .ok_or_else(|| "DNS answer data is truncated".to_string())?;
        if record_type == 1 && class == 1 && index < answers && rcode == 0 {
            if data.len() != 4 {
                return Err("invalid DNS A record length".into());
            }
            addresses.push(Ipv4Addr::new(data[0], data[1], data[2], data[3]));
        }
        offset += data_length;
    }
    Ok((rcode, addresses, if answers == 0 { 0 } else { ttl }))
}

pub(super) fn parse_dns_a_response(
    packet: &[u8],
    expected_id: u16,
    host: &str,
) -> Result<Vec<Ipv4Addr>, String> {
    let (rcode, addresses, _) = parse_dns_reply(packet, expected_id, host)?;
    if rcode != 0 {
        return Err(format!("DNS response returned rcode {}", rcode));
    }
    if addresses.is_empty() {
        return Err("DNS response contains no IPv4 address".to_string());
    }
    Ok(addresses)
}

pub(super) fn query_ipv4_over_tls(
    resolver: &str,
    tls_name: &str,
    host: &str,
) -> Result<Vec<Ipv4Addr>, String> {
    let timeout = Duration::from_secs(8);

    let address = resolver
        .parse::<SocketAddr>()
        .map_err(|_| "invalid DoT endpoint")?;
    let stream =
        TcpStream::connect_timeout(&address, timeout).map_err(|_| "DoT connection failed")?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    let query_id = random_u16().map_err(|_| "DNS random ID unavailable")?;
    let query = build_dns_a_query(host, query_id)?;
    let mut framed_query = Vec::with_capacity(query.len() + 2);
    framed_query.extend_from_slice(&(query.len() as u16).to_be_bytes());
    framed_query.extend_from_slice(&query);
    let response = SharedTlsContext::get()?.exchange(
        &stream,
        tls_name,
        &framed_query,
        TlsResponseMode::DnsFrame,
    )?;
    parse_dns_a_response(&response, query_id, host)
}

pub(super) fn dns_endpoint(host: &str, port: u16) -> io::Result<SocketAddr> {
    host.parse::<Ipv4Addr>()
        .map(|ip| SocketAddr::from((ip, port)))
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "expected IPv4 DNS endpoint"))
}
pub(super) fn query_dns_udp(
    host: &str,
    upstream: SocketAddr,
    timeout: Duration,
) -> Result<RawAnswer, String> {
    let id = random_u16().map_err(|_| "DNS random ID unavailable")?;
    let query = build_dns_a_query(host, id)?;
    let exchange = || -> io::Result<Vec<u8>> {
        let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))?;
        socket.set_read_timeout(Some(timeout))?;
        socket.set_write_timeout(Some(timeout))?;
        socket.connect(upstream)?;
        socket.send(&query)?;
        let mut packet = vec![0; 65535];
        let len = socket.recv(&mut packet)?;
        packet.truncate(len);
        Ok(packet)
    };
    let packet = exchange().map_err(|err| format!("DNS query failed: {}", err))?;
    parse_dns_reply(&packet, id, host)
}

#[derive(Clone)]
pub(super) struct DnsFacadeConfig {
    pub(super) bind: String,
    pub(super) port: u16,
    pub(super) upstream_host: String,
    pub(super) upstream_port: u16,
    pub(super) domains: Vec<String>,
    pub(super) allowed_clients: Vec<String>,
    pub(super) allow_fake_ip: bool,
    pub(super) ttl: u32,
    pub(super) timeout_ms: u64,
    pub(super) max_workers: usize,
    pub(super) self_redirect: bool,
}

impl DnsFacadeConfig {
    pub(super) fn load() -> Self {
        let mut cfg = Self {
            bind: "0.0.0.0".into(),
            port: 0,
            upstream_host: "198.18.255.1".into(),
            upstream_port: 53,
            domains: Vec::new(),
            allowed_clients: Vec::new(),
            allow_fake_ip: false,
            ttl: 5,
            timeout_ms: 1000,
            max_workers: 64,
            self_redirect: false,
        };
        for (key, value) in env::vars_os() {
            if let Some(key) = key.to_str().filter(|s| s.starts_with("ATRUST_DNS_FACADE_")) {
                cfg.set(key, value.to_string_lossy().into_owned());
            }
        }
        cfg
    }

    pub(super) fn set(&mut self, key: &str, value: String) {
        let split = |ch: char| ch == ',' || ch.is_ascii_whitespace();
        match key {
            "ATRUST_DNS_FACADE_BIND" => self.bind = value,
            "ATRUST_DNS_FACADE_PORT" => self.port = value.parse().unwrap_or(0),
            "ATRUST_DNS_FACADE_UPSTREAM_HOST" => self.upstream_host = value,
            "ATRUST_DNS_FACADE_UPSTREAM_PORT" => self.upstream_port = value.parse().unwrap_or(53),
            "ATRUST_DNS_FACADE_DOMAINS" => {
                self.domains = value
                    .split(split)
                    .map(|s| s.trim_matches('.').to_ascii_lowercase())
                    .filter(|s| !s.is_empty())
                    .collect()
            }
            // Keep invalid entries nonempty: a typo must not turn into allow-all.
            "ATRUST_DNS_FACADE_ALLOWED_CLIENTS" => {
                self.allowed_clients = value
                    .split(split)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect()
            }
            "ATRUST_DNS_FACADE_ALLOW_FAKE_IP" => self.allow_fake_ip = flag_enabled(&value),
            "ATRUST_DNS_FACADE_TTL" => self.ttl = value.parse().unwrap_or(5),
            "ATRUST_DNS_FACADE_TIMEOUT_MS" => self.timeout_ms = value.parse().unwrap_or(1000),
            "ATRUST_DNS_FACADE_MAX_WORKERS" => self.max_workers = value.parse().unwrap_or(64),
            "ATRUST_DNS_FACADE_SELF_REDIRECT" => self.self_redirect = flag_enabled(&value),
            _ => {}
        }
    }

    pub(super) fn enabled(&self) -> bool {
        self.port > 0 && !self.domains.is_empty()
    }

    pub(super) fn redirect_ip(&self, primary: &str, upstream: SocketAddr) -> Option<Ipv4Addr> {
        let ip = primary.parse::<Ipv4Addr>().ok()?;
        (self.self_redirect && self.enabled() && upstream != SocketAddr::from((ip, 53)))
            .then_some(ip)
    }

    fn filter(&self, addresses: &[Ipv4Addr]) -> Vec<Ipv4Addr> {
        let mut result = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for &ip in addresses {
            let fake = matches!(ip.octets(), [198, 18 | 19, _, _]);
            if (ip.is_private() || (self.allow_fake_ip && fake)) && seen.insert(ip) {
                result.push(ip);
            }
        }
        result
    }
}

pub(super) fn dns_response(
    packet: &[u8],
    end: usize,
    rcode: u16,
    addresses: &[Ipv4Addr],
    ttl: u32,
) -> Vec<u8> {
    let mut reply = vec![0; 12];
    reply[..2].copy_from_slice(&dns_u16(packet, 0).unwrap_or(0).to_be_bytes());
    let flags = 0x8080 | (dns_u16(packet, 2).unwrap_or(0) & 0x0100) | rcode;
    reply[2..4].copy_from_slice(&flags.to_be_bytes());
    if end > 12 {
        reply[5] = 1;
        reply.extend_from_slice(&packet[12..end]);
    }
    reply[6..8].copy_from_slice(&(addresses.len() as u16).to_be_bytes());
    for ip in addresses {
        reply.extend_from_slice(&[0xc0, 12, 0, 1, 0, 1]);
        reply.extend_from_slice(&ttl.to_be_bytes());
        reply.extend_from_slice(&[0, 4]);
        reply.extend_from_slice(&ip.octets());
    }
    reply
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn literals_precede_hosts_and_deleted_aliases_do_not_survive() {
        let mut hosts = Hosts::default();
        let path = env::temp_dir().join(format!("atrust-hosts-{}", std::process::id()));
        fs::write(
            &path,
            "192.0.2.1 name alias 127.0.0.1 # comment\n::1 name\n",
        )
        .unwrap();
        assert_eq!(
            hosts.lookup_at("127.0.0.1", &path),
            Some(vec![IpAddr::V4(Ipv4Addr::LOCALHOST)])
        );
        assert!(hosts.mtime.is_none());
        assert_eq!(hosts.lookup_at("ALIAS.", &path).unwrap().len(), 1);
        assert_eq!(hosts.lookup_at("name", &path).unwrap().len(), 2);
        assert!(hosts.lookup_at("comment", &path).is_none());
        assert!(hosts.mtime.is_some());
        fs::remove_file(&path).unwrap();
        assert!(hosts.lookup_at("alias", &path).is_none());
    }
    #[test]
    fn wire_ttl_minimum_includes_zero_and_excludes_additional() {
        let q = build_dns_a_query("Example.test.", 22).unwrap();
        let mut packet = dns_response(&q, q.len(), 0, &[Ipv4Addr::LOCALHOST; 3], 70000);
        let second = q.len() + 16 + 6;
        packet[second..second + 4].copy_from_slice(&66000u32.to_be_bytes());
        packet[second + 16..second + 20].fill(0);
        let parse = |p: &[u8]| parse_dns_reply(p, 22, "example.test").unwrap().2;
        assert_eq!(parse(&packet), 0);
        packet[7] = 2;
        packet[11] = 1;
        assert_eq!(parse(&packet), 66000);
        packet[2] |= 2;
        assert!(parse_dns_reply(&packet, 22, "example.test").is_err());
    }
    #[test]
    fn cache_ttl_expiry_key_and_lru() {
        let mut cache = Cache::default();
        let start = Instant::now();
        let key = |i| {
            Key(
                SocketAddr::from((Ipv4Addr::LOCALHOST, 53)),
                format!("{i}.test"),
                1,
            )
        };
        let mut answer = (0, vec![Ipv4Addr::LOCALHOST], 0);
        cache.insert(key(0), &answer, start);
        assert!(cache.entries.is_empty());
        answer.2 = 30;
        for i in 0..1024 {
            cache.insert(key(i), &answer, start);
        }
        assert_eq!(
            cache
                .get(&key(0), start + Duration::from_secs(2), 5)
                .unwrap()
                .2,
            3
        );
        cache.insert(key(1024), &answer, start);
        assert_eq!(cache.entries.len(), 1024);
        assert!(cache.get(&key(1), start, 5).is_none());
        let mut other = key(0);
        other.2 = 28;
        assert!(cache.get(&other, start, 5).is_none());
        other.2 = 1;
        other.0.set_port(5353);
        assert!(cache.get(&other, start, 5).is_none());
        assert!(cache
            .get(&key(0), start + Duration::from_secs(5), 5)
            .is_none());
    }
    #[test]
    fn coalescing_caps_and_raw_cache_isolation() {
        let upstream = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let mut cfg = test_config().dns_facade;
        cfg.upstream_port = upstream.local_addr().unwrap().port();
        cfg.max_workers = 1;
        let mut dns = DnsEngine::new(&cfg).unwrap();
        for id in 0..64 {
            assert!(dns
                .submit(
                    if id == 0 {
                        "APP.EXAMPLE.TEST."
                    } else {
                        "app.example.test"
                    },
                    id
                )
                .is_none())
        }
        assert_eq!(dns.ids.len(), 1);
        for host in ["other.test", "app.example.test"] {
            let overflow = dns.submit(host, 65).unwrap();
            assert!(overflow.overloaded);
            assert_eq!(overflow.answer.0, 2);
        }
        let key = dns.ids.values().next().unwrap().clone();
        let ips = vec![
            Ipv4Addr::new(192, 0, 2, 1),
            Ipv4Addr::new(198, 18, 0, 1),
            Ipv4Addr::new(10, 0, 0, 1),
        ];
        let result = dns.finish(key, (0, ips.clone(), 60));
        assert_eq!(result.waiters.len(), 64);
        let q = build_dns_a_query("app.example.test", 12).unwrap();
        let wire = cfg.reply(&q, &result.answer);
        let (_, filtered, ttl) = parse_dns_reply(&wire, 12, "app.example.test").unwrap();
        assert_eq!(filtered, ips[2..]);
        assert_eq!(ttl, 5);
        cfg.allow_fake_ip = true;
        assert_eq!(cfg.filter(&ips), ips[1..]);
        assert_eq!(dns.submit("app.example.test", 66).unwrap().answer.1, ips);
        assert!(dns.submit("timeout.test", 0).is_none());
        assert_eq!(
            dns.expire(Instant::now() + Duration::from_secs(5))[0]
                .answer
                .0,
            2
        );
    }
    #[test]
    fn facade_restricts_clients_domains_classes_types_and_redirect() {
        let mut cfg = test_config().dns_facade;
        let peer = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let mut q = build_dns_a_query("app.example.test", 1).unwrap();
        let code = |q: &[u8], p| cfg.question(q, p, "lo").unwrap_err()[3] & 15;
        assert!(cfg.question(&q, peer, "lo").is_ok());
        assert_eq!(code(&q, IpAddr::V4(Ipv4Addr::UNSPECIFIED)), 5);
        assert_eq!(
            code(&build_dns_a_query("notexample.test", 1).unwrap(), peer),
            5
        );
        let n = q.len();
        q[n - 3] = 28;
        assert_eq!(code(&q, peer), 0);
        q[n - 1] = 3;
        assert_eq!(code(&q, peer), 5);
        assert_eq!(code(&[], peer), 1);
        q[12..14].copy_from_slice(&[0xc0, 12]);
        assert_eq!(code(&q, peer), 1);
        cfg.port = 5354;
        let mut addr = SocketAddr::new(peer, 53);
        cfg.self_redirect = true;
        assert!(cfg.redirect_ip("127.0.0.1", addr).is_none());
        addr.set_port(5353);
        assert!(cfg.redirect_ip("127.0.0.1", addr).is_some());
        cfg.self_redirect = false;
        assert!(cfg.redirect_ip("127.0.0.1", addr).is_none());
    }
    #[test]
    fn uncached_probe_preserves_rcode_and_rejects_tc() {
        let server = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let upstream = server.local_addr().unwrap();
        let timeout = Duration::from_secs(2);
        server.set_read_timeout(Some(timeout)).unwrap();
        let worker = thread::spawn(move || {
            let mut buf = [0; 512];
            for flags in [0x8180u16, 0x8183, 0x8182, 0x8380] {
                let (n, peer) = server.recv_from(&mut buf).unwrap();
                buf[2..4].copy_from_slice(&flags.to_be_bytes());
                server.send_to(&buf[..n], peer).unwrap();
            }
        });
        for rcode in [0, 3, 2] {
            assert_eq!(
                query_dns_udp("app.example.test", upstream, timeout).unwrap(),
                (rcode, vec![], 0)
            );
        }
        assert!(query_dns_udp("app.example.test", upstream, timeout).is_err());
        worker.join().unwrap();
    }
}
