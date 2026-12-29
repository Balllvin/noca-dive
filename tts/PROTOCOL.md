# NOCA Dive NeuTTS Daemon Protocol (v1)

Wire contract for `noca-neutts` (`/Users/alvin/src/noca-dive/tts/bin/noca-neutts.mjs`), a standalone zero-dependency Node ESM CLI and daemon running Crystal's exact **NeuTTS Mini 1** WASM runtime (`neutts-web.{mjs,wasm}`) with zero runtime dependency on `crystal`, zero telemetry, and zero cloud calls.

## Transport

- **Daemon mode (`--daemon`)**: Unix Domain Socket carrying newline-delimited UTF-8 JSON (NDJSON, one object per `\n`).
  - Default socket: `$NOCA_DIVE_TTS_SOCKET`, else `$HOME/.local/state/noca-dive/run/tts.sock`.
  - Parent directory mode: `0700`. Socket file mode: `0600` (same-UID access control).
  - Max single line size: `16 MiB`.
  - Emits initial `tts.ready` to stdout on startup and to every socket client upon connect.
  - Broadcasts `tts.chunk`, `tts.done`, `tts.stopped`, `tts.state`, and synthesis `tts.error` to all connected clients. Replies `tts.pong` and command-validation `tts.error` directly to the requesting client.
- **CLI modes**:
  - `--text "..." --voice amelia --out /tmp/out.wav [--rate 1.0] [--seed 42]`: synthesizes 24 kHz mono s16le WAV and prints a JSON summary (`ok`, `out`, `voice`, `rate`, `audio_ms`, `load_ms`, `synth_ms`, `ttfa_ms`, `rtf`, `rss_mb_loaded`).
  - `--list-voices`: prints the 20 verified Crystal voices with license, language, transcript, and SHA-256 metadata.

## Envelope

Matches `bridge/PROTOCOL.md` v1 verbatim:

```json
{
  "v": 1,
  "type": "<event_or_command>",
  "seq": 1,
  "session_id": "tts_1798549571123",
  "ts_ms": 1798549571123,
  "payload": {}
}
```

- `v`: integer `1` (`v` optional on inbound commands; rejected if present and `!= 1`).
- `seq`: strictly monotonic integer per daemon instance (starts at `1`).
- `session_id`: `tts_<epoch_ms>` (empty string `""` for CLI parse errors before init).
- `ts_ms`: Unix epoch milliseconds integer.
- `payload`: JSON object (never `null`).

## Defaults and Flags

- `--model-dir $NOCA_DIVE_TTS_MODEL_DIR` or `/Users/alvin/models/neutts-mini-1`
- `--vendor-dir /Users/alvin/src/noca-dive/tts/vendor`
- `--voice amelia` (`CC0-1.0`, Mozilla Common Voice; `oscar` is also installed by default)
- `--rate 1.0` (validated `[0.75, 1.75]`, rounded to `0.05` steps matching Crystal's `clampTtsSpeed`; echoed on `tts.state`/`tts.chunk`/`tts.done` because NeuTTS `w_speak` has no native rate argument and playback speed uses pitch-preserving `AVAudioUnitTimePitch` on the client)
- `--idle-unload-ms 60000` (`worker.terminate()` after 60 s idle returns WASM linear memory to `0 MB`)
- `--preload` (optional warm-load on startup; default is lazy load on first `speak` or `preload` command)

All model weights and WASM runtime files are SHA-256 verified before loading. Chinese voices (`wei`, `mei`, `hao`, or `lang: "zh..."`) require optional `zh_g2p.bin.gz` (or unpacked `zh_g2p.bin`) in `--model-dir`; `noca-neutts` never fetches files over the network at runtime and returns `tts.error` (`code: "zh_g2p_missing"`) if absent.

## Inbound Commands (client -> `noca-neutts`)

| `type` | `payload` | Behavior |
|---|---|---|
| `speak` | `{ "utterance_id"?, "text": str, "voice"?: str, "lang"?: str, "rate"?: 0.75..1.75, "stream"?: true, "interrupt"?: false, "seed"?: 42 }` | Strips Markdown via Crystal's `spokenText()`, splits via EN/KO/ZH `splitSpeechChunks()`, and synthesizes 24 kHz mono s16le PCM. Fails with `muted`, `bad_voice`, `voice_missing`, `zh_g2p_missing`, or `bad_rate`. `interrupt: true` stops any active utterance and clears the queue before speaking. `stream: false` buffers chunks until sentence completion and drops them if stopped. |
| `stop` | `{ "reason"?: str }` | Immediate barge-in cancellation. Flips `SharedArrayBuffer` `Atomics` flag so WASM `onAudio` returns `false` on the next chunk, drops all pending queued utterances/chunks, and emits `tts.stopped` immediately. |
| `set_voice` | `{ "voice": str }` | Validates voice id and local `.mtv` (and `zh_g2p.bin.gz` for `zh`), updates default voice, emits `tts.state`. |
| `set_rate` | `{ "rate": 0.75..1.75 }` | Validates `[0.75, 1.75]`, rounds to `0.05` step, updates default rate, emits `tts.state`. |
| `mute` | `{}` | Cancels active/queued utterances (`tts.stopped` `reason: "mute"`), sets `muted: true`, emits `tts.state`. |
| `unmute` | `{}` | Sets `muted: false`, emits `tts.state`. |
| `preload` | `{ "voice"?: str }` | Spawns worker thread and loads WASM + backbone + decoder + voice ahead of first utterance; emits `tts.state` (`load_ms`, `rss_mb`). |
| `unload` | `{}` | Stops any active/queued speech and calls `worker.terminate()` so WASM linear memory drops to `0 MB`; emits `tts.state` (`state: "unloaded"`, `worker_loaded: false`, `rss_mb`). |
| `ping` | `{}` | Replies `tts.pong` to requesting client. |
| `quit` | `{}` | Stops speech, broadcasts `tts.state` (`stopping: true`), terminates worker, removes socket, exits `0`. |

## Outbound Events (`noca-neutts` -> client)

- **`tts.ready`**:
  `{ "engine": "neutts-mini-1", "version": "2.0", "model_dir": "...", "voice": "amelia", "voices": [{"id":"amelia","label":"Amelia (EN)","language":"en","license":"CC0-1.0","installed":true}], "rate": 1, "muted": false, "sample_rate": 24000, "channels": 1, "format": "s16le", "worker_loaded": false, "vendor_ok": true, "model_ok": true, "zh_g2p_installed": false, "idle_unload_ms": 60000, "rss_mb": 46.2, "pid": 1234, "socket": "..." }`
- **`tts.chunk`**:
  `{ "utterance_id": "utt_1", "chunk_index": 0, "sample_rate": 24000, "channels": 1, "format": "s16le", "pcm_b64": "...", "text": "Open my spreadsheet.", "duration_ms": 640.0, "voice": "amelia", "rate": 1 }`
- **`tts.done`**:
  `{ "utterance_id": "utt_1", "audio_ms": 2120.0, "synth_ms": 480.2, "load_ms": 215.4, "ttfa_ms": 340.1, "rtf": 0.2265, "chunks": 4, "voice": "amelia", "rate": 1 }`
- **`tts.stopped`**:
  `{ "utterance_id": "utt_1", "reason": "stop", "dropped_chunks": 2 }` (`utterance_id` is `null` if idle when stopped)
- **`tts.state`**:
  `{ "state": "idle" | "loading" | "ready" | "speaking" | "unloaded" | "error", "worker_loaded": bool, "loaded_voice": str | null, "voice": str, "rate": number, "muted": bool, "active_utterance_id": str | null, "queue_depth": int, "idle_unload_ms": int, "zh_g2p_loaded": bool, "rss_mb": number }` (plus `load_ms`, `unload_reason`, or `stopping`/`reason` when applicable)
- **`tts.pong`**:
  `{ "ok": true, "worker_loaded": bool, "voice": str, "loaded_voice": str | null, "rate": number, "muted": bool, "speaking": bool, "queue_depth": int, "rss_mb": number, "uptime_ms": int }`
- **`tts.error`**:
  `{ "code": "binary_missing" | "model_missing" | "voice_missing" | "zh_g2p_missing" | "bad_voice" | "bad_rate" | "bad_command" | "muted" | "hash_mismatch" | "load_error" | "synth_error", "message": str, "utterance_id"?: str }`
