use ironrdp_core::{Encode, EncodeResult, WriteCursor, impl_as_any};
use ironrdp_dvc::{DvcClientProcessor, DvcEncode, DvcMessage, DvcProcessor};
use ironrdp_pdu::PduResult;
use tokio::sync::mpsc;

use crate::framing::Frame;

pub const CHANNEL_NAME: &str = "rdpview";

pub enum DvcEvent {
    Opened(u32),
    Frame(Frame),
    Closed,
}

pub struct RawDvcBytes(pub Vec<u8>);

impl Encode for RawDvcBytes {
    fn encode(&self, dst: &mut WriteCursor<'_>) -> EncodeResult<()> {
        dst.write_slice(&self.0);
        Ok(())
    }

    fn name(&self) -> &'static str {
        "RdpViewRawDvcBytes"
    }

    fn size(&self) -> usize {
        self.0.len()
    }
}

impl DvcEncode for RawDvcBytes {}

pub struct RdpViewDvc {
    tx: mpsc::UnboundedSender<DvcEvent>,
}

impl_as_any!(RdpViewDvc);

impl RdpViewDvc {
    pub fn new(tx: mpsc::UnboundedSender<DvcEvent>) -> Self {
        Self { tx }
    }
}

impl DvcProcessor for RdpViewDvc {
    fn channel_name(&self) -> &str {
        CHANNEL_NAME
    }

    fn start(&mut self, channel_id: u32) -> PduResult<Vec<DvcMessage>> {
        let _ = self.tx.send(DvcEvent::Opened(channel_id));
        Ok(Vec::new())
    }

    fn process(&mut self, _channel_id: u32, payload: &[u8]) -> PduResult<Vec<DvcMessage>> {
        if let Some(frame) = Frame::decode(payload) {
            let _ = self.tx.send(DvcEvent::Frame(frame));
        }
        Ok(Vec::new())
    }

    fn close(&mut self, _channel_id: u32) {
        let _ = self.tx.send(DvcEvent::Closed);
    }
}

impl DvcClientProcessor for RdpViewDvc {}
