//! Binary framing structs (FAST_PROTOCOL.md v2) and v1 NDJSON envelope helpers.

use std::mem::size_of;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::json::{self, Json};

pub const PROTOCOL_VERSION: i64 = 1;
pub const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;

pub const NDB2_MAGIC: u32 = 0x4E44_4232; // "NDB2"
pub const NDFR_MAGIC: u32 = 0x4E44_4652; // "NDFR"
pub const NDPC_MAGIC: u32 = 0x4E44_5043; // "NDPC"

pub const KIND_JSON_EVENT: u16 = 0x0001;
pub const KIND_FRAME_READY: u16 = 0x0002;
pub const KIND_INSPECT_READY: u16 = 0x0003;
#[allow(dead_code)]
pub const KIND_TTS_PCM_CHUNK: u16 = 0x0010;
pub const KIND_TTS_PCM_NOTIFY: u16 = 0x0011;
#[allow(dead_code)]
pub const KIND_ASR_PCM_CHUNK: u16 = 0x0020;
pub const KIND_ASR_EVENT_BIN: u16 = 0x0021;
pub const KIND_FAST_CMD: u16 = 0x0030;
pub const KIND_TAKEOVER_ABORT: u16 = 0x0040;

pub const FLAG_URGENT: u16 = 1 << 0;
pub const FLAG_RAW_BINARY: u16 = 1 << 1;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NdFrameHeader {
    pub magic: u32,
    pub kind: u16,
    pub flags: u16,
    pub payload_len: u32,
    pub seq: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct NdFrameMeta {
    pub frame_seq: u64,
    pub monotonic_ns: u64,
    pub slot_idx: u32,
    pub display_id: u32,
    pub capture_width_px: u32,
    pub capture_height_px: u32,
    pub stride_bytes: u32,
    pub pixel_format: u32,
    pub dirty_x: u32,
    pub dirty_y: u32,
    pub dirty_w: u32,
    pub dirty_h: u32,
    pub display_origin_x_pt: f32,
    pub display_origin_y_pt: f32,
    pub display_width_pt: f32,
    pub display_height_pt: f32,
    pub backing_scale: f32,
    pub change_score: f32,
    pub data_len: u32,
    pub flags: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct NdInspectMeta {
    pub inspect_id: u64,
    pub source_frame_seq: u64,
    pub display_id: u32,
    pub pixel_format: u32,
    pub crop_origin_x_px: u32,
    pub crop_origin_y_px: u32,
    pub crop_source_w_px: u32,
    pub crop_source_h_px: u32,
    pub crop_image_w_px: u32,
    pub crop_image_h_px: u32,
    pub capture_w_px: u32,
    pub capture_h_px: u32,
    pub stride_bytes: u32,
    pub data_len: u32,
    pub ok: u32,
    pub reserved0: u32,
    pub reserved1: u64,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NdPcmHeader {
    pub utterance_id: u64,
    pub generation: u64,
    pub chunk_index: u32,
    pub sample_rate: u32,
    pub byte_len: u32,
    pub channels: u16,
    pub format: u16,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NdAsrEventBin {
    pub utterance_id: u64,
    pub latency_us: u32,
    pub kind: u16,
    pub stability_q16: u16,
    pub stable_bytes: u16,
    pub flags: u16,
    pub text_len: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NdFastCmd {
    pub opcode: u16,
    pub flags: u16,
    pub arg0: i32,
    pub arg1: i32,
    pub reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct NdTakeoverAbort {
    pub ts_ns: u64,
    pub reason: u16,
    pub reserved: u16,
    pub delta_px: f32,
    pub discarded_batch_hash: u64,
}

// Compile-time struct size locks matching FAST_PROTOCOL.md byte-for-byte.
const _: () = assert!(size_of::<NdFrameHeader>() == 16);
const _: () = assert!(size_of::<NdFrameMeta>() == 88);
const _: () = assert!(size_of::<NdInspectMeta>() == 80);
const _: () = assert!(size_of::<NdPcmHeader>() == 32);
const _: () = assert!(size_of::<NdAsrEventBin>() == 24);
const _: () = assert!(size_of::<NdFastCmd>() == 16);
const _: () = assert!(size_of::<NdTakeoverAbort>() == 24);

#[allow(dead_code)]
pub const FRAME_META_BYTES: usize = size_of::<NdFrameMeta>();

#[inline]
pub fn as_bytes<T: Copy>(val: &T) -> &[u8] {
    unsafe { std::slice::from_raw_parts(val as *const T as *const u8, size_of::<T>()) }
}

#[inline]
pub fn read_struct<T: Copy + Default>(buf: &[u8]) -> Option<T> {
    if buf.len() < size_of::<T>() {
        return None;
    }
    let mut out = T::default();
    unsafe {
        std::ptr::copy_nonoverlapping(buf.as_ptr(), &mut out as *mut T as *mut u8, size_of::<T>());
    }
    Some(out)
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn encode_envelope(event_type: &str, payload: Json, seq: i64, session_id: &str) -> Result<String, String> {
    if !matches!(payload, Json::Obj(_)) {
        return Err(format!("payload for {event_type} must be an object"));
    }
    let env = json::obj(vec![
        ("v", Json::Num(PROTOCOL_VERSION as f64)),
        ("type", Json::Str(event_type.to_string())),
        ("seq", Json::Num(seq as f64)),
        ("session_id", Json::Str(session_id.to_string())),
        ("ts_ms", Json::Num(now_ms() as f64)),
        ("payload", payload),
    ]);
    let s = env.to_json_string();
    if s.len() + 1 > MAX_LINE_BYTES {
        return Err("payload_too_large".into());
    }
    Ok(s)
}

pub fn decode_envelope(line: &str) -> Result<(String, Json), String> {
    if line.len() > MAX_LINE_BYTES {
        return Err("payload_too_large".into());
    }
    let val = json::parse(line).map_err(|e| format!("invalid JSON: {e}"))?;
    let v = val.get_i64("v").unwrap_or(0);
    if v != PROTOCOL_VERSION {
        return Err(format!("unsupported protocol version: {v}"));
    }
    let ty = val
        .get_str("type")
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "missing event type".to_string())?
        .to_string();
    let payload = val
        .get("payload")
        .filter(|p| matches!(p, Json::Obj(_)))
        .cloned()
        .ok_or_else(|| "payload must be object".to_string())?;
    Ok((ty, payload))
}

/// Validates exact capture_px bounds without silent 1000-grid fallback.
pub fn validate_pixel_point(x: f64, y: f64, w: u32, h: u32, label: &str) -> Result<(i64, i64), String> {
    if !x.is_finite() || !y.is_finite() {
        return Err(format!("{label} coordinates contain NaN/Inf"));
    }
    if x < 0.0 || y < 0.0 || x >= w as f64 || y >= h as f64 {
        return Err(format!(
            "{label} ({x}, {y}) out of bounds for {w}x{h} pixels; valid capture_px range is x in 0..{}, y in 0..{}. Retry inside screen bounds.",
            w.saturating_sub(1),
            h.saturating_sub(1)
        ));
    }
    Ok((x.round() as i64, y.round() as i64))
}

pub fn validate_pixel_rect(
    x: f64,
    y: f64,
    rw: f64,
    rh: f64,
    fw: u32,
    fh: u32,
) -> Result<(i64, i64, i64, i64), String> {
    let (ix, iy) = validate_pixel_point(x, y, fw, fh, "rect origin")?;
    if !rw.is_finite() || !rh.is_finite() {
        return Err("rect dimensions non-finite".into());
    }
    let iw = rw.round() as i64;
    let ih = rh.round() as i64;
    if iw <= 0 || ih <= 0 {
        return Err(format!("rect size ({iw}x{ih}) must be > 0"));
    }
    if ix + iw > fw as i64 || iy + ih > fh as i64 {
        return Err(format!("rect ({ix},{iy},{iw},{ih}) exceeds {fw}x{fh} pixels"));
    }
    Ok((ix, iy, iw, ih))
}

#[allow(dead_code)]
pub fn pixel_to_display_pt(meta: &NdFrameMeta, x_px: f64, y_px: f64) -> Result<(f64, f64), String> {
    validate_pixel_point(x_px, y_px, meta.capture_width_px, meta.capture_height_px, "point")?;
    let x_pt = meta.display_origin_x_pt as f64
        + x_px * (meta.display_width_pt as f64) / (meta.capture_width_px as f64);
    let y_pt = meta.display_origin_y_pt as f64
        + y_px * (meta.display_height_pt as f64) / (meta.capture_height_px as f64);
    Ok((x_pt, y_pt))
}
