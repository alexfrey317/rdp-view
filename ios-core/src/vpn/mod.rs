pub mod auth;
pub mod cstp;
pub mod dns;
pub mod http;
pub mod netstack;

use std::sync::Arc;
use std::time::Duration;

use rustls::ClientConfig;
use rustls::pki_types::ServerName;
use rustls_platform_verifier::BuilderVerifierExt;
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;

use crate::session::{ConnectedStream, RdpTransport, SessionHandle};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const LOGOUT_TIMEOUT: Duration = Duration::from_secs(8);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GatewayUrl {
    pub host: String,
    pub port: u16,
    pub path: String,
}

impl GatewayUrl {
    pub fn parse(raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err("VPN gateway URL is empty".to_string());
        }
        if trimmed
            .bytes()
            .any(|b| b.is_ascii_control() || b.is_ascii_whitespace())
        {
            return Err(
                "VPN gateway URL contains invalid whitespace or control characters".to_string(),
            );
        }
        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("http://") {
            return Err("VPN gateway URL must use https://".to_string());
        }
        let without_scheme = if lower.starts_with("https://") {
            &trimmed[8..]
        } else if has_uri_scheme(trimmed) {
            return Err("VPN gateway URL must use https://".to_string());
        } else {
            trimmed
        };

        let without_frag = without_scheme.split('#').next().unwrap_or(without_scheme);
        let split_at = without_frag.find(['/', '?']);
        let (authority, path_part) = match split_at {
            Some(idx) => (&without_frag[..idx], &without_frag[idx..]),
            None => (without_frag, "/"),
        };

        if authority.is_empty() || authority.contains('@') {
            return Err("invalid VPN gateway authority".to_string());
        }

        let (host, port) = if let Some(rest) = authority.strip_prefix('[') {
            let (addr, tail) = rest
                .split_once(']')
                .ok_or_else(|| "invalid IPv6 literal in VPN gateway URL".to_string())?;
            let port = parse_optional_port(tail)?;
            (addr.to_string(), port)
        } else if let Some((h, p)) = authority.rsplit_once(':') {
            let port: u16 = p
                .parse()
                .map_err(|_| format!("invalid port in VPN gateway URL: {p}"))?;
            (h.to_string(), port)
        } else {
            (authority.to_string(), 443)
        };

        if host.is_empty() {
            return Err("missing host in VPN gateway URL".to_string());
        }

        let path = if path_part.is_empty() {
            "/".to_string()
        } else if path_part.starts_with('?') {
            format!("/{path_part}")
        } else {
            path_part.to_string()
        };

        Ok(Self { host, port, path })
    }

    pub fn host_header(&self) -> String {
        let host = if self.host.contains(':') && !self.host.starts_with('[') {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        };
        if self.port == 443 {
            host
        } else {
            format!("{host}:{}", self.port)
        }
    }

    pub fn full_url(&self) -> String {
        format!("https://{}{}", self.host_header(), self.path)
    }

    pub fn resolve_redirect(&self, location: &str) -> Result<Self, String> {
        let loc = location.trim();
        if loc.is_empty() {
            return Err("empty redirect Location".to_string());
        }
        let lower = loc.to_ascii_lowercase();
        if lower.starts_with("http://") {
            return Err("refusing insecure HTTP redirect from VPN gateway".to_string());
        }
        if lower.starts_with("https://") {
            return Self::parse(loc);
        }
        if let Some(rest) = loc.strip_prefix("//") {
            return Self::parse(&format!("https://{rest}"));
        }
        if has_uri_scheme(loc) {
            return Err("refusing non-HTTPS redirect from VPN gateway".to_string());
        }
        let loc_no_frag = loc.split('#').next().unwrap_or(loc);
        let mut next = self.clone();
        if loc_no_frag.starts_with('/') {
            next.path = loc_no_frag.to_string();
        } else if loc_no_frag.starts_with('?') {
            let base = self.path.split('?').next().unwrap_or(&self.path);
            next.path = format!("{base}{loc_no_frag}");
        } else {
            let base_no_query = self.path.split('?').next().unwrap_or(&self.path);
            let dir = match base_no_query.rfind('/') {
                Some(idx) => &base_no_query[..=idx],
                None => "/",
            };
            next.path = format!("{dir}{loc_no_frag}");
        }
        Ok(next)
    }
}

fn has_uri_scheme(raw: &str) -> bool {
    raw.find("://")
        .is_some_and(|i| raw[..i].find(['/', '?', '#']).is_none())
}

fn parse_optional_port(tail: &str) -> Result<u16, String> {
    if tail.is_empty() {
        return Ok(443);
    }
    let port_str = tail
        .strip_prefix(':')
        .ok_or_else(|| "malformed port after IPv6 address".to_string())?;
    port_str
        .parse()
        .map_err(|_| format!("invalid port in VPN gateway URL: {port_str}"))
}

#[allow(deprecated)]
fn ring_provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

pub fn platform_tls_config() -> Result<Arc<ClientConfig>, String> {
    let config = ClientConfig::builder_with_provider(ring_provider())
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("TLS protocol config failed: {e}"))?
        .with_platform_verifier()
        .map_err(|e| format!("TLS platform verifier init failed: {e}"))?
        .with_no_client_auth();
    Ok(Arc::new(config))
}

pub async fn connect_tls_stream(
    gateway: &GatewayUrl,
    tls_config: Arc<ClientConfig>,
) -> Result<TlsStream<TcpStream>, String> {
    let tcp = tokio::time::timeout(
        CONNECT_TIMEOUT,
        TcpStream::connect((gateway.host.as_str(), gateway.port)),
    )
    .await
    .map_err(|_| {
        format!(
            "timed out connecting to VPN gateway {}",
            gateway.host_header()
        )
    })?
    .map_err(|e| format!("VPN gateway TCP connect failed: {e}"))?;
    let _ = tcp.set_nodelay(true);

    let server_name = ServerName::try_from(gateway.host.clone())
        .map_err(|_| format!("invalid TLS server name: {}", gateway.host))?;
    let connector = TlsConnector::from(tls_config);
    tokio::time::timeout(CONNECT_TIMEOUT, connector.connect(server_name, tcp))
        .await
        .map_err(|_| format!("TLS handshake timed out with {}", gateway.host_header()))?
        .map_err(|e| format!("VPN gateway TLS handshake failed: {e}"))
}

/// Explicitly terminates a gateway `webvpn` session over CSTP (`BYE`).
/// A `401`/`403` response means the gateway already invalidated the cookie and counts as success.
pub async fn logout_cstp(
    gateway: &GatewayUrl,
    cookie: &str,
    tls_config: Arc<ClientConfig>,
) -> Result<(), String> {
    tokio::time::timeout(LOGOUT_TIMEOUT, async {
        // A flushed BYE only reached our TLS stack. Ask the gateway whether
        // the cookie still works. Close even a second accepted tunnel with BYE.
        for _ in 0..2 {
            let tls_stream = connect_tls_stream(gateway, tls_config.clone()).await?;
            let mut channel =
                match cstp::connect_cstp(tls_stream, &gateway.host_header(), cookie).await {
                    Ok(channel) => channel,
                    Err(cstp::CstpError::AuthExpired(_)) => return Ok(()),
                    Err(e) => return Err(e.to_string()),
                };
            use tokio::io::AsyncWriteExt;
            channel
                .stream
                .write_all(&cstp::encode_bye("User disconnected"))
                .await
                .map_err(|e| format!("failed sending VPN disconnect packet: {e}"))?;
            channel
                .stream
                .flush()
                .await
                .map_err(|e| format!("failed flushing VPN disconnect packet: {e}"))?;
            let _ = channel.stream.shutdown().await;
        }
        Err("VPN gateway still accepted the session after logout".to_string())
    })
    .await
    .map_err(|_| "timed out contacting VPN gateway to sign out".to_string())?
}

pub struct VpnConfig {
    pub gateway: GatewayUrl,
    pub cookie: String,
    pub tls_config: Option<Arc<ClientConfig>>,
}

pub struct VpnTransport {
    config: VpnConfig,
}

impl VpnTransport {
    pub fn new(config: VpnConfig) -> Self {
        Self { config }
    }
}

impl RdpTransport for VpnTransport {
    type Stream = netstack::VpnStream;

    async fn connect(
        &self,
        host: &str,
        port: u16,
        handle: &Arc<SessionHandle>,
    ) -> Result<ConnectedStream<netstack::VpnStream>, String> {
        handle.set_status("connecting vpn");
        let tls_config = match &self.config.tls_config {
            Some(cfg) => cfg.clone(),
            None => platform_tls_config()?,
        };
        let tls_stream = connect_tls_stream(&self.config.gateway, tls_config).await?;
        let channel = cstp::connect_cstp(
            tls_stream,
            &self.config.gateway.host_header(),
            &self.config.cookie,
        )
        .await
        .map_err(|e| e.to_string())?;
        netstack::open_vpn_tcp(channel, host, port, handle).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustls::RootCertStore;
    use rustls::pki_types::PrivateKeyDer;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;
    use tokio_rustls::TlsAcceptor;

    #[test]
    fn parses_and_validates_gateway_urls() {
        let g = GatewayUrl::parse("vpn.example.test").unwrap();
        assert_eq!(g.host, "vpn.example.test");
        assert_eq!(g.port, 443);
        assert_eq!(g.path, "/");
        assert_eq!(g.full_url(), "https://vpn.example.test/");

        let g2 = GatewayUrl::parse("https://vpn.example.test:8443/group").unwrap();
        assert_eq!(g2.host_header(), "vpn.example.test:8443");
        assert_eq!(g2.path, "/group");

        let g3 = GatewayUrl::parse("https://vpn.example.test?group=corp").unwrap();
        assert_eq!(g3.host, "vpn.example.test");
        assert_eq!(g3.port, 443);
        assert_eq!(g3.path, "/?group=corp");

        assert!(GatewayUrl::parse("http://vpn.example.test").is_err());
        assert!(GatewayUrl::parse("https://user@vpn.example.test").is_err());
        assert!(g2.resolve_redirect("http://vpn.example.test/x").is_err());
        assert_eq!(
            g2.resolve_redirect("/next").unwrap().full_url(),
            "https://vpn.example.test:8443/next"
        );
        assert_eq!(
            g2.resolve_redirect("step2?a=1").unwrap().full_url(),
            "https://vpn.example.test:8443/step2?a=1"
        );
        assert_eq!(
            g2.resolve_redirect("?retry=1").unwrap().full_url(),
            "https://vpn.example.test:8443/group?retry=1"
        );
        assert_eq!(
            g2.resolve_redirect("//node2.example.test/auth")
                .unwrap()
                .full_url(),
            "https://node2.example.test/auth"
        );
        assert_eq!(
            g2.resolve_redirect("/+CSCOE+/saml?return=https://vpn.example.test/")
                .unwrap()
                .full_url(),
            "https://vpn.example.test:8443/+CSCOE+/saml?return=https://vpn.example.test/"
        );
        assert!(g2.resolve_redirect("ftp://vpn.example.test/bad").is_err());
    }

    #[tokio::test]
    async fn aggregate_auth_v2_end_to_end_over_localhost_tls() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
        let cert_der = cert.cert.der().clone();
        let key_der = PrivateKeyDer::Pkcs8(cert.signing_key.serialize_der().into());

        let provider = ring_provider();
        let server_cfg = rustls::ServerConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert_der.clone()], key_der)
            .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(server_cfg));

        let mut roots = RootCertStore::empty();
        roots.add(cert_der).unwrap();
        let client_cfg = Arc::new(
            ClientConfig::builder_with_provider(provider)
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        );

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            // Serve 3 sequential HTTPS POST requests: init -> init+cert-fail -> auth-reply.
            for step in 0..3 {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut tls = acceptor.accept(tcp).await.unwrap();
                let mut buf = vec![0u8; 4096];
                let n = tls.read(&mut buf).await.unwrap();
                let req = String::from_utf8_lossy(&buf[..n]).into_owned();

                let body = match step {
                    0 => {
                        assert!(req.contains("type=\"init\""));
                        assert!(!req.contains("client-cert-fail"));
                        r#"<?xml version="1.0" encoding="UTF-8"?><config-auth client="vpn" type="auth-request" aggregate-auth-version="2"><auth id="main"><client-cert-request></client-cert-request></auth></config-auth>"#
                    }
                    1 => {
                        assert!(req.contains("type=\"init\""));
                        assert!(req.contains("<client-cert-fail/>"));
                        r#"<?xml version="1.0" encoding="UTF-8"?><config-auth client="vpn" type="auth-request" aggregate-auth-version="2"><opaque is-for="sg"><tg>SAML</tg></opaque><auth id="main"><sso-v2-login>https://localhost/saml/login?a=1&#x26;b=2</sso-v2-login><sso-v2-login-final>https://localhost/saml/final</sso-v2-login-final><sso-v2-token-cookie-name>acSamlv2Token</sso-v2-token-cookie-name><sso-v2-error-cookie-name>acSamlv2Error</sso-v2-error-cookie-name><form action="/complete"><input type="sso" name="sso-token"></input></form></auth></config-auth>"#
                    }
                    _ => {
                        assert!(req.starts_with("POST /complete HTTP/1.1"));
                        assert!(req.contains("type=\"auth-reply\""));
                        assert!(req.contains("<opaque is-for=\"sg\"><tg>SAML</tg></opaque>"));
                        assert!(req.contains("<sso-token>saml-tok-999</sso-token>"));
                        r#"<?xml version="1.0" encoding="UTF-8"?><config-auth client="vpn" type="complete" aggregate-auth-version="2"><session-token>final-webvpn-cookie</session-token><auth id="success"/></config-auth>"#
                    }
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: {}\r\n\r\n{}",
                    body.len(),
                    body
                );
                tls.write_all(resp.as_bytes()).await.unwrap();
                tls.shutdown().await.unwrap();
            }
        });

        let gw = GatewayUrl::parse(&format!("https://localhost:{}", addr.port())).unwrap();
        let challenge = auth::begin_sso(&gw, client_cfg.clone()).await.unwrap();
        assert_eq!(challenge.login_url, "https://localhost/saml/login?a=1&b=2");
        assert_eq!(challenge.action_path, "/complete");
        assert_eq!(
            challenge.opaque_xml,
            r#"<opaque is-for="sg"><tg>SAML</tg></opaque>"#
        );

        // Cross-origin form action must be rejected before sending the SSO token.
        let cross_err = auth::finish_sso(
            &gw,
            "https://evil.example.test/steal",
            &challenge.opaque_xml,
            &challenge.sso_input_name,
            "saml-tok-999",
            challenge.group_select.as_deref(),
            &challenge.cookies,
            client_cfg.clone(),
        )
        .await
        .unwrap_err();
        assert!(
            cross_err.contains("cross-origin"),
            "unexpected error: {cross_err}"
        );

        let session = auth::finish_sso(
            &gw,
            &challenge.action_path,
            &challenge.opaque_xml,
            &challenge.sso_input_name,
            "saml-tok-999",
            challenge.group_select.as_deref(),
            &challenge.cookies,
            client_cfg,
        )
        .await
        .unwrap();
        assert_eq!(session.cookie, "final-webvpn-cookie");
        assert_eq!(
            session.gateway_url,
            format!("https://localhost:{}", addr.port())
        );
        server.await.unwrap();
    }

    #[tokio::test]
    async fn finish_sso_preserves_webvpn_cookie_from_same_origin_redirect() {
        let certified = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
        let cert_der = certified.cert.der().clone();
        let key_der = PrivateKeyDer::Pkcs8(certified.signing_key.serialize_der().into());

        let server_cfg = rustls::ServerConfig::builder_with_provider(ring_provider())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert_der.clone()], key_der)
            .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(server_cfg));

        let mut roots = RootCertStore::empty();
        roots.add(cert_der).unwrap();
        let client_cfg = Arc::new(
            ClientConfig::builder_with_provider(ring_provider())
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        );

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            for hop in 0..2 {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut tls = acceptor.accept(tcp).await.unwrap();
                let mut req_buf = vec![0u8; 4096];
                let n = tls.read(&mut req_buf).await.unwrap();
                let req = String::from_utf8_lossy(&req_buf[..n]);
                if hop == 0 {
                    assert!(req.starts_with("POST /sso-finish HTTP/1.1"));
                    let resp = "HTTP/1.1 302 Found\r\nLocation: /complete\r\nSet-Cookie: webvpn=redirect-issued-cookie; Path=/; Secure\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    tls.write_all(resp.as_bytes()).await.unwrap();
                } else {
                    assert!(req.starts_with("POST /complete HTTP/1.1"));
                    assert!(req.contains("Cookie: webvpn=redirect-issued-cookie"));
                    let xml = r#"<?xml version="1.0" encoding="UTF-8"?><config-auth client="vpn" type="complete"></config-auth>"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        xml.len(),
                        xml
                    );
                    tls.write_all(resp.as_bytes()).await.unwrap();
                }
                let _ = tls.shutdown().await;
            }
        });

        let gw = GatewayUrl::parse(&format!("https://localhost:{}/", addr.port())).unwrap();
        // A stale webvpn passed in initial_cookies must be ignored; the redirect-issued one wins.
        let stale = [auth::GatewayCookie {
            host: gw.host_header().to_ascii_lowercase(),
            name: "webvpn".to_string(),
            value: "stale-cookie".to_string(),
        }];
        let session = auth::finish_sso(
            &gw,
            "/sso-finish",
            r#"<opaque is-for="sg"><tg>SAML</tg></opaque>"#,
            "sso-token",
            "tok-123",
            None,
            &stale,
            client_cfg,
        )
        .await
        .unwrap();
        assert_eq!(session.cookie, "redirect-issued-cookie");
        server.await.unwrap();
    }

    #[tokio::test]
    async fn logout_cstp_sends_bye_and_accepts_401() {
        test_logout(true).await;
    }

    #[tokio::test]
    async fn logout_requires_gateway_confirmation() {
        test_logout(false).await;
    }

    async fn test_logout(confirm: bool) {
        let certified = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
        let cert_der = certified.cert.der().clone();
        let key_der = PrivateKeyDer::Pkcs8(certified.signing_key.serialize_der().into());

        let server_cfg = rustls::ServerConfig::builder_with_provider(ring_provider())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert_der.clone()], key_der)
            .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(server_cfg));

        let mut roots = RootCertStore::empty();
        roots.add(cert_der).unwrap();
        let client_cfg = Arc::new(
            ClientConfig::builder_with_provider(ring_provider())
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        );

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            // Connection 1: valid cookie -> 200 OK -> expect CSTP BYE frame.
            let (tcp, _) = listener.accept().await.unwrap();
            let mut tls = acceptor.accept(tcp).await.unwrap();
            let mut buf = vec![0u8; 4096];
            let n = tls.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.contains("CONNECT /CSCOSSLC/tunnel HTTP/1.1"));
            assert!(req.contains("Cookie: webvpn=active-cookie"));
            let resp = "HTTP/1.1 200 CONNECTED\r\nX-CSTP-Address: 10.10.0.2\r\nX-CSTP-Netmask: 255.255.255.255\r\nX-CSTP-MTU: 1300\r\n\r\n";
            tls.write_all(resp.as_bytes()).await.unwrap();
            tls.flush().await.unwrap();

            let mut reader = cstp::CstpFrameReader::new(tls);
            let pkt = reader.next_packet().await.unwrap();
            assert!(
                matches!(pkt, Some(cstp::CstpPacket::Disconnect(_))),
                "expected CSTP BYE, got {pkt:?}"
            );

            if !confirm {
                // A locally successful write is not evidence that the session was revoked.
                return;
            }
            // Confirm the active cookie is now rejected, then check an already expired one.
            for cookie in ["active-cookie", "expired-cookie"] {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut tls = acceptor.accept(tcp).await.unwrap();
                let n = tls.read(&mut buf).await.unwrap();
                assert!(
                    String::from_utf8_lossy(&buf[..n])
                        .contains(&format!("Cookie: webvpn={cookie}"))
                );
                tls.write_all(
                    b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                )
                .await
                .unwrap();
                let _ = tls.shutdown().await;
            }
        });

        let gw = GatewayUrl::parse(&format!("https://localhost:{}", addr.port())).unwrap();
        let result = logout_cstp(&gw, "active-cookie", client_cfg.clone()).await;
        if confirm {
            result.unwrap();
            logout_cstp(&gw, "expired-cookie", client_cfg)
                .await
                .unwrap();
        } else {
            assert!(result.is_err(), "logout succeeded without confirmation");
        }
        server.await.unwrap();
    }
}
