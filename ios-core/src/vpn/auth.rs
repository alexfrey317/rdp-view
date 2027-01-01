use std::sync::Arc;
use std::time::Duration;

use quick_xml::Reader;
use quick_xml::events::Event;
use rustls::ClientConfig;
use serde::{Deserialize, Serialize};

use super::http::{BufferedStream, HttpResponse, read_http_response, write_http_request};
use super::{GatewayUrl, connect_tls_stream};

pub const USER_AGENT: &str = "AnyConnect-compatible OpenConnect VPN Agent";
const MAX_REDIRECTS: usize = 3;
const HTTP_IO_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SsoSession {
    pub cookie: String,
    pub gateway_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GatewayCookie {
    pub host: String,
    pub name: String,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SsoChallenge {
    pub gateway_url: String,
    pub action_path: String,
    pub opaque_xml: String,
    pub login_url: String,
    pub login_final_url: String,
    pub token_cookie_name: String,
    pub error_cookie_name: String,
    pub sso_input_name: String,
    pub group_select: Option<String>,
    #[serde(default)]
    pub cookies: Vec<GatewayCookie>,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct ParsedConfigAuth {
    pub auth_id: Option<String>,
    pub error_message: Option<String>,
    pub message: Option<String>,
    pub has_client_cert_request: bool,
    pub cert_authenticated: bool,
    pub opaque_xml: String,
    pub form_action: Option<String>,
    pub sso_login_url: Option<String>,
    pub sso_login_final_url: Option<String>,
    pub sso_token_cookie_name: Option<String>,
    pub sso_error_cookie_name: Option<String>,
    pub sso_input_name: Option<String>,
    pub group_select_default: Option<String>,
    pub session_token: Option<String>,
}

pub fn xml_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

pub fn build_init_xml(group_access_url: &str, client_cert_fail: bool) -> String {
    let cert_fail = if client_cert_fail {
        "<client-cert-fail/>"
    } else {
        ""
    };
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\
         <config-auth client=\"vpn\" type=\"init\" aggregate-auth-version=\"2\">\
         <version who=\"vpn\">9.12</version>\
         <device-id>apple-ios</device-id>\
         <capabilities><auth-method>single-sign-on-v2</auth-method></capabilities>\
         <group-access>{}</group-access>\
         {}\
         </config-auth>",
        xml_escape(group_access_url),
        cert_fail
    )
}

pub fn build_auth_reply_xml(
    opaque_xml: &str,
    sso_input_name: &str,
    sso_token: &str,
    group_select: Option<&str>,
) -> Result<String, String> {
    let trimmed_opaque = opaque_xml.trim();
    if !trimmed_opaque.is_empty()
        && !(trimmed_opaque.starts_with("<opaque") && trimmed_opaque.ends_with("</opaque>"))
    {
        return Err("invalid opaque XML payload".to_string());
    }
    if !is_valid_xml_name(sso_input_name) {
        return Err(format!("invalid SSO input field name: {sso_input_name}"));
    }
    let group_xml = match group_select.map(str::trim).filter(|s| !s.is_empty()) {
        Some(g) => format!("<group-select>{}</group-select>", xml_escape(g)),
        None => String::new(),
    };
    Ok(format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\
         <config-auth client=\"vpn\" type=\"auth-reply\" aggregate-auth-version=\"2\">\
         <version who=\"vpn\">9.12</version>\
         <device-id>apple-ios</device-id>\
         <capabilities><auth-method>single-sign-on-v2</auth-method></capabilities>\
         {}\
         {}\
         <auth><{}>{}</{}></auth>\
         </config-auth>",
        trimmed_opaque,
        group_xml,
        sso_input_name,
        xml_escape(sso_token),
        sso_input_name
    ))
}

fn is_valid_xml_name(name: &str) -> bool {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
}

pub fn parse_config_auth(xml: &str) -> Result<ParsedConfigAuth, String> {
    let mut reader = Reader::from_str(xml);
    let mut out = ParsedConfigAuth::default();
    let mut stack: Vec<String> = Vec::new();
    let mut opaque_start: Option<usize> = None;
    let mut opaque_depth: usize = 0;
    let mut in_group_list_select = false;
    let mut first_group_option: Option<String> = None;
    let mut selected_group_option: Option<String> = None;
    let mut current_option_selected = false;
    let mut current_option_value: Option<String> = None;
    let mut current_option_text = String::new();

    loop {
        let pos_before = reader.buffer_position() as usize;
        let event = reader
            .read_event()
            .map_err(|e| format!("XML parse error: {e}"))?;
        let pos_after = reader.buffer_position() as usize;

        match event {
            Event::Eof => break,
            Event::Start(ref e) => {
                let name = e.name().as_ref().to_string();
                if name == "opaque" && opaque_depth == 0 {
                    opaque_start = find_tag_start(xml, pos_before, pos_after, "<opaque");
                    opaque_depth = 1;
                } else if opaque_depth > 0 {
                    opaque_depth += 1;
                }

                match name.as_str() {
                    "auth" => {
                        if let Some(id) = attr_value(e, "id")? {
                            out.auth_id = Some(id);
                        }
                    }
                    "client-cert-request" => out.has_client_cert_request = true,
                    "cert-authenticated" => out.cert_authenticated = true,
                    "form" => {
                        if let Some(action) = attr_value(e, "action")? {
                            out.form_action = Some(action);
                        }
                    }
                    "input" => {
                        let typ = attr_value(e, "type")?.unwrap_or_default();
                        if typ == "sso"
                            && let Some(n) = attr_value(e, "name")?
                        {
                            out.sso_input_name = Some(n);
                        }
                    }
                    "select" => {
                        if attr_value(e, "name")?.as_deref() == Some("group_list") {
                            in_group_list_select = true;
                        }
                    }
                    "option" if in_group_list_select => {
                        current_option_selected =
                            attr_value(e, "selected")?.as_deref() == Some("true");
                        current_option_value = attr_value(e, "value")?;
                        current_option_text.clear();
                    }
                    _ => {}
                }
                stack.push(name);
            }
            Event::Empty(ref e) => {
                let qname = e.name();
                match qname.as_ref() {
                    "client-cert-request" => out.has_client_cert_request = true,
                    "cert-authenticated" => out.cert_authenticated = true,
                    "option" if in_group_list_select => {
                        let sel = attr_value(e, "selected")?.as_deref() == Some("true");
                        if let Some(val) = attr_value(e, "value")? {
                            let trimmed = val.trim();
                            if !trimmed.is_empty() {
                                if sel {
                                    selected_group_option = Some(trimmed.to_string());
                                } else if first_group_option.is_none() {
                                    first_group_option = Some(trimmed.to_string());
                                }
                            }
                        }
                    }
                    "input" => {
                        let typ = attr_value(e, "type")?.unwrap_or_default();
                        if typ == "sso"
                            && let Some(n) = attr_value(e, "name")?
                        {
                            out.sso_input_name = Some(n);
                        }
                    }
                    _ => {}
                }
            }
            Event::End(ref e) => {
                let qname = e.name();
                let name = qname.as_ref();
                if opaque_depth > 0 {
                    opaque_depth -= 1;
                    if opaque_depth == 0
                        && let Some(start) = opaque_start.take()
                        && start <= pos_after
                        && pos_after <= xml.len()
                    {
                        out.opaque_xml = xml[start..pos_after].to_string();
                    }
                }
                if name == "option" && in_group_list_select {
                    let chosen = current_option_value
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| current_option_text.trim());
                    if !chosen.is_empty() {
                        if current_option_selected {
                            selected_group_option = Some(chosen.to_string());
                        } else if first_group_option.is_none() {
                            first_group_option = Some(chosen.to_string());
                        }
                    }
                    current_option_value = None;
                    current_option_text.clear();
                    current_option_selected = false;
                }
                if name == "select" {
                    in_group_list_select = false;
                }
                stack.pop();
            }
            Event::Text(ref e) => {
                let text = quick_xml::escape::unescape(e.as_ref())
                    .map_err(|err| format!("XML entity unescape error: {err}"))?
                    .into_owned();
                append_text(
                    &mut out,
                    &stack,
                    &text,
                    in_group_list_select,
                    &mut current_option_text,
                );
            }
            Event::GeneralRef(ref e) => {
                let text = resolve_entity(e.as_ref())?;
                append_text(
                    &mut out,
                    &stack,
                    &text,
                    in_group_list_select,
                    &mut current_option_text,
                );
            }
            Event::CData(ref e) => {
                let text = e.as_ref();
                append_text(
                    &mut out,
                    &stack,
                    text,
                    in_group_list_select,
                    &mut current_option_text,
                );
            }
            _ => {}
        }
    }

    out.group_select_default = selected_group_option.or(first_group_option);
    Ok(out)
}

fn find_tag_start(xml: &str, pos_before: usize, pos_after: usize, needle: &str) -> Option<usize> {
    let slice = xml.get(pos_before..pos_after)?;
    slice.find(needle).map(|rel| pos_before + rel)
}

fn resolve_entity(name: &str) -> Result<String, String> {
    let raw = format!("&{name};");
    quick_xml::escape::unescape(&raw)
        .map(|s| s.into_owned())
        .map_err(|e| format!("XML entity error for {raw}: {e}"))
}

fn attr_value(e: &quick_xml::events::BytesStart<'_>, key: &str) -> Result<Option<String>, String> {
    for attr in e.attributes() {
        let attr = attr.map_err(|err| format!("XML attribute error: {err}"))?;
        if attr.key.as_ref() == key {
            let val = attr
                .normalized_value(quick_xml::XmlVersion::Implicit1_0)
                .map_err(|err| format!("XML attribute unescape error: {err}"))?;
            return Ok(Some(val.into_owned()));
        }
    }
    Ok(None)
}

fn append_text(
    out: &mut ParsedConfigAuth,
    stack: &[String],
    text: &str,
    in_group_list_select: bool,
    current_option_text: &mut String,
) {
    let Some(current) = stack.last().map(String::as_str) else {
        return;
    };
    let append_opt = |slot: &mut Option<String>, value: &str| {
        slot.get_or_insert_with(String::new).push_str(value);
    };
    match current {
        "error" => append_opt(&mut out.error_message, text),
        "message" => append_opt(&mut out.message, text),
        "sso-v2-login" => append_opt(&mut out.sso_login_url, text),
        "sso-v2-login-final" => append_opt(&mut out.sso_login_final_url, text),
        "sso-v2-token-cookie-name" => append_opt(&mut out.sso_token_cookie_name, text),
        "sso-v2-error-cookie-name" => append_opt(&mut out.sso_error_cookie_name, text),
        "session-token" => append_opt(&mut out.session_token, text),
        "option" if in_group_list_select => current_option_text.push_str(text),
        _ => {}
    }
}

pub async fn begin_sso(
    gateway: &GatewayUrl,
    tls_config: Arc<ClientConfig>,
) -> Result<SsoChallenge, String> {
    let mut cookies: Vec<GatewayCookie> = Vec::new();
    let (mut current_gw, resp) = post_xml_with_redirects(
        gateway,
        &build_init_xml(&gateway.full_url(), false),
        &tls_config,
        &mut cookies,
        true,
    )
    .await?;

    let body_str = String::from_utf8_lossy(&resp.body);
    let mut parsed = parse_config_auth(&body_str)?;

    if parsed.has_client_cert_request
        && !parsed.cert_authenticated
        && parsed.sso_login_url.is_none()
    {
        let retry_xml = build_init_xml(&current_gw.full_url(), true);
        let (next_gw, retry_resp) =
            post_xml_with_redirects(&current_gw, &retry_xml, &tls_config, &mut cookies, true)
                .await?;
        current_gw = next_gw;
        let retry_str = String::from_utf8_lossy(&retry_resp.body);
        parsed = parse_config_auth(&retry_str)?;
    }

    let Some(login_url) = parsed
        .sso_login_url
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    else {
        if let Some(err) = parsed.error_message.filter(|s| !s.trim().is_empty()) {
            return Err(format!("VPN gateway rejected init: {}", err.trim()));
        }
        return Err("VPN gateway did not advertise SSO v2 login".to_string());
    };

    if !login_url.starts_with("https://") {
        return Err("VPN SSO login URL must use https://".to_string());
    }

    let action_path = parsed
        .form_action
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| current_gw.path.clone());

    let token_cookie_name = parsed
        .sso_token_cookie_name
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "acSamlv2Token".to_string());
    let error_cookie_name = parsed
        .sso_error_cookie_name
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "acSamlv2Error".to_string());
    let sso_input_name = parsed
        .sso_input_name
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "sso-token".to_string());
    let login_final_url = parsed
        .sso_login_final_url
        .map(|s| s.trim().to_string())
        .unwrap_or_default();

    Ok(SsoChallenge {
        gateway_url: current_gw.full_url(),
        action_path,
        opaque_xml: parsed.opaque_xml,
        login_url,
        login_final_url,
        token_cookie_name,
        error_cookie_name,
        sso_input_name,
        group_select: parsed
            .group_select_default
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty()),
        cookies,
    })
}

#[allow(clippy::too_many_arguments)]
pub async fn finish_sso(
    gateway: &GatewayUrl,
    action_path: &str,
    opaque_xml: &str,
    sso_input_name: &str,
    sso_token: &str,
    group_select: Option<&str>,
    initial_cookies: &[GatewayCookie],
    tls_config: Arc<ClientConfig>,
) -> Result<SsoSession, String> {
    let target = if action_path.trim().is_empty() {
        gateway.clone()
    } else {
        gateway.resolve_redirect(action_path)?
    };
    if !same_origin(gateway, &target) {
        return Err("refusing cross-origin VPN SSO token submission".to_string());
    }
    let body = build_auth_reply_xml(opaque_xml, sso_input_name, sso_token, group_select)?;
    // Strip any pre-existing webvpn cookie so only a freshly issued session cookie from
    // this token exchange (including an authenticated same-origin redirect) can complete login.
    let mut cookies: Vec<GatewayCookie> = initial_cookies
        .iter()
        .filter(|c| !c.name.eq_ignore_ascii_case("webvpn"))
        .cloned()
        .collect();
    let (final_gw, resp) =
        post_xml_with_redirects(&target, &body, &tls_config, &mut cookies, false).await?;
    let body_str = String::from_utf8_lossy(&resp.body);
    let parsed = parse_config_auth(&body_str)?;

    let final_host = final_gw.host_header();
    let final_origin = format!("https://{final_host}");
    if let Some(token) = parsed
        .session_token
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    {
        return Ok(SsoSession {
            cookie: token,
            gateway_url: final_origin,
        });
    }
    if let Some(cookie) = resp.head.cookie("webvpn") {
        return Ok(SsoSession {
            cookie,
            gateway_url: final_origin,
        });
    }
    if let Some(err) = parsed.error_message.filter(|s| !s.trim().is_empty()) {
        return Err(format!("VPN auth rejected: {}", err.trim()));
    }
    if let Some(cookie) = cookies
        .iter()
        .rev()
        .find(|c| {
            c.host.eq_ignore_ascii_case(&final_host)
                && c.name.eq_ignore_ascii_case("webvpn")
                && !c.value.is_empty()
        })
        .map(|c| c.value.clone())
    {
        return Ok(SsoSession {
            cookie,
            gateway_url: final_origin,
        });
    }
    Err(format!(
        "VPN auth did not return a session token (HTTP {})",
        resp.head.status
    ))
}

fn same_origin(a: &GatewayUrl, b: &GatewayUrl) -> bool {
    a.host.eq_ignore_ascii_case(&b.host) && a.port == b.port
}

async fn post_xml_with_redirects(
    initial: &GatewayUrl,
    xml_body: &str,
    tls_config: &Arc<ClientConfig>,
    cookies: &mut Vec<GatewayCookie>,
    allow_cross_host_redirect: bool,
) -> Result<(GatewayUrl, HttpResponse), String> {
    let mut current = initial.clone();
    for _ in 0..=MAX_REDIRECTS {
        let tls = connect_tls_stream(&current, tls_config.clone()).await?;
        let mut stream = BufferedStream::new(tls);
        let content_len = xml_body.len().to_string();
        let host_hdr = current.host_header();
        let host_key = host_hdr.to_ascii_lowercase();
        let cookie_hdr: String = cookies
            .iter()
            .filter(|c| c.host.eq_ignore_ascii_case(&host_key))
            .map(|c| format!("{}={}", c.name, c.value))
            .collect::<Vec<_>>()
            .join("; ");
        let mut headers = vec![
            ("Host", host_hdr.as_str()),
            ("User-Agent", USER_AGENT),
            ("Accept", "*/*"),
            ("Accept-Encoding", "identity"),
            ("Connection", "close"),
            ("X-Transcend-Version", "1"),
            ("X-Aggregate-Auth", "1"),
            ("X-Support-HTTP-Auth", "true"),
            ("Content-Type", "application/xml; charset=utf-8"),
            ("Content-Length", content_len.as_str()),
        ];
        if !cookie_hdr.is_empty() {
            headers.push(("Cookie", cookie_hdr.as_str()));
        }
        let resp = tokio::time::timeout(HTTP_IO_TIMEOUT, async {
            write_http_request(
                &mut stream,
                "POST",
                &current.path,
                &headers,
                xml_body.as_bytes(),
            )
            .await?;
            read_http_response(&mut stream).await
        })
        .await
        .map_err(|_| {
            format!(
                "timed out waiting for VPN gateway {} response",
                current.host_header()
            )
        })??;

        for raw in resp.head.headers_named("set-cookie") {
            let first = raw.split(';').next().unwrap_or("").trim();
            if let Some((k, v)) = first.split_once('=') {
                let k = k.trim();
                let v = v.trim();
                if !k.is_empty() {
                    cookies.retain(|c| !(c.host.eq_ignore_ascii_case(&host_key) && c.name == k));
                    if !v.is_empty() {
                        cookies.push(GatewayCookie {
                            host: host_key.clone(),
                            name: k.to_string(),
                            value: v.to_string(),
                        });
                    }
                }
            }
        }

        if matches!(resp.head.status, 301 | 302 | 303 | 307 | 308) {
            let Some(loc) = resp.head.header("location") else {
                return Err(format!(
                    "HTTP {} redirect missing Location header",
                    resp.head.status
                ));
            };
            let next = current.resolve_redirect(loc)?;
            if !allow_cross_host_redirect && !same_origin(&current, &next) {
                return Err(
                    "refusing cross-origin redirect during VPN SSO token exchange".to_string(),
                );
            }
            current = next;
            continue;
        }
        if resp.head.status != 200 {
            let reason = resp
                .head
                .header("x-reason")
                .unwrap_or(resp.head.reason.as_str());
            return Err(format!(
                "VPN gateway returned HTTP {} ({})",
                resp.head.status, reason
            ));
        }
        return Ok((current, resp));
    }
    Err("too many VPN gateway redirects".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cert_request_init_xml() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
<opaque is-for="sg"><tunnel-group>default</tunnel-group></opaque>
<auth id="main">
<client-cert-request></client-cert-request>
</auth>
</config-auth>"#;
        let parsed = parse_config_auth(xml).unwrap();
        assert!(parsed.has_client_cert_request);
        assert!(!parsed.cert_authenticated);
        assert_eq!(
            parsed.opaque_xml,
            r#"<opaque is-for="sg"><tunnel-group>default</tunnel-group></opaque>"#
        );
    }

    #[test]
    fn parses_sso_challenge_with_numeric_xml_entities() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
<opaque is-for="sg">
<tunnel-group>AnyConnect_SAML</tunnel-group>
<aggauth-handle>123456</aggauth-handle>
</opaque>
<auth id="main">
<sso-v2-login>https://vpn.example.test/+CSCOE+/saml/sp/login?tgname=AnyConnect_SAML&#x26;acsamlcap=v2</sso-v2-login>
<sso-v2-login-final>https://vpn.example.test/+CSCOE+/saml_ac_login.html</sso-v2-login-final>
<sso-v2-token-cookie-name>acSamlv2Token</sso-v2-token-cookie-name>
<sso-v2-error-cookie-name>acSamlv2Error</sso-v2-error-cookie-name>
<form method="post" action="/auth">
<input type="sso" name="sso-token"></input>
<select name="group_list">
<option selected="true">AnyConnect_SAML</option>
<option>Fallback</option>
</select>
</form>
</auth>
</config-auth>"#;
        let parsed = parse_config_auth(xml).unwrap();
        assert_eq!(
            parsed.sso_login_url.as_deref(),
            Some(
                "https://vpn.example.test/+CSCOE+/saml/sp/login?tgname=AnyConnect_SAML&acsamlcap=v2"
            )
        );
        assert_eq!(
            parsed.sso_login_final_url.as_deref(),
            Some("https://vpn.example.test/+CSCOE+/saml_ac_login.html")
        );
        assert_eq!(
            parsed.sso_token_cookie_name.as_deref(),
            Some("acSamlv2Token")
        );
        assert_eq!(
            parsed.sso_error_cookie_name.as_deref(),
            Some("acSamlv2Error")
        );
        assert_eq!(parsed.sso_input_name.as_deref(), Some("sso-token"));
        assert_eq!(parsed.form_action.as_deref(), Some("/auth"));
        assert_eq!(
            parsed.group_select_default.as_deref(),
            Some("AnyConnect_SAML")
        );
        assert!(parsed.opaque_xml.starts_with(r#"<opaque is-for="sg">"#));
        assert!(parsed.opaque_xml.ends_with("</opaque>"));
        assert!(
            parsed
                .opaque_xml
                .contains("<aggauth-handle>123456</aggauth-handle>")
        );
    }

    #[test]
    fn parses_auth_complete_session_token() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<config-auth client="vpn" type="complete" aggregate-auth-version="2">
<session-id>1234</session-id>
<session-token>tok-abc-123@xyz</session-token>
<auth id="success"><message>Login succeeded</message></auth>
</config-auth>"#;
        let parsed = parse_config_auth(xml).unwrap();
        assert_eq!(parsed.auth_id.as_deref(), Some("success"));
        assert_eq!(parsed.session_token.as_deref(), Some("tok-abc-123@xyz"));
    }

    #[test]
    fn auth_reply_rejects_malformed_opaque_and_field_name() {
        assert!(build_auth_reply_xml("<evil/>", "sso-token", "tok", None).is_err());
        assert!(build_auth_reply_xml("", "bad><tag", "tok", None).is_err());
        let ok = build_auth_reply_xml(
            "<opaque is-for=\"sg\"><k>v</k></opaque>",
            "sso-token",
            "a&b<c",
            Some("G1"),
        )
        .unwrap();
        assert!(ok.contains("<group-select>G1</group-select>"));
        assert!(ok.contains("<sso-token>a&amp;b&lt;c</sso-token>"));
    }

    #[test]
    fn unselected_group_options_picks_only_first() {
        let xml = r#"<config-auth><auth id="main"><form action="complete"><select name="group_list"><option value="corp_id">Primary Display</option><option value="alt_id">Secondary</option></select></form></auth></config-auth>"#;
        let parsed = parse_config_auth(xml).unwrap();
        assert_eq!(parsed.group_select_default.as_deref(), Some("corp_id"));
        assert_eq!(parsed.form_action.as_deref(), Some("complete"));

        let xml_selected = r#"<config-auth><auth id="main"><form><select name="group_list"><option value="g1">One</option><option selected="true" value="g2">Two</option></select></form></auth></config-auth>"#;
        let parsed2 = parse_config_auth(xml_selected).unwrap();
        assert_eq!(parsed2.group_select_default.as_deref(), Some("g2"));
    }
}
