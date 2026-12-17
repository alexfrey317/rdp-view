pub const HEADER_SIZE: usize = 9;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameType {
    Open = 1,
    Data = 2,
    Close = 3,
}

impl FrameType {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Open),
            2 => Some(Self::Data),
            3 => Some(Self::Close),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub kind: FrameType,
    pub stream_id: u32,
    pub payload: Vec<u8>,
}

impl Frame {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(HEADER_SIZE + self.payload.len());
        out.push(self.kind as u8);
        out.extend_from_slice(&self.stream_id.to_be_bytes());
        out.extend_from_slice(&(self.payload.len() as u32).to_be_bytes());
        out.extend_from_slice(&self.payload);
        out
    }

    pub fn decode(data: &[u8]) -> Option<Self> {
        if data.len() < HEADER_SIZE {
            return None;
        }
        let kind = FrameType::from_u8(data[0])?;
        let stream_id = u32::from_be_bytes(data[1..5].try_into().ok()?);
        let len = u32::from_be_bytes(data[5..9].try_into().ok()?) as usize;
        if data.len() < HEADER_SIZE + len {
            return None;
        }
        Some(Self {
            kind,
            stream_id,
            payload: data[HEADER_SIZE..HEADER_SIZE + len].to_vec(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_open_and_data() {
        let open = Frame {
            kind: FrameType::Open,
            stream_id: 7,
            payload: b"3190".to_vec(),
        };
        assert_eq!(Frame::decode(&open.encode()), Some(open));

        let close = Frame {
            kind: FrameType::Close,
            stream_id: 99,
            payload: Vec::new(),
        };
        assert_eq!(Frame::decode(&close.encode()), Some(close));
        assert_eq!(Frame::decode(&[1, 0, 0]), None);
    }
}
