use super::*;

pub(super) const AUTH_OK: c_int = 0;
pub(super) const AUTH_SMS: c_int = 2;
type AtrustInitial = unsafe extern "C" fn(*const c_char) -> c_int;
type AtrustUninitial = unsafe extern "C" fn();
type AtrustFree = unsafe extern "C" fn(*mut c_void);
type AtrustQueryStatus = unsafe extern "C" fn(*mut *mut c_void) -> c_int;
type AtrustLoginPwd = unsafe extern "C" fn(
    *const c_char,
    *const c_char,
    c_uchar,
    *mut c_int,
    *mut *mut c_void,
) -> c_int;
type AtrustFetchSms = unsafe extern "C" fn(*mut *mut c_void) -> c_int;
type AtrustLoginSms = unsafe extern "C" fn(*const c_char, *mut c_int, *mut *mut c_void) -> c_int;
type AtrustLogout = unsafe extern "C" fn() -> c_int;

#[derive(Clone, Default)]
pub(super) struct Status {
    pub(super) sdk_code: i32,
    pub(super) connected: bool,
    pub(super) pending_sms: bool,
    pub(super) user_status: i32,
    pub(super) tunnel_status: i32,
}

impl Status {
    pub(super) fn idle(pending_sms: bool) -> Self {
        Self {
            sdk_code: 0,
            connected: false,
            pending_sms,
            user_status: 0,
            tunnel_status: 0,
        }
    }
}

pub(super) struct Sdk {
    _handle: *mut c_void,
    initialized_server: Option<String>,
    pub(super) pending_sms: bool,
    pub(super) pending_sms_since: Option<SystemTime>,
    initial: AtrustInitial,
    uninitial: AtrustUninitial,
    free_ptr: AtrustFree,
    query_status: AtrustQueryStatus,
    login_pwd: AtrustLoginPwd,
    fetch_sms: AtrustFetchSms,
    login_sms: AtrustLoginSms,
    logout: AtrustLogout,
}

impl Sdk {
    pub(super) fn load(path: &str) -> Result<Self, String> {
        let c_path = CString::new(path).map_err(|_| "invalid SDK path".to_string())?;
        let handle = unsafe { dlopen(c_path.as_ptr(), RTLD_NOW | RTLD_GLOBAL) };
        if handle.is_null() {
            return Err(format!("dlopen {} failed: {}", path, dl_error()));
        }
        Ok(Self {
            _handle: handle,
            initialized_server: None,
            pending_sms: false,
            pending_sms_since: None,
            initial: load_symbol(handle, "atrust_initial")?,
            uninitial: load_symbol(handle, "atrust_uninitial")?,
            free_ptr: load_symbol(handle, "atrust_free")?,
            query_status: load_symbol(handle, "atrust_sync_query_status")?,
            login_pwd: load_symbol(handle, "atrust_sync_login_by_pwd")?,
            fetch_sms: load_symbol(handle, "atrust_sync_fetch_sms")?,
            login_sms: load_symbol(handle, "atrust_sync_login_by_sms")?,
            logout: load_symbol(handle, "atrust_sync_logout")?,
        })
    }

    // Do not reinitialize a live SDK (especially an SMS challenge) on a read.
    pub(super) fn prepare_login(&mut self, address: &str) -> i32 {
        if self.initialized_server.as_deref() != Some(address) {
            self.reset_session();
        }
        self.ensure_initial(address)
    }
    pub(super) fn ensure_initial(&mut self, address: &str) -> i32 {
        if self.initialized_server.is_some() {
            return 0;
        }
        if address.is_empty() {
            return -2;
        }
        let server = match CString::new(address) {
            Ok(server) => server,
            Err(_) => return -3,
        };
        let code = unsafe { (self.initial)(server.as_ptr()) };
        if code == 0 {
            self.initialized_server = Some(address.to_owned());
        }
        code
    }

    pub(super) fn status(&mut self, server: &str) -> Status {
        let mut status = Status::idle(self.pending_sms);
        status.sdk_code = self.ensure_initial(server);
        if status.sdk_code != 0 {
            return status;
        }
        let mut out = ptr::null_mut();
        status.sdk_code = unsafe { (self.query_status)(&mut out) };
        if status.sdk_code == 0 && !out.is_null() {
            let fields = out.cast::<i32>();
            unsafe {
                status.user_status = *fields;
                status.tunnel_status = *fields.add(1);
            }
            status.connected = status.tunnel_status == 2;
        }
        self.free(out);
        status
    }
    pub(super) fn password_login(&mut self, user: &CString, password: &CString) -> (i32, i32) {
        let (mut next, mut data) = (0, ptr::null_mut());
        let rc =
            unsafe { (self.login_pwd)(user.as_ptr(), password.as_ptr(), 1, &mut next, &mut data) };
        self.free(data);
        (rc, next)
    }
    pub(super) fn request_sms(&mut self) -> i32 {
        let mut data = ptr::null_mut();
        let rc = unsafe { (self.fetch_sms)(&mut data) };
        self.free(data);
        rc
    }
    pub(super) fn sms_login(&mut self, code: &CString) -> (i32, i32) {
        let (mut next, mut data) = (0, ptr::null_mut());
        let rc = unsafe { (self.login_sms)(code.as_ptr(), &mut next, &mut data) };
        self.free(data);
        (rc, next)
    }
    pub(super) fn logout(&mut self) -> i32 {
        unsafe { (self.logout)() }
    }

    fn free(&self, ptr: *mut c_void) {
        if !ptr.is_null() {
            unsafe { (self.free_ptr)(ptr) };
        }
    }

    pub(super) fn reset_session(&mut self) {
        if self.initialized_server.take().is_some() {
            unsafe { (self.uninitial)() };
        }
        self.clear_pending_sms();
    }

    pub(super) fn mark_pending_sms(&mut self) {
        self.pending_sms = true;
        self.pending_sms_since = Some(SystemTime::now());
    }

    pub(super) fn clear_pending_sms(&mut self) {
        self.pending_sms = false;
        self.pending_sms_since = None;
    }

    pub(super) fn pending_sms_time_remaining(&mut self, cfg: &Config) -> i64 {
        if !self.pending_sms || cfg.pending_sms_ttl_seconds <= 0 {
            return -1;
        }
        let since = self.pending_sms_since.get_or_insert_with(SystemTime::now);
        let elapsed = since.elapsed().unwrap_or_default().as_secs() as i64;
        (cfg.pending_sms_ttl_seconds - elapsed).max(0)
    }
}
