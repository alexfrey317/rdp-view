use std::collections::HashMap;
use std::sync::atomic::{AtomicU16, AtomicU32, Ordering};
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
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;

use crate::desktop::Desktop;
use crate::dvc::{DvcEvent, RawDvcBytes, RdpViewDvc};
use crate::framing::{Frame, FrameType};
use ironrdp_pdu::input::fast_path::FastPathInputEvent;

#[derive(Clone)]
pub struct ConnectParams {
    pub desktop: bool,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: String,
    pub domain: Option<String>,
    pub remote_target_port: u16,
}

pub const DECK: u16 = 3191;

pub struct SessionHandle {
    pub deck_frame: Mutex<Option<Vec<u8>>>,
    deck_input: mpsc::Sender<Vec<u8>>,
    deck_events: Mutex<Option<mpsc::Receiver<Vec<u8>>>>,
    pub desktop: Option<Desktop>,
    local_port: AtomicU16,
    status: Mutex<String>,
    stopped: tokio::sync::Notify,
    target_port: AtomicU16,
}

impl SessionHandle {
    pub fn new(initial_target_port: u16, desktop: Option<Desktop>) -> Arc<Self> {
        let (deck_input, events) = mpsc::channel(64);
        Arc::new(Self {
            deck_frame: Mutex::new(None),
            deck_input,
            deck_events: Mutex::new(Some(events)),
            desktop,
            local_port: AtomicU16::new(0),
            status: Mutex::new("connecting".to_string()),
            stopped: tokio::sync::Notify::new(),
            target_port: AtomicU16::new(initial_target_port),
        })
    }

    pub fn set_status(&self, msg: impl Into<String>) {
        if let Ok(mut s) = self.status.lock() {
            *s = msg.into();
        }
    }

    pub fn status(&self) -> String {
        self.status.lock().map(|s| s.clone()).unwrap_or_default()
    }

    pub fn local_port(&self) -> u16 {
        self.local_port.load(Ordering::SeqCst)
    }

    pub fn set_target_port(&self, port: u16) {
        self.target_port.store(port, Ordering::SeqCst);
    }

    pub fn try_deck_input(&self, command: Vec<u8>) -> bool {
        let status = self.status.lock().unwrap();
        *status == "ready" && self.deck_input.try_send(command).is_ok()
    }

    fn reset_deck(&self, commands: &mut mpsc::Receiver<Vec<u8>>) {
        self.set_status("waiting for windows bridge");
        while commands.try_recv().is_ok() {}
        *self.deck_frame.lock().unwrap() = None;
    }

    pub fn stop(&self) {
        self.stopped.notify_one();
    }
}

struct NoopNetworkClient;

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
            height: if params.desktop { 1100 } else { 600 },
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
        client_name: if params.desktop {
            "rdpview-deck"
        } else if params.remote_target_port == DECK {
            "rdpview-mobile"
        } else {
            "rdpview-ios"
        }
        .to_string(),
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

pub async fn run_session(
    params: ConnectParams,
    handle: Arc<SessionHandle>,
    events: mpsc::Receiver<Vec<FastPathInputEvent>>,
) {
    let result = tokio::select! {
        biased;
        _ = handle.stopped.notified() => Ok(()),
        outcome = run_session_inner(params, handle.clone(), events) => outcome,
    };
    if let Err(e) = result {
        handle.set_status(format!("error: {e}"));
    } else {
        handle.set_status("disconnected");
    }
}

async fn run_session_inner(
    params: ConnectParams,
    handle: Arc<SessionHandle>,
    mut events: mpsc::Receiver<Vec<FastPathInputEvent>>,
) -> Result<(), String> {
    let deck = params.remote_target_port == DECK;
    let listener = if params.desktop || deck {
        None
    } else {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| format!("loopback bind: {e}"))?;
        let port = listener
            .local_addr()
            .map_err(|e| format!("local_addr: {e}"))?
            .port();
        handle.local_port.store(port, Ordering::SeqCst);
        Some(listener)
    };

    handle.set_status("connecting tcp");
    let tcp = TcpStream::connect((params.host.as_str(), params.port))
        .await
        .map_err(|e| format!("tcp connect: {e}"))?;
    let _ = tcp.set_nodelay(true);
    let client_addr = tcp.local_addr().map_err(|e| format!("local_addr: {e}"))?;

    let (dvc_event_tx, mut dvc_event_rx) = mpsc::unbounded_channel::<DvcEvent>();
    let drdynvc = DrdynvcClient::new().with_dynamic_channel(RdpViewDvc::new(dvc_event_tx));

    let mut connector = ClientConnector::new(build_config(&params), client_addr);
    if !params.desktop {
        connector = connector.with_static_channel(drdynvc);
    }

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

    let mut image = DecodedImage::new(
        ironrdp_graphics::image_processing::PixelFormat::RgbA32,
        conn_result.desktop_size.width,
        conn_result.desktop_size.height,
    );

    if let Some(desktop) = &handle.desktop {
        handle.set_status("ready");
        let mut dirty = false;
        loop {
            let outputs = tokio::select! {
                _ = desktop.request.notified(), if dirty => {
                    desktop.snapshot(&image);
                    dirty = false;
                    continue;
                }
                Some(keys) = events.recv() => active_stage.process_fastpath_input(&mut image, &keys),
                pdu = tls_framed.read_pdu() => {
                    let (action, payload) = pdu.map_err(|e| format!("read_pdu: {e}"))?;
                    active_stage.process(&mut image, action, &payload, None)
                }
            }.map_err(|e| format!("desktop: {e}"))?;
            for output in outputs {
                match output {
                    ActiveStageOutput::ResponseFrame(frame) => {
                        tls_framed
                            .write_all(&frame)
                            .await
                            .map_err(|e| format!("desktop write: {e}"))?
                    }
                    ActiveStageOutput::GraphicsUpdate(_) => dirty = true,
                    ActiveStageOutput::DeactivateAll => {
                        image = crate::desktop::reactivate(
                            &mut tls_framed,
                            &conn_result.activation_factory,
                            &mut active_stage,
                        )
                        .await?;
                        dirty = true;
                    }
                    ActiveStageOutput::Terminate(_) => return Ok(()),
                    _ => {}
                }
            }
        }
    }
    let mut deck_events = handle.deck_events.lock().unwrap().take().unwrap();
    handle.set_status("waiting for windows bridge");

    let (out_frame_tx, mut out_frame_rx) = mpsc::unbounded_channel::<Frame>();
    let streams: Arc<Mutex<HashMap<u32, mpsc::UnboundedSender<Vec<u8>>>>> =
        Arc::new(Mutex::new(HashMap::new()));
    let next_stream_id = Arc::new(AtomicU32::new(1));
    let mut dvc_channel_id: Option<u32> = None;
    let bridge_timeout = std::time::Duration::from_secs(25);
    // Initial Windows logon may take longer. Bound only recovery after a channel closes.
    let mut deadline = tokio::time::Instant::now();
    let mut recovering_deck = false;

    loop {
        tokio::select! {
            _ = tokio::time::sleep_until(deadline), if recovering_deck => {
                return Err("Deck bridge timeout".into());
            }
            Some(payload) = deck_events.recv(), if deck && dvc_channel_id.is_some() && out_frame_rx.is_empty() => {
                let _ = out_frame_tx.send(Frame { kind: FrameType::Data, stream_id: 0, payload });
            }
            accepted = async { listener.as_ref().unwrap().accept().await }, if !deck && dvc_channel_id.is_some() => {
                if let Ok((sock, _)) = accepted {
                    let _ = sock.set_nodelay(true);
                    let sid = next_stream_id.fetch_add(1, Ordering::SeqCst);
                    let (to_sock_tx, mut to_sock_rx) = mpsc::unbounded_channel::<Vec<u8>>();
                    if let Ok(mut map) = streams.lock() {
                        map.insert(sid, to_sock_tx);
                    }
                    let target_port = handle.target_port.load(Ordering::SeqCst);
                    let _ = out_frame_tx.send(Frame {
                        kind: FrameType::Open,
                        stream_id: sid,
                        payload: target_port.to_string().into_bytes(),
                    });
                    let out_tx = out_frame_tx.clone();
                    let streams_ref = streams.clone();
                    tokio::spawn(async move {
                        let (mut r, mut w) = sock.into_split();
                        let writer = tokio::spawn(async move {
                            while let Some(chunk) = to_sock_rx.recv().await {
                                if w.write_all(&chunk).await.is_err() {
                                    break;
                                }
                            }
                        });
                        let mut buf = [0u8; 16384];
                        loop {
                            match r.read(&mut buf).await {
                                Ok(0) | Err(_) => break,
                                Ok(n) => {
                                    if out_tx.send(Frame {
                                        kind: FrameType::Data,
                                        stream_id: sid,
                                        payload: buf[..n].to_vec(),
                                    }).is_err() {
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
            }
            Some(ev) = dvc_event_rx.recv() => {
                match ev {
                    DvcEvent::Opened(cid) => {
                        dvc_channel_id = Some(cid);
                        handle.set_status("ready");
                    }
                    DvcEvent::Closed if deck => {
                        // A reconnect gets a new renderer. Discard any gestures meant for the old one.
                        if dvc_channel_id.take().is_some() && !recovering_deck {
                            recovering_deck = true;
                            deadline = tokio::time::Instant::now() + bridge_timeout;
                        }
                        handle.reset_deck(&mut deck_events);
                        while out_frame_rx.try_recv().is_ok() {}
                    }
                    DvcEvent::Closed => {
                        dvc_channel_id = None;
                        handle.set_status("waiting for windows bridge");
                        if let Ok(mut map) = streams.lock() {
                            map.clear();
                        }
                    }
                    DvcEvent::Frame(frame) if deck => {
                        if frame.kind == FrameType::Close {
                            return Err("Deck renderer unavailable".into());
                        }
                        if frame.kind == FrameType::Data && frame.stream_id == 0 && frame.payload.len() <= 2097152 {
                            recovering_deck = false;
                            *handle.deck_frame.lock().unwrap() = Some(frame.payload);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deck_reconnect_drops_old_input_and_frames() {
        let handle = SessionHandle::new(DECK, None);
        let mut commands = handle.deck_events.lock().unwrap().take().unwrap();
        handle.set_status("ready");
        *handle.deck_frame.lock().unwrap() = Some(vec![1, 2, 3]);
        assert!(handle.try_deck_input(vec![42]));
        handle.reset_deck(&mut commands);
        assert_eq!(handle.status(), "waiting for windows bridge");
        assert!(!handle.try_deck_input(vec![3]));
        assert!(commands.try_recv().is_err());
        assert!(handle.deck_frame.lock().unwrap().is_none());
        handle.set_status("ready");
        assert!(handle.try_deck_input(vec![7]));
        assert_eq!(commands.try_recv().unwrap(), vec![7]);
    }
}
