use std::fmt;
use std::net::Ipv4Addr;

#[cfg(test)]
use tokio::io::AsyncWriteExt;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};

use super::auth::USER_AGENT;
use super::http::{BufferedStream, is_tls_unclean_eof, parse_response_head, write_http_request};

pub const CSTP_MAGIC: [u8; 4] = [b'S', b'T', b'F', 0x01];
pub const CSTP_HEADER_LEN: usize = 8;
pub const MAX_CSTP_PAYLOAD: usize = 16 * 1024;

pub const AC_PKT_DATA: u8 = 0x00;
pub const AC_PKT_DPD_OUT: u8 = 0x03;
pub const AC_PKT_DPD_RESP: u8 = 0x04;
pub const AC_PKT_DISCONN: u8 = 0x05;
pub const AC_PKT_KEEPALIVE: u8 = 0x07;
pub const AC_PKT_COMPRESSED: u8 = 0x08;
pub const AC_PKT_TERM_SERVER: u8 = 0x09;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CstpConfig {
    pub address: Ipv4Addr,
    pub netmask: Ipv4Addr,
    pub prefix_len: u8,
    pub dns_servers: Vec<Ipv4Addr>,
    pub default_domain: Option<String>,
    pub split_dns: Vec<String>,
    pub mtu: usize,
    pub dpd_secs: u64,
    pub keepalive_secs: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CstpError {
    AuthExpired(String),
    ServerUnavailable(String),
    Protocol(String),
    Io(String),
}

impl fmt::Display for CstpError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CstpError::AuthExpired(_) => write!(f, "vpn auth expired"),
            CstpError::ServerUnavailable(m) => write!(f, "vpn server unavailable: {m}"),
            CstpError::Protocol(m) => write!(f, "vpn protocol: {m}"),
            CstpError::Io(m) => write!(f, "vpn transport: {m}"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CstpPacket {
    Data(Vec<u8>),
    DpdReq(Vec<u8>),
    DpdResp(Vec<u8>),
    Disconnect(String),
    Keepalive,
    TerminateServer,
}

pub struct CstpChannel<S> {
    pub stream: BufferedStream<S>,
    pub config: CstpConfig,
}

pub async fn connect_cstp<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    host_header: &str,
    cookie: &str,
) -> Result<CstpChannel<S>, CstpError> {
    let mut buffered = BufferedStream::new(stream);
    let cookie_header = format!("webvpn={cookie}");
    let headers = [
        ("Host", host_header),
        ("User-Agent", USER_AGENT),
        ("Cookie", cookie_header.as_str()),
        ("X-CSTP-Version", "1"),
        ("X-CSTP-Hostname", "rdpview-ios"),
        ("X-CSTP-Protocol", "Copyright (c) 2004 Cisco Systems, Inc."),
        ("X-CSTP-Base-MTU", "1406"),
        ("X-CSTP-MTU", "1300"),
        ("X-CSTP-Address-Type", "IPv4"),
    ];
    let raw_head = tokio::time::timeout(std::time::Duration::from_secs(20), async {
        write_http_request(&mut buffered, "CONNECT", "/CSCOSSLC/tunnel", &headers, b"")
            .await
            .map_err(CstpError::Io)?;
        buffered
            .read_until_header_end()
            .await
            .map_err(CstpError::Io)
    })
    .await
    .map_err(|_| CstpError::Io("timed out negotiating CSTP tunnel".to_string()))??;
    let head = parse_response_head(&raw_head).map_err(CstpError::Protocol)?;

    let x_reason = head
        .header("x-reason")
        .unwrap_or(head.reason.as_str())
        .to_string();

    match head.status {
        200 => {}
        401 | 403 => return Err(CstpError::AuthExpired(x_reason)),
        503 => return Err(CstpError::ServerUnavailable(x_reason)),
        code => {
            return Err(CstpError::Protocol(format!(
                "CSTP CONNECT failed with HTTP {code} ({x_reason})"
            )));
        }
    }

    if let Some(enc) = head.header("x-cstp-content-encoding") {
        let lower = enc.trim().to_ascii_lowercase();
        if !lower.is_empty() && lower != "none" && lower != "identity" {
            return Err(CstpError::Protocol(format!(
                "unsupported CSTP compression: {enc}"
            )));
        }
    }

    let address: Ipv4Addr = head
        .header("x-cstp-address")
        .ok_or_else(|| CstpError::Protocol("missing X-CSTP-Address".to_string()))?
        .trim()
        .parse()
        .map_err(|_| CstpError::Protocol("invalid X-CSTP-Address".to_string()))?;

    let netmask: Ipv4Addr = head
        .header("x-cstp-netmask")
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(Ipv4Addr::new(255, 255, 255, 255));
    let prefix_len = netmask_to_prefix(netmask);

    let mut dns_servers = Vec::new();
    for raw in head.headers_named("x-cstp-dns") {
        for token in raw.split(|c: char| c.is_ascii_whitespace() || c == ',') {
            if let Ok(ip) = token.trim().parse::<Ipv4Addr>()
                && !dns_servers.contains(&ip)
            {
                dns_servers.push(ip);
            }
        }
    }

    let default_domain = head
        .header("x-cstp-default-domain")
        .map(|s| s.trim().trim_matches('.').to_string())
        .filter(|s| !s.is_empty());

    let mut split_dns = Vec::new();
    for raw in head.headers_named("x-cstp-split-dns") {
        for token in raw.split(|c: char| c.is_ascii_whitespace() || c == ',') {
            let domain = token.trim().trim_matches('.').to_string();
            if !domain.is_empty()
                && !split_dns
                    .iter()
                    .any(|d: &String| d.eq_ignore_ascii_case(&domain))
            {
                split_dns.push(domain);
            }
        }
    }

    let mtu = head
        .header("x-cstp-mtu")
        .and_then(|s| s.trim().parse::<usize>().ok())
        .unwrap_or(1300)
        .clamp(576, 1500);

    let dpd_secs = head
        .header("x-cstp-dpd")
        .and_then(|s| s.trim().parse::<u64>().ok())
        .map(|v| if v == 0 { 0 } else { v.max(10) })
        .unwrap_or(30);

    let keepalive_secs = head
        .header("x-cstp-keepalive")
        .and_then(|s| s.trim().parse::<u64>().ok())
        .map(|v| if v == 0 { 0 } else { v.max(5) })
        .unwrap_or(20);

    Ok(CstpChannel {
        stream: buffered,
        config: CstpConfig {
            address,
            netmask,
            prefix_len,
            dns_servers,
            default_domain,
            split_dns,
            mtu,
            dpd_secs,
            keepalive_secs,
        },
    })
}

pub fn netmask_to_prefix(mask: Ipv4Addr) -> u8 {
    let bits = u32::from(mask);
    let ones = bits.leading_ones();
    if bits.trailing_zeros() + ones == 32 {
        ones as u8
    } else {
        32
    }
}

pub fn encode_frame(pkt_type: u8, payload: &[u8]) -> Result<Vec<u8>, String> {
    if payload.len() > MAX_CSTP_PAYLOAD {
        return Err(format!("CSTP payload too large ({} bytes)", payload.len()));
    }
    let len = payload.len() as u16;
    let mut out = Vec::with_capacity(CSTP_HEADER_LEN + payload.len());
    out.extend_from_slice(&CSTP_MAGIC);
    out.extend_from_slice(&len.to_be_bytes());
    out.push(pkt_type);
    out.push(0x00);
    out.extend_from_slice(payload);
    Ok(out)
}

pub fn encode_bye(reason: &str) -> Vec<u8> {
    let mut payload = Vec::with_capacity(1 + reason.len());
    payload.push(0xb0);
    payload.extend_from_slice(reason.as_bytes());
    encode_frame(AC_PKT_DISCONN, &payload).expect("short bye payload")
}

/// Cancellation-safe CSTP frame reader. Only awaits a single `AsyncRead::read`,
/// preserving partial bytes inside `buf` across `tokio::select!` cancellations.
pub struct CstpFrameReader<R> {
    reader: R,
    buf: Vec<u8>,
    pos: usize,
}

impl<R: AsyncRead + Unpin> CstpFrameReader<R> {
    pub fn new(reader: R) -> Self {
        Self {
            reader,
            buf: Vec::with_capacity(4096),
            pos: 0,
        }
    }

    pub async fn next_packet(&mut self) -> Result<Option<CstpPacket>, String> {
        let mut scratch = [0u8; 4096];
        loop {
            if let Some(pkt) = self.try_decode_frame()? {
                return Ok(Some(pkt));
            }
            match self.reader.read(&mut scratch).await {
                Ok(0) => {
                    if self.pos < self.buf.len() {
                        return Err("truncated CSTP frame at EOF".to_string());
                    }
                    return Ok(None);
                }
                Ok(n) => self.buf.extend_from_slice(&scratch[..n]),
                Err(e) if is_tls_unclean_eof(&e) => {
                    if self.pos < self.buf.len() {
                        return Err("truncated CSTP frame on peer close".to_string());
                    }
                    return Ok(None);
                }
                Err(e) => return Err(format!("CSTP read error: {e}")),
            }
        }
    }

    fn try_decode_frame(&mut self) -> Result<Option<CstpPacket>, String> {
        let avail = &self.buf[self.pos..];
        if avail.len() < CSTP_HEADER_LEN {
            return Ok(None);
        }
        if avail[0..4] != CSTP_MAGIC {
            return Err(format!("invalid CSTP frame magic: {:02x?}", &avail[0..4]));
        }
        let payload_len = u16::from_be_bytes([avail[4], avail[5]]) as usize;
        let pkt_type = avail[6];
        let reserved = avail[7];
        if reserved != 0 {
            return Err(format!("unexpected CSTP reserved byte: 0x{reserved:02x}"));
        }
        if payload_len > MAX_CSTP_PAYLOAD {
            return Err(format!("CSTP payload exceeds limit ({payload_len} bytes)"));
        }
        let total = CSTP_HEADER_LEN + payload_len;
        if avail.len() < total {
            return Ok(None);
        }
        let payload = avail[CSTP_HEADER_LEN..total].to_vec();
        self.pos += total;
        if self.pos >= self.buf.len() {
            self.buf.clear();
            self.pos = 0;
        } else if self.pos >= 8192 {
            self.buf.drain(..self.pos);
            self.pos = 0;
        }

        match pkt_type {
            AC_PKT_DATA => Ok(Some(CstpPacket::Data(payload))),
            AC_PKT_DPD_OUT => Ok(Some(CstpPacket::DpdReq(payload))),
            AC_PKT_DPD_RESP => Ok(Some(CstpPacket::DpdResp(payload))),
            AC_PKT_DISCONN => {
                let reason = if payload.len() > 1 {
                    String::from_utf8_lossy(&payload[1..]).into_owned()
                } else {
                    String::new()
                };
                Ok(Some(CstpPacket::Disconnect(reason)))
            }
            AC_PKT_KEEPALIVE => Ok(Some(CstpPacket::Keepalive)),
            AC_PKT_COMPRESSED => Err("unexpected compressed CSTP packet".to_string()),
            AC_PKT_TERM_SERVER => Ok(Some(CstpPacket::TerminateServer)),
            other => Err(format!("unknown CSTP packet type: 0x{other:02x}")),
        }
    }
}

#[cfg(test)]
pub async fn write_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    pkt_type: u8,
    payload: &[u8],
) -> Result<(), String> {
    let frame = encode_frame(pkt_type, payload)?;
    writer
        .write_all(&frame)
        .await
        .map_err(|e| format!("CSTP write failed: {e}"))?;
    writer
        .flush()
        .await
        .map_err(|e| format!("CSTP flush failed: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn connect_cstp_parses_headers_and_preserves_first_frame() {
        let (client, mut server) = tokio::io::duplex(8192);
        let server_task = tokio::spawn(async move {
            let mut req = [0u8; 1024];
            let n = server.read(&mut req).await.unwrap();
            let req_str = String::from_utf8_lossy(&req[..n]);
            assert!(req_str.starts_with("CONNECT /CSCOSSLC/tunnel HTTP/1.1\r\n"));
            assert!(req_str.contains("Cookie: webvpn=test-cookie\r\n"));
            assert!(req_str.contains("X-CSTP-Version: 1\r\n"));

            let mut resp = b"HTTP/1.1 200 CONNECTED\r\n\
                X-CSTP-Address: 10.200.1.50\r\n\
                X-CSTP-Netmask: 255.255.255.0\r\n\
                X-CSTP-DNS: 10.200.0.10\r\n\
                X-CSTP-DNS: 10.200.0.11\r\n\
                X-CSTP-Default-Domain: corp.example\r\n\
                X-CSTP-Split-DNS: lab.example, corp.example\r\n\
                X-CSTP-MTU: 1280\r\n\
                X-CSTP-DPD: 45\r\n\
                X-CSTP-Keepalive: 25\r\n\r\n"
                .to_vec();
            resp.extend_from_slice(&encode_frame(AC_PKT_DATA, &[0x45, 0x00, 0x00, 0x14]).unwrap());
            resp.extend_from_slice(&encode_frame(AC_PKT_DPD_OUT, b"ping").unwrap());
            server.write_all(&resp).await.unwrap();
        });

        let ch = connect_cstp(client, "vpn.example.test", "test-cookie")
            .await
            .unwrap();
        assert_eq!(ch.config.address, Ipv4Addr::new(10, 200, 1, 50));
        assert_eq!(ch.config.prefix_len, 24);
        assert_eq!(
            ch.config.dns_servers,
            vec![Ipv4Addr::new(10, 200, 0, 10), Ipv4Addr::new(10, 200, 0, 11)]
        );
        assert_eq!(ch.config.default_domain.as_deref(), Some("corp.example"));
        assert_eq!(ch.config.split_dns, vec!["lab.example", "corp.example"]);
        assert_eq!(ch.config.mtu, 1280);
        assert_eq!(ch.config.dpd_secs, 45);
        assert_eq!(ch.config.keepalive_secs, 25);

        let mut reader = CstpFrameReader::new(ch.stream);
        assert_eq!(
            reader.next_packet().await.unwrap(),
            Some(CstpPacket::Data(vec![0x45, 0x00, 0x00, 0x14]))
        );
        assert_eq!(
            reader.next_packet().await.unwrap(),
            Some(CstpPacket::DpdReq(b"ping".to_vec()))
        );
        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn connect_cstp_401_maps_to_auth_expired() {
        let (client, mut server) = tokio::io::duplex(2048);
        tokio::spawn(async move {
            let mut req = [0u8; 1024];
            let _ = server.read(&mut req).await;
            let _ = server
                .write_all(b"HTTP/1.1 401 Unauthorized\r\nX-Reason: Auth error\r\n\r\n")
                .await;
        });

        let err = connect_cstp(client, "vpn.example.test", "expired")
            .await
            .err()
            .unwrap();
        assert!(matches!(err, CstpError::AuthExpired(_)));
        assert_eq!(err.to_string(), "vpn auth expired");
    }

    #[tokio::test]
    async fn frame_reader_handles_byte_by_byte_fragmentation() {
        let (client, mut server) = tokio::io::duplex(128);
        let frame = encode_frame(AC_PKT_DATA, b"hello-vpn-payload").unwrap();
        let bye = encode_bye("user requested");
        tokio::spawn(async move {
            for b in frame.iter().chain(bye.iter()) {
                server.write_all(&[*b]).await.unwrap();
                tokio::task::yield_now().await;
            }
        });

        let mut reader = CstpFrameReader::new(client);
        assert_eq!(
            reader.next_packet().await.unwrap(),
            Some(CstpPacket::Data(b"hello-vpn-payload".to_vec()))
        );
        assert_eq!(
            reader.next_packet().await.unwrap(),
            Some(CstpPacket::Disconnect("user requested".to_string()))
        );
        assert_eq!(reader.next_packet().await.unwrap(), None);
    }
}
