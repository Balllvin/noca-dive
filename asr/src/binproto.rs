//! Zero-copy binary wire framing matching `/Users/alvin/src/noca-dive/bridge-rs/FAST_PROTOCOL.md` (NDB2).

use crate::protocol::WordTimestamp;
use std::io::{self, Read, Write};

pub const NDB2_MAGIC: u32 = 0x4E44_4232; // "NDB2"
pub const HEADER_LEN: usize = 16;
pub const MAX_PAYLOAD_LEN: usize = 16 * 1024 * 1024;

pub const KIND_JSON_EVENT: u16 = 0x0001;
pub const KIND_ASR_PCM_CHUNK: u16 = 0x0020;
pub const KIND_ASR_EVENT_BIN: u16 = 0x0021;
pub const KIND_FAST_CMD: u16 = 0x0030;

pub const FLAG_URGENT: u16 = 1 << 0;
pub const FLAG_RAW_BINARY: u16 = 1 << 1;

pub const ASR_BIN_PARTIAL: u16 = 1;
pub const ASR_BIN_FINAL: u16 = 2;
pub const ASR_BIN_SPEECH_START: u16 = 3;
pub const ASR_BIN_SPEECH_END: u16 = 4;
pub const ASR_BIN_MIC_SILENT: u16 = 5;

pub const ASR_FLAG_HAS_WORDS_TAIL: u16 = 1 << 0;

pub const PCM_FMT_S16LE: u16 = 1;
pub const PCM_FMT_F32LE: u16 = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameHeader {
    pub kind: u16,
    pub flags: u16,
    pub payload_len: u32,
    pub seq: u32,
}

impl FrameHeader {
    pub fn decode(bytes: &[u8; HEADER_LEN]) -> Result<Self, String> {
        let magic = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        if magic != NDB2_MAGIC {
            return Err(format!("bad NDB2 magic 0x{magic:08x}"));
        }
        let kind = u16::from_le_bytes([bytes[4], bytes[5]]);
        let flags = u16::from_le_bytes([bytes[6], bytes[7]]);
        let payload_len = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
        let seq = u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]);
        if payload_len as usize > MAX_PAYLOAD_LEN {
            return Err(format!("NDB2 payload_len {payload_len} exceeds {MAX_PAYLOAD_LEN}"));
        }
        Ok(Self {
            kind,
            flags,
            payload_len,
            seq,
        })
    }

    pub fn write_into(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(&NDB2_MAGIC.to_le_bytes());
        out.extend_from_slice(&self.kind.to_le_bytes());
        out.extend_from_slice(&self.flags.to_le_bytes());
        out.extend_from_slice(&self.payload_len.to_le_bytes());
        out.extend_from_slice(&self.seq.to_le_bytes());
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PcmHeader {
    pub utterance_id: u64,
    pub generation: u64,
    pub chunk_index: u32,
    pub sample_rate: u32,
    pub byte_len: u32,
    pub channels: u16,
    pub format: u16,
}

impl PcmHeader {
    pub const LEN: usize = 32;

    pub fn decode(b: &[u8]) -> Result<Self, String> {
        if b.len() < Self::LEN {
            return Err(format!("NdPcmHeader truncated: {} < {}", b.len(), Self::LEN));
        }
        Ok(Self {
            utterance_id: u64::from_le_bytes(b[0..8].try_into().unwrap()),
            generation: u64::from_le_bytes(b[8..16].try_into().unwrap()),
            chunk_index: u32::from_le_bytes(b[16..20].try_into().unwrap()),
            sample_rate: u32::from_le_bytes(b[20..24].try_into().unwrap()),
            byte_len: u32::from_le_bytes(b[24..28].try_into().unwrap()),
            channels: u16::from_le_bytes(b[28..30].try_into().unwrap()),
            format: u16::from_le_bytes(b[30..32].try_into().unwrap()),
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FastCmd {
    pub opcode: u16,
    pub flags: u16,
    pub arg0: i32,
    pub arg1: i32,
    pub reserved: u32,
}

impl FastCmd {
    pub const LEN: usize = 16;

    pub fn decode(b: &[u8]) -> Result<Self, String> {
        if b.len() < Self::LEN {
            return Err(format!("NdFastCmd truncated: {} < {}", b.len(), Self::LEN));
        }
        Ok(Self {
            opcode: u16::from_le_bytes(b[0..2].try_into().unwrap()),
            flags: u16::from_le_bytes(b[2..4].try_into().unwrap()),
            arg0: i32::from_le_bytes(b[4..8].try_into().unwrap()),
            arg1: i32::from_le_bytes(b[8..12].try_into().unwrap()),
            reserved: u32::from_le_bytes(b[12..16].try_into().unwrap()),
        })
    }
}

pub fn read_frame(r: &mut impl Read, payload: &mut Vec<u8>) -> io::Result<Option<FrameHeader>> {
    let mut hdr = [0u8; HEADER_LEN];
    match r.read_exact(&mut hdr) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let frame = FrameHeader::decode(&hdr)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    payload.clear();
    payload.resize(frame.payload_len as usize, 0);
    if frame.payload_len > 0 {
        r.read_exact(payload)?;
    }
    Ok(Some(frame))
}

pub fn encode_json_frame(out: &mut Vec<u8>, seq: u32, json_bytes: &[u8]) {
    out.clear();
    let hdr = FrameHeader {
        kind: KIND_JSON_EVENT,
        flags: 0,
        payload_len: json_bytes.len() as u32,
        seq,
    };
    hdr.write_into(out);
    out.extend_from_slice(json_bytes);
}

#[allow(clippy::too_many_arguments)]
pub fn encode_asr_event_bin(
    out: &mut Vec<u8>,
    seq: u32,
    urgent: bool,
    utterance_id: u64,
    latency_us: u32,
    bin_kind: u16,
    stability_q16: u16,
    stable_bytes: u16,
    text: &str,
    words: Option<&[WordTimestamp]>,
) {
    out.clear();
    let text_bytes = text.as_bytes();
    let has_words = words.is_some_and(|w| !w.is_empty());
    let mut payload_len = 24 + text_bytes.len();
    if let Some(ws) = words.filter(|w| !w.is_empty()) {
        payload_len += 2; // u16 word_count
        for w in ws {
            payload_len += 4 + 4 + 1 + 2 + w.word.len();
        }
    }
    let frame_flags = FLAG_RAW_BINARY | if urgent { FLAG_URGENT } else { 0 };
    let hdr = FrameHeader {
        kind: KIND_ASR_EVENT_BIN,
        flags: frame_flags,
        payload_len: payload_len as u32,
        seq,
    };
    hdr.write_into(out);

    let bin_flags = if has_words { ASR_FLAG_HAS_WORDS_TAIL } else { 0 };
    out.extend_from_slice(&utterance_id.to_le_bytes());
    out.extend_from_slice(&latency_us.to_le_bytes());
    out.extend_from_slice(&bin_kind.to_le_bytes());
    out.extend_from_slice(&stability_q16.to_le_bytes());
    out.extend_from_slice(&stable_bytes.to_le_bytes());
    out.extend_from_slice(&bin_flags.to_le_bytes());
    out.extend_from_slice(&(text_bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(text_bytes);

    if let Some(ws) = words.filter(|w| !w.is_empty()) {
        let count = ws.len().min(u16::MAX as usize);
        out.extend_from_slice(&(count as u16).to_le_bytes());
        for w in &ws[..count] {
            out.extend_from_slice(&(w.start_ms as u32).to_le_bytes());
            out.extend_from_slice(&(w.end_ms as u32).to_le_bytes());
            out.push(if w.join { 1 } else { 0 });
            let wb = w.word.as_bytes();
            let wlen = wb.len().min(u16::MAX as usize);
            out.extend_from_slice(&(wlen as u16).to_le_bytes());
            out.extend_from_slice(&wb[..wlen]);
        }
    }
}

pub fn write_all_frame(w: &mut impl Write, frame: &[u8]) -> io::Result<()> {
    w.write_all(frame)?;
    w.flush()
}

pub fn stability_q16_from_prob(prob: f32) -> u16 {
    (prob.clamp(0.0, 1.0) * 65535.0).round() as u16
}

pub fn stability_q16_from_prefix(stable_bytes: usize, total_bytes: usize, is_stable: bool) -> u16 {
    if is_stable && total_bytes > 0 {
        return u16::MAX;
    }
    if total_bytes == 0 {
        return 0;
    }
    ((stable_bytes.min(total_bytes) as u64 * 65535) / total_bytes as u64) as u16
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn round_trips_asr_event_bin_with_words_tail() {
        let words = vec![
            WordTimestamp { word: "Open".into(), start_ms: 0, end_ms: 210, join: false },
            WordTimestamp { word: "PDF.".into(), start_ms: 220, end_ms: 610, join: false },
        ];
        let mut buf = Vec::new();
        encode_asr_event_bin(
            &mut buf,
            7,
            false,
            42,
            1450,
            ASR_BIN_FINAL,
            65535,
            9,
            "Open PDF.",
            Some(&words),
        );
        let mut cur = Cursor::new(&buf);
        let mut payload = Vec::new();
        let hdr = read_frame(&mut cur, &mut payload).unwrap().unwrap();
        assert_eq!(hdr.kind, KIND_ASR_EVENT_BIN);
        assert_eq!(hdr.seq, 7);
        assert_eq!(hdr.flags & FLAG_RAW_BINARY, FLAG_RAW_BINARY);
        assert_eq!(u64::from_le_bytes(payload[0..8].try_into().unwrap()), 42);
        assert_eq!(u32::from_le_bytes(payload[8..12].try_into().unwrap()), 1450);
        assert_eq!(u16::from_le_bytes(payload[12..14].try_into().unwrap()), ASR_BIN_FINAL);
        assert_eq!(u16::from_le_bytes(payload[14..16].try_into().unwrap()), 65535);
        assert_eq!(u16::from_le_bytes(payload[16..18].try_into().unwrap()), 9);
        assert_eq!(u16::from_le_bytes(payload[18..20].try_into().unwrap()), ASR_FLAG_HAS_WORDS_TAIL);
        let tlen = u32::from_le_bytes(payload[20..24].try_into().unwrap()) as usize;
        assert_eq!(&payload[24..24 + tlen], b"Open PDF.");
        assert_eq!(u16::from_le_bytes(payload[24 + tlen..26 + tlen].try_into().unwrap()), 2);
    }

    #[test]
    fn rejects_bad_magic_and_oversized_payload() {
        let bad = [0u8; HEADER_LEN];
        assert!(FrameHeader::decode(&bad).is_err());

        let mut big = Vec::new();
        FrameHeader {
            kind: KIND_JSON_EVENT,
            flags: 0,
            payload_len: (MAX_PAYLOAD_LEN + 1) as u32,
            seq: 1,
        }
        .write_into(&mut big);
        let arr: [u8; HEADER_LEN] = big.try_into().unwrap();
        assert!(FrameHeader::decode(&arr).is_err());
    }
}
