use std::collections::HashMap;
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Arc, Mutex};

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
use tokio::net::{TcpListener, TcpStream, UnixStream};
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

// Mosaic, the app for the agents that run on the workstation.
const MOSAIC: u16 = 3200;
const PROGRESS: u16 = 3190;

type Streams = Arc<Mutex<HashMap<u32, mpsc::UnboundedSender<Vec<u8>>>>>;

pub struct SessionHandle {
    local_port: AtomicU16,
    pub relay: Mutex<Option<mpsc::Sender<UnixStream>>>,
    status: Mutex<String>,
    status_changed: Option<extern "C" fn()>,
    stopped: tokio::sync::Notify,
}

impl SessionHandle {
    pub fn new(status_changed: Option<extern "C" fn()>) -> Arc<Self> {
        Arc::new(Self {
            local_port: AtomicU16::new(0),
            relay: Mutex::new(None),
            status: Mutex::new("connecting".to_string()),
            status_changed,
            stopped: tokio::sync::Notify::new(),
        })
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

    pub fn stop(&self) {
        self.stopped.notify_one();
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

fn open_stream(
    sock: impl AsyncRead + AsyncWrite + Send + 'static,
    target: impl ToString,
    sid: u32,
    streams: &Streams,
    out_frame_tx: &mpsc::UnboundedSender<Frame>,
) {
    let (to_sock_tx, mut to_sock_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    if let Ok(mut map) = streams.lock() {
        map.insert(sid, to_sock_tx);
    }
    let _ = out_frame_tx.send(Frame {
        kind: FrameType::Open,
        stream_id: sid,
        payload: target.to_string().into_bytes(),
    });
    let out_tx = out_frame_tx.clone();
    let streams_ref = streams.clone();
    tokio::spawn(async move {
        let (mut r, mut w) = tokio::io::split(sock);
        let writer = tokio::spawn(async move {
            while let Some(chunk) = to_sock_rx.recv().await {
                if w.write_all(&chunk).await.is_err() {
                    break;
                }
            }
            let _ = w.shutdown().await;
        });
        let mut buf = [0u8; 16384];
        loop {
            match r.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if out_tx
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
            }
        }
        let _ = out_tx.send(Frame {
            kind: FrameType::Close,
            stream_id: sid,
            payload: Vec::new(),
        });
        if let Ok(mut map) = streams_ref.lock() {
            map.remove(&sid);
        }
        writer.abort();
    });
}

#[tokio::test]
async fn relay_is_private_and_closes_with_the_channel() {
    let (mut phone, relay) = UnixStream::pair().unwrap();
    let (tx, mut rx) = mpsc::unbounded_channel();
    let streams: Streams = Arc::default();
    open_stream(relay, "relay", 2, &streams, &tx);
    let open = rx.recv().await.unwrap();
    assert_eq!(
        (open.kind, open.stream_id, open.payload),
        (FrameType::Open, 2, b"relay".to_vec())
    );
    phone.write_all(b"touch").await.unwrap();
    assert_eq!(rx.recv().await.unwrap().payload, b"touch");
    streams
        .lock()
        .unwrap()
        .remove(&2)
        .unwrap()
        .send(b"frame".to_vec())
        .unwrap();
    let mut bytes = Vec::new();
    tokio::time::timeout(
        std::time::Duration::from_secs(2),
        phone.read_to_end(&mut bytes),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(bytes, b"frame");
}

pub async fn run_session(params: ConnectParams, handle: Arc<SessionHandle>) {
    let result = tokio::select! {
        biased;
        _ = handle.stopped.notified() => Ok(()),
        outcome = run_session_inner(params, handle.clone()) => outcome,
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

async fn run_session_inner(
    params: ConnectParams,
    handle: Arc<SessionHandle>,
) -> Result<(), String> {
    // Mosaic only answers requests whose Host is its own port, so mirror that port here.
    let mosaic = bind(MOSAIC).await?;
    let progress = bind(0).await?;
    let port = progress
        .local_addr()
        .map_err(|e| format!("local_addr: {e}"))?
        .port();
    handle.local_port.store(port, Ordering::SeqCst);

    handle.set_status("connecting tcp");
    let tcp = TcpStream::connect((params.host.as_str(), params.port))
        .await
        .map_err(|e| format!("tcp connect: {e}"))?;
    let _ = tcp.set_nodelay(true);
    let client_addr = tcp.local_addr().map_err(|e| format!("local_addr: {e}"))?;

    let (dvc_event_tx, mut dvc_event_rx) = mpsc::unbounded_channel::<DvcEvent>();
    let drdynvc = DrdynvcClient::new().with_dynamic_channel(RdpViewDvc::new(dvc_event_tx));

    let mut connector =
        ClientConnector::new(build_config(&params), client_addr).with_static_channel(drdynvc);

    let mut framed = TokioFramed::new(tcp);
    handle.set_status("rdp handshake");
    let should_upgrade = connect_begin(&mut framed, &mut connector)
        .await
        .map_err(|e| format!("connect_begin: {e}"))?;

    let tcp_stream = framed.into_inner_no_leftover();
    handle.set_status("tls upgrade");
    let (tls_stream, cert) = ironrdp_tls::upgrade(tcp_stream, &params.host)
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

    let (out_frame_tx, mut out_frame_rx) = mpsc::unbounded_channel::<Frame>();
    let (relay_tx, mut relay_rx) = mpsc::channel(1);
    *handle.relay.lock().unwrap() = Some(relay_tx);
    let streams: Streams = Arc::new(Mutex::new(HashMap::new()));
    let mut next_stream_id = 1u32;
    let mut dvc_channel_id: Option<u32> = None;

    loop {
        tokio::select! {
            accepted = mosaic.accept(), if dvc_channel_id.is_some() => {
                if let Ok((sock, _)) = accepted {
                    let _ = sock.set_nodelay(true);
                    open_stream(sock, MOSAIC, next_stream_id, &streams, &out_frame_tx);
                    next_stream_id += 1;
                }
            }
            accepted = progress.accept(), if dvc_channel_id.is_some() => {
                if let Ok((sock, _)) = accepted {
                    let _ = sock.set_nodelay(true);
                    open_stream(sock, PROGRESS, next_stream_id, &streams, &out_frame_tx);
                    next_stream_id += 1;
                }
            }
            Some(sock) = relay_rx.recv(), if dvc_channel_id.is_some() => {
                open_stream(sock, "relay", next_stream_id, &streams, &out_frame_tx);
                next_stream_id += 1;
            }
            Some(ev) = dvc_event_rx.recv() => {
                match ev {
                    DvcEvent::Opened(cid) => {
                        dvc_channel_id = Some(cid);
                        handle.set_status("ready");
                    }
                    DvcEvent::Closed => {
                        dvc_channel_id = None;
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
                        ActiveStageOutput::Terminate(_) => {
                            return Ok(());
                        }
                        _ => {}
                    }
                }
            }
        }
    }
}
