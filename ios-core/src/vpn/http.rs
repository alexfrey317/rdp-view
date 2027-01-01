use std::io;
use std::pin::Pin;
use std::task::{Context, Poll};

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_BODY_BYTES: usize = 512 * 1024;

/// Buffered wrapper over an async stream that preserves leftover bytes after
/// HTTP headers are parsed (essential when upgrading to CSTP binary framing).
pub struct BufferedStream<S> {
    inner: S,
    buf: Vec<u8>,
    pos: usize,
}

impl<S> BufferedStream<S> {
    pub fn new(inner: S) -> Self {
        Self {
            inner,
            buf: Vec::new(),
            pos: 0,
        }
    }

    fn buffered(&self) -> &[u8] {
        &self.buf[self.pos..]
    }

    fn consume(&mut self, n: usize) {
        self.pos += n;
        if self.pos >= self.buf.len() {
            self.buf.clear();
            self.pos = 0;
        } else if self.pos >= 4096 {
            self.buf.drain(..self.pos);
            self.pos = 0;
        }
    }

    /// Reads until `\r\n\r\n` (inclusive) and returns the header bytes, leaving
    /// any bytes that arrived after the header block buffered for subsequent reads.
    pub async fn read_until_header_end(&mut self) -> Result<Vec<u8>, String>
    where
        S: AsyncRead + Unpin,
    {
        let mut scratch = [0u8; 4096];
        loop {
            if let Some(end) = find_header_end(self.buffered()) {
                let head = self.buffered()[..end].to_vec();
                self.consume(end);
                return Ok(head);
            }
            if self.buffered().len() >= MAX_HEADER_BYTES {
                return Err("HTTP response headers too large".to_string());
            }
            match self.inner.read(&mut scratch).await {
                Ok(0) => {
                    // Some VPN gateways terminate TLS right after an error header block.
                    if let Some(end) = find_header_end(self.buffered()) {
                        let head = self.buffered()[..end].to_vec();
                        self.consume(end);
                        return Ok(head);
                    }
                    if !self.buffered().is_empty() {
                        let head = self.buffered().to_vec();
                        self.buf.clear();
                        self.pos = 0;
                        return Ok(head);
                    }
                    return Err("connection closed before HTTP response headers".to_string());
                }
                Ok(n) => self.buf.extend_from_slice(&scratch[..n]),
                Err(e) if is_tls_unclean_eof(&e) && !self.buffered().is_empty() => {
                    let head = self.buffered().to_vec();
                    self.buf.clear();
                    self.pos = 0;
                    return Ok(head);
                }
                Err(e) => return Err(format!("HTTP header read failed: {e}")),
            }
        }
    }

    async fn read_line(&mut self, max_len: usize) -> Result<String, String>
    where
        S: AsyncRead + Unpin,
    {
        let mut scratch = [0u8; 2048];
        loop {
            if let Some(idx) = self.buffered().windows(2).position(|w| w == b"\r\n") {
                let line = String::from_utf8_lossy(&self.buffered()[..idx]).into_owned();
                self.consume(idx + 2);
                return Ok(line);
            }
            if self.buffered().len() >= max_len {
                return Err("HTTP line too long".to_string());
            }
            match self.inner.read(&mut scratch).await {
                Ok(0) => return Err("unexpected EOF reading HTTP line".to_string()),
                Ok(n) => self.buf.extend_from_slice(&scratch[..n]),
                Err(e) => return Err(format!("HTTP line read failed: {e}")),
            }
        }
    }

    async fn read_exact_bytes(&mut self, len: usize) -> Result<Vec<u8>, String>
    where
        S: AsyncRead + Unpin,
    {
        let mut out = Vec::with_capacity(len);
        let take = self.buffered().len().min(len);
        if take > 0 {
            out.extend_from_slice(&self.buffered()[..take]);
            self.consume(take);
        }
        if out.len() < len {
            let start = out.len();
            out.resize(len, 0);
            self.inner
                .read_exact(&mut out[start..])
                .await
                .map_err(|e| format!("HTTP body read failed: {e}"))?;
        }
        Ok(out)
    }

    async fn read_to_eof(&mut self, max_bytes: usize) -> Result<Vec<u8>, String>
    where
        S: AsyncRead + Unpin,
    {
        let mut out = Vec::new();
        if !self.buffered().is_empty() {
            if self.buffered().len() > max_bytes {
                return Err("HTTP response body too large".to_string());
            }
            out.extend_from_slice(self.buffered());
            self.buf.clear();
            self.pos = 0;
        }
        let mut scratch = [0u8; 4096];
        loop {
            match self.inner.read(&mut scratch).await {
                Ok(0) => return Ok(out),
                Ok(n) => {
                    if out.len() + n > max_bytes {
                        return Err("HTTP response body too large".to_string());
                    }
                    out.extend_from_slice(&scratch[..n]);
                }
                Err(e) if is_tls_unclean_eof(&e) => return Ok(out),
                Err(e) => return Err(format!("HTTP body read failed: {e}")),
            }
        }
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for BufferedStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if !self.buffered().is_empty() {
            let take = self.buffered().len().min(buf.remaining());
            buf.put_slice(&self.buffered()[..take]);
            self.consume(take);
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for BufferedStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[derive(Debug, Clone)]
pub struct HttpResponseHead {
    pub status: u16,
    pub reason: String,
    pub headers: Vec<(String, String)>,
}

impl HttpResponseHead {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    pub fn headers_named(&self, name: &str) -> Vec<&str> {
        self.headers
            .iter()
            .filter(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
            .collect()
    }

    pub fn cookie(&self, name: &str) -> Option<String> {
        for raw in self.headers_named("set-cookie") {
            let first = raw.split(';').next().unwrap_or("").trim();
            if let Some((k, v)) = first.split_once('=')
                && k.trim() == name
                && !v.trim().is_empty()
            {
                return Some(v.trim().to_string());
            }
        }
        None
    }
}

#[derive(Debug, Clone)]
pub struct HttpResponse {
    pub head: HttpResponseHead,
    pub body: Vec<u8>,
}

pub fn parse_response_head(raw: &[u8]) -> Result<HttpResponseHead, String> {
    let text = String::from_utf8_lossy(raw);
    let mut lines = text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| "empty HTTP response".to_string())?;
    let mut parts = status_line.splitn(3, ' ');
    let version = parts
        .next()
        .ok_or_else(|| "malformed HTTP status line".to_string())?;
    if !version.starts_with("HTTP/1.") {
        return Err(format!("unexpected HTTP version: {version}"));
    }
    let status_str = parts
        .next()
        .ok_or_else(|| "missing HTTP status code".to_string())?;
    let status: u16 = status_str
        .parse()
        .map_err(|_| format!("invalid HTTP status code: {status_str}"))?;
    let reason = parts.next().unwrap_or("").trim().to_string();

    let mut headers = Vec::new();
    for line in lines {
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            headers.push((name.trim().to_string(), value.trim().to_string()));
        }
    }

    Ok(HttpResponseHead {
        status,
        reason,
        headers,
    })
}

pub async fn write_http_request<S: AsyncWrite + Unpin>(
    stream: &mut S,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> Result<(), String> {
    validate_header_token(method, "method")?;
    validate_header_token(path, "path")?;

    let mut req = Vec::with_capacity(256 + body.len());
    req.extend_from_slice(method.as_bytes());
    req.push(b' ');
    req.extend_from_slice(path.as_bytes());
    req.extend_from_slice(b" HTTP/1.1\r\n");
    for (k, v) in headers {
        validate_header_token(k, "header name")?;
        validate_header_token(v, "header value")?;
        req.extend_from_slice(k.as_bytes());
        req.extend_from_slice(b": ");
        req.extend_from_slice(v.as_bytes());
        req.extend_from_slice(b"\r\n");
    }
    req.extend_from_slice(b"\r\n");
    req.extend_from_slice(body);

    stream
        .write_all(&req)
        .await
        .map_err(|e| format!("HTTP request write failed: {e}"))?;
    stream
        .flush()
        .await
        .map_err(|e| format!("HTTP request flush failed: {e}"))?;
    Ok(())
}

pub async fn read_http_response<S: AsyncRead + Unpin>(
    stream: &mut BufferedStream<S>,
) -> Result<HttpResponse, String> {
    let raw_head = stream.read_until_header_end().await?;
    let head = parse_response_head(&raw_head)?;

    let body = if head.status == 204 || head.status == 304 {
        Vec::new()
    } else if head
        .headers_named("transfer-encoding")
        .iter()
        .any(|v| v.to_ascii_lowercase().contains("chunked"))
    {
        read_chunked_body(stream).await?
    } else if let Some(cl) = head.header("content-length") {
        let len: usize = cl
            .parse()
            .map_err(|_| format!("invalid Content-Length: {cl}"))?;
        if len > MAX_BODY_BYTES {
            return Err(format!("HTTP response body too large ({len} bytes)"));
        }
        stream.read_exact_bytes(len).await?
    } else {
        stream.read_to_eof(MAX_BODY_BYTES).await?
    };

    Ok(HttpResponse { head, body })
}

async fn read_chunked_body<S: AsyncRead + Unpin>(
    stream: &mut BufferedStream<S>,
) -> Result<Vec<u8>, String> {
    let mut body = Vec::new();
    loop {
        let size_line = stream.read_line(4096).await?;
        let hex = size_line.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(hex, 16)
            .map_err(|_| format!("invalid HTTP chunk size: {size_line}"))?;
        if size == 0 {
            loop {
                let trailer = stream.read_line(4096).await?;
                if trailer.is_empty() {
                    break;
                }
            }
            return Ok(body);
        }
        if size > MAX_BODY_BYTES.saturating_sub(body.len()) {
            return Err("chunked HTTP response body too large".to_string());
        }
        let chunk = stream.read_exact_bytes(size).await?;
        body.extend_from_slice(&chunk);
        let crlf = stream.read_exact_bytes(2).await?;
        if crlf != b"\r\n" {
            return Err("malformed HTTP chunk terminator".to_string());
        }
    }
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n").map(|i| i + 4)
}

fn validate_header_token(val: &str, label: &str) -> Result<(), String> {
    if val.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
        return Err(format!("invalid control character in HTTP {label}"));
    }
    Ok(())
}

pub fn is_tls_unclean_eof(e: &io::Error) -> bool {
    e.kind() == io::ErrorKind::UnexpectedEof
        || e.kind() == io::ErrorKind::ConnectionReset
        || e.to_string().contains("close_notify")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn chunked_response_and_leftover_bytes() {
        let (mut client, mut server) = tokio::io::duplex(4096);
        let writer = tokio::spawn(async move {
            server
                .write_all(
                    b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nSet-Cookie: webvpn=abc123; path=/; secure\r\n\r\n5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
                )
                .await
                .unwrap();
        });

        let mut buffered = BufferedStream::new(&mut client);
        let resp = read_http_response(&mut buffered).await.unwrap();
        writer.await.unwrap();

        assert_eq!(resp.head.status, 200);
        assert_eq!(resp.body, b"hello world");
        assert_eq!(resp.head.cookie("webvpn").as_deref(), Some("abc123"));
    }

    #[tokio::test]
    async fn header_read_preserves_trailing_binary_stream() {
        let (mut client, mut server) = tokio::io::duplex(4096);
        let writer = tokio::spawn(async move {
            server
                .write_all(
                    b"HTTP/1.1 200 CONNECTED\r\nX-CSTP-MTU: 1300\r\n\r\nSTF\x01\x00\x00\x07\x00",
                )
                .await
                .unwrap();
        });

        let mut buffered = BufferedStream::new(&mut client);
        let raw_head = buffered.read_until_header_end().await.unwrap();
        let head = parse_response_head(&raw_head).unwrap();
        assert_eq!(head.status, 200);
        assert_eq!(head.header("x-cstp-mtu"), Some("1300"));

        let mut trailing = [0u8; 8];
        buffered.read_exact(&mut trailing).await.unwrap();
        assert_eq!(&trailing, b"STF\x01\x00\x00\x07\x00");
        writer.await.unwrap();
    }

    #[tokio::test]
    async fn chunked_response_rejects_overflowing_chunk_length() {
        let raw =
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\nffffffffffffffff\r\n";
        let mut s = BufferedStream::new(std::io::Cursor::new(raw.to_vec()));
        let err = read_http_response(&mut s).await.unwrap_err();
        assert!(err.contains("too large"), "unexpected error: {err}");
    }

    #[tokio::test]
    async fn rejects_crlf_injection_in_request() {
        let (mut client, _server) = tokio::io::duplex(1024);
        let err = write_http_request(
            &mut client,
            "CONNECT",
            "/CSCOSSLC/tunnel",
            &[("Cookie", "webvpn=ok\r\nX-Injected: 1")],
            b"",
        )
        .await
        .unwrap_err();
        assert!(err.contains("control character"));
    }
}
