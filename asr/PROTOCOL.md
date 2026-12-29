# NOCA Dive TinyASR Daemon Protocol (v1)

Wire contract for `noca-tinyasr` (`/Users/alvin/src/noca-dive/asr/target/release/noca-tinyasr`), a standalone **GPL-3.0-or-later** Rust subprocess wrapping upstream Telegram TinyASR (`dkaraush/tinyasr` + `TelegramMessenger/TinyASR`).

`bridge/` and `desktop/` MUST NOT link `libtinyasr.a` directly. They communicate exclusively over NDJSON (Unix domain socket or stdout/stdin) so the GPL-3.0 license boundary remains cleanly isolated.

There are zero mocks and zero fallbacks to Whisper or macOS Dictation. If the binary, model file, or microphone is missing or denied, `noca-tinyasr` emits `asr.error` and fails visibly.

## Transport

- **Daemon mode (`--daemon`)**: Unix Domain Socket carrying newline-delimited UTF-8 JSON (one object per `\n`).
  - Default socket: `$NOCA_DIVE_ASR_SOCKET`, else `$HOME/.local/state/noca-dive/run/tinyasr.sock`.
  - Parent directory mode: `0700`. Socket file mode: `0600` (same-UID access control).
  - Also writes initial `asr.ready` (and startup `asr.error`, if any) to stdout so a supervising parent can detect readiness immediately.
  - Multiple simultaneous socket clients receive broadcasted events; control replies (`asr.pong`, command validation `asr.error`) go to the requesting client.
- **CLI modes**:
  - `--wav <path.wav> [--stream]`: emits `asr.ready`, `asr.vad`, optional `asr.partial` (with `--stream`), and `asr.final` NDJSON lines to stdout. Supports PCM 16/24/32-bit and f32le WAVs, mono or multi-channel, auto-resampled to 16 kHz.
  - `--stdin-pcm [--pcm-format f32le|s16le]`: reads raw 16 kHz mono PCM from stdin and streams NDJSON events to stdout (in `ptt` mode without `--daemon`, pipe lifetime acts as the PTT hold window).
  - `--daemon --stdin-pcm [--pcm-format f32le|s16le]`: runs full Unix-socket control protocol using stdin PCM instead of CoreAudio mic capture (for deterministic integration testing).
  - `--daemon --no-mic`: control-only daemon without opening CoreAudio capture.
- **Zero-copy binary IPC mode (`--binary-sock <path>`)** — matches `/Users/alvin/src/noca-dive/bridge-rs/FAST_PROTOCOL.md` (**`NDB2`**, v2) byte-for-byte:
  - Dir mode `0700`, socket mode `0600`.
  - Every message uses the 16-byte little-endian `NdFrameHeader`: `[u32 magic=0x4E444232 ("NDB2")][u16 kind][u16 flags][u32 payload_len][u32 seq]`.
  - Inbound kinds:
    - `0x0020` `ASR_PCM_CHUNK`: `NdPcmHeader` (`32 B`) + raw `16 kHz` mono `s16le` (`format=1`) or `f32le` (`format=2`) PCM bytes (zero JSON/base64).
    - `0x0030` `FAST_CMD`: `NdFastCmd` (`16 B`): `opcode` `1=quit`, `4=mute`, `5=unmute`, `11=start_ptt`, `12=stop_ptt`, `14=ping`.
    - `0x0001` `JSON_EVENT`: UTF-8 v1 control envelope (for `set_mode`, `set_bias`, `start_ptt`, `stop_ptt`, `mute`, `unmute`, `ping`, `quit`).
  - Outbound kinds:
    - `0x0021` `ASR_EVENT_BIN`: `NdAsrEventBin` (`24 B`: `u64 utterance_id`, `u32 latency_us`, `u16 kind [1=partial, 2=final, 3=speech_start, 4=speech_end, 5=mic_silent]`, `u16 stability_q16`, `u16 stable_bytes`, `u16 flags [bit0=has_words_tail]`, `u32 text_len`) + `text_len` UTF-8 bytes + optional words tail (`[u16 count]{[u32 start_ms][u32 end_ms][u8 join][u16 w_len][w_utf8]}`).
    - `0x0001` `JSON_EVENT`: cold-path control events (`asr.ready`, `asr.state`, `asr.pong`, non-`mic_silent` `asr.error`).
- **Optional POSIX SHM SPSC audio ring (`--shm-ring <name>`)** — matches `NdShmPcmHeader` (`64 B`, magic `0x4E445043` `"NDPC"`, v2, `1 MiB` power-of-two capacity, `0600`, macOS name strictly `< 31` bytes e.g. `/nda_asr01`). Producer advances `write_pos` (Release); consumer drains zero-alloc; bumping `generation` resets/flushes queued audio in `<1 µs`.

## Envelope

Matches `bridge/PROTOCOL.md` v1 verbatim:

```json
{
  "v": 1,
  "type": "<event_or_command>",
  "seq": 1,
  "session_id": "asr_1798546247251",
  "ts_ms": 1798546247251,
  "payload": {}
}
```

- `v`: integer `1`.
- `seq`: strictly monotonic integer per daemon instance (starts at `1`).
- `session_id`: empty string for startup CLI errors before engine init, otherwise `asr_*`.
- `ts_ms`: Unix epoch milliseconds.
- `payload`: JSON object (never `null`).

## Defaults & CLI Flags

- `--model-dir /Users/alvin/models/tinyasr` (auto-loads `en-ru-uk.tzf`, `silero_vad.onnx`, optional `tinypar.tpar`, optional `tinylid.bin`)
- `--lang en` (pass `--lang auto` to run `tinylid.bin` once per utterance after ~0.6 s of speech)
- `--mode ptt` (Push-to-Talk default to prevent TTS/background false triggers; optional `vad`)
- `--beam 4` (full-context second-pass beam width; `1` = greedy)
- `--threads 0` (auto: `min(hw.perflevel0.physicalcpu, 4)` on macOS = `4` on Apple M5 Pro)
- `--vad-threshold 0.50` (`(0.0, 1.0)`)
- `--vad-off-threshold <threshold - 0.15>` (clamped >= `0.10`, must be `< vad_threshold`)
- `--silence-hangover-ms 700` (`100..=10000`)
- `--partial-min-interval-ms 40` (`0..=2000`; emits eager speculative partials every `40–80 ms` when text or prefix stability changes, immediately when `is_stable` turns `true`)
- `--bias-terms <csv>` (optional comma-separated explicit hotword phrases for shallow-fusion context biasing; e.g. `"export,PDF,spreadsheet,header row,bold,annotations,Guide,Act,Safari,Finder"`)
- `--bias-score 0` (per-BPE-token log-prob bonus in `0.0..=10.0`; `0` uses upstream default `1.3`)

In `ptt` mode with CoreAudio mic capture, the `cpal` stream stays paused while idle or muted so audio never enters TinyASR and the macOS mic indicator turns off between utterances. In `vad` mode, a 320 ms ring buffer provides pre-roll when `speech_start` triggers so initial consonants are preserved.

While capture is active (`!muted && (mode == "vad" || ptt_active)`), a Crystal-parity dead-mic monitor tracks sample peak amplitude. If `32,000` samples (`2.0 s` at `16 kHz`) arrive with `peak < 0.001`, `noca-tinyasr` emits `asr.error` with `code: "mic_silent"` once per silent stretch (automatically resetting whenever signal `>= 0.001` resumes or capture restarts).

## Outbound Events (`noca-tinyasr` -> client)

### `asr.ready`
Emitted immediately on daemon startup (stdout) and to each client upon socket connect.

```json
{
  "engine": "tinyasr",
  "version": 10,
  "model": "/Users/alvin/models/tinyasr/en-ru-uk.tzf",
  "mode": "ptt",
  "muted": false,
  "ptt_active": false,
  "language": "en",
  "languages": ["en", "ru", "uk"],
  "sample_rate": 16000,
  "threads": 4,
  "beam": 4,
  "vad_threshold": 0.5,
  "vad_off_threshold": 0.35,
  "silence_hangover_ms": 700,
  "bias_terms_count": 0,
  "bias_score": 1.3,
  "tinylid_loaded": true,
  "tinypar_loaded": true,
  "mic_ready": true,
  "mic_device": "MacBook Pro Microphone",
  "mic_input_sample_rate": 48000,
  "mic_input_channels": 1,
  "load_ms": 79.84,
  "rss_mb": 81.02,
  "pid": 2509,
  "socket": "/Users/alvin/.local/state/noca-dive/run/tinyasr.sock"
}
```
(`mic_input_sample_rate`, `mic_input_channels`, and `socket` are included when applicable.)

### `asr.vad`
```json
{
  "event": "speech_start",
  "prob": 0.933,
  "timestamp_ms": 1056
}
```
`event`: `"speech_start"` | `"speech_end"`.

### `asr.partial`
```json
{
  "utterance_id": "utt_1",
  "text": "Show me where to export a PD.",
  "stable_prefix": "Show me where to",
  "unstable_tail": "export a PD.",
  "stable_bytes": 16,
  "stability_q16": 36157,
  "is_stable": false,
  "partial_seq": 5,
  "language": "en",
  "latency_ms": 75.38,
  "elapsed_ms": 75
}
```
(`stable_prefix` is the word-aligned longest common prefix confirmed across consecutive partials and committed/open full-context words; `bridge-rs` can start speculative voice-to-vision KV prefill while the user is still speaking.)

### `asr.final`
```json
{
  "utterance_id": "utt_1",
  "text": "Show me where to export a PDF.",
  "language": "en",
  "words": [
    { "word": "Show", "start_ms": 40, "end_ms": 360 },
    { "word": "me", "start_ms": 360, "end_ms": 400 }
  ],
  "audio_ms": 2251.88,
  "decode_ms": 29.14,
  "rtf": 0.0129,
  "latency_ms": 29.14
}
```
- `words[].join`: omitted when `false`; `true` when the word attaches with no leading space (e.g. CJK/Khmer).
- On explicit `stop_ptt`, `asr.final` is always emitted (with `text: ""` and `words: []` if nothing was spoken) so callers never hang. In `vad` mode, empty utterances are suppressed.

### `asr.state`
Emitted after `start_ptt`, `stop_ptt`, `set_mode`, `mute`, `unmute`, and before exit on `quit` (`"stopping": true`).

```json
{
  "mode": "ptt",
  "muted": false,
  "ptt_active": true,
  "language": "en",
  "vad_threshold": 0.5,
  "vad_off_threshold": 0.35,
  "silence_hangover_ms": 700,
  "bias_terms_count": 10,
  "bias_score": 1.3,
  "in_speech": false,
  "rss_mb": 84.12
}
```

### `asr.pong`
```json
{
  "ok": true,
  "mode": "ptt",
  "muted": false,
  "ptt_active": false,
  "mic_ready": true,
  "language": "en",
  "rss_mb": 81.2,
  "uptime_ms": 4120
}
```

### `asr.error`
```json
{
  "code": "mic_error",
  "message": "no default microphone input device found"
}
```
`code`: `"model_missing"` | `"load_error"` | `"mic_error"` | `"mic_silent"` | `"muted"` | `"bad_mode"` | `"bad_command"` | `"decode_error"`.
(`mic_silent` also carries `"peak": f64` and `"duration_ms": u64`.)

## Inbound Control Commands (client -> `noca-tinyasr`)

All commands use the v1 envelope (`v` optional if omitted, rejected if present and `!= 1`; `payload` must be an object if present).

| `type` | `payload` | Behavior |
|---|---|---|
| `start_ptt` | `{}` | Activates PTT utterance & mic capture. Fails with `muted`, `bad_mode`, or `mic_error` when unavailable. Idempotent if already active. |
| `stop_ptt` | `{}` | Ends PTT utterance, runs `Session::finish()`, emits `asr.final`, pauses mic, emits `asr.state`. |
| `set_mode` | `{ "mode"?: "ptt"\|"vad", "vad_threshold"?: f32, "vad_off_threshold"?: f32, "silence_hangover_ms"?: u64, "language"?: str }` | At least one field required. Cleanly flushes any active utterance on `mode`/`language` change, updates Silero VAD gate & mic activity, emits `asr.state`. |
| `set_bias` | `{ "terms"?: [str], "title"?: str, "description"?: str, "caption"?: str, "score"?: f32 }` | Configures TinyASR shallow-fusion context biasing (persists across utterances and applies immediately to any active session). If `terms` is non-empty, uses `set_context_phrases` (up to 64 phrases); otherwise extracts rare terms from `title`/`description`/`caption` via `set_context` (Crystal parity). Pass `{}` or empty values to clear. Upstream filters common 1-piece BPE tokens automatically. `score: 0` uses default `1.3`. Emits `asr.state`. |
| `mute` | `{}` | Flushes any active utterance, pauses mic, sets `muted: true`, emits `asr.state`. |
| `unmute` | `{}` | Sets `muted: false`; resumes mic if `mode == "vad"`; emits `asr.state`. |
| `ping` | `{}` | Replies with `asr.pong` to caller. |
| `quit` | `{}` | Flushes active utterance, broadcasts `asr.state` (`stopping: true`), removes socket file, exits `0`. |

## Toolchain Note (macOS)

On this machine, the default `stable` (1.98.1) rustup sysroot lacks `aarch64-apple-darwin/lib/`. `/Users/alvin/src/noca-dive/asr/rust-toolchain.toml` pins `channel = "1.99.0"` (complete installed sysroot) so `cargo build --release` and `cargo test --release` work directly from `/Users/alvin/src/noca-dive/asr/` with `export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"`.
