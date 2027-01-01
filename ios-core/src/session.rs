use std::collections::HashMap;
use std::future::Future;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use ironrdp_connector::{ClientConnector, Config, Credentials, DesktopSize, ServerName};
use ironrdp_dvc::{DrdynvcClient, DvcMessage, encode_dvc_messages};
use ironrdp_pdu::gcc::{self, KeyboardType};
use ironrdp_pdu::rdp::capability_sets::{MajorPlatformType, RailSupportLevel};
use ironrdp_pdu::rdp::client_info::{PerformanceFlags, TimezoneInfo};
use ironrdp_session::image::DecodedImage;
use ironrdp_session::{ActiveStageBuilder, ActiveStageOutput};
use ironrdp_svc::ChannelFlags;
use ironrdp_tokio::{FramedWrite, TokioFramed, connect_begin, connect_finalize, mark_as_upgraded};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;

use crate::dvc::{DvcEvent, RawDvcBytes, RdpViewDvc};
use crate::framing::{Frame, FrameType};

#[derive(Clone)]
pub struct ConnectParams {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: String,
    pub domain: Option<String>,
}

pub struct ConnectedStream<S> {
    pub stream: S,
    pub client_addr: SocketAddr,
}

pub trait RdpTransport {
    type Stream: AsyncRead + AsyncWrite + Unpin + Send + Sync + 'static;

    fn connect(
        &self,
        host: &str,
        port: u16,
        handle: &Arc<SessionHandle>,
    ) -> impl Future<Output = Result<ConnectedStream<Self::Stream>, String>> + Send;
}

pub struct DirectTcpTransport;

impl RdpTransport for DirectTcpTransport {
    type Stream = TcpStream;

    async fn connect(
        &self,
        host: &str,
        port: u16,
        handle: &Arc<SessionHandle>,
    ) -> Result<ConnectedStream<TcpStream>, String> {
        handle.set_status("connecting tcp");
        let tcp = TcpStream::connect((host, port))
            .await
            .map_err(|e| format!("tcp connect: {e}"))?;
        let _ = tcp.set_nodelay(true);
        let client_addr = tcp.local_addr().map_err(|e| format!("local_addr: {e}"))?;
        Ok(ConnectedStream {
            stream: tcp,
            client_addr,
        })
    }
}

// Mosaic, the app for the agents that run on the workstation.
const MOSAIC: u16 = 3200;
const PROGRESS: u16 = 3190;

type Streams = Arc<Mutex<HashMap<u32, mpsc::UnboundedSender<Vec<u8>>>>>;

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);

pub struct SessionHandle {
    id: u64,
    local_port: AtomicU16,
    ports: Mutex<Option<LocalPorts>>,
    status: Mutex<String>,
    status_changed: Option<extern "C" fn()>,
    stop_tx: tokio::sync::watch::Sender<bool>,
    _stop_rx: tokio::sync::watch::Receiver<bool>,
    send_vpn_bye: AtomicBool,
    vpn_tunnel_spawned: AtomicBool,
    vpn_bye_tx: tokio::sync::watch::Sender<Option<bool>>,
    _vpn_bye_rx: tokio::sync::watch::Receiver<Option<bool>>,
}

impl SessionHandle {
    pub fn new(status_changed: Option<extern "C" fn()>) -> Arc<Self> {
        let (stop_tx, stop_rx) = tokio::sync::watch::channel(false);
        let (vpn_bye_tx, vpn_bye_rx) = tokio::sync::watch::channel(None);
        Arc::new(Self {
            id: NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed),
            local_port: AtomicU16::new(0),
            ports: Mutex::new(None),
            status: Mutex::new("connecting".to_string()),
            status_changed,
            stop_tx,
            _stop_rx: stop_rx,
            send_vpn_bye: AtomicBool::new(true),
            vpn_tunnel_spawned: AtomicBool::new(false),
            vpn_bye_tx,
            _vpn_bye_rx: vpn_bye_rx,
        })
    }

    pub fn id(&self) -> u64 {
        self.id
    }

    pub fn set_status(&self, msg: impl Into<String>) {
        if let Ok(mut s) = self.status.lock() {
            *s = msg.into();
        }
        if let Some(notify) = self.status_changed {
            notify();
        }
    }

    pub fn status(&self) -> String {
        self.status.lock().map(|s| s.clone()).unwrap_or_default()
    }

    pub fn local_port(&self) -> u16 {
        self.local_port.load(Ordering::SeqCst)
    }

    // A reconnect replaces the transport, but WebKit must keep both original origins.
    pub fn inherit_ports(&self, old: &SessionHandle) {
        if let Some(ports) = old.ports.lock().unwrap().take() {
            self.local_port.store(old.local_port(), Ordering::SeqCst);
            *self.ports.lock().unwrap() = Some(ports);
        }
    }

    async fn bind_ports(&self, mosaic_port: u16) -> Result<(), String> {
        if self.ports.lock().unwrap().is_none() {
            let mosaic = bind(mosaic_port).await?;
            let progress = bind(self.local_port()).await?;
            let port = progress.local_addr().map_err(|e| e.to_string())?.port();
            let ports =
                LocalPorts::new(mosaic, progress).map_err(|e| format!("loopback bind: {e}"))?;
            *self.ports.lock().unwrap() = Some(ports);
            self.local_port.store(port, Ordering::SeqCst);
        }
        Ok(())
    }

    async fn attach_ports(&self, mosaic_port: u16) -> Result<mpsc::Receiver<Incoming>, String> {
        // iOS can invalidate listening sockets during suspension. A failed
        // marker must not leave every subsequent attempt inheriting dead ports.
        {
            let mut ports = self.ports.lock().unwrap();
            let next = ports.as_ref().ok_or("session stopped")?.attach();
            if !next.is_closed() {
                return Ok(next);
            }
            ports.take();
        }
        self.bind_ports(mosaic_port).await?;
        let ports = self.ports.lock().unwrap();
        let next = ports.as_ref().ok_or("session stopped")?.attach();
        if next.is_closed() {
            Err("loopback reconnect failed".into())
        } else {
            Ok(next)
        }
    }

    pub fn is_stopped(&self) -> bool {
        *self.stop_tx.borrow()
    }

    pub fn should_send_vpn_bye(&self) -> bool {
        self.send_vpn_bye.load(Ordering::SeqCst)
    }

    pub fn mark_vpn_tunnel_spawned(&self) {
        self.vpn_tunnel_spawned.store(true, Ordering::SeqCst);
    }

    pub fn has_vpn_tunnel_spawned(&self) -> bool {
        self.vpn_tunnel_spawned.load(Ordering::SeqCst)
    }

    pub fn mark_vpn_bye_outcome(&self, written: bool) {
        self.vpn_bye_tx.send_if_modified(|cur| {
            if cur.is_none() {
                *cur = Some(written);
                true
            } else {
                false
            }
        });
    }

    pub async fn wait_vpn_bye_write(&self, timeout: Duration) -> bool {
        let mut rx = self.vpn_bye_tx.subscribe();
        let res = tokio::time::timeout(timeout, rx.wait_for(|v| v.is_some())).await;
        matches!(res, Ok(Ok(val)) if *val == Some(true))
    }

    pub async fn stopped_notified(&self) {
        let mut rx = self.stop_tx.subscribe();
        let _ = rx.wait_for(|&stopped| stopped).await;
    }

    pub fn stop(&self) {
        self.ports.lock().unwrap().take();
        self.send_vpn_bye.store(true, Ordering::SeqCst);
        self.stop_tx.send_replace(true);
    }

    pub fn stop_keep_vpn(&self) {
        self.ports.lock().unwrap().take();
        self.send_vpn_bye.store(false, Ordering::SeqCst);
        self.stop_tx.send_replace(true);
    }
}

struct SessionExitGuard(Arc<SessionHandle>);

impl Drop for SessionExitGuard {
    fn drop(&mut self) {
        if !self.0.has_vpn_tunnel_spawned() {
            self.0.mark_vpn_bye_outcome(false);
        }
    }
}

struct NoopNetworkClient;

#[test]
fn notify_after_status_change() {
    static CALLS: AtomicU16 = AtomicU16::new(0);
    extern "C" fn changed() {
        CALLS.fetch_add(1, Ordering::SeqCst);
    }
    let handle = SessionHandle::new(Some(changed));
    handle.set_status("ready");
    handle.set_status("disconnected");
    assert_eq!(CALLS.load(Ordering::SeqCst), 2);
    assert_eq!(handle.status(), "disconnected");
}

impl ironrdp_tokio::NetworkClient for NoopNetworkClient {
    async fn send(
        &mut self,
        _request: &ironrdp_connector::sspi::generator::NetworkRequest,
    ) -> ironrdp_connector::ConnectorResult<Vec<u8>> {
        Err(ironrdp_connector::custom_err!(
            "NetworkClient",
            std::io::Error::other("KDC proxy not supported")
        ))
    }
}

fn build_config(params: &ConnectParams) -> Config {
    #[allow(deprecated)]
    Config {
        desktop_size: DesktopSize {
            width: 800,
            height: 600,
        },
        monitor_layout: None,
        desktop_scale_factor: 100,
        desktop_physical_size: None,
        desktop_orientation: None,
        device_scale_factor: None,
        monitor_extended_layout: None,
        relative_mouse_input: false,
        enable_tls: false,
        enable_credssp: true,
        enable_standard_rdp_security: false,
        credentials: Credentials::UsernamePassword {
            username: params.username.clone(),
            password: params.password.clone(),
        },
        domain: params.domain.clone(),
        client_build: 0,
        client_name: "rdpview-ios".to_string(),
        keyboard_type: KeyboardType::IBM_ENHANCED,
        keyboard_subtype: 0,
        keyboard_functional_keys_count: 12,
        keyboard_layout: 0x0409,
        connection_type: gcc::ConnectionType::Lan,
        ime_file_name: String::new(),
        bitmap: None,
        dig_product_id: String::new(),
        client_dir: String::new(),
        alternate_shell: String::new(),
        work_dir: String::new(),
        remote_application_mode: false,
        rail_support_level: RailSupportLevel::empty(),
        platform: MajorPlatformType::IOS,
        hardware_id: None,
        request_data: None,
        autologon: true,
        enable_audio_playback: false,
        enable_audio_capture: false,
        audio_playback_mode: None,
        performance_flags: PerformanceFlags::default(),
        license_cache: None,
        timezone_info: TimezoneInfo::default(),
        compression_type: None,
        enable_server_pointer: false,
        pointer_software_rendering: false,
        multitransport_flags: None,
        support_dyn_vc_gfx_protocol: false,
        rdp_version: gcc::RdpVersion::V5_PLUS,
    }
}

// A session that was just stopped may still be releasing the port.
async fn bind(port: u16) -> Result<TcpListener, String> {
    let mut tries = 0;
    loop {
        match TcpListener::bind(("127.0.0.1", port)).await {
            Ok(listener) => return Ok(listener),
            Err(_) if tries < 40 => {
                tries += 1;
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            }
            Err(e) => return Err(format!("loopback bind: {e}")),
        }
    }
}

type Incoming = (TcpStream, u16);

// Keep accepting during an outage so requests made offline are closed, never
// queued for a later session. Each bridge opening gets a new receiver.
struct LocalPorts {
    addresses: [SocketAddr; 2],
    route: Arc<Mutex<Option<Route>>>,
    task: tokio::task::JoinHandle<()>,
}

struct Route {
    markers: [Option<std::net::TcpStream>; 2],
    tx: mpsc::Sender<Incoming>,
}

impl LocalPorts {
    fn new(mosaic: TcpListener, progress: TcpListener) -> std::io::Result<Self> {
        let addresses = [mosaic.local_addr()?, progress.local_addr()?];
        let route = Arc::new(Mutex::new(None::<Route>));
        let current = route.clone();
        let task = tokio::spawn(async move {
            loop {
                let (accepted, index) = tokio::select! {
                    sock = mosaic.accept() => (sock, 0),
                    sock = progress.accept() => (sock, 1),
                };
                let Ok((sock, peer)) = accepted else {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    continue;
                };
                if let Some(route) = current.lock().unwrap().as_mut() {
                    if let Some(marker) = &route.markers[index] {
                        if marker.local_addr().ok() == Some(peer) {
                            route.markers[index] = None;
                        }
                        continue;
                    }
                    let _ = route.tx.try_send((sock, [MOSAIC, PROGRESS][index]));
                }
            }
        });
        Ok(Self {
            addresses,
            route,
            task,
        })
    }

    fn attach(&self) -> mpsc::Receiver<Incoming> {
        let (tx, rx) = mpsc::channel(64);
        // A completed connect can still be invisible to nonblocking accept.
        // Put a loopback marker in each queue before announcing readiness.
        // Discard everything through that marker, including in-flight accepts.
        let mut route = self.route.lock().unwrap();
        *route = None;
        let mut markers = [None, None];
        for (marker, addr) in markers.iter_mut().zip(&self.addresses) {
            let Ok(socket) = std::net::TcpStream::connect_timeout(addr, Duration::from_millis(100))
            else {
                return rx;
            };
            *marker = Some(socket);
        }
        *route = Some(Route { markers, tx });
        rx
    }
}

impl Drop for LocalPorts {
    fn drop(&mut self) {
        self.task.abort();
    }
}

fn open_stream(
    sock: TcpStream,
    target_port: u16,
    sid: u32,
    streams: &Streams,
    out_frame_tx: &mpsc::UnboundedSender<Frame>,
) {
    let _ = sock.set_nodelay(true);
    let (to_sock_tx, mut to_sock_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    if let Ok(mut map) = streams.lock() {
        map.insert(sid, to_sock_tx);
    }
    let _ = out_frame_tx.send(Frame {
        kind: FrameType::Open,
        stream_id: sid,
        payload: target_port.to_string().into_bytes(),
    });
    let out_tx = out_frame_tx.clone();
    let streams_ref = Arc::downgrade(streams);
    tokio::spawn(async move {
        let (mut r, mut w) = sock.into_split();
        let writer = async {
            while let Some(chunk) = to_sock_rx.recv().await {
                if w.write_all(&chunk).await.is_err() {
                    break;
                }
            }
        };
        let reader = async {
            let mut buf = [0u8; 16384];
            while let Ok(n) = r.read(&mut buf).await {
                if n == 0
                    || out_tx
                        .send(Frame {
                            kind: FrameType::Data,
                            stream_id: sid,
                            payload: buf[..n].to_vec(),
                        })
                        .is_err()
                {
                    break;
                }
            }
        };
        // Dropping the session map must also wake an idle browser socket.
        tokio::select! {
            _ = writer => {}
            _ = reader => {}
            _ = out_tx.closed() => {}
        }
        let _ = out_tx.send(Frame {
            kind: FrameType::Close,
            stream_id: sid,
            payload: Vec::new(),
        });
        if let Some(streams) = streams_ref.upgrade()
            && let Ok(mut map) = streams.lock()
        {
            map.remove(&sid);
        }
    });
}

pub async fn run_session(params: ConnectParams, handle: Arc<SessionHandle>) {
    run_session_with_transport(params, DirectTcpTransport, MOSAIC, handle).await;
}

pub async fn run_session_with_transport<T: RdpTransport>(
    params: ConnectParams,
    transport: T,
    mosaic_port: u16,
    handle: Arc<SessionHandle>,
) {
    let _exit_guard = SessionExitGuard(handle.clone());
    let result = tokio::select! {
        biased;
        () = handle.stopped_notified() => Ok(()),
        outcome = run_session_inner(params, transport, mosaic_port, handle.clone()) => outcome,
    };
    if let Err(e) = result {
        handle.set_status(format!("error: {e}"));
    } else {
        handle.set_status("disconnected");
    }
}

// RDPView only renders the two web apps. Ask Windows to treat the unused
// desktop as minimized while the virtual channel continues to carry traffic.
fn suppress_desktop(
    stage: &ironrdp_session::ActiveStage,
    supported: bool,
) -> Result<Option<Vec<u8>>, String> {
    if !supported {
        return Ok(None);
    }
    stage
        .encode_suppress_output(None)
        .map(Some)
        .map_err(|e| format!("suppress desktop: {e}"))
}

#[test]
fn suppress_only_when_negotiated() {
    let stage = ActiveStageBuilder {
        static_channels: ironrdp_svc::StaticChannelSet::new(),
        user_channel_id: 1001,
        io_channel_id: 1003,
        message_channel_id: None,
        share_id: 1,
        compression_type: None,
        enable_server_pointer: false,
        pointer_software_rendering: false,
    }
    .build();
    assert!(suppress_desktop(&stage, false).unwrap().is_none());
    let frame = suppress_desktop(&stage, true).unwrap().unwrap();
    // TS_SUPPRESS_OUTPUT_PDU, allowDisplayUpdates = 0, no desktop rectangle.
    assert!(frame.ends_with(&[0x23, 0, 0, 0, 0, 0, 0, 0]));
}

fn check_session_status(output: ActiveStageOutput) -> Result<(), String> {
    use ironrdp_pdu::rdp::session_info::{
        LogonErrorNotificationData as Data, LogonErrorNotificationDataErrorCode as Code,
        LogonErrorNotificationType as Kind,
    };
    match output {
        ActiveStageOutput::Terminate(reason) => Err(format!("RDP session ended: {reason}")),
        ActiveStageOutput::LogonErrors(info)
            if matches!(
                info.error_type,
                Kind::AccessDenied | Kind::NoPermission | Kind::SessionTerminate
            ) || matches!(info.error_type, Kind::NtStatus(code) if code >= 0xc0000000)
                || matches!(
                    info.error_data,
                    Data::ErrorCode(
                        Code::FailedBadPassword | Code::FailedUpdatePassword | Code::FailedOther
                    )
                ) =>
        {
            Err("Windows logon failed".into())
        }
        _ => Ok(()),
    }
}

#[cfg(test)]
mod login_tests;

async fn run_session_inner<T: RdpTransport>(
    params: ConnectParams,
    transport: T,
    mosaic_port: u16,
    handle: Arc<SessionHandle>,
) -> Result<(), String> {
    handle.bind_ports(mosaic_port).await?;

    let ConnectedStream {
        stream,
        client_addr,
    } = transport
        .connect(&params.host, params.port, &handle)
        .await?;

    let (dvc_event_tx, mut dvc_event_rx) = mpsc::unbounded_channel::<DvcEvent>();
    let drdynvc = DrdynvcClient::new().with_dynamic_channel(RdpViewDvc::new(dvc_event_tx));

    let mut connector =
        ClientConnector::new(build_config(&params), client_addr).with_static_channel(drdynvc);

    let mut framed = TokioFramed::new(stream);
    handle.set_status("rdp handshake");
    let should_upgrade = connect_begin(&mut framed, &mut connector)
        .await
        .map_err(|e| format!("connect_begin: {e}"))?;

    let stream = framed.into_inner_no_leftover();
    handle.set_status("tls upgrade");
    let (tls_stream, cert) = ironrdp_tls::upgrade(stream, &params.host)
        .await
        .map_err(|e| format!("tls upgrade: {e}"))?;
    let server_public_key = ironrdp_tls::extract_tls_server_public_key(&cert)
        .ok_or_else(|| "missing TLS server public key".to_string())?
        .to_vec();

    let upgraded = mark_as_upgraded(should_upgrade, &mut connector);
    let mut tls_framed = TokioFramed::new(tls_stream);
    let mut net_client = NoopNetworkClient;

    handle.set_status("nla auth");
    let outcome = connect_finalize(
        upgraded,
        connector,
        &mut tls_framed,
        &mut net_client,
        ServerName::new(&params.host),
        server_public_key,
        None,
    )
    .await
    .map_err(|e| format!("connect_finalize: {e}"))?;

    let conn_result = outcome
        .into_connected()
        .map_err(|e| format!("redirected: {e}"))?;

    let mut active_stage = ActiveStageBuilder {
        static_channels: conn_result.static_channels,
        user_channel_id: conn_result.user_channel_id,
        io_channel_id: conn_result.io_channel_id,
        message_channel_id: conn_result.message_channel_id,
        share_id: conn_result.share_id,
        compression_type: conn_result.compression_type,
        enable_server_pointer: false,
        pointer_software_rendering: false,
    }
    .build();

    if let Some(frame) = suppress_desktop(&active_stage, conn_result.suppress_output_support)? {
        tls_framed
            .write_all(&frame)
            .await
            .map_err(|e| format!("tls write suppress desktop: {e}"))?;
    }

    let mut image = DecodedImage::new(
        ironrdp_graphics::image_processing::PixelFormat::RgbA32,
        conn_result.desktop_size.width,
        conn_result.desktop_size.height,
    );

    handle.set_status("waiting for windows bridge");

    let (mut out_frame_tx, mut out_frame_rx) = mpsc::unbounded_channel::<Frame>();
    let mut incoming: Option<mpsc::Receiver<Incoming>> = None;
    let streams: Streams = Arc::new(Mutex::new(HashMap::new()));
    let mut next_stream_id = 1u32;
    let mut dvc_channel_id: Option<u32> = None;
    let bridge_timeout = tokio::time::sleep(Duration::from_secs(30));
    tokio::pin!(bridge_timeout);

    loop {
        tokio::select! {
            _ = &mut bridge_timeout, if dvc_channel_id.is_none() => {
                return Err("windows bridge timeout".into());
            }
            accepted = async { incoming.as_mut()?.recv().await }, if incoming.is_some() => {
                let (sock, port) = accepted.ok_or("loopback accept failed")?;
                open_stream(sock, port, next_stream_id, &streams, &out_frame_tx);
                next_stream_id += 1;
            }
            Some(ev) = dvc_event_rx.recv() => {
                match ev {
                    DvcEvent::Opened(cid) => {
                        incoming = Some(handle.attach_ports(mosaic_port).await?);
                        dvc_channel_id = Some(cid);
                        handle.set_status("ready");
                    }
                    DvcEvent::Closed => {
                        bridge_timeout.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(30));
                        dvc_channel_id = None;
                        incoming = None;
                        // Never carry writes or unaccepted sockets across a bridge outage.
                        (out_frame_tx, out_frame_rx) = mpsc::unbounded_channel();

                        handle.set_status("waiting for windows bridge");
                        if let Ok(mut map) = streams.lock() {
                            map.clear();
                        }
                    }
                    DvcEvent::Frame(frame) => {
                        match frame.kind {
                            FrameType::Data => {
                                if let Ok(map) = streams.lock()
                                    && let Some(tx) = map.get(&frame.stream_id) {
                                        let _ = tx.send(frame.payload);
                                    }
                            }
                            FrameType::Close => {
                                if let Ok(mut map) = streams.lock() {
                                    map.remove(&frame.stream_id);
                                }
                            }
                            FrameType::Open => {}
                        }
                    }
                }
            }
            Some(frame) = out_frame_rx.recv(), if dvc_channel_id.is_some() => {
                if let Some(cid) = dvc_channel_id {
                    let msg: DvcMessage = Box::new(RawDvcBytes(frame.encode()));
                    let svc_msgs = encode_dvc_messages(cid, vec![msg], ChannelFlags::empty())
                        .map_err(|e| format!("encode_dvc_messages: {e}"))?;
                    let raw = active_stage
                        .encode_dvc_messages(svc_msgs)
                        .map_err(|e| format!("active_stage encode_dvc: {e}"))?;
                    tls_framed
                        .write_all(&raw)
                        .await
                        .map_err(|e| format!("tls write: {e}"))?;
                }
            }
            pdu = tls_framed.read_pdu() => {
                let (action, payload) = pdu.map_err(|e| format!("read_pdu: {e}"))?;
                let outputs = active_stage
                    .process(&mut image, action, &payload, None)
                    .map_err(|e| format!("active_stage process: {e}"))?;
                for out in outputs {
                    match out {
                        ActiveStageOutput::ResponseFrame(frame) => {
                            tls_framed
                                .write_all(&frame)
                                .await
                                .map_err(|e| format!("tls write response: {e}"))?;
                        }
                        other => check_session_status(other)?,
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod recovery_tests;

#[cfg(test)]
mod backlog_tests;

#[cfg(test)]
mod suspended_tests;

#[cfg(test)]
mod transport_tests {
    use super::*;
    use std::net::{IpAddr, Ipv4Addr};
    use tokio::io::DuplexStream;

    #[tokio::test]
    async fn reconnect_keeps_origin_and_discards_offline_requests() {
        let first = SessionHandle::new(None);
        first.bind_ports(0).await.unwrap();
        let address = ("127.0.0.1", first.local_port());
        let mut rx = first.ports.lock().unwrap().as_ref().unwrap().attach();
        let first_client = TcpStream::connect(address).await.unwrap();
        let (sock, port) = rx.recv().await.unwrap();
        assert_eq!(port, PROGRESS);
        drop((first_client, sock, rx));

        let mut offline = TcpStream::connect(address).await.unwrap();
        let mut buf = [0; 1];
        let result = tokio::time::timeout(Duration::from_secs(1), offline.read(&mut buf)).await;
        assert!(matches!(result, Ok(Ok(0)) | Ok(Err(_))));

        let next = SessionHandle::new(None);
        next.inherit_ports(&first);
        first.stop_keep_vpn();
        next.bind_ports(0).await.unwrap();
        assert_eq!(next.local_port(), address.1);
        let mut rx = next.ports.lock().unwrap().as_ref().unwrap().attach();
        let client = TcpStream::connect(address).await.unwrap();
        let (sock, _) = rx.recv().await.unwrap();
        assert_eq!(sock.peer_addr().unwrap(), client.local_addr().unwrap());
    }

    struct DuplexTransport {
        client_side: Mutex<Option<DuplexStream>>,
        client_addr: SocketAddr,
        seen_target: Arc<Mutex<Option<(String, u16)>>>,
    }

    impl RdpTransport for DuplexTransport {
        type Stream = DuplexStream;

        async fn connect(
            &self,
            host: &str,
            port: u16,
            handle: &Arc<SessionHandle>,
        ) -> Result<ConnectedStream<DuplexStream>, String> {
            handle.set_status("connecting tcp");
            *self.seen_target.lock().unwrap() = Some((host.to_string(), port));
            let stream = self
                .client_side
                .lock()
                .unwrap()
                .take()
                .ok_or_else(|| "duplex already consumed".to_string())?;
            Ok(ConnectedStream {
                stream,
                client_addr: self.client_addr,
            })
        }
    }

    fn sample_params() -> ConnectParams {
        ConnectParams {
            host: "workstation.example.internal".to_string(),
            port: 3389,
            username: "user".to_string(),
            password: "secret".to_string(),
            domain: Some("CORP".to_string()),
        }
    }

    #[tokio::test]
    async fn generic_duplex_transport_starts_rdp_handshake() {
        let (client_side, mut server_side) = tokio::io::duplex(16 * 1024);
        let seen_target = Arc::new(Mutex::new(None));
        let transport = DuplexTransport {
            client_side: Mutex::new(Some(client_side)),
            client_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 200, 0, 42)), 49152),
            seen_target: seen_target.clone(),
        };
        let handle = SessionHandle::new(None);
        let task = tokio::spawn(run_session_with_transport(
            sample_params(),
            transport,
            0,
            handle.clone(),
        ));

        // TPKT header (version 3, reserved 0) + X.224 Connection Request PDU.
        let mut buf = [0u8; 64];
        let n = server_side.read(&mut buf).await.expect("read x224 cr");
        assert!(n >= 11, "expected TPKT + X.224 CR, got {n} bytes");
        assert_eq!(&buf[0..2], &[0x03, 0x00]);
        assert_eq!(
            seen_target.lock().unwrap().clone(),
            Some(("workstation.example.internal".to_string(), 3389))
        );
        assert_ne!(handle.local_port(), 0);

        drop(server_side);
        task.await.unwrap();
        assert!(
            handle.status().starts_with("error: connect_begin:"),
            "unexpected status: {}",
            handle.status()
        );
    }

    #[tokio::test]
    async fn generic_duplex_transport_stops_cleanly() {
        let (client_side, mut server_side) = tokio::io::duplex(16 * 1024);
        let transport = DuplexTransport {
            client_side: Mutex::new(Some(client_side)),
            client_addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 200, 0, 43)), 49153),
            seen_target: Arc::new(Mutex::new(None)),
        };
        let handle = SessionHandle::new(None);
        let task = tokio::spawn(run_session_with_transport(
            sample_params(),
            transport,
            0,
            handle.clone(),
        ));

        let mut buf = [0u8; 64];
        let n = server_side.read(&mut buf).await.expect("read x224 cr");
        assert!(n >= 11);
        assert_eq!(handle.status(), "rdp handshake");

        handle.stop();
        task.await.unwrap();
        assert_eq!(handle.status(), "disconnected");
    }
}
