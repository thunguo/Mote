use bytes::{Buf, BufMut, Bytes, BytesMut};
use thiserror::Error;

/// Current Mote wire protocol version.
pub const PROTOCOL_VERSION: u32 = 1;

/// ALPN identifier negotiated over iroh QUIC connections.
pub const MOTE_ALPN: &[u8] = b"mote/v1";

/// Fixed wire size of [`VideoFrameHeader`] in bytes.
pub const VIDEO_FRAME_HEADER_LEN: usize = 16;

/// Fixed wire size of [`AudioFrameHeader`] in bytes.
pub const AUDIO_FRAME_HEADER_LEN: usize = 12;

/// Stream kind discriminator written as the first byte of every QUIC stream.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QuicStreamTag {
    Control = 0x00,
    Semantic = 0x01,
    VideoGop = 0x02,
    Audio = 0x03,
}

impl TryFrom<u8> for QuicStreamTag {
    type Error = FrameError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0x00 => Ok(Self::Control),
            0x01 => Ok(Self::Semantic),
            0x02 => Ok(Self::VideoGop),
            0x03 => Ok(Self::Audio),
            other => Err(FrameError::InvalidStreamTag(other)),
        }
    }
}

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameCodec {
    Hevc = 0,
    H264 = 1,
    Av1 = 2,
}

impl TryFrom<u8> for FrameCodec {
    type Error = FrameError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0 => Ok(Self::Hevc),
            1 => Ok(Self::H264),
            2 => Ok(Self::Av1),
            other => Err(FrameError::InvalidCodec(other)),
        }
    }
}

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColorSpace {
    Srgb = 0,
    DisplayP3 = 1,
    Hdr10 = 2,
}

impl TryFrom<u8> for ColorSpace {
    type Error = FrameError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0 => Ok(Self::Srgb),
            1 => Ok(Self::DisplayP3),
            2 => Ok(Self::Hdr10),
            other => Err(FrameError::InvalidColorSpace(other)),
        }
    }
}

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoStreamKind {
    Window = 0,
    VirtualDisplay = 1,
    FullDesktop = 2,
}

impl TryFrom<u8> for VideoStreamKind {
    type Error = FrameError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0 => Ok(Self::Window),
            1 => Ok(Self::VirtualDisplay),
            2 => Ok(Self::FullDesktop),
            other => Err(FrameError::InvalidVideoStreamKind(other)),
        }
    }
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum FrameError {
    #[error("buffer too short: expected at least {expected} bytes, got {actual}")]
    BufferTooShort { expected: usize, actual: usize },
    #[error("invalid stream tag: 0x{0:02x}")]
    InvalidStreamTag(u8),
    #[error("invalid video codec bits: {0}")]
    InvalidCodec(u8),
    #[error("invalid color space bits: {0}")]
    InvalidColorSpace(u8),
    #[error("invalid video stream kind: {0}")]
    InvalidVideoStreamKind(u8),
}

/// Compact 16-byte fixed header preceding every encoded video frame payload.
///
/// Layout (big-endian):
/// - `frame_id`: `u32` (bytes 0..4)
/// - `gop_id`: `u16` (bytes 4..6)
/// - `flags`: `u8` (byte 6: bit 0 = keyframe, bits 1..=2 = codec, bits 3..=4 = color_space)
/// - `stream_kind`: `u8` (byte 7)
/// - `capture_ts_us`: `u64` (bytes 8..16)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoFrameHeader {
    pub frame_id: u32,
    pub gop_id: u16,
    pub is_keyframe: bool,
    pub codec: FrameCodec,
    pub color_space: ColorSpace,
    pub stream_kind: VideoStreamKind,
    pub capture_ts_us: u64,
}

impl VideoFrameHeader {
    pub fn encode(&self, dst: &mut impl BufMut) {
        let mut flags = if self.is_keyframe { 1u8 } else { 0u8 };
        flags |= ((self.codec as u8) & 0x03) << 1;
        flags |= ((self.color_space as u8) & 0x03) << 3;

        dst.put_u32(self.frame_id);
        dst.put_u16(self.gop_id);
        dst.put_u8(flags);
        dst.put_u8(self.stream_kind as u8);
        dst.put_u64(self.capture_ts_us);
    }

    pub fn to_bytes(&self) -> [u8; VIDEO_FRAME_HEADER_LEN] {
        let mut buf = BytesMut::with_capacity(VIDEO_FRAME_HEADER_LEN);
        self.encode(&mut buf);
        let mut out = [0u8; VIDEO_FRAME_HEADER_LEN];
        out.copy_from_slice(&buf);
        out
    }

    pub fn decode(mut src: &[u8]) -> Result<Self, FrameError> {
        if src.len() < VIDEO_FRAME_HEADER_LEN {
            return Err(FrameError::BufferTooShort {
                expected: VIDEO_FRAME_HEADER_LEN,
                actual: src.len(),
            });
        }
        let frame_id = src.get_u32();
        let gop_id = src.get_u16();
        let flags = src.get_u8();
        let stream_kind = VideoStreamKind::try_from(src.get_u8())?;
        let capture_ts_us = src.get_u64();

        let is_keyframe = (flags & 0x01) != 0;
        let codec = FrameCodec::try_from((flags >> 1) & 0x03)?;
        let color_space = ColorSpace::try_from((flags >> 3) & 0x03)?;

        Ok(Self {
            frame_id,
            gop_id,
            is_keyframe,
            codec,
            color_space,
            stream_kind,
            capture_ts_us,
        })
    }
}

/// Complete encoded video frame packet (16B header + raw Annex-B / AVCC NAL payload).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoFramePacket {
    pub header: VideoFrameHeader,
    pub payload: Bytes,
}

impl VideoFramePacket {
    pub fn encode(&self) -> Bytes {
        let mut buf = BytesMut::with_capacity(VIDEO_FRAME_HEADER_LEN + self.payload.len());
        self.header.encode(&mut buf);
        buf.extend_from_slice(&self.payload);
        buf.freeze()
    }

    pub fn decode(mut data: Bytes) -> Result<Self, FrameError> {
        let header = VideoFrameHeader::decode(&data)?;
        let payload = data.split_off(VIDEO_FRAME_HEADER_LEN);
        Ok(Self { header, payload })
    }
}

/// Compact 12-byte header preceding every Opus audio frame payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AudioFrameHeader {
    pub seq: u32,
    pub capture_ts_us: u64,
}

impl AudioFrameHeader {
    pub fn encode(&self, dst: &mut impl BufMut) {
        dst.put_u32(self.seq);
        dst.put_u64(self.capture_ts_us);
    }

    pub fn decode(mut src: &[u8]) -> Result<Self, FrameError> {
        if src.len() < AUDIO_FRAME_HEADER_LEN {
            return Err(FrameError::BufferTooShort {
                expected: AUDIO_FRAME_HEADER_LEN,
                actual: src.len(),
            });
        }
        Ok(Self {
            seq: src.get_u32(),
            capture_ts_us: src.get_u64(),
        })
    }
}

/// Complete encoded audio frame packet (12B header + Opus payload).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioFramePacket {
    pub header: AudioFrameHeader,
    pub payload: Bytes,
}

impl AudioFramePacket {
    pub fn encode(&self) -> Bytes {
        let mut buf = BytesMut::with_capacity(AUDIO_FRAME_HEADER_LEN + self.payload.len());
        self.header.encode(&mut buf);
        buf.extend_from_slice(&self.payload);
        buf.freeze()
    }

    pub fn decode(mut data: Bytes) -> Result<Self, FrameError> {
        let header = AudioFrameHeader::decode(&data)?;
        let payload = data.split_off(AUDIO_FRAME_HEADER_LEN);
        Ok(Self { header, payload })
    }
}
