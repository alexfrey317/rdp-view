use std::collections::VecDeque;
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::{Duration, Instant as StdInstant};

use smoltcp::iface::{Config as IfaceConfig, Interface, SocketSet};
use smoltcp::phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken};
use smoltcp::socket::tcp::{self, Socket as TcpSocket, SocketBuffer as TcpSocketBuffer};
use smoltcp::socket::udp::{PacketBuffer as UdpPacketBuffer, PacketMetadata, Socket as UdpSocket};
use smoltcp::time::{Duration as SmolDuration, Instant as SmolInstant};
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr, IpEndpoint};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadBuf};

use super::cstp::{
    AC_PKT_DATA, AC_PKT_DPD_OUT, AC_PKT_DPD_RESP, AC_PKT_KEEPALIVE, CstpChannel, CstpConfig,
    CstpFrameReader, CstpPacket, encode_bye, encode_frame,
};
use super::dns::{DnsReply, build_a_query, candidate_names, parse_a_response};
use crate::session::{ConnectedStream, SessionHandle};

const TCP_BUF_SIZE: usize = 128 * 1024;
const APP_DUPLEX_SIZE: usize = 256 * 1024;
const MAX_PENDING_APP_BYTES: usize = 128 * 1024;
const TCP_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const DNS_ATTEMPT_TIMEOUT: Duration = Duration::from_secs(2);
const DNS_ATTEMPTS_PER_SERVER: usize = 2;

/// Virtual userspace TCP stream backed by a CSTP + `smoltcp` background driver.
pub struct VpnStream {
    inner: DuplexStream,
}

impl AsyncRead for VpnStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for VpnStream {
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

struct ChannelDevice {
    mtu: usize,
    rx_queue: VecDeque<Vec<u8>>,
    tx_queue: VecDeque<Vec<u8>>,
}

impl ChannelDevice {
    fn new(mtu: usize) -> Self {
        Self {
            mtu,
            rx_queue: VecDeque::new(),
            tx_queue: VecDeque::new(),
        }
    }

    fn push_rx(&mut self, pkt: Vec<u8>) {
        if self.rx_queue.len() < 512 {
            self.rx_queue.push_back(pkt);
        }
    }

    fn pop_tx(&mut self) -> Option<Vec<u8>> {
        self.tx_queue.pop_front()
    }
}

struct VecRxToken(Vec<u8>);

impl RxToken for VecRxToken {
    fn consume<R, F>(self, f: F) -> R
    where
        F: FnOnce(&[u8]) -> R,
    {
        f(&self.0)
    }
}

struct VecTxToken<'a>(&'a mut VecDeque<Vec<u8>>);

impl<'a> TxToken for VecTxToken<'a> {
    fn consume<R, F>(self, len: usize, f: F) -> R
    where
        F: FnOnce(&mut [u8]) -> R,
    {
        let mut buf = vec![0u8; len];
        let res = f(&mut buf);
        self.0.push_back(buf);
        res
    }
}

impl Device for ChannelDevice {
    type RxToken<'a> = VecRxToken;
    type TxToken<'a> = VecTxToken<'a>;

    fn receive(
        &mut self,
        _timestamp: SmolInstant,
    ) -> Option<(Self::RxToken<'_>, Self::TxToken<'_>)> {
        let pkt = self.rx_queue.pop_front()?;
        Some((VecRxToken(pkt), VecTxToken(&mut self.tx_queue)))
    }

    fn transmit(&mut self, _timestamp: SmolInstant) -> Option<Self::TxToken<'_>> {
        Some(VecTxToken(&mut self.tx_queue))
    }

    fn capabilities(&self) -> DeviceCapabilities {
        let mut caps = DeviceCapabilities::default();
        caps.medium = Medium::Ip;
        caps.max_transmission_unit = self.mtu;
        caps
    }
}

fn smol_now(epoch: StdInstant) -> SmolInstant {
    SmolInstant::from_millis(epoch.elapsed().as_millis() as i64)
}

fn create_interface(
    config: &CstpConfig,
    device: &mut ChannelDevice,
    now: SmolInstant,
) -> Interface {
    let mut iface_cfg = IfaceConfig::new(HardwareAddress::Ip);
    iface_cfg.random_seed = rand::random();
    let mut iface = Interface::new(iface_cfg, device, now);
    iface.update_ip_addrs(|addrs| {
        let _ = addrs.push(IpCidr::new(
            IpAddress::Ipv4(config.address),
            config.prefix_len,
        ));
    });
    let gateway = if config.address == Ipv4Addr::new(0, 0, 0, 1) {
        Ipv4Addr::new(0, 0, 0, 2)
    } else {
        Ipv4Addr::new(0, 0, 0, 1)
    };
    let _ = iface.routes_mut().add_default_ipv4_route(gateway);
    iface
}

fn vpn_tcp_socket() -> TcpSocket<'static> {
    let mut socket = TcpSocket::new(
        TcpSocketBuffer::new(vec![0u8; TCP_BUF_SIZE]),
        TcpSocketBuffer::new(vec![0u8; TCP_BUF_SIZE]),
    );
    socket.set_nagle_enabled(false);
    // A peer using Nagle can hold its next small RDP write until we ACK.
    socket.set_ack_delay(None);

    socket.set_keep_alive(Some(SmolDuration::from_secs(30)));
    socket.set_timeout(Some(SmolDuration::from_secs(45)));
    socket
}

struct ByeOutcomeGuard(Arc<SessionHandle>);

impl Drop for ByeOutcomeGuard {
    fn drop(&mut self) {
        self.0.mark_vpn_bye_outcome(false);
    }
}

pub async fn open_vpn_tcp<S>(
    channel: CstpChannel<S>,
    target_host: &str,
    target_port: u16,
    handle: &Arc<SessionHandle>,
) -> Result<ConnectedStream<VpnStream>, String>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let target_host = target_host.to_string();
    let bg_handle = handle.clone();
    bg_handle.mark_vpn_tunnel_spawned();

    // Run DNS + virtual TCP setup inside the spawned tunnel task so cancelling the
    // outer session future during setup still lets this task send CSTP BYE cleanly.
    tokio::spawn(async move {
        let _bye_guard = ByeOutcomeGuard(bg_handle.clone());
        let epoch = StdInstant::now();
        let config = channel.config;
        let (raw_reader, mut cstp_writer) = tokio::io::split(channel.stream);
        let mut cstp_reader = CstpFrameReader::new(raw_reader);

        let mut device = ChannelDevice::new(config.mtu);
        let mut iface = create_interface(&config, &mut device, smol_now(epoch));
        let mut sockets = SocketSet::new(vec![]);

        let target_ip = if let Ok(ip) = target_host.trim().parse::<Ipv4Addr>() {
            ip
        } else {
            bg_handle.set_status("resolving workstation");
            match resolve_host_in_tunnel(
                &target_host,
                &config,
                epoch,
                &mut iface,
                &mut device,
                &mut sockets,
                &mut cstp_reader,
                &mut cstp_writer,
                &bg_handle,
            )
            .await
            {
                Ok(ip) => ip,
                Err(e) => {
                    if bg_handle.is_stopped()
                        && !e.contains("timed out writing")
                        && !e.contains("CSTP write")
                    {
                        send_bye_if_needed(&mut cstp_writer, &bg_handle).await;
                    }
                    let _ = ready_tx.send(Err(e));
                    return;
                }
            }
        };

        bg_handle.set_status("connecting tcp");

        let mut tcp_sock = vpn_tcp_socket();
        let local_port = 49152 + (rand::random::<u16>() % 16383);
        if let Err(e) = tcp_sock.connect(
            iface.context(),
            (IpAddress::Ipv4(target_ip), target_port),
            local_port,
        ) {
            if bg_handle.is_stopped() {
                send_bye_if_needed(&mut cstp_writer, &bg_handle).await;
            }
            let _ = ready_tx.send(Err(format!("virtual TCP connect failed: {e}")));
            return;
        }
        let tcp_handle = sockets.add(tcp_sock);

        let deadline = tokio::time::Instant::now() + TCP_CONNECT_TIMEOUT;
        loop {
            iface.poll(smol_now(epoch), &mut device, &mut sockets);
            if let Err(e) = flush_device_tx(&mut device, &mut cstp_writer, &bg_handle).await {
                if bg_handle.is_stopped() && e == "disconnected" {
                    send_bye_if_needed(&mut cstp_writer, &bg_handle).await;
                }
                let _ = ready_tx.send(Err(e));
                return;
            }

            let state = sockets.get::<TcpSocket>(tcp_handle).state();
            if state == tcp::State::Established {
                break;
            }
            if state == tcp::State::Closed {
                let _ = ready_tx.send(Err(format!(
                    "TCP connection to {target_ip}:{target_port} was refused"
                )));
                return;
            }
            if bg_handle.is_stopped() {
                send_bye_if_needed(&mut cstp_writer, &bg_handle).await;
                let _ = ready_tx.send(Err("disconnected".to_string()));
                return;
            }
            let now_tokio = tokio::time::Instant::now();
            if now_tokio >= deadline {
                let _ = ready_tx.send(Err(format!(
                    "timed out connecting to {target_ip}:{target_port}"
                )));
                return;
            }
            let wake = iface
                .poll_delay(smol_now(epoch), &sockets)
                .map(|d| now_tokio + Duration::from_millis(d.total_millis().max(1)))
                .unwrap_or(deadline)
                .min(deadline);

            tokio::select! {
                res = cstp_reader.next_packet() => {
                    match res {
                        Ok(pkt) => {
                            if let Err(e) = handle_inbound_cstp(pkt, &mut device, &mut cstp_writer, &bg_handle).await {
                                if bg_handle.is_stopped() && e == "disconnected" {
                                    send_bye_if_needed(&mut cstp_writer, &bg_handle).await;
                                }
                                let _ = ready_tx.send(Err(e));
                                return;
                            }
                        }
                        Err(e) => {
                            let _ = ready_tx.send(Err(e));
                            return;
                        }
                    }
                }
                () = tokio::time::sleep_until(wake) => {}
                () = bg_handle.stopped_notified() => {
                    send_bye_if_needed(&mut cstp_writer, &bg_handle).await;
                    let _ = ready_tx.send(Err("disconnected".to_string()));
                    return;
                }
            }
        }

        let assigned_ip = config.address;
        let (app_stream, stack_stream) = tokio::io::duplex(APP_DUPLEX_SIZE);
        let connected = ConnectedStream {
            stream: VpnStream { inner: app_stream },
            client_addr: SocketAddr::new(IpAddr::V4(assigned_ip), local_port),
        };
        if ready_tx.send(Ok(connected)).is_err() {
            if bg_handle.is_stopped() {
                send_bye_if_needed(&mut cstp_writer, &bg_handle).await;
            }
            return;
        }

        drive_tunnel(
            epoch,
            config,
            iface,
            device,
            sockets,
            tcp_handle,
            cstp_reader,
            cstp_writer,
            stack_stream,
            bg_handle,
        )
        .await;
    });

    ready_rx
        .await
        .map_err(|_| "VPN tunnel task terminated unexpectedly".to_string())?
}

#[allow(clippy::too_many_arguments)]
async fn resolve_host_in_tunnel<R, W>(
    host: &str,
    config: &CstpConfig,
    epoch: StdInstant,
    iface: &mut Interface,
    device: &mut ChannelDevice,
    sockets: &mut SocketSet<'_>,
    cstp_reader: &mut CstpFrameReader<R>,
    cstp_writer: &mut W,
    handle: &SessionHandle,
) -> Result<Ipv4Addr, String>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    if config.dns_servers.is_empty() {
        return Err("VPN gateway did not provide any DNS servers".to_string());
    }
    let names = candidate_names(host, config.default_domain.as_deref(), &config.split_dns);
    if names.is_empty() {
        return Err(format!("invalid hostname: {host}"));
    }

    let rx_buf = UdpPacketBuffer::new(vec![PacketMetadata::EMPTY; 8], vec![0u8; 4096]);
    let tx_buf = UdpPacketBuffer::new(vec![PacketMetadata::EMPTY; 8], vec![0u8; 4096]);
    let mut udp_sock = UdpSocket::new(rx_buf, tx_buf);
    let udp_port = 49152 + (rand::random::<u16>() % 16383);
    udp_sock
        .bind(udp_port)
        .map_err(|e| format!("DNS UDP bind failed: {e}"))?;
    let udp_handle = sockets.add(udp_sock);

    let mut last_err = format!("could not resolve {host} via VPN DNS");
    let mut recv_buf = [0u8; 1500];

    'names: for name in &names {
        for &dns_ip in &config.dns_servers {
            for _attempt in 0..DNS_ATTEMPTS_PER_SERVER {
                let tx_id: u16 = rand::random();
                let query = build_a_query(tx_id, name)?;
                let dst = IpEndpoint::new(IpAddress::Ipv4(dns_ip), 53);
                {
                    let sock = sockets.get_mut::<UdpSocket>(udp_handle);
                    sock.send_slice(&query, dst)
                        .map_err(|e| format!("DNS send failed: {e}"))?;
                }
                iface.poll(smol_now(epoch), device, sockets);
                flush_device_tx(device, cstp_writer, handle).await?;

                let deadline = tokio::time::Instant::now() + DNS_ATTEMPT_TIMEOUT;
                loop {
                    iface.poll(smol_now(epoch), device, sockets);
                    flush_device_tx(device, cstp_writer, handle).await?;

                    let mut got_packet = None;
                    {
                        let sock = sockets.get_mut::<UdpSocket>(udp_handle);
                        while sock.can_recv() {
                            if let Ok((n, meta)) = sock.recv_slice(&mut recv_buf) {
                                if meta.endpoint != dst {
                                    continue;
                                }
                                got_packet = Some(recv_buf[..n].to_vec());
                                break;
                            }
                        }
                    }

                    if let Some(pkt) = got_packet {
                        match parse_a_response(tx_id, name, &pkt) {
                            Ok(DnsReply::Found(ip)) => {
                                sockets.remove(udp_handle);
                                return Ok(ip);
                            }
                            Ok(DnsReply::NxDomain) => {
                                last_err = format!("DNS NXDOMAIN for {name}");
                                continue 'names;
                            }
                            Ok(DnsReply::NoRecords) => {
                                last_err = format!("no IPv4 A record for {name}");
                                continue 'names;
                            }
                            Err(_) => {
                                // Ignore stale or mismatched UDP datagrams until timeout.
                            }
                        }
                    }

                    if handle.is_stopped() {
                        sockets.remove(udp_handle);
                        return Err("disconnected".to_string());
                    }
                    if tokio::time::Instant::now() >= deadline {
                        last_err = format!("DNS timeout querying {dns_ip} for {name}");
                        break;
                    }

                    tokio::select! {
                        res = cstp_reader.next_packet() => {
                            if let Err(e) = handle_inbound_cstp(res?, device, cstp_writer, handle).await {
                                sockets.remove(udp_handle);
                                return Err(e);
                            }
                        }
                        () = tokio::time::sleep_until(deadline) => {}
                        () = handle.stopped_notified() => {
                            sockets.remove(udp_handle);
                            return Err("disconnected".to_string());
                        }
                    }
                }
            }
        }
    }

    sockets.remove(udp_handle);
    Err(last_err)
}

const SETUP_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const SETUP_STOP_FINISH_TIMEOUT: Duration = Duration::from_millis(1500);

async fn write_frame_cancellable<W: AsyncWrite + Unpin>(
    writer: &mut W,
    pkt_type: u8,
    payload: &[u8],
    handle: &SessionHandle,
) -> Result<(), String> {
    if handle.is_stopped() {
        return Err("disconnected".to_string());
    }
    let buf = encode_frame(pkt_type, payload)?;
    let deadline = tokio::time::Instant::now() + SETUP_WRITE_TIMEOUT;
    let mut offset = 0usize;
    while offset < buf.len() {
        let wrote = if offset == 0 {
            tokio::select! {
                biased;
                () = handle.stopped_notified() => return Err("disconnected".to_string()),
                res = tokio::time::timeout_at(deadline, writer.write(&buf[offset..])) => {
                    res.map_err(|_| "timed out writing VPN setup packet".to_string())?
                        .map_err(|e| format!("CSTP write failed: {e}"))?
                }
            }
        } else {
            // Once bytes of a frame are on the wire, finish this frame (bounded by the
            // shutdown timeout) so a subsequent CSTP BYE stays frame-aligned.
            let finish_deadline = if handle.is_stopped() {
                deadline.min(tokio::time::Instant::now() + SETUP_STOP_FINISH_TIMEOUT)
            } else {
                deadline
            };
            tokio::time::timeout_at(finish_deadline, writer.write(&buf[offset..]))
                .await
                .map_err(|_| "timed out writing VPN setup packet".to_string())?
                .map_err(|e| format!("CSTP write failed: {e}"))?
        };
        if wrote == 0 {
            return Err("CSTP write closed unexpectedly".to_string());
        }
        offset += wrote;
    }
    let flush_deadline = if handle.is_stopped() {
        deadline.min(tokio::time::Instant::now() + SETUP_STOP_FINISH_TIMEOUT)
    } else {
        deadline
    };
    tokio::time::timeout_at(flush_deadline, writer.flush())
        .await
        .map_err(|_| "timed out writing VPN setup packet".to_string())?
        .map_err(|e| format!("CSTP flush failed: {e}"))?;
    if handle.is_stopped() {
        return Err("disconnected".to_string());
    }
    Ok(())
}

async fn send_bye_if_needed<W: AsyncWrite + Unpin>(cstp_writer: &mut W, handle: &SessionHandle) {
    if handle.should_send_vpn_bye() {
        let bye = encode_bye("User disconnected");
        let bye_ok = matches!(
            tokio::time::timeout(Duration::from_millis(1500), async {
                cstp_writer.write_all(&bye).await?;
                cstp_writer.flush().await
            })
            .await,
            Ok(Ok(()))
        );
        handle.mark_vpn_bye_outcome(bye_ok);
    }
}

async fn flush_device_tx<W: AsyncWrite + Unpin>(
    device: &mut ChannelDevice,
    writer: &mut W,
    handle: &SessionHandle,
) -> Result<(), String> {
    while let Some(pkt) = device.pop_tx() {
        write_frame_cancellable(writer, AC_PKT_DATA, &pkt, handle).await?;
    }
    Ok(())
}

async fn handle_inbound_cstp<W: AsyncWrite + Unpin>(
    pkt: Option<CstpPacket>,
    device: &mut ChannelDevice,
    writer: &mut W,
    handle: &SessionHandle,
) -> Result<(), String> {
    match pkt {
        Some(CstpPacket::Data(ip_pkt)) => {
            device.push_rx(ip_pkt);
            Ok(())
        }
        Some(CstpPacket::DpdReq(payload)) => {
            write_frame_cancellable(writer, AC_PKT_DPD_RESP, &payload, handle).await
        }
        Some(CstpPacket::DpdResp(_)) | Some(CstpPacket::Keepalive) => Ok(()),
        Some(CstpPacket::Disconnect(reason)) => {
            if reason.is_empty() {
                Err("VPN server disconnected".to_string())
            } else {
                Err(format!("VPN server disconnected: {reason}"))
            }
        }
        Some(CstpPacket::TerminateServer) => Err("VPN server terminated session".to_string()),
        None => Err("VPN tunnel closed by gateway".to_string()),
    }
}

#[allow(clippy::too_many_arguments)]
async fn drive_tunnel<R, W>(
    epoch: StdInstant,
    config: CstpConfig,
    mut iface: Interface,
    mut device: ChannelDevice,
    mut sockets: SocketSet<'_>,
    tcp_handle: smoltcp::iface::SocketHandle,
    mut cstp_reader: CstpFrameReader<R>,
    mut cstp_writer: W,
    stack_stream: DuplexStream,
    handle: Arc<SessionHandle>,
) where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let (mut app_reader, mut app_writer) = tokio::io::split(stack_stream);
    let mut app_rx_scratch = [0u8; 16 * 1024];
    let mut tcp_rx_scratch = [0u8; 16 * 1024];
    let mut pending_to_app: VecDeque<u8> = VecDeque::new();
    let mut pending_from_app: VecDeque<u8> = VecDeque::new();
    let mut pending_cstp_frames: VecDeque<Vec<u8>> = VecDeque::new();
    let mut cstp_tx_offset: usize = 0;
    let mut needs_cstp_flush = false;
    let mut app_closed = false;

    let dpd_interval = (config.dpd_secs > 0).then(|| Duration::from_secs(config.dpd_secs));
    let keepalive_interval =
        (config.keepalive_secs > 0).then(|| Duration::from_secs(config.keepalive_secs));
    let mut last_rx = tokio::time::Instant::now();
    let mut last_tx = tokio::time::Instant::now();
    let mut dpd_sent_at: Option<tokio::time::Instant> = None;

    loop {
        iface.poll(smol_now(epoch), &mut device, &mut sockets);

        // Drain outbound IP packets into CSTP wire queue.
        while let Some(ip_pkt) = device.pop_tx() {
            if let Ok(frame) = encode_frame(AC_PKT_DATA, &ip_pkt) {
                pending_cstp_frames.push_back(frame);
            }
        }

        // Flush any buffered outbound app bytes into the TCP socket and drain inbound TCP payload.
        let (tcp_send_space, tcp_active, tcp_may_recv) = {
            let sock = sockets.get_mut::<TcpSocket>(tcp_handle);
            while !pending_from_app.is_empty() && sock.can_send() {
                pending_from_app.make_contiguous();
                let chunk = pending_from_app.as_slices().0;
                match sock.send_slice(chunk) {
                    Ok(0) | Err(_) => break,
                    Ok(sent) => {
                        pending_from_app.drain(..sent);
                    }
                }
            }
            while sock.can_recv() && pending_to_app.len() < MAX_PENDING_APP_BYTES {
                let space =
                    (MAX_PENDING_APP_BYTES - pending_to_app.len()).min(tcp_rx_scratch.len());
                match sock.recv_slice(&mut tcp_rx_scratch[..space]) {
                    Ok(0) => break,
                    Ok(n) => pending_to_app.extend(&tcp_rx_scratch[..n]),
                    Err(_) => break,
                }
            }
            if app_closed && pending_from_app.is_empty() && sock.may_send() {
                sock.close();
            }
            let send_space = if sock.can_send() && pending_from_app.is_empty() {
                sock.send_capacity().saturating_sub(sock.send_queue())
            } else {
                0
            };
            (send_space, sock.is_active(), sock.may_recv())
        };

        // Re-poll if draining RX/TX changed TCP state or queued outbound segments.
        iface.poll(smol_now(epoch), &mut device, &mut sockets);
        while let Some(ip_pkt) = device.pop_tx() {
            if let Ok(frame) = encode_frame(AC_PKT_DATA, &ip_pkt) {
                pending_cstp_frames.push_back(frame);
            }
        }

        if !tcp_active
            && pending_to_app.is_empty()
            && pending_cstp_frames.is_empty()
            && !needs_cstp_flush
        {
            break;
        }
        if !tcp_may_recv && pending_to_app.is_empty() {
            let _ = app_writer.shutdown().await;
            if app_closed
                && pending_from_app.is_empty()
                && pending_cstp_frames.is_empty()
                && !needs_cstp_flush
            {
                break;
            }
        }

        let now = tokio::time::Instant::now();
        if let Some(dpd_iv) = dpd_interval {
            if let Some(sent_at) = dpd_sent_at {
                if now.duration_since(sent_at) >= dpd_iv * 2 {
                    break;
                }
            } else if now.duration_since(last_rx) >= dpd_iv {
                if let Ok(frame) = encode_frame(AC_PKT_DPD_OUT, b"") {
                    pending_cstp_frames.push_back(frame);
                }
                dpd_sent_at = Some(now);
            }
        }
        if let Some(ka_iv) = keepalive_interval
            && now.duration_since(last_tx) >= ka_iv
            && pending_cstp_frames.is_empty()
            && !needs_cstp_flush
            && let Ok(frame) = encode_frame(AC_PKT_KEEPALIVE, b"")
        {
            pending_cstp_frames.push_back(frame);
        }

        let mut next_wake = now + Duration::from_secs(30);
        if let Some(delay) = iface.poll_delay(smol_now(epoch), &sockets) {
            next_wake = next_wake.min(now + Duration::from_millis(delay.total_millis().max(1)));
        }
        if let Some(dpd_iv) = dpd_interval {
            let dpd_wake = match dpd_sent_at {
                Some(sent_at) => sent_at + dpd_iv * 2,
                None => last_rx + dpd_iv,
            };
            next_wake = next_wake.min(dpd_wake);
        }
        if let Some(ka_iv) = keepalive_interval
            && pending_cstp_frames.is_empty()
            && !needs_cstp_flush
        {
            next_wake = next_wake.min(last_tx + ka_iv);
        }

        let has_cstp_tx = !pending_cstp_frames.is_empty();
        let has_app_tx = !pending_to_app.is_empty();
        let app_read_limit = tcp_send_space.min(app_rx_scratch.len());
        let cstp_slice = match pending_cstp_frames.front() {
            Some(frame) => &frame[cstp_tx_offset..],
            None => &[],
        };
        let app_slice = if has_app_tx {
            pending_to_app.make_contiguous();
            pending_to_app.as_slices().0
        } else {
            &[]
        };

        enum CstpTxOut {
            Written(io::Result<usize>),
            Flushed(io::Result<()>),
        }

        enum Event {
            CstpIn(Result<Option<CstpPacket>, String>),
            CstpTx(CstpTxOut),
            AppRead(io::Result<usize>),
            AppWritten(io::Result<usize>),
            Timer,
            Stopped,
        }

        let ev = tokio::select! {
            biased;
            () = handle.stopped_notified() => Event::Stopped,
            res = cstp_reader.next_packet() => Event::CstpIn(res),
            out = async {
                if has_cstp_tx {
                    CstpTxOut::Written(cstp_writer.write(cstp_slice).await)
                } else {
                    CstpTxOut::Flushed(cstp_writer.flush().await)
                }
            }, if has_cstp_tx || needs_cstp_flush => Event::CstpTx(out),
            res = app_reader.read(&mut app_rx_scratch[..app_read_limit]), if !app_closed && app_read_limit > 0 => Event::AppRead(res),
            res = app_writer.write(app_slice), if has_app_tx => Event::AppWritten(res),
            () = tokio::time::sleep_until(next_wake) => Event::Timer,
        };

        match ev {
            Event::CstpIn(Ok(Some(CstpPacket::Data(ip_pkt)))) => {
                last_rx = tokio::time::Instant::now();
                dpd_sent_at = None;
                device.push_rx(ip_pkt);
            }
            Event::CstpIn(Ok(Some(CstpPacket::DpdReq(payload)))) => {
                last_rx = tokio::time::Instant::now();
                dpd_sent_at = None;
                if let Ok(frame) = encode_frame(AC_PKT_DPD_RESP, &payload) {
                    pending_cstp_frames.push_back(frame);
                }
            }
            Event::CstpIn(Ok(Some(CstpPacket::DpdResp(_))))
            | Event::CstpIn(Ok(Some(CstpPacket::Keepalive))) => {
                last_rx = tokio::time::Instant::now();
                dpd_sent_at = None;
            }
            Event::CstpIn(Ok(Some(CstpPacket::Disconnect(_))))
            | Event::CstpIn(Ok(Some(CstpPacket::TerminateServer)))
            | Event::CstpIn(Ok(None))
            | Event::CstpIn(Err(_)) => {
                break;
            }
            Event::CstpTx(CstpTxOut::Written(Ok(0)))
            | Event::CstpTx(CstpTxOut::Written(Err(_)))
            | Event::CstpTx(CstpTxOut::Flushed(Err(_))) => {
                break;
            }
            Event::CstpTx(CstpTxOut::Written(Ok(n))) => {
                cstp_tx_offset += n;
                if let Some(front) = pending_cstp_frames.front()
                    && cstp_tx_offset >= front.len()
                {
                    pending_cstp_frames.pop_front();
                    cstp_tx_offset = 0;
                }
                needs_cstp_flush = true;
                last_tx = tokio::time::Instant::now();
            }
            Event::CstpTx(CstpTxOut::Flushed(Ok(()))) => {
                needs_cstp_flush = false;
                last_tx = tokio::time::Instant::now();
            }
            Event::AppRead(Ok(0)) | Event::AppRead(Err(_)) => {
                app_closed = true;
            }
            Event::AppRead(Ok(n)) => {
                let sock = sockets.get_mut::<TcpSocket>(tcp_handle);
                let mut offset = 0;
                while offset < n && sock.can_send() {
                    match sock.send_slice(&app_rx_scratch[offset..n]) {
                        Ok(0) | Err(_) => break,
                        Ok(sent) => offset += sent,
                    }
                }
                if offset < n {
                    pending_from_app.extend(&app_rx_scratch[offset..n]);
                }
            }
            Event::AppWritten(Ok(0)) | Event::AppWritten(Err(_)) => {
                app_closed = true;
                pending_to_app.clear();
            }
            Event::AppWritten(Ok(n)) => {
                pending_to_app.drain(..n);
            }
            Event::Timer => {}
            Event::Stopped => {
                if handle.should_send_vpn_bye() {
                    let partial_tail = if cstp_tx_offset > 0 {
                        pending_cstp_frames
                            .front()
                            .map(|f| f[cstp_tx_offset..].to_vec())
                    } else {
                        None
                    };
                    let bye = encode_bye("User disconnected");
                    let bye_ok = matches!(
                        tokio::time::timeout(Duration::from_millis(1500), async {
                            if let Some(tail) = partial_tail {
                                cstp_writer.write_all(&tail).await?;
                            }
                            cstp_writer.write_all(&bye).await?;
                            cstp_writer.flush().await
                        })
                        .await,
                        Ok(Ok(()))
                    );
                    handle.mark_vpn_bye_outcome(bye_ok);
                }
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vpn::cstp::write_frame;
    use smoltcp::wire::{IpProtocol, Ipv4Packet, UdpPacket};

    #[test]
    fn small_tcp_bursts_do_not_wait_for_ack_timers() {
        let mut now = SmolInstant::ZERO;
        let mut dev = ChannelDevice::new(1300);
        let mut iface = Interface::new(IfaceConfig::new(HardwareAddress::Ip), &mut dev, now);
        let ip = IpAddress::Ipv4(Ipv4Addr::new(10, 200, 5, 9));
        iface.update_ip_addrs(|addrs| addrs.push(IpCidr::new(ip, 24)).unwrap());

        // Keep the workstation's default Nagle and delayed ACK behavior.
        let mut server = TcpSocket::new(
            TcpSocketBuffer::new(vec![0; 4096]),
            TcpSocketBuffer::new(vec![0; 4096]),
        );
        server.listen((ip, 3389)).unwrap();
        let mut client = vpn_tcp_socket();
        client.connect(iface.context(), (ip, 3389), 49152).unwrap();
        let mut sockets = SocketSet::new(vec![]);
        let client = sockets.add(client);
        let server = sockets.add(server);

        // Loop packets back with zero link latency. Advance time only when
        // neither endpoint has a packet ready and the next write is stalled.
        let mut pump = |now, sockets: &mut SocketSet<'_>| {
            iface.poll(now, &mut dev, sockets);
            while let Some(packet) = dev.pop_tx() {
                dev.push_rx(packet);
                iface.poll(now, &mut dev, sockets);
            }
        };
        pump(now, &mut sockets);
        for (direction, sender, receiver) in
            [("outbound", client, server), ("inbound", server, client)]
        {
            let start = now;
            for seq in 0..16 {
                let data = [seq; 64];
                let tcp = sockets.get_mut::<TcpSocket>(sender);
                assert_eq!(tcp.send_slice(&data).unwrap(), data.len());
                pump(now, &mut sockets);
                while !sockets.get::<TcpSocket>(receiver).can_recv() {
                    now += SmolDuration::from_millis(1);
                    assert!((now - start).total_millis() < 1000, "TCP burst stalled");
                    pump(now, &mut sockets);
                }
                let mut received = [0; 64];
                let tcp = sockets.get_mut::<TcpSocket>(receiver);
                assert_eq!(tcp.recv_slice(&mut received).unwrap(), data.len());
                assert_eq!(received, data);
            }
            let wait_ms = (now - start).total_millis();
            eprintln!("{direction} 16 × 64 bytes: {wait_ms} ms simulated wait");
            assert_eq!(wait_ms, 0, "{direction} burst waited for ACKs");
        }
    }

    /// Full in-memory end-to-end test:
    /// Client `open_vpn_tcp` <-> CSTP framing <-> Mock gateway with server-side `smoltcp` TCP echo
    /// + UDP DNS responder answering `workstation.corp.example -> 10.200.5.9`.
    #[tokio::test]
    async fn full_cstp_dns_and_tcp_echo_over_smoltcp() {
        let (client_link, server_link) = tokio::io::duplex(256 * 1024);

        let server_task = tokio::spawn(async move {
            let (mut srv_r, mut srv_w) = tokio::io::split(server_link);
            // Read CSTP CONNECT request
            let mut req = [0u8; 2048];
            let n = srv_r.read(&mut req).await.unwrap();
            assert!(String::from_utf8_lossy(&req[..n]).starts_with("CONNECT /CSCOSSLC/tunnel"));

            let resp = b"HTTP/1.1 200 CONNECTED\r\n\
                X-CSTP-Address: 10.200.1.50\r\n\
                X-CSTP-Netmask: 255.255.255.0\r\n\
                X-CSTP-DNS: 10.200.0.53\r\n\
                X-CSTP-Default-Domain: corp.example\r\n\
                X-CSTP-MTU: 1300\r\n\
                X-CSTP-DPD: 60\r\n\
                X-CSTP-Keepalive: 60\r\n\r\n";
            srv_w.write_all(resp).await.unwrap();
            srv_w.flush().await.unwrap();

            // Server-side smoltcp stack hosting workstation 10.200.5.9:3389 + DNS 10.200.0.53:53.
            let epoch = StdInstant::now();
            let mut dev = ChannelDevice::new(1300);
            let mut cfg = IfaceConfig::new(HardwareAddress::Ip);
            cfg.random_seed = 42;
            let mut iface = Interface::new(cfg, &mut dev, smol_now(epoch));
            iface.update_ip_addrs(|addrs| {
                let _ = addrs.push(IpCidr::new(
                    IpAddress::Ipv4(Ipv4Addr::new(10, 200, 5, 9)),
                    24,
                ));
                let _ = addrs.push(IpCidr::new(
                    IpAddress::Ipv4(Ipv4Addr::new(10, 200, 0, 53)),
                    24,
                ));
            });
            let _ = iface
                .routes_mut()
                .add_default_ipv4_route(Ipv4Addr::new(0, 0, 0, 1));

            let mut sockets = SocketSet::new(vec![]);
            let mut tcp_srv = TcpSocket::new(
                TcpSocketBuffer::new(vec![0u8; 65536]),
                TcpSocketBuffer::new(vec![0u8; 65536]),
            );
            tcp_srv
                .listen((IpAddress::Ipv4(Ipv4Addr::new(10, 200, 5, 9)), 3389))
                .unwrap();
            let tcp_h = sockets.add(tcp_srv);

            let mut udp_dns = UdpSocket::new(
                UdpPacketBuffer::new(vec![PacketMetadata::EMPTY; 8], vec![0u8; 4096]),
                UdpPacketBuffer::new(vec![PacketMetadata::EMPTY; 8], vec![0u8; 4096]),
            );
            udp_dns
                .bind((IpAddress::Ipv4(Ipv4Addr::new(10, 200, 0, 53)), 53))
                .unwrap();
            let dns_h = sockets.add(udp_dns);

            let mut frame_reader = CstpFrameReader::new(srv_r);
            let mut buf = [0u8; 4096];
            let mut saw_bye = false;

            loop {
                iface.poll(smol_now(epoch), &mut dev, &mut sockets);

                // Answer DNS A query for workstation.corp.example -> 10.200.5.9
                {
                    let dns = sockets.get_mut::<UdpSocket>(dns_h);
                    while dns.can_recv() {
                        if let Ok((len, meta)) = dns.recv_slice(&mut buf) {
                            let tx_id = [buf[0], buf[1]];
                            let mut ans = Vec::new();
                            ans.extend_from_slice(&tx_id);
                            ans.extend_from_slice(&[0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]);
                            ans.extend_from_slice(&buf[12..len]); // Echo question
                            ans.extend_from_slice(&[
                                0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0, 0, 0, 60, 0x00, 0x04, 10,
                                200, 5, 9,
                            ]);
                            let _ = dns.send_slice(&ans, meta.endpoint);
                        }
                    }
                }

                // Echo TCP bytes back on 10.200.5.9:3389
                {
                    let tcp = sockets.get_mut::<TcpSocket>(tcp_h);
                    if tcp.can_recv()
                        && tcp.can_send()
                        && let Ok(n) = tcp.recv_slice(&mut buf)
                    {
                        let _ = tcp.send_slice(&buf[..n]);
                    }
                }

                iface.poll(smol_now(epoch), &mut dev, &mut sockets);
                while let Some(pkt) = dev.pop_tx() {
                    if write_frame(&mut srv_w, AC_PKT_DATA, &pkt).await.is_err() {
                        return saw_bye;
                    }
                }

                let wake = tokio::time::Instant::now() + Duration::from_millis(5);
                tokio::select! {
                    pkt = frame_reader.next_packet() => {
                        match pkt {
                            Ok(Some(CstpPacket::Data(ip))) => {
                                // Sanity-check IPv4 packet format on the wire.
                                if let Ok(v4) = Ipv4Packet::new_checked(&ip) {
                                    if v4.next_header() == IpProtocol::Udp {
                                        let _ = UdpPacket::new_checked(v4.payload());
                                    }
                                    dev.push_rx(ip);
                                }
                            }
                            Ok(Some(CstpPacket::Disconnect(_))) => {
                                saw_bye = true;
                                return saw_bye;
                            }
                            Ok(Some(CstpPacket::DpdReq(p))) => {
                                let _ = write_frame(&mut srv_w, AC_PKT_DPD_RESP, &p).await;
                            }
                            Ok(None) | Err(_) => return saw_bye,
                            _ => {}
                        }
                    }
                    () = tokio::time::sleep_until(wake) => {}
                }
            }
        });

        let ch = super::super::cstp::connect_cstp(client_link, "vpn.example.test", "tok")
            .await
            .unwrap();
        let handle = SessionHandle::new(None);

        // Pass short hostname "workstation" -> resolved via Default-Domain "corp.example" -> 10.200.5.9!
        let connected = open_vpn_tcp(ch, "workstation", 3389, &handle)
            .await
            .unwrap();
        assert_eq!(
            connected.client_addr.ip(),
            IpAddr::V4(Ipv4Addr::new(10, 200, 1, 50))
        );

        // Echo 512 KB (> 4x TCP_BUF_SIZE) across the virtual CSTP + smoltcp TCP stream
        // to exercise TX/RX window backpressure without dropping a single byte.
        let payload: Vec<u8> = (0..524_288).map(|i| (i % 251) as u8).collect();
        let write_payload = payload.clone();
        let (mut r, mut w) = tokio::io::split(connected.stream);
        let writer = tokio::spawn(async move {
            w.write_all(&write_payload).await.unwrap();
        });
        let mut echoed = vec![0u8; payload.len()];
        r.read_exact(&mut echoed).await.unwrap();
        writer.await.unwrap();
        assert_eq!(echoed, payload);

        // Explicit stop sends CSTP BYE.
        handle.stop();
        let saw_bye = tokio::time::timeout(Duration::from_secs(3), server_task)
            .await
            .unwrap()
            .unwrap();
        assert!(saw_bye, "expected explicit stop to transmit CSTP BYE");
    }

    #[tokio::test]
    async fn stop_keep_vpn_omits_cstp_bye() {
        let (client_link, server_link) = tokio::io::duplex(64 * 1024);

        let server_task = tokio::spawn(async move {
            let (mut srv_r, mut srv_w) = tokio::io::split(server_link);
            let mut req = [0u8; 2048];
            let _ = srv_r.read(&mut req).await.unwrap();
            srv_w
                .write_all(
                    b"HTTP/1.1 200 CONNECTED\r\nX-CSTP-Address: 10.200.2.10\r\nX-CSTP-MTU: 1300\r\n\r\n",
                )
                .await
                .unwrap();
            srv_w.flush().await.unwrap();

            let epoch = StdInstant::now();
            let mut dev = ChannelDevice::new(1300);
            let mut cfg = IfaceConfig::new(HardwareAddress::Ip);
            cfg.random_seed = 7;
            let mut iface = Interface::new(cfg, &mut dev, smol_now(epoch));
            iface.update_ip_addrs(|addrs| {
                let _ = addrs.push(IpCidr::new(
                    IpAddress::Ipv4(Ipv4Addr::new(10, 200, 5, 9)),
                    24,
                ));
            });
            let _ = iface
                .routes_mut()
                .add_default_ipv4_route(Ipv4Addr::new(0, 0, 0, 1));
            let mut sockets = SocketSet::new(vec![]);
            let mut tcp_srv = TcpSocket::new(
                TcpSocketBuffer::new(vec![0u8; 16384]),
                TcpSocketBuffer::new(vec![0u8; 16384]),
            );
            tcp_srv
                .listen((IpAddress::Ipv4(Ipv4Addr::new(10, 200, 5, 9)), 3389))
                .unwrap();
            let _ = sockets.add(tcp_srv);

            let mut reader = CstpFrameReader::new(srv_r);
            let mut saw_bye = false;
            loop {
                iface.poll(smol_now(epoch), &mut dev, &mut sockets);
                while let Some(pkt) = dev.pop_tx() {
                    if write_frame(&mut srv_w, AC_PKT_DATA, &pkt).await.is_err() {
                        return saw_bye;
                    }
                }
                tokio::select! {
                    pkt = reader.next_packet() => {
                        match pkt {
                            Ok(Some(CstpPacket::Data(ip))) => dev.push_rx(ip),
                            Ok(Some(CstpPacket::Disconnect(_))) => { saw_bye = true; return saw_bye; }
                            Ok(None) | Err(_) => return saw_bye,
                            _ => {}
                        }
                    }
                    () = tokio::time::sleep(Duration::from_millis(5)) => {}
                }
            }
        });

        let ch = super::super::cstp::connect_cstp(client_link, "vpn.example.test", "tok")
            .await
            .unwrap();
        let handle = SessionHandle::new(None);
        let _connected = open_vpn_tcp(ch, "10.200.5.9", 3389, &handle).await.unwrap();

        handle.stop_keep_vpn();
        let saw_bye = tokio::time::timeout(Duration::from_secs(3), server_task)
            .await
            .unwrap()
            .unwrap();
        assert!(!saw_bye, "stop_keep_vpn must not send CSTP BYE");
    }

    #[tokio::test]
    async fn cstp_backpressure_preserves_frame_boundaries_on_stop() {
        // Tiny 128-byte CSTP link forces partial writes and flush backpressure.
        let (client_link, server_link) = tokio::io::duplex(128);

        let server_task = tokio::spawn(async move {
            let (mut srv_r, mut srv_w) = tokio::io::split(server_link);
            let mut req_buf = Vec::new();
            let mut tmp = [0u8; 256];
            while !req_buf.windows(4).any(|w| w == b"\r\n\r\n") {
                let n = srv_r.read(&mut tmp).await.unwrap();
                assert!(n > 0);
                req_buf.extend_from_slice(&tmp[..n]);
            }
            srv_w
                .write_all(
                    b"HTTP/1.1 200 CONNECTED\r\nX-CSTP-Address: 10.200.3.10\r\nX-CSTP-MTU: 1300\r\nX-CSTP-Keepalive: 1\r\n\r\n",
                )
                .await
                .unwrap();
            srv_w.flush().await.unwrap();

            let epoch = StdInstant::now();
            let mut dev = ChannelDevice::new(1300);
            let mut cfg = IfaceConfig::new(HardwareAddress::Ip);
            cfg.random_seed = 9;
            let mut iface = Interface::new(cfg, &mut dev, smol_now(epoch));
            iface.update_ip_addrs(|addrs| {
                let _ = addrs.push(IpCidr::new(
                    IpAddress::Ipv4(Ipv4Addr::new(10, 200, 5, 9)),
                    24,
                ));
            });
            let _ = iface
                .routes_mut()
                .add_default_ipv4_route(Ipv4Addr::new(0, 0, 0, 1));
            let mut sockets = SocketSet::new(vec![]);
            let mut tcp_srv = TcpSocket::new(
                TcpSocketBuffer::new(vec![0u8; 65536]),
                TcpSocketBuffer::new(vec![0u8; 65536]),
            );
            tcp_srv
                .listen((IpAddress::Ipv4(Ipv4Addr::new(10, 200, 5, 9)), 3389))
                .unwrap();
            let tcp_h = sockets.add(tcp_srv);

            let mut reader = CstpFrameReader::new(srv_r);
            let mut connected = false;
            loop {
                iface.poll(smol_now(epoch), &mut dev, &mut sockets);
                {
                    let s = sockets.get_mut::<TcpSocket>(tcp_h);
                    if s.is_active() && s.may_recv() && !connected {
                        connected = true;
                        // Stall reading briefly once connected so the client hits CSTP write backpressure.
                        tokio::time::sleep(Duration::from_millis(80)).await;
                    }
                    let mut sink = [0u8; 4096];
                    while s.can_recv() {
                        if s.recv_slice(&mut sink).unwrap_or(0) == 0 {
                            break;
                        }
                    }
                }
                while let Some(pkt) = dev.pop_tx() {
                    if write_frame(&mut srv_w, AC_PKT_DATA, &pkt).await.is_err() {
                        return Ok(false);
                    }
                }
                tokio::select! {
                    pkt = reader.next_packet() => {
                        match pkt {
                            Ok(Some(CstpPacket::Data(ip))) => dev.push_rx(ip),
                            Ok(Some(CstpPacket::Disconnect(_))) => return Ok(true),
                            Ok(None) => return Ok(false),
                            Err(e) => return Err(e),
                            _ => {}
                        }
                    }
                    () = tokio::time::sleep(Duration::from_millis(5)) => {}
                }
            }
        });

        let ch = super::super::cstp::connect_cstp(client_link, "vpn.example.test", "tok")
            .await
            .unwrap();
        let handle = SessionHandle::new(None);
        let mut connected = open_vpn_tcp(ch, "10.200.5.9", 3389, &handle).await.unwrap();

        // Queue several MTU-sized TCP segments into the tiny CSTP link, then stop mid-flight.
        let burst = vec![0x42u8; 16 * 1024];
        connected.stream.write_all(&burst).await.unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        handle.stop();

        let result: Result<bool, String> =
            tokio::time::timeout(Duration::from_secs(3), server_task)
                .await
                .unwrap()
                .unwrap();
        assert_eq!(
            result,
            Ok(true),
            "expected valid uncorrupted CSTP frames ending in BYE under backpressure"
        );
    }

    #[tokio::test]
    async fn stop_during_dns_sends_bye_even_when_caller_drops_future() {
        let (client_link, server_link) = tokio::io::duplex(4096);

        let server_task = tokio::spawn(async move {
            let (mut srv_r, mut srv_w) = tokio::io::split(server_link);
            let mut req_buf = Vec::new();
            let mut tmp = [0u8; 256];
            while !req_buf.windows(4).any(|w| w == b"\r\n\r\n") {
                let n = srv_r.read(&mut tmp).await.unwrap();
                assert!(n > 0);
                req_buf.extend_from_slice(&tmp[..n]);
            }
            srv_w
                .write_all(
                    b"HTTP/1.1 200 CONNECTED\r\nX-CSTP-Address: 10.200.4.10\r\nX-CSTP-DNS: 10.200.0.53\r\nX-CSTP-MTU: 1300\r\n\r\n",
                )
                .await
                .unwrap();
            srv_w.flush().await.unwrap();

            let mut reader = CstpFrameReader::new(srv_r);
            loop {
                match reader.next_packet().await {
                    Ok(Some(CstpPacket::Disconnect(_))) => return true,
                    Ok(Some(_)) => {}
                    Ok(None) | Err(_) => return false,
                }
            }
        });

        let ch = super::super::cstp::connect_cstp(client_link, "vpn.example.test", "tok")
            .await
            .unwrap();
        let handle = SessionHandle::new(None);

        // Simulate run_session_with_transport's biased select dropping open_vpn_tcp immediately on stop.
        let stop_handle = handle.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            stop_handle.stop();
        });
        tokio::select! {
            biased;
            () = handle.stopped_notified() => {}
            _ = open_vpn_tcp(ch, "workstation.corp.example", 3389, &handle) => {
                panic!("DNS server never replied so open_vpn_tcp should not complete");
            }
        }

        let saw_bye = tokio::time::timeout(Duration::from_secs(3), server_task)
            .await
            .unwrap()
            .unwrap();
        assert!(
            saw_bye,
            "spawned tunnel task must still send CSTP BYE when open_vpn_tcp future is dropped on stop"
        );
    }
}
