# NOCA Dive Fast Protocol (v2: Binary Socket + POSIX SHM)

Canonical zero-copy wire and shared-memory layout between:
- `desktop/` (`NOCA Dive.app`, Swift)
- `bridge-rs/` (`noca-dive-core`, pure Rust `1.99.0`, zero external crates)
- `asr/` (`noca-tinyasr`, standalone GPL-3.0 Rust subprocess)
- `tts-native/` (`noca-neutts-native`, standalone native TTS subprocess)
- `gemma4-mac-infer` (`--unix-sock` raw pixel + dirty-rect mode)

All multi-byte integers are **little-endian**. All structs are `#[repr(C)]`, naturally aligned, and sized to multiples of 8/64 bytes for Apple Silicon (`arm64`).

**macOS POSIX `shm_open` name limit:** keep names strictly `< 31` bytes including leading `/` (e.g. `/ndf_<tag>`, `/nda_<tag>` where `<tag>` is up to 12 hex/alnum chars). Mode is always `0600` (same-UID access control).

## 1. Binary Length-Prefixed Unix Domain Socket

- Default path: `$NOCA_DIVE_BIN_SOCKET`, else `$HOME/.local/state/noca-dive/run/bridge.bin.sock` (dir `0700`, sock `0600`).
- Compatibility NDJSON socket (`bridge.sock`) and read-only HTTP (`127.0.0.1:18220` `/health`, `/status`) remain served natively by `noca-dive-core`.

```c
// 16 bytes, little-endian
struct NdFrameHeader {
    uint32_t magic;       // 0x4E444232 ("NDB2")
    uint16_t kind;        // NdMsgKind
    uint16_t flags;       // bit 0: URGENT/BARGE_IN, bit 1: RAW_BINARY
    uint32_t payload_len; // bytes immediately following header (max 16 MiB)
    uint32_t seq;         // monotonic per sender
};
```

| `kind` | Name | Payload |
|---|---|---|
| `0x0001` | `JSON_EVENT` | UTF-8 v1 envelope `{v:1, type, seq, session_id, ts_ms, payload}` (reuses `bridge/PROTOCOL.md`) |
| `0x0002` | `FRAME_READY` | `NdFrameMeta` (`88 B` fixed) announcing new frame in SHM slot `slot_idx` |
| `0x0003` | `INSPECT_READY` | `NdInspectMeta` (`80 B` fixed) announcing raw unscaled crop in SHM inspect slot |
| `0x0010` | `TTS_PCM_CHUNK` | `NdPcmHeader` (`32 B`) + raw `24 kHz` mono `s16le` PCM bytes |
| `0x0011` | `TTS_PCM_NOTIFY` | `NdPcmHeader` (`32 B`) doorbell after producer writes raw PCM to SHM ring |
| `0x0020` | `ASR_PCM_CHUNK` | `NdPcmHeader` (`32 B`) + raw `16 kHz` mono `f32le` or `s16le` PCM bytes |
| `0x0021` | `ASR_EVENT_BIN` | `NdAsrEventBin` (`24 B`) + UTF-8 transcript bytes (zero JSON parse jitter) |
| `0x0030` | `FAST_CMD` | `NdFastCmd` (`16 B`: opcode, arg0, arg1, flags) for `<1 µs` control dispatch |
| `0x0040` | `TAKEOVER_ABORT` | `NdTakeoverAbort` (`24 B`: reason, delta_px, ts_ns), `flags |= 1` |

## 2. Shared-Memory Double-Buffered Video Frame Region

- Default name env: `$NOCA_DIVE_FRAME_SHM` (announced in `session.created.fast_ipc.frame_shm`), e.g. `/ndf_noca01`.
- Total size: `128 + 2 * (88 + slot_cap) + (80 + inspect_cap)`.
- Default capacities: `slot_cap = 32 * 1024 * 1024` (`32 MiB`, holds up to native `3456x2234` 16" Retina BGRA8; untouched pages are not faulted), `inspect_cap = 8 * 1024 * 1024` (`8 MiB`).

```c
// 128 bytes at offset 0
struct NdShmFrameHeader {
    uint32_t magic;            // 0x4E444652 ("NDFR")
    uint32_t version;          // 2
    uint32_t slot_count;       // 2
    uint32_t reserved0;
    uint64_t slot_capacity;    // pixel bytes per frame slot (32 MiB default)
    uint64_t inspect_offset;   // byte offset of inspect slot header
    uint64_t inspect_capacity; // pixel bytes in inspect slot (8 MiB default)
    uint64_t write_seq;        // AtomicU64, Release store after frame write
    uint32_t active_slot;      // AtomicU32 (0 or 1), Release store
    uint32_t reader_slot;      // AtomicU32 (0, 1, or 0xFFFFFFFF if none)
    uint8_t  pad[72];
};

// 88 bytes: sent over FRAME_READY AND stored at start of each SHM frame slot
struct NdFrameMeta {
    uint64_t frame_seq;          // monotonic frame counter
    uint64_t monotonic_ns;       // capture timestamp
    uint32_t slot_idx;           // 0 or 1
    uint32_t display_id;
    uint32_t capture_width_px;   // coordinate_scale = "pixels" ALWAYS
    uint32_t capture_height_px;
    uint32_t stride_bytes;       // bytesPerRow
    uint32_t pixel_format;       // 1 = BGRA8, 2 = RGBA8, 3 = RGB8
    uint32_t dirty_x;            // exact changed bounding box in capture_px
    uint32_t dirty_y;
    uint32_t dirty_w;            // 0 = unchanged / full frame when equal to capture_w
    uint32_t dirty_h;
    float    display_origin_x_pt;
    float    display_origin_y_pt;
    float    display_width_pt;
    float    display_height_pt;
    float    backing_scale;
    float    change_score;
    uint32_t data_len;           // stride_bytes * capture_height_px
    uint32_t flags;              // bit 0: full_frame, bit 1: dirty_rect_valid
};

// 80 bytes: sent over INSPECT_READY AND stored at inspect_offset
struct NdInspectMeta {
    uint64_t inspect_id;
    uint64_t source_frame_seq;
    uint32_t display_id;
    uint32_t pixel_format;       // 1 = BGRA8, 2 = RGBA8, 3 = RGB8
    uint32_t crop_origin_x_px;
    uint32_t crop_origin_y_px;
    uint32_t crop_source_w_px;
    uint32_t crop_source_h_px;
    uint32_t crop_image_w_px;
    uint32_t crop_image_h_px;
    uint32_t capture_w_px;
    uint32_t capture_h_px;
    uint32_t stride_bytes;
    uint32_t data_len;
    uint32_t ok;                 // 1 = ok, 0 = error
    uint32_t reserved0;
    uint64_t reserved1;
};
```

**Lock-free double-buffer handoff:**
1. Writer (`desktop`) picks `slot = 1 - active_slot` (never blocks; overwrites stale unpublished slot).
2. Writes `NdFrameMeta` + pixel bytes (strictly `capture_px`, never 1000-grid!).
3. Stores `active_slot = slot` and increments `write_seq` with `Release` ordering.
4. Sends 16-byte `NdFrameHeader` + `NdFrameMeta` (`FRAME_READY`) on `bridge.bin.sock`.
5. Reader (`noca-dive-core`) sets `reader_slot = slot`, reads/forwards pixels directly with dirty rect metadata, clears `reader_slot = 0xFFFFFFFF`.

## 3. Shared-Memory SPSC Audio PCM Ring (TTS Output)

- Default name env: `$NOCA_DIVE_TTS_SHM`, e.g. `/nda_noca01`.
- Capacity: `1_048_576` bytes (`1 MiB`, power of two, ~21.8 s of `24 kHz` mono `s16le`).

```c
// 64 bytes at offset 0
struct NdShmPcmHeader {
    uint32_t magic;          // 0x4E445043 ("NDPC")
    uint32_t version;        // 2
    uint32_t sample_rate;    // 24000 (TTS) or 16000 (ASR)
    uint16_t channels;       // 1
    uint16_t format;         // 1 = s16le, 2 = f32le
    uint32_t capacity_bytes; // power of two (1048576)
    uint32_t reserved0;
    uint64_t write_pos;      // AtomicU64, Release
    uint64_t read_pos;       // AtomicU64, Release
    uint64_t generation;     // AtomicU64; bump on barge-in stop!
    uint8_t  pad[16];
};

// 32 bytes: header for TTS_PCM_CHUNK / TTS_PCM_NOTIFY / ASR_PCM_CHUNK
struct NdPcmHeader {
    uint64_t utterance_id;
    uint64_t generation;     // drop chunk if < ring header generation
    uint32_t chunk_index;
    uint32_t sample_rate;    // 24000 or 16000
    uint32_t byte_len;       // raw PCM bytes (inline or written to ring)
    uint16_t channels;       // 1
    uint16_t format;         // 1 = s16le, 2 = f32le
};
```

**Instant barge-in (`<1 µs`):**
Producer or bridge increments `generation` and sets `read_pos = write_pos`. Consumer checks `generation` before every audio enqueue and flushes `AVAudioPlayerNode` immediately on mismatch.

## 4. Binary ASR Event, Fast Command, and Takeover Structs

```c
// 24 bytes + payload_len - 24 UTF-8 text bytes
struct NdAsrEventBin {
    uint64_t utterance_id;
    uint32_t latency_us;
    uint16_t kind;           // 1=partial, 2=final, 3=speech_start, 4=speech_end, 5=mic_silent
    uint16_t stability_q16;  // 0..65535 stable prefix confidence for speculative prefill
    uint16_t stable_bytes;   // byte length of stable prefix in UTF-8 text
    uint16_t flags;          // bit 0: has_words_tail
    uint32_t text_len;
};

// 16 bytes
struct NdFastCmd {
    uint16_t opcode;  // 1=stop, 2=pause, 3=resume, 4=mute, 5=unmute, 6=guide, 7=act, 8=clear, 9=scroll, 10=speed, 11=ptt_start, 12=ptt_stop, 13=tts_stop
    uint16_t flags;
    int32_t  arg0;    // scroll dx or speed enum (1=deliberate,2=balanced,3=fast)
    int32_t  arg1;    // scroll dy
    uint32_t reserved;
};

// 24 bytes
struct NdTakeoverAbort {
    uint64_t ts_ns;
    uint16_t reason;  // 1=mouse_move, 2=keypress, 3=double_esc, 4=hotkey_stop, 5=hud_stop
    uint16_t reserved;
    float    delta_px;
    uint64_t discarded_batch_hash;
};
```

## 5. `gemma4-mac-infer --unix-sock` Raw Pixel Handoff

`noca-dive-core` connects to `$NOCA_ENGINE_UNIX_SOCK` if configured (else falls back transparently to HTTP/SSE `http://127.0.0.1:18210`). When using the Unix socket, `@engine-perf` and `bridge-rs` exchange `NdFrameHeader` (`magic="NDB2"`) with `JSON_EVENT` metadata or raw `BGRA8`/`RGB8` + dirty rect, keeping `max_tokens` omitted, `enable_thinking=true`, `think_budget=-1`, `repeat_penalty=1.0`, and `coordinate_scale="pixels"`.

## 6. Policy and Task Control Plane (v2 / Phase 4)

`policy.{set,get,status}` and `task.{spawn,pause,resume,steer,cancel,status,list}` travel over `KIND_JSON_EVENT` (`0x0001`) on `bridge.bin.sock` and over NDJSON on `bridge.sock` using the v1 envelope fields defined in `bridge/PROTOCOL.md` section 6.

`noca-dive-core` also exposes one-shot CLI task commands targeting `bridge.sock` (`$NOCA_DIVE_SOCKET`, override `--socket`):
- `noca-dive-core run "<instruction>" [--policy PRESET] [--allow-domain D]... [--blocked-domain D]... [--allow-app A]... [--max-steps N]`
- `noca-dive-core task "<goal>" [--policy PRESET] [--allow-domain D]... [--blocked-domain D]... [--allow-app A]... [--max-steps N]`
- `noca-dive-core tasks`
- `noca-dive-core stop <task_id>` / `pause <task_id>` / `resume <task_id>` / `steer <task_id> "<note>"`
