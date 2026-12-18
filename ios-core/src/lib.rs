mod desktop;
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
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_start(
    host: *const c_char,
    port: u16,
    username: *const c_char,
    password: *const c_char,
    domain: *const c_char,
    remote_target_port: u16,
    desktop: u8,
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
        desktop: desktop != 0,
        host,
        port: if port == 0 { 3389 } else { port },
        username,
        password,
        domain: if domain_str.is_empty() {
            None
        } else {
            Some(domain_str)
        },
        remote_target_port: if remote_target_port == 0 {
            3190
        } else {
            remote_target_port
        },
    };

    let (input, events) = tokio::sync::mpsc::channel(64);
    let handle = SessionHandle::new(
        params.remote_target_port,
        params.desktop.then(|| desktop::Desktop::new(input)),
    );
    if let Ok(mut guard) = CURRENT.lock() {
        *guard = Some(handle.clone());
    }

    runtime().spawn(run_session(params, handle, events));
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_set_target_port(remote_target_port: u16) {
    if let Ok(guard) = CURRENT.lock()
        && let Some(h) = guard.as_ref()
    {
        h.set_target_port(remote_target_port);
    }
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

/// # Safety
/// Input must point to a NUL-terminated UTF-8 command.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_deck_input(input: *const c_char) -> u8 {
    let command = cstr_to_string(input);
    if command.is_empty() || command.len() > 32768 {
        return 0;
    }
    let guard = CURRENT.lock().unwrap();
    guard
        .as_ref()
        .is_some_and(|h| h.deck_input.try_send(command.into_bytes()).is_ok()) as u8
}

/// # Safety
/// The caller must provide capacity writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_deck_frame(dst: *mut u8, capacity: usize) -> usize {
    let guard = CURRENT.lock().unwrap();
    let Some(handle) = guard.as_ref() else {
        return 0;
    };
    let mut frame = handle.deck_frame.lock().unwrap();
    let Some(bytes) = frame.as_ref() else {
        return 0;
    };
    if dst.is_null() || capacity < bytes.len() {
        return 0;
    }
    let size = bytes.len();
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), dst, size) };
    *frame = None;
    size
}
