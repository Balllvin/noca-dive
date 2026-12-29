# NOCA Dive Architecture

NOCA Dive implements a local, supervised, Skydive-style desktop co-pilot on macOS Apple Silicon using `gemma4-mac-infer`, NOCA-1.2-E2B, Telegram TinyASR, and native Swift ScreenCaptureKit / `CGEvent` control.

## End-to-End Flow

```mermaid
flowchart LR
  User["User (Voice PTT/VAD or Text Cmd+D)"] --> ASR["noca-tinyasr (Rust, GPL-3.0, 107.5x RT)"]
  User --> HUD["NOCA Dive.app (Swift, BGRA8 SHM + AVAudioEngine)"]
  SCK["ScreenCaptureKit (excludes own windows)"] --> HUD
  HUD <-->|"NDB2 bin sock + NDFR/NDPC POSIX SHM (0600)"| Bridge["noca-dive-core (Pure Rust, 832 KB, 0 Python)"]
  ASR <-->|"NDB2/NDJSON Unix sock (IPC boundary)"| Bridge
  TTS["noca-neutts-native (Pure C11, 156 KB, 33.2x RT)"] <-->|"NDB2 + NDPC POSIX SHM (0600)"| Bridge
  Bridge --> Fast["Zero-Alloc Fast Router (42 ns p50, 0 VLM)"]
  Bridge --> Model["gemma4-mac-infer (NOCA-1.2-E2B, assistant B=6, NDB2)"]
  Model --> Adapter["NOCA pixels Adapter + Loop Detector"]
  Adapter --> Safety["Two-Tier Synchronous Safety Gate (2.0 us p50)"]
  Safety -->|"Tier 2 confirm (timeout = reject)"| HUD
  Safety -->|"Allowed / Approved"| HUD
  Fast --> HUD
  Bridge --> Audit["Background libsqlite3 WAL Ledger (0600, 0 raw media)"]
  HUD --> CG["CGEvent Actuation / Overlay Ink"]
```

## Comparison with OpenAI Skydive

| Dimension | OpenAI Skydive | NOCA Dive |
|---|---|---|
| Inference location | Cloud (`gpt-6.1-terra`, shared quota) | Local Apple M5 Pro (`NOCA-1.2-E2B` via `gemma4-mac-infer`) |
| Speech input | Always-on 48 kHz Opus audio tokens (no PTT) | Local Telegram TinyASR, Push-to-Talk default + optional Silero VAD |
| Video transport | LiveKitWebRTC H.264 (`POST /realtime/sd`) | Local `0600` Unix domain socket NDJSON (`frame.capture`, latest-frame drop) |
| Frame limit | Gateway drops >64 KB DataChannel frames | `16 MiB` NDJSON line limit for base64 PNG/JPEG crops and full frames |
| Self-masking | `SCContentFilter` hiding Skydive windows | `SCContentFilter` excluding HUD + `sharingType = .none` overlay |
| Fast path | Cloud round-trip | Local deterministic router (`<5 ms`, 0 VLM calls) |
| Coordinates | Reported absolute pixels + `inspect` crop | Explicit `coordinate_scale: "pixels"` (`capture_px`) + `zoom_screenshot` crop mapping |
| Takeover abort | Launch post vs Help Center ambiguity; `Esc x 2` can clear focused drafts | Hard `>6 px` mouse or keypress abort + `Esc x 2` even when draft input focused |
| Safety gate | Tier 1 activation probes + Tier 2 offline reasoning monitor | Tier 1 deterministic rules + prompt-injection tags; Tier 2 fail-closed UI confirm |
| Audit retention | Cloud zero-retention policy (flagged text retained) | Local SQLite (`0600`), schema forbids raw image/audio/video blobs |

## Relationship to the Native NOCA Harness

On `serv1`, the native `noca` Go binary (`/home/balllvin/.local/bin/noca`) is a Linux x86-64 ELF targeting Linux desktop services and D-Bus, and `NOCA-local-driver-v2` is a Playwright browser QA runner. Neither runs native macOS ScreenCaptureKit + `CGEvent` streaming directly.

NOCA Dive therefore talks straight to `gemma4-mac-infer` (`127.0.0.1:18210`) while reusing the verified NOCA-1.2-E2B contract:

- Exact `NOCA_COMMON` and pixels-mode `computer_use_system_prompt` text from `noca-1.1/data/noca_formatter.py`.
- Discriminated `oneOf` visual `computer_action` schema (`click`, `move_pointer`, `drag`, `scroll`, `type_text`, `key_press`, `hotkey`, `hold_key`) with zero `null` fields, plus `zoom_screenshot`, `draw_ink`, `wait`, and `terminate`.
- Image content part placed **before** text content part in user turns.
- `constrained_planner_schema()` matching `propose_plan` and `repair_json_arguments()` handling stringified JSON containers, duplicate-key rejection, trailing commas, leaked `<parameter name="...">` tags, and Gemma 4 `<|"|>` DSL.
- Action ledger compaction (`compact_history`) stripping base64 payloads from older user turns while preserving `coordinate_scale="pixels"` dimensions and pending confirmation summaries.

## Physics-Only Inference Contract

`gemma4-mac-infer` launches with:

```text
--spec assistant --assistant-model NOCA-1.2-E2B-assistant-Q8_0.gguf
--spec-block-len 6 --mem-budget-gb 0 --kv-type int8 --max-seq-len 0
--unix-sock ~/.local/state/noca-dive/run/engine.sock
```

`gemma4-mac-infer` (`perf/noca-dive-fast@6ef85e9`) fixed the stack-buffer `SIGBUS` and SWA ring overwrite bugs across speculative modes (`assistant`, `schema`, `ngram+schema+assistant`) and added multimodal system/tool prefix KV caching (`26.9 ms` repeat TTFT), GPU bicubic resize + dirty-rect patch-delta ViT caching (`0 / 705,024` F16 bit diffs), and `NDB2` raw-pixel `--unix-sock` (`160.0 ms` new-screen TTFT via `raw://latest`). Defaulting to `--spec assistant --spec-block-len 6` gives `224.2 tok/s` (`1.83x` over `--spec none`) with exact parity.

- Requests omit `max_tokens`, send `Content-Length` (never `Transfer-Encoding: chunked`, which `g4_server.c` rejects with HTTP 400), and keep `enable_thinking: true`, `think_budget: -1`, `repeat_penalty: 1.0`.
- `X-Vision-Tier: 560` is used for live desktop frames and `1120` for `zoom_screenshot` inspect crops.
- Because `g4_server.c` emits raw `<|channel>thought...<channel|>` and `<|tool_call>call:name{...}<tool_call|>` delimiters on SSE streams (`stream: true`), `noca_adapter.parse_gemma4_output()` parses them client-side while `detect_repetition_loop()` monitors the stream to abort genuine runaway cycles without arbitrary token caps.

## Coordinate Contract (Retina-Safe)

All wire coordinates declare `coordinate_scale: "pixels"` in the referenced frame's exact capture pixel space (`capture_width_px` x `capture_height_px`). Missing scales, `1000`-grid values, booleans, `NaN`, and out-of-bounds pixels raise `CoordinateContractError` and are rejected rather than silently rescaled.

Desktop maps `capture_px` to Quartz global logical points (`pt`, top-left origin, negative origins preserved on multi-display setups) via:

```text
x_pt = display_origin_x_pt + (x_px * display_width_pt / capture_width_px)
y_pt = display_origin_y_pt + (y_px * display_height_pt / capture_height_px)
```

## Two-Tier Safety Gate and Threat Model

- **Assets:** local files, SSH/API credentials, browser sessions, payment flows, outbound messages.
- **Trust boundaries:** live screen text, web pages, emails, and tool outputs are untrusted data. Only the user over the `0600` Unix domain socket can approve confirmations or switch into Act mode.
- **Tier 1 (synchronous deterministic classifier):** inspects every proposed command batch and model reasoning text for `external_comms`, `destructive_delete`, `shell_privilege`, `credentials`, `financial`, `untrusted_url`, sensitive hotkeys (`Cmd+Enter`, `Cmd+Shift+D`, `Cmd+Shift+Backspace`), and indirect prompt-injection cues (zero-width characters, override phrases).
- **Tier 2 (fail-closed human review):** catastrophic commands (`rm -rf /`, `curl | sh`, `dd of=/dev/disk*`, fork bombs) and risky actions combined with active prompt-injection cues are hard-blocked (`tier2_block`). Other risky actions (plus any action while screen injection cues are active) pause execution and emit `safety.confirm_request`. Timeout, disconnect, or takeover abort always resolves to `reject`.
- **Fail-closed sandbox engine (`bridge-rs/src/sandbox.rs`):** every proposed batch runs through `evaluate_action_batch` under one of five presets (`guide_only`, `stay_on_site`, `app_scoped`, `read_only_browser`, `allow_all`) plus capability flags, `allowed_domains`, `blocked_domains`, `allowed_apps`, and `max_steps`. `stay_on_site`, `app_scoped`, and `read_only_browser` escalate shell, delete, external comms, untrusted URLs, and on-screen prompt-injection cues from confirm to hard block. `bridge-rs/src/lib.rs` exports these modules directly so `sim/` tests the exact production gate.
- **Task lifecycle (`bridge-rs/src/tasks.rs`):** `TaskManager` handles short turns (`max_steps <= 4`) and multi-step goals (pause, resume, mid-flight `steer`, cancel, timeline history capped at 64 records). `session.control` `set_mode` keeps `mode` and `policy_preset` aligned (`guide` selects `guide_only`; `act` upgrades `guide_only` to `allow_all` while preserving stricter custom presets).
- **Guide mode lock:** Both bridge and desktop reject every actuating command while `mode == "guide"`. Only `ink`, `inspect`, and readout text are permitted.

## Privacy and Process Isolation

- **Zero raw media on disk:** `AuditLedger` refuses `bytes`, `data_base64`/`image_bytes`/`audio_pcm`/`pcm_b64`/`audio_b64`/`tts_audio`/`video_frame` keys, and inline `data:image/`, `data:audio/`, or `data:video/` URIs. The SQLite file is created with mode `0600` inside a `0700` directory.
- **Process boundaries:** `noca-tinyasr` (GPL-3.0-or-later) and `noca-neutts` (NeuTTS Open License v1.1, US$1,000,000 commercial revenue threshold; CC0 `amelia`/`oscar` voices) both run as standalone subprocesses over `0600` Unix domain socket NDJSON IPC. Neither `bridge/` nor `desktop/` links `libtinyasr.a` or embeds `neutts-web.wasm`.
- **Degraded behavior without fakes:** When `noca-tinyasr` or `/Users/alvin/models/tinyasr/` is absent, the bridge emits `asr.error` (`binary_missing` or `model_missing`). When `noca-neutts` or `/Users/alvin/models/neutts-mini-1/` is absent, it emits `tts.error`. Zero mock transcripts, Whisper fallback, macOS Dictation, cloud TTS, or macOS `say` fallbacks exist.
- **Full-duplex voice & barge-in:** TinyASR supports `--bias-terms` / `set_bias` hotword biasing (desktop UI vocabulary by default) and emits `asr.error` `code: "mic_silent"` after 2 s (`32,000` samples) of zero/near-zero amplitude (`peak < 0.001`) while keeping the daemon healthy. NeuTTS streams 24 kHz mono `s16le` PCM chunks with `SharedArrayBuffer` `Atomics` cancellation triggered immediately on `start_ptt`, `asr.vad` `speech_start`, `stop`, `pause`, or `takeover.abort`; `worker.terminate()` frees WASM linear memory after 60 s idle or explicit `unload`.
