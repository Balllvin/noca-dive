# NOCA Dive

Local macOS Apple Silicon real-time desktop co-pilot inspired by OpenAI Skydive, powered by [`balllvin/NOCA-1.2-E2B-GGUF`](https://huggingface.co/balllvin/NOCA-1.2-E2B-GGUF). Related gaming suite: [`Balllvin/noca-game`](https://github.com/Balllvin/noca-game) ([`balllvin/NOCA-Game-E2B`](https://huggingface.co/balllvin/NOCA-Game-E2B)).

## UI & Overlay Showcase

| Collapsed Command Bar | Task Spawner & Sandbox Drawer |
| --- | --- |
| ![Collapsed Bar](docs/assets/pill_collapsed.png) | ![Task Spawner](docs/assets/panel_spawner_sandbox.png) |

| Running Tasks | Optional Voice & Audio Drawer |
| --- | --- |
| ![Running Tasks](docs/assets/panel_running_task.png) | ![Voice Drawer](docs/assets/panel_voice_drawer.png) |

| High-Stakes Approval Card | Click-Through Guide Overlay |
| --- | --- |
| ![Approval Card](docs/assets/panel_confirm_card.png) | ![Guide Overlay](docs/assets/overlay_guide_ink.png) |

The Phase 3 runtime uses **zero Python** on the hot path:

- **`desktop/` (`NOCA Dive.app`)** — Native Swift 6.3.3 (`-O -whole-module-optimization`): ScreenCaptureKit `IOSurface` BGRA8 capture excluding its own windows, dirty-rect tracker, POSIX SHM double-buffered frame publisher, click-through overlay (`ink` primitives), `CGEvent` actuation with Guide-mode lock, `>6 px` mouse/keypress takeover abort, double-`Esc` stop, `AVAudioEngine` raw `s16le` PCM ring playback (`0.75–1.75x`), and floating HUD.
- `bridge-rs/` (`noca-dive-core`, pure zero-dependency Rust `1.99.0`, `lto="fat"`, `target-cpu=native`): exposes `libnoca_dive_core` (`bridge-rs/src/lib.rs`) shared directly with `sim/`, serves `NDB2` binary socket + POSIX SHM (`NDFR`/`NDPC`), compat NDJSON socket + read-only `127.0.0.1:18220` HTTP `/health` and `/status`, fast-path router (`42 ns` p50), fail-closed sandbox policy engine (5 presets), task spawner (`task.*` / `policy.*` IPC plus CLI subcommands), two-tier synchronous Safety Gate (`2.0 us` p50), speculative voice-to-vision prefix warming, NOCA-1.2-E2B `capture_px` contract with loop detection, and dedicated background `libsqlite3` WAL ledger (`0600`, zero raw media).
- **`asr/` (`noca-tinyasr`)** — Standalone GPL-3.0-or-later Rust subprocess (`1.2M`, NEON `dot`, `107.5x RT`): Silero VAD, Push-to-Talk default, `--bias-terms`/`set_bias`, 2 s `mic_silent` diagnostic, eager speculative partials (`40 ms`), and `NDB2`/`NDPC` zero-copy IPC.
- **`tts-native/` (`noca-neutts-native`)** — Standalone pure C11 + Accelerate engine (`156 KB`, zero deps): mmap GGUF v3 + `MTV1`, `Q8_0` `vdotq_s32` pair kernel, overlapped `minidec`, instant PCM phrase cache (`0.085 ms` SHM hit), `NDB2` + `NDPC` ring, and `munmap` unload. Legacy Node WASM fallback stays in `tts/`.
- **`gemma4-mac-infer`** (`perf/noca-dive-fast@6ef85e9`) — Pure C11 + Metal 4 engine serving unmodified `NOCA-1.2-E2B-UD-Q4_K_XL` + `mmproj-F16` + `assistant-Q8_0` (`--spec assistant --spec-block-len 6 --mem-budget-gb 0 --kv-type int8 --max-seq-len 0 --unix-sock`), with fixed SWA spec rollback, multimodal prefix KV cache, GPU bicubic resize + dirty-rect ViT patch cache, and `raw://latest` zero-base64 frame chat.

No cloud API calls, no telemetry, no raw screen video saved to disk, and no raw mic or TTS audio saved to disk.

## Measured Phase 3 Speedups (Apple M5 Pro, Unmodified Weights)

| Stage | BEFORE (Phase 2) | AFTER (Phase 3 Native) | Speedup |
|---|---:|---:|---:|
| Desktop capture -> bridge frame | `1.383 ms` (JPEG + b64) | **`0.154 ms`** (dirty diff + SHM BGRA8) | **`8.4×`** |
| Desktop audio enqueue (`--no-audio`) | `9.42 µs` (JSON + b64) | **`0.05 µs`** (SHM raw `s16le`) | **`201×`** |
| Bridge fast-path command router | `1.06 µs` (Python) | **`0.042 µs`** p50 (`0.084 µs` p99, Rust) | **`25×`** |
| TinyASR `long.wav` (`11.6 s`) / `NDB2` p99 | `120.25 ms` / `86.5 µs` | **`107.38 ms`** (`107.5× RT`) / **`35.2 µs`** | **`1.12×` / `2.46×`** |
| NeuTTS cold load / warm TTFA | `109.7 ms` / `226.8 ms` | **`25.47 ms`** / **`27.15 ms`** (`0.085 ms` cache) | **`4.3×` / `8.4×`** |
| NeuTTS RTF / loaded RSS | `0.319–0.409` / `563.7 MiB` | **`0.0301`** (`33.2× RT`) / **`47.77 MB`** | **`10.6×` / `11.8×`** |
| `NOCA-1.2-E2B` decode (`6` prompts) | `122.7 tok/s` (`none`) | **`224.2 tok/s`** (`assistant B=6`) | **`1.83×`** |
| `NOCA-1.2-E2B` repeat turn TTFT / total | `627.4 / 1,391.9 ms` | **`26.9 / 415.9 ms`** | **`23.4×` / `3.34×`** |
| `NOCA-1.2-E2B` new screen TTFT / total (`NDB2`) | `755.8 / 1,520 ms` | **`160.0 / 552.3 ms`** | **`4.72×` / `2.75×`** |

## Quickstart

```bash
./scripts/start-noca-dive.sh --dry-run
make build
make test
make bench
make bundle
make run
make status
make stop
```

## Task spawner CLI and sandbox presets

With `noca-dive-core` running, drive one-turn or long-running tasks directly from a shell (`--socket` overrides `$NOCA_DIVE_SOCKET`):

```bash
noca-dive-core run "Highlight the Export PDF button" --policy guide_only
noca-dive-core task "Export Q4 table as PDF" --policy stay_on_site --allow-domain app.example.com --max-steps 12
noca-dive-core tasks
noca-dive-core pause tsk_0001
noca-dive-core steer tsk_0001 "Select the Q4 tab first"
noca-dive-core resume tsk_0001
noca-dive-core stop tsk_0001
```

Presets enforced fail-closed in `bridge-rs/src/sandbox.rs`:
- `guide_only`: blocks all clicks, typing, scrolling, and hotkeys (only `ink`, `zoom_screenshot`, `wait`, `terminate`).
- `stay_on_site`: restricts active and target URLs to `allowed_domains` (rejects IP literals, userinfo `@`, backslashes, punycode/non-ASCII hosts, non-default ports, double percent-encoding, protocol-relative and query redirectors, navigation hotkeys, app switches, shell/delete, and missing `current_url`).
- `app_scoped`: restricts actions to `allowed_apps` and blocks external URLs, Spotlight/app-switch hotkeys, and destructive targets.
- `read_only_browser`: allows reading and scrolling while blocking typing, mutating keys (`Return`, `Enter`, `Backspace`, `Delete`), and mutating clicks (submit, save, delete, upload, download, checkout, send, sign out).
- `allow_all`: allows general desktop use while keeping catastrophic blocks (`rm -rf /`, `curl | sh`), `blocked_domains`, and Tier-2 human confirmation active for sudo, deletion, comms, credentials, payments, and prompt-injection cues.

Expected local model files:
- Engine: `/Users/alvin/src/gemma4-mac-infer/build/gemma4-mac-infer` (`perf/noca-dive-fast`)
- Model: `/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/NOCA-1.2-E2B-UD-Q4_K_XL.gguf`
- Vision projector: `/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/mmproj-NOCA-1.2-E2B-F16.gguf`
- Assistant drafter: `/Users/alvin/src/noca-1.1/train/runs/noca12_assistant_export/NOCA-1.2-E2B-assistant-Q8_0.gguf`
- TinyASR models: `/Users/alvin/models/tinyasr/`
- NeuTTS Mini 1 models: `/Users/alvin/models/neutts-mini-1/`

## macOS Permissions

1. **Screen Recording** — lets ScreenCaptureKit capture the display while excluding NOCA Dive's own HUD and overlay windows.
2. **Accessibility** — lets `CGEvent` act in Act mode and lets the physical input monitor abort immediately on takeover.
3. **Microphone** — optional; needed only for TinyASR voice input.

## License Boundaries

- **Telegram TinyASR** (`asr/`): **GPL-3.0-or-later** (Section 7 app-store exception), isolated behind a standalone subprocess IPC boundary.
- **NeuTTS Mini 1** (`tts-native/` + `tts/`): **NeuTTS Open License v1.1** (free for research and commercial use up to **US$1,000,000 annual revenue**; separate license above US$1M). Default English voices `amelia` and `oscar` are **CC0-1.0**; 18 multilingual catalog voices are **CC-BY-4.0**.
- See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), [bridge-rs/FAST_PROTOCOL.md](bridge-rs/FAST_PROTOCOL.md), [bridge/PROTOCOL.md](bridge/PROTOCOL.md), [asr/PROTOCOL.md](asr/PROTOCOL.md), and [tts/PROTOCOL.md](tts/PROTOCOL.md).
