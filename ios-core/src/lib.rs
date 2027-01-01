mod dvc;
mod framing;
mod session;
pub mod vpn;

use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use serde::Serialize;
use session::{ConnectParams, SessionHandle, run_session, run_session_with_transport};
use vpn::{GatewayUrl, VpnConfig, VpnTransport};

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static CURRENT: Mutex<Option<Arc<SessionHandle>>> = Mutex::new(None);
static STOPPING: OnceLock<Mutex<HashMap<u64, Arc<SessionHandle>>>> = OnceLock::new();

fn stopping_map() -> &'static Mutex<HashMap<u64, Arc<SessionHandle>>> {
    STOPPING.get_or_init(|| Mutex::new(HashMap::new()))
}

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
    if let Ok(mut guard) = CURRENT.lock()
        && let Some(old) = guard.replace(handle.clone())
    {
        handle.inherit_ports(&old);
        old.stop();
    }

    runtime().spawn(run_session(params, handle));
    0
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

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_stop_keep_vpn() {
    if let Ok(mut guard) = CURRENT.lock()
        && let Some(h) = guard.take()
    {
        h.stop_keep_vpn();
    }
}

/// Stops the current session synchronously and returns its session ID so a background
/// `rdpview_vpn_confirm_logout` call can await CSTP BYE delivery without racing newer sessions.
#[unsafe(no_mangle)]
pub extern "C" fn rdpview_stop_for_logout() -> u64 {
    let handle = CURRENT.lock().ok().and_then(|mut g| g.take());
    if let Some(h) = handle {
        let id = h.id();
        h.stop();
        if let Ok(mut map) = stopping_map().lock() {
            if map.len() >= 8 {
                map.clear();
            }
            map.insert(id, h);
        }
        id
    } else {
        0
    }
}

/// # Safety
/// String parameters must be null or point to valid NUL-terminated C strings.
/// The callback must remain valid for the life of the process and may run on any thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_start_with_vpn(
    host: *const c_char,
    port: u16,
    username: *const c_char,
    password: *const c_char,
    domain: *const c_char,
    vpn_gateway: *const c_char,
    vpn_cookie: *const c_char,
    status_changed: Option<extern "C" fn()>,
) -> i32 {
    let host = cstr_to_string(host);
    let username = cstr_to_string(username);
    let password = cstr_to_string(password);
    let domain_str = cstr_to_string(domain);
    let gateway_str = cstr_to_string(vpn_gateway);
    let cookie_str = cstr_to_string(vpn_cookie);
    if host.is_empty() || username.is_empty() || gateway_str.is_empty() || cookie_str.is_empty() {
        return -1;
    }

    let gateway = match GatewayUrl::parse(&gateway_str) {
        Ok(g) => g,
        Err(e) => {
            let handle = SessionHandle::new(status_changed);
            handle.set_status(format!("error: {e}"));
            if let Ok(mut guard) = CURRENT.lock() {
                *guard = Some(handle);
            }
            return -1;
        }
    };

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

    let transport = VpnTransport::new(VpnConfig {
        gateway,
        cookie: cookie_str,
        tls_config: None,
    });

    let handle = SessionHandle::new(status_changed);
    if let Ok(mut guard) = CURRENT.lock()
        && let Some(old) = guard.replace(handle.clone())
    {
        handle.inherit_ports(&old);
        old.stop_keep_vpn();
    }

    runtime().spawn(run_session_with_transport(params, transport, 3200, handle));
    0
}

#[derive(Serialize)]
struct SsoBeginResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    #[serde(flatten, skip_serializing_if = "Option::is_none")]
    challenge: Option<vpn::auth::SsoChallenge>,
}

#[derive(Serialize)]
struct SsoFinishResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cookie: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    gateway_url: Option<String>,
}

fn json_to_c_string<T: Serialize>(value: &T) -> *mut c_char {
    let text = serde_json::to_string(value)
        .unwrap_or_else(|_| r#"{"ok":false,"error":"serialization failed"}"#.to_string());
    CString::new(text).unwrap_or_default().into_raw()
}

/// # Safety
/// `gateway_url` must be null or point to a valid NUL-terminated C string.
/// The caller must free the returned pointer with `rdpview_free_string`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_vpn_sso_begin(gateway_url: *const c_char) -> *mut c_char {
    let raw_url = cstr_to_string(gateway_url);
    let res = (|| {
        let gw = GatewayUrl::parse(&raw_url)?;
        let tls = vpn::platform_tls_config()?;
        runtime().block_on(vpn::auth::begin_sso(&gw, tls))
    })();
    match res {
        Ok(challenge) => json_to_c_string(&SsoBeginResponse {
            ok: true,
            error: None,
            challenge: Some(challenge),
        }),
        Err(e) => json_to_c_string(&SsoBeginResponse {
            ok: false,
            error: Some(e),
            challenge: None,
        }),
    }
}

/// # Safety
/// String parameters must be null or point to valid NUL-terminated C strings.
/// The caller must free the returned pointer with `rdpview_free_string`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_vpn_sso_finish(
    gateway_url: *const c_char,
    action_path: *const c_char,
    opaque_xml: *const c_char,
    sso_input_name: *const c_char,
    sso_token: *const c_char,
    group_select: *const c_char,
    cookies_json: *const c_char,
) -> *mut c_char {
    let raw_url = cstr_to_string(gateway_url);
    let action_path = cstr_to_string(action_path);
    let opaque_xml = cstr_to_string(opaque_xml);
    let sso_input_name = cstr_to_string(sso_input_name);
    let sso_token = cstr_to_string(sso_token);
    let group_select = cstr_to_string(group_select);
    let group_opt = (!group_select.is_empty()).then_some(group_select.as_str());
    let raw_cookies = cstr_to_string(cookies_json);
    let initial_cookies: Vec<vpn::auth::GatewayCookie> = if raw_cookies.trim().is_empty() {
        Vec::new()
    } else {
        serde_json::from_str(&raw_cookies).unwrap_or_default()
    };

    let res = (|| {
        let gw = GatewayUrl::parse(&raw_url)?;
        let tls = vpn::platform_tls_config()?;
        runtime().block_on(vpn::auth::finish_sso(
            &gw,
            &action_path,
            &opaque_xml,
            &sso_input_name,
            &sso_token,
            group_opt,
            &initial_cookies,
            tls,
        ))
    })();
    match res {
        Ok(session) => json_to_c_string(&SsoFinishResponse {
            ok: true,
            error: None,
            cookie: Some(session.cookie),
            gateway_url: Some(session.gateway_url),
        }),
        Err(e) => json_to_c_string(&SsoFinishResponse {
            ok: false,
            error: Some(e),
            cookie: None,
            gateway_url: None,
        }),
    }
}

#[derive(Serialize)]
struct VpnLogoutResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

/// Let the old tunnel finish writing BYE before checking revocation with the gateway.
///
/// # Safety
/// String parameters must be null or point to valid NUL-terminated C strings.
/// The caller must free the returned pointer with `rdpview_free_string`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_vpn_confirm_logout(
    session_id: u64,
    gateway_url: *const c_char,
    cookie: *const c_char,
) -> *mut c_char {
    let raw_url = cstr_to_string(gateway_url);
    let cookie_str = cstr_to_string(cookie);
    let stopping_handle = if session_id != 0 {
        stopping_map()
            .lock()
            .ok()
            .and_then(|mut m| m.remove(&session_id))
    } else {
        None
    };

    let res: Result<(), String> = runtime().block_on(async {
        if let Some(h) = stopping_handle {
            h.wait_vpn_bye_write(Duration::from_millis(2500)).await;
        }
        if raw_url.trim().is_empty() || cookie_str.trim().is_empty() {
            return Err("Missing gateway or session for VPN sign-out".to_string());
        }
        let gw = GatewayUrl::parse(&raw_url)?;
        let tls = vpn::platform_tls_config()?;
        vpn::logout_cstp(&gw, &cookie_str, tls).await
    });

    match res {
        Ok(()) => json_to_c_string(&VpnLogoutResponse {
            ok: true,
            error: None,
        }),
        Err(e) => json_to_c_string(&VpnLogoutResponse {
            ok: false,
            error: Some(e),
        }),
    }
}
