pub mod frame;

/// Generated Protocol Buffers types for Mote Stream 0 (Control) & Stream 1 (Semantic/Input).
pub mod v1 {
    include!(concat!(env!("OUT_DIR"), "/mote.v1.rs"));
}

pub use frame::{
    AUDIO_FRAME_HEADER_LEN, AudioFrameHeader, AudioFramePacket, ColorSpace, FrameCodec, FrameError,
    MOTE_ALPN, PROTOCOL_VERSION, QuicStreamTag, VIDEO_FRAME_HEADER_LEN, VideoFrameHeader,
    VideoFramePacket, VideoStreamKind,
};
pub use prost::Message;

#[cfg(test)]
mod tests {
    use super::*;
    use bytes::Bytes;

    #[test]
    fn video_frame_header_roundtrip() {
        let hdr = VideoFrameHeader {
            frame_id: 42_001,
            gop_id: 17,
            is_keyframe: true,
            codec: FrameCodec::Hevc,
            color_space: ColorSpace::DisplayP3,
            stream_kind: VideoStreamKind::Window,
            capture_ts_us: 1_735_232_000_123_456,
        };
        let raw = hdr.to_bytes();
        assert_eq!(raw.len(), VIDEO_FRAME_HEADER_LEN);
        let decoded = VideoFrameHeader::decode(&raw).expect("decode header");
        assert_eq!(decoded, hdr);
    }

    #[test]
    fn video_frame_packet_roundtrip() {
        let pkt = VideoFramePacket {
            header: VideoFrameHeader {
                frame_id: 99,
                gop_id: 3,
                is_keyframe: false,
                codec: FrameCodec::H264,
                color_space: ColorSpace::Srgb,
                stream_kind: VideoStreamKind::VirtualDisplay,
                capture_ts_us: 9_876_543,
            },
            payload: Bytes::from_static(&[0x00, 0x00, 0x00, 0x01, 0x41, 0x9a]),
        };
        let encoded = pkt.encode();
        assert_eq!(encoded.len(), VIDEO_FRAME_HEADER_LEN + 6);
        let decoded = VideoFramePacket::decode(encoded).expect("decode packet");
        assert_eq!(decoded, pkt);
    }

    #[test]
    fn audio_frame_packet_roundtrip() {
        let pkt = AudioFramePacket {
            header: AudioFrameHeader {
                seq: 777,
                capture_ts_us: 123_456_789,
            },
            payload: Bytes::from_static(&[0xf8, 0xff, 0xfe]),
        };
        let encoded = pkt.encode();
        assert_eq!(encoded.len(), AUDIO_FRAME_HEADER_LEN + 3);
        let decoded = AudioFramePacket::decode(encoded).expect("decode audio");
        assert_eq!(decoded, pkt);
    }

    #[test]
    fn protobuf_control_and_semantic_roundtrip() {
        let ctrl = v1::ControlMessage {
            seq: 1,
            payload: Some(v1::control_message::Payload::Hello(v1::Hello {
                protocol_version: PROTOCOL_VERSION,
                device_name: "iPhone 16 Pro".into(),
                platform: v1::Platform::Ios as i32,
                supported_codecs: vec![v1::VideoCodec::Hevc as i32, v1::VideoCodec::H264 as i32],
                max_width: 1206,
                max_height: 2622,
                max_fps: 120,
            })),
        };
        let bytes = ctrl.encode_to_vec();
        let decoded = v1::ControlMessage::decode(bytes.as_slice()).expect("decode control");
        assert_eq!(decoded, ctrl);

        let sem = v1::SemanticMessage {
            seq: 2,
            payload: Some(v1::semantic_message::Payload::PointerInput(
                v1::PointerInput {
                    window_id: 1024,
                    phase: v1::PointerPhase::Tap as i32,
                    x_norm: 0.42,
                    y_norm: 0.73,
                    magnetic_assist: true,
                    tap_id: 42,
                    stream_id: 1234,
                },
            )),
        };
        let sem_bytes = sem.encode_to_vec();
        let sem_decoded = v1::SemanticMessage::decode(sem_bytes.as_slice()).expect("decode sem");
        assert_eq!(sem_decoded, sem);
    }
}
