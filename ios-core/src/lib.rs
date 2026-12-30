mod dvc;
mod framing;
mod session;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::{Arc, Mutex, OnceLock};

use session::{ConnectParams, SessionHandle, run_session};

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static CURRENT: Mutex<Option<Arc<SessionHandle>>> = Mutex::new(None);

fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

/// # Safety
/// String parameters must be null or point to valid NUL-terminated C strings.
/// The callback must remain valid for the life of the process and may run on any thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_start(
    host: *const c_char,
    port: u16,
    username: *const c_char,
    password: *const c_char,
    domain: *const c_char,
    status_changed: Option<extern "C" fn()>,
) -> i32 {
    rdpview_stop();

    let host = cstr_to_string(host);
    let username = cstr_to_string(username);
    let password = cstr_to_string(password);
    let domain_str = cstr_to_string(domain);
    if host.is_empty() || username.is_empty() {
        return -1;
    }

    let params = ConnectParams {
        host,
        port: if port == 0 { 3389 } else { port },
        username,
        password,
        domain: if domain_str.is_empty() {
            None
        } else {
            Some(domain_str)
        },
    };

    let handle = SessionHandle::new(status_changed);
    if let Ok(mut guard) = CURRENT.lock() {
        *guard = Some(handle.clone());
    }

    runtime().spawn(run_session(params, handle));
    0
}

// A private socket pair keeps Chrome control out of reach of web pages and other apps.
#[unsafe(no_mangle)]
pub extern "C" fn rdpview_relay_open() -> i32 {
    use std::os::fd::IntoRawFd;
    let _guard = runtime().enter();
    let Some((app, channel)) = tokio::net::UnixStream::pair().ok() else {
        return -1;
    };
    let Some(app) = app.into_std().ok() else {
        return -1;
    };
    let sender = CURRENT
        .lock()
        .ok()
        .and_then(|g| g.as_ref()?.relay.lock().ok()?.clone());
    if app.set_nonblocking(false).is_ok()
        && let Some(tx) = sender
        && tx.try_send(channel).is_ok()
    {
        return app.into_raw_fd();
    }
    -1
}

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_local_port() -> u16 {
    if let Ok(guard) = CURRENT.lock()
        && let Some(h) = guard.as_ref()
    {
        return h.local_port();
    }
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_status() -> *mut c_char {
    let status = CURRENT
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(|h| h.status()))
        .unwrap_or_else(|| "idle".to_string());
    CString::new(status).unwrap_or_default().into_raw()
}

/// # Safety
/// Pass null or an unfreed pointer returned by rdpview_status.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_stop() {
    if let Ok(mut guard) = CURRENT.lock()
        && let Some(h) = guard.take()
    {
        h.stop();
    }
}
