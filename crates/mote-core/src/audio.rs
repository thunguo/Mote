//! Low-latency 48 kHz stereo Opus audio encoder/decoder powered by pure-Rust `rusty-opus`.
//!
//! Shared across Mac Host (encoder), iOS Client (decoder), and future Android Client (decoder)
//! with zero C/CMake cross-compilation dependencies and runtime NEON/AVX2 SIMD dispatch.

use rusty_opus::{Application, OpusDecoder, OpusEncoder};

use crate::MoteError;

pub const AUDIO_SAMPLE_RATE: i32 = 48_000;
pub const AUDIO_CHANNELS: usize = 2;
/// 20 ms frame at 48 kHz = 960 samples per channel (1920 interleaved f32 samples).
pub const AUDIO_FRAME_SAMPLES: usize = 960;
pub const AUDIO_FRAME_INTERLEAVED_FLOATS: usize = AUDIO_FRAME_SAMPLES * AUDIO_CHANNELS;

/// Streaming 48 kHz stereo Opus encoder accepting arbitrary-length interleaved f32 PCM chunks
/// and emitting exact 20 ms Opus packets ready for QUIC `AudioFramePacket` framing.
pub struct MoteOpusEncoder {
    encoder: OpusEncoder,
    staging: Vec<f32>,
    packet_buf: Vec<u8>,
    seq: u32,
}

impl MoteOpusEncoder {
    pub fn new(bitrate_bps: i32) -> Result<Self, MoteError> {
        let mut encoder = OpusEncoder::new(AUDIO_SAMPLE_RATE, AUDIO_CHANNELS, Application::Audio)
            .map_err(|e| MoteError::Protocol(format!("init opus encoder: {e:?}")))?;
        encoder.bitrate_bps = bitrate_bps.clamp(32_000, 192_000);
        Ok(Self {
            encoder,
            staging: Vec::with_capacity(AUDIO_FRAME_INTERLEAVED_FLOATS * 4),
            packet_buf: vec![0u8; 1500],
            seq: 0,
        })
    }

    pub fn set_bitrate(&mut self, bitrate_bps: i32) {
        self.encoder.bitrate_bps = bitrate_bps.clamp(32_000, 192_000);
    }

    pub fn reset(&mut self) {
        self.staging.clear();
        self.seq = 0;
    }

    /// Appends little-endian interleaved f32 stereo PCM bytes (`48 kHz, 2 ch`) and returns
    /// 0..N encoded `(seq, opus_packet)` tuples for every complete 20 ms frame accumulated.
    pub fn push_pcm_f32_le(&mut self, pcm_bytes: &[u8]) -> Result<Vec<(u32, Vec<u8>)>, MoteError> {
        let float_count = pcm_bytes.len() / 4;
        if float_count == 0 {
            return Ok(Vec::new());
        }
        self.staging.reserve(float_count);
        for chunk in pcm_bytes.chunks_exact(4) {
            let v = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
            // Guard against NaN/Inf from system audio taps
            self.staging
                .push(if v.is_finite() { v.clamp(-1.0, 1.0) } else { 0.0 });
        }

        // Prevent unbounded latency buildup if host stalls > 200 ms
        let max_backlog = AUDIO_FRAME_INTERLEAVED_FLOATS * 10;
        if self.staging.len() > max_backlog {
            let excess = self.staging.len() - max_backlog;
            self.staging.drain(..excess);
        }

        let mut packets = Vec::new();
        while self.staging.len() >= AUDIO_FRAME_INTERLEAVED_FLOATS {
            let len = self
                .encoder
                .encode(
                    &self.staging[..AUDIO_FRAME_INTERLEAVED_FLOATS],
                    AUDIO_FRAME_SAMPLES,
                    &mut self.packet_buf,
                )
                .map_err(|e| MoteError::Protocol(format!("opus encode: {e:?}")))?;
            self.staging.drain(..AUDIO_FRAME_INTERLEAVED_FLOATS);
            let seq = self.seq;
            self.seq = self.seq.wrapping_add(1);
            packets.push((seq, self.packet_buf[..len].to_vec()));
        }
        Ok(packets)
    }
}

/// 48 kHz stereo Opus decoder outputting little-endian interleaved f32 PCM bytes
/// (`960 * 2 * 4 = 7680` bytes per 20 ms packet), supporting automatic packet-loss concealment
/// when given an empty slice.
pub struct MoteOpusDecoder {
    decoder: OpusDecoder,
    out_pcm: Vec<f32>,
}

impl MoteOpusDecoder {
    pub fn new() -> Result<Self, MoteError> {
        let decoder = OpusDecoder::new(AUDIO_SAMPLE_RATE, AUDIO_CHANNELS)
            .map_err(|e| MoteError::Protocol(format!("init opus decoder: {e:?}")))?;
        Ok(Self {
            decoder,
            out_pcm: vec![0.0f32; AUDIO_FRAME_INTERLEAVED_FLOATS * 3], // up to 60 ms packet
        })
    }

    pub fn decode_to_pcm_f32_le(&mut self, opus_packet: &[u8]) -> Result<Vec<u8>, MoteError> {
        let frame_size = if opus_packet.is_empty() {
            AUDIO_FRAME_SAMPLES // Conceal exactly one 20 ms frame on PLC
        } else {
            self.out_pcm.len() / AUDIO_CHANNELS
        };
        let samples_per_ch = self
            .decoder
            .decode(opus_packet, frame_size, &mut self.out_pcm)
            .map_err(|e| MoteError::Protocol(format!("opus decode: {e:?}")))?;
        let total_floats = samples_per_ch * AUDIO_CHANNELS;
        let mut bytes = Vec::with_capacity(total_floats * 4);
        for &sample in &self.out_pcm[..total_floats] {
            bytes.extend_from_slice(&sample.to_le_bytes());
        }
        Ok(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opus_stereo_48khz_roundtrip() {
        let mut enc = MoteOpusEncoder::new(96_000).expect("encoder");
        let mut dec = MoteOpusDecoder::new().expect("decoder");

        let mut pcm_bytes = Vec::with_capacity(AUDIO_FRAME_INTERLEAVED_FLOATS * 4);
        for i in 0..AUDIO_FRAME_SAMPLES {
            let t = i as f32 / AUDIO_SAMPLE_RATE as f32;
            let l = (2.0 * std::f32::consts::PI * 440.0 * t).sin() * 0.4;
            let r = (2.0 * std::f32::consts::PI * 660.0 * t).sin() * 0.4;
            pcm_bytes.extend_from_slice(&l.to_le_bytes());
            pcm_bytes.extend_from_slice(&r.to_le_bytes());
        }

        let pkts = enc.push_pcm_f32_le(&pcm_bytes).expect("encode");
        assert_eq!(pkts.len(), 1);
        assert!(pkts[0].1.len() > 10 && pkts[0].1.len() < 400);

        let decoded = dec.decode_to_pcm_f32_le(&pkts[0].1).expect("decode");
        assert_eq!(decoded.len(), AUDIO_FRAME_INTERLEAVED_FLOATS * 4);

        // Verify PLC (empty packet) works without error
        let plc = dec.decode_to_pcm_f32_le(&[]).expect("plc");
        assert_eq!(plc.len(), AUDIO_FRAME_INTERLEAVED_FLOATS * 4);
    }
}
