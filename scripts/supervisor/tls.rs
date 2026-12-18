use super::*;

const DEFAULT_CA_BUNDLE: &str = "/etc/ssl/certs/ca-certificates.crt";
const SSL_VERIFY_PEER: c_int = 0x01;
const SSL_CTRL_SET_TLSEXT_HOSTNAME: c_int = 55;
type TlsClientMethod = unsafe extern "C" fn() -> *const c_void;
type SslCtxNew = unsafe extern "C" fn(*const c_void) -> *mut c_void;
type SslCtxFree = unsafe extern "C" fn(*mut c_void);
type SslCtxLoadVerifyLocations =
    unsafe extern "C" fn(*mut c_void, *const c_char, *const c_char) -> c_int;
type SslCtxSetVerify = unsafe extern "C" fn(*mut c_void, c_int, *mut c_void);
type SslNew = unsafe extern "C" fn(*mut c_void) -> *mut c_void;
type SslFree = unsafe extern "C" fn(*mut c_void);
type SslSetFd = unsafe extern "C" fn(*mut c_void, c_int) -> c_int;
type SslCtrl = unsafe extern "C" fn(*mut c_void, c_int, c_long, *mut c_void) -> c_long;
type SslSet1Host = unsafe extern "C" fn(*mut c_void, *const c_char) -> c_int;
type SslGet0Param = unsafe extern "C" fn(*mut c_void) -> *mut c_void;
type X509VerifyParamSet1IpAsc = unsafe extern "C" fn(*mut c_void, *const c_char) -> c_int;
type SslConnect = unsafe extern "C" fn(*mut c_void) -> c_int;
type SslWrite = unsafe extern "C" fn(*mut c_void, *const c_void, c_int) -> c_int;
type SslRead = unsafe extern "C" fn(*mut c_void, *mut c_void, c_int) -> c_int;
type SslGetError = unsafe extern "C" fn(*const c_void, c_int) -> c_int;
type SslShutdown = unsafe extern "C" fn(*mut c_void) -> c_int;
#[derive(Clone, Copy)]
pub(super) enum TlsResponseMode {
    Http,
    DnsFrame,
}

// OpenSSL >=1.1 supports concurrent SSL_new on an immutable, fully configured context.
// Each SSL object is owned by one exchange and freed before the Arc can drop.
pub(super) struct SharedTlsContext {
    api: OpenSslApi,
    ctx: *mut c_void,
}
unsafe impl Send for SharedTlsContext {}
unsafe impl Sync for SharedTlsContext {}
static TLS: OnceLock<Result<Arc<SharedTlsContext>, String>> = OnceLock::new();
impl SharedTlsContext {
    pub(super) fn get() -> Result<Arc<Self>, String> {
        TLS.get_or_init(Self::init).clone()
    }
    fn init() -> Result<Arc<Self>, String> {
        let api = OpenSslApi::load()?;
        let ca = CString::new(DEFAULT_CA_BUNDLE).unwrap();
        let ctx = unsafe { (api.ctx_new)((api.tls_client_method)()) };
        if ctx.is_null() {
            return Err("TLS context creation failed".into());
        }
        let shared = Self { api, ctx };
        unsafe {
            if (shared.api.ctx_load_verify_locations)(ctx, ca.as_ptr(), ptr::null()) != 1 {
                return Err("TLS CA load failed".into());
            }
            (shared.api.ctx_set_verify)(ctx, SSL_VERIFY_PEER, ptr::null_mut());
        }
        Ok(Arc::new(shared))
    }
    pub(super) fn exchange(
        &self,
        stream: &TcpStream,
        host: &str,
        request: &[u8],
        mode: TlsResponseMode,
    ) -> Result<Vec<u8>, String> {
        self.api
            .exchange_with_ctx(self.ctx, stream, host, request, mode)
    }
    pub(super) fn send_request(
        &self,
        stream: &TcpStream,
        host: &str,
        request: &[u8],
    ) -> Result<(), String> {
        validate_http_response(&self.exchange(stream, host, request, TlsResponseMode::Http)?)
    }
}
#[cfg(test)]
#[test]
fn shared_context_initialization_is_process_wide() {
    let worker = thread::spawn(SharedTlsContext::get);
    match (SharedTlsContext::get(), worker.join().unwrap()) {
        (Ok(a), Ok(b)) => assert!(Arc::ptr_eq(&a, &b)),
        // A minimal runtime without OpenSSL must cache the failure too.
        (Err(a), Err(b)) => assert_eq!(a, b),
        _ => panic!("inconsistent TLS initialization"),
    }
}

impl Drop for SharedTlsContext {
    fn drop(&mut self) {
        unsafe { (self.api.ctx_free)(self.ctx) }
    }
}

struct OpenSslApi {
    handle: *mut c_void,
    tls_client_method: TlsClientMethod,
    ctx_new: SslCtxNew,
    ctx_free: SslCtxFree,
    ctx_load_verify_locations: SslCtxLoadVerifyLocations,
    ctx_set_verify: SslCtxSetVerify,
    ssl_new: SslNew,
    ssl_free: SslFree,
    ssl_set_fd: SslSetFd,
    ssl_ctrl: SslCtrl,
    ssl_set1_host: SslSet1Host,
    ssl_get0_param: SslGet0Param,
    x509_verify_param_set1_ip_asc: X509VerifyParamSet1IpAsc,
    ssl_connect: SslConnect,
    ssl_write: SslWrite,
    ssl_read: SslRead,
    ssl_get_error: SslGetError,
    ssl_shutdown: SslShutdown,
}

impl OpenSslApi {
    fn load() -> Result<Self, String> {
        let mut failures = Vec::new();
        let mut handle = ptr::null_mut();
        for library in ["libssl.so.1.1", "libssl.so.3", "libssl.so"] {
            let c_library = CString::new(library).expect("static OpenSSL library name");
            handle = unsafe { dlopen(c_library.as_ptr(), RTLD_NOW) };
            if !handle.is_null() {
                break;
            }
            failures.push(format!("{}: {}", library, dl_error()));
        }
        if handle.is_null() {
            return Err(format!("could not load OpenSSL ({})", failures.join("; ")));
        }

        let result = (|| {
            Ok(Self {
                handle,
                tls_client_method: load_symbol(handle, "TLS_client_method")?,
                ctx_new: load_symbol(handle, "SSL_CTX_new")?,
                ctx_free: load_symbol(handle, "SSL_CTX_free")?,
                ctx_load_verify_locations: load_symbol(handle, "SSL_CTX_load_verify_locations")?,
                ctx_set_verify: load_symbol(handle, "SSL_CTX_set_verify")?,
                ssl_new: load_symbol(handle, "SSL_new")?,
                ssl_free: load_symbol(handle, "SSL_free")?,
                ssl_set_fd: load_symbol(handle, "SSL_set_fd")?,
                ssl_ctrl: load_symbol(handle, "SSL_ctrl")?,
                ssl_set1_host: load_symbol(handle, "SSL_set1_host")?,
                ssl_get0_param: load_symbol(handle, "SSL_get0_param")?,
                x509_verify_param_set1_ip_asc: load_symbol(
                    handle,
                    "X509_VERIFY_PARAM_set1_ip_asc",
                )?,
                ssl_connect: load_symbol(handle, "SSL_connect")?,
                ssl_write: load_symbol(handle, "SSL_write")?,
                ssl_read: load_symbol(handle, "SSL_read")?,
                ssl_get_error: load_symbol(handle, "SSL_get_error")?,
                ssl_shutdown: load_symbol(handle, "SSL_shutdown")?,
            })
        })();
        if result.is_err() {
            unsafe {
                dlclose(handle);
            }
        }
        result
    }

    fn exchange_with_ctx(
        &self,
        ctx: *mut c_void,
        stream: &TcpStream,
        host: &str,
        request: &[u8],
        response_mode: TlsResponseMode,
    ) -> Result<Vec<u8>, String> {
        let ssl = unsafe { (self.ssl_new)(ctx) };
        if ssl.is_null() {
            return Err("TLS session creation failed".to_string());
        }
        let result = (|| {
            let c_host =
                CString::new(host).map_err(|_| "TLS host contains a NUL byte".to_string())?;
            if host.parse::<std::net::IpAddr>().is_ok() {
                let param = unsafe { (self.ssl_get0_param)(ssl) };
                if param.is_null()
                    || unsafe { (self.x509_verify_param_set1_ip_asc)(param, c_host.as_ptr()) } != 1
                {
                    return Err(format!(
                        "TLS could not configure IP verification for {}",
                        host
                    ));
                }
            } else {
                if unsafe { (self.ssl_set1_host)(ssl, c_host.as_ptr()) } != 1 {
                    return Err(format!(
                        "TLS could not configure hostname verification for {}",
                        host
                    ));
                }
                if unsafe {
                    (self.ssl_ctrl)(
                        ssl,
                        SSL_CTRL_SET_TLSEXT_HOSTNAME,
                        0,
                        c_host.as_ptr() as *mut c_void,
                    )
                } != 1
                {
                    return Err(format!("TLS could not configure SNI for {}", host));
                }
            }
            if unsafe { (self.ssl_set_fd)(ssl, stream.as_raw_fd()) } != 1 {
                return Err("TLS could not attach the SOCKS socket".to_string());
            }
            let connected = unsafe { (self.ssl_connect)(ssl) };
            if connected != 1 {
                return Err(self.ssl_error("handshake", ssl, connected));
            }

            let mut written = 0;
            while written < request.len() {
                let remaining = request.len() - written;
                let chunk = remaining.min(c_int::MAX as usize) as c_int;
                let count = unsafe {
                    (self.ssl_write)(ssl, request[written..].as_ptr() as *const c_void, chunk)
                };
                if count <= 0 {
                    return Err(self.ssl_error("request write", ssl, count));
                }
                written += count as usize;
            }

            let response = match response_mode {
                TlsResponseMode::Http => {
                    let mut response = vec![0u8; 4096];
                    let count = unsafe {
                        (self.ssl_read)(
                            ssl,
                            response.as_mut_ptr() as *mut c_void,
                            response.len() as c_int,
                        )
                    };
                    if count <= 0 {
                        return Err(self.ssl_error("response read", ssl, count));
                    }
                    response.truncate(count as usize);
                    response
                }
                TlsResponseMode::DnsFrame => {
                    let mut length = [0u8; 2];
                    self.ssl_read_exact(ssl, &mut length)?;
                    let length = u16::from_be_bytes(length) as usize;
                    if length < 12 {
                        return Err(format!("DNS over TLS returned a short frame ({})", length));
                    }
                    let mut response = vec![0u8; length];
                    self.ssl_read_exact(ssl, &mut response)?;
                    response
                }
            };
            let _ = unsafe { (self.ssl_shutdown)(ssl) };
            Ok(response)
        })();
        unsafe {
            (self.ssl_free)(ssl);
        }
        result
    }

    fn ssl_read_exact(&self, ssl: *mut c_void, output: &mut [u8]) -> Result<(), String> {
        let mut read = 0usize;
        while read < output.len() {
            let remaining = output.len() - read;
            let chunk = remaining.min(c_int::MAX as usize) as c_int;
            let count =
                unsafe { (self.ssl_read)(ssl, output[read..].as_mut_ptr() as *mut c_void, chunk) };
            if count <= 0 {
                return Err(self.ssl_error("response read", ssl, count));
            }
            read += count as usize;
        }
        Ok(())
    }

    fn ssl_error(&self, operation: &str, ssl: *mut c_void, result: c_int) -> String {
        let code = unsafe { (self.ssl_get_error)(ssl, result) };
        format!("TLS {} failed (SSL error {})", operation, code)
    }
}

impl Drop for OpenSslApi {
    fn drop(&mut self) {
        unsafe {
            dlclose(self.handle);
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct KeepaliveTarget {
    pub(super) tls: bool,
    pub(super) host: String,
    pub(super) port: u16,
    pub(super) host_header: String,
    pub(super) path: String,
}

impl KeepaliveTarget {
    pub(super) fn request(&self) -> String {
        format!(
            "GET {} HTTP/1.1\r\nHost: {}\r\nUser-Agent: atrust-lite-supervisor/1\r\nAccept: */*\r\nConnection: close\r\n\r\n",
            self.path, self.host_header
        )
    }
}

pub(super) fn parse_keepalive_target(value: &str) -> Result<KeepaliveTarget, String> {
    let value = value.trim();
    if value
        .chars()
        .any(|ch| ch.is_ascii_control() || ch.is_ascii_whitespace())
    {
        return Err(
            "keepalive target must not contain whitespace or control characters".to_string(),
        );
    }
    let (remainder, default_port, tls) = if let Some(remainder) = value.strip_prefix("https://") {
        (remainder, 443, true)
    } else if let Some(remainder) = value.strip_prefix("http://") {
        (remainder, 80, false)
    } else {
        return Err("keepalive target must use http:// or https://".to_string());
    };

    let authority_end = remainder
        .find(|ch| matches!(ch, '/' | '?' | '#'))
        .unwrap_or(remainder.len());
    let authority = &remainder[..authority_end];
    if authority.is_empty() || authority.contains('@') {
        return Err("keepalive target has an invalid authority".to_string());
    }

    let (host, port, bracketed_host) = if let Some(bracketed) = authority.strip_prefix('[') {
        let end = bracketed
            .find(']')
            .ok_or_else(|| "keepalive IPv6 target is missing ]".to_string())?;
        let host = &bracketed[..end];
        let suffix = &bracketed[end + 1..];
        let port = if suffix.is_empty() {
            default_port
        } else if let Some(raw_port) = suffix.strip_prefix(':') {
            parse_keepalive_port(raw_port)?
        } else {
            return Err("keepalive IPv6 target has an invalid port".to_string());
        };
        (host, port, true)
    } else {
        if authority.matches(':').count() > 1 {
            return Err("keepalive IPv6 targets must use brackets".to_string());
        }
        match authority.rsplit_once(':') {
            Some((host, raw_port)) => (host, parse_keepalive_port(raw_port)?, false),
            None => (authority, default_port, false),
        }
    };

    if host.is_empty() {
        return Err("keepalive target host is empty".to_string());
    }
    let suffix = &remainder[authority_end..];
    let request_target = suffix
        .split_once('#')
        .map(|(path, _)| path)
        .unwrap_or(suffix);
    let path = if request_target.is_empty() {
        "/".to_string()
    } else if request_target.starts_with('?') {
        format!("/{}", request_target)
    } else if request_target.starts_with('/') {
        request_target.to_string()
    } else {
        return Err("keepalive target has an invalid request path".to_string());
    };
    let mut host_header = if bracketed_host {
        format!("[{}]", host)
    } else {
        host.to_string()
    };
    if port != default_port {
        host_header.push(':');
        host_header.push_str(&port.to_string());
    }
    Ok(KeepaliveTarget {
        tls,
        host: host.to_string(),
        port,
        host_header,
        path,
    })
}

fn parse_keepalive_port(value: &str) -> Result<u16, String> {
    let port = value
        .parse::<u16>()
        .map_err(|_| format!("invalid keepalive target port: {}", value))?;
    if port == 0 {
        return Err("keepalive target port must be greater than zero".to_string());
    }
    Ok(port)
}

pub(super) fn validate_http_response(response: &[u8]) -> Result<(), String> {
    if response.is_empty() {
        return Err("keepalive endpoint returned an empty response".to_string());
    }
    let line_end = response
        .windows(2)
        .position(|window| window == b"\r\n")
        .or_else(|| response.iter().position(|byte| *byte == b'\n'))
        .unwrap_or(response.len());
    let status_line = std::str::from_utf8(&response[..line_end])
        .map_err(|_| "keepalive endpoint returned a non-UTF-8 status line".to_string())?;
    let mut fields = status_line.split_whitespace();
    let version = fields.next().unwrap_or_default();
    let code = fields
        .next()
        .ok_or_else(|| format!("invalid HTTP status line: {}", status_line))?
        .parse::<u16>()
        .map_err(|_| format!("invalid HTTP status line: {}", status_line))?;
    if !version.starts_with("HTTP/") || !(100..600).contains(&code) {
        return Err(format!("invalid HTTP status line: {}", status_line));
    }
    Ok(())
}
