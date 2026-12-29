# NOCA Dive

Local macOS Apple Silicon real-time desktop co-pilot inspired by OpenAI Skydive. It pairs **NOCA-1.2-E2B** running on `gemma4-mac-infer` (`--spec assistant`), **Telegram TinyASR** for local voice input, **NeuTTS Mini 1** for local voice output, a Python stdlib **runtime bridge** with a two-tier synchronous safety gate, and a native Swift **ScreenCaptureKit + overlay + CGEvent** app.

No cloud API calls, no telemetry, no raw screen video saved to disk, and no raw mic or TTS audio saved to disk.

## Components

- `desktop/` — Native Swift macOS app (`NOCA Dive.app`): ScreenCaptureKit capture excluding its own windows, click-through overlay (`ink` primitives), `CGEvent` actuation with Guide-mode lock, `>6 px` mouse/keypress takeover abort, double-`Esc` stop, `AVAudioEngine` barge-in TTS playback (`0.75–1.75x`), and floating HUD.
- `bridge/` — Zero-dependency Python 3.10+ async orchestrator (`noca-dive-bridge`): Unix domain socket NDJSON IPC (`0600`), read-only `127.0.0.1:18220` health/status, dual-route fast commands (`<5 ms`, zero VLM), NOCA-1.2-E2B prompt/tool adapter (`coordinate_scale="pixels"`), `gemma4-mac-infer` SSE client with loop detection, TinyASR context biasing + 2 s silent-mic handling, NeuTTS streaming + barge-in cancellation, two-tier safety gate with fail-closed confirmations, and SQLite metadata-only audit ledger.
- `asr/` — Standalone Rust wrapper (`noca-tinyasr`) around Telegram TinyASR (Silero VAD, Push-to-Talk default, optional continuous VAD, `--bias-terms`/`set_bias` hotword biasing, 2 s zero-peak `mic_silent` diagnostic).
- `tts/` — Standalone zero-dependency Node ESM daemon (`tts/bin/noca-neutts.mjs`) running NeuTTS Mini 1 WASM (`neutts-web.{mjs,wasm}`) inside a `worker_threads` worker with `SharedArrayBuffer` barge-in `stop` and 60 s idle `worker.terminate()` memory release.
- `scripts/start-noca-dive.sh` — One-command launcher with `--dry-run`, `--skip-model`, `--skip-asr`, `--skip-tts`, `--no-audio`, `--skip-desktop`, `--status`, and `--stop`.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the data flow diagram, Skydive comparison, native NOCA harness relationship, and security model. See [bridge/PROTOCOL.md](bridge/PROTOCOL.md), [asr/PROTOCOL.md](asr/PROTOCOL.md), and [tts/PROTOCOL.md](tts/PROTOCOL.md) for the IPC wire contracts, and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for exact licenses and SHA-256 provenance.

## Quickstart

```bash
# Check wiring without starting daemons
./scripts/start-noca-dive.sh --dry-run

# Build all present components and run tests
make build
make test

# Package NOCA Dive.app and start the stack
make bundle
make run

# Inspect or stop running services
make status
make stop
```

`start-noca-dive.sh` expects the canonical local model files:

- Engine: `/Users/alvin/src/gemma4-mac-infer/build/gemma4-mac-infer`
- Model: `/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/NOCA-1.2-E2B-UD-Q4_K_XL.gguf`
- Vision projector: `/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/mmproj-NOCA-1.2-E2B-F16.gguf`
- Assistant drafter: `/Users/alvin/src/noca-1.1/train/runs/noca12_assistant_export/NOCA-1.2-E2B-assistant-Q8_0.gguf`
- TinyASR models: `/Users/alvin/models/tinyasr/` (if missing, the bridge reports `asr.error` and stays usable in text-only mode; it never falls back to Whisper or macOS Dictation)
- NeuTTS Mini 1 models: `/Users/alvin/models/neutts-mini-1/` (`amelia.mtv` and `oscar.mtv` CC0 default voices; if missing, the bridge reports `tts.error` and stays usable silently without calling cloud TTS or macOS `say`)

## macOS Permissions

Grant these in System Settings -> Privacy & Security (Full Disk Access is not required):

1. **Screen Recording** — lets ScreenCaptureKit stream frames while excluding NOCA Dive's own HUD and overlay windows.
2. **Accessibility** — lets `CGEvent` move/click/type in Act mode and lets the physical input monitor trigger instant takeover aborts.
3. **Microphone** — optional; needed only for TinyASR voice input.

## License Boundaries (TinyASR GPL-3.0 & NeuTTS Open License v1.1)

- **Telegram TinyASR** is licensed under **GPL-3.0-or-later** (with Section 7 app-store exception) and lives exclusively inside the standalone `asr/` Rust binary (`noca-tinyasr`).
- **NeuTTS Mini 1** is licensed under **NeuTTS Open License v1.1** (Neuphonic Limited, 22 Dec 2026) — free for research and commercial use up to **US$1,000,000 annual revenue** (commercial use above US$1M requires a separate license). Default English voices `amelia` and `oscar` are **CC0-1.0**; the 18 multilingual catalog voices are **CC-BY-4.0**.
- Both run as standalone subprocesses communicating strictly over `0600` Unix domain socket NDJSON IPC. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), `asr/THIRD_PARTY_NOTICES.md`, and `tts/THIRD_PARTY_NOTICES.md` for full terms and SHA-256 digests.

## Honest Limits and Latency

- **Local 2B model ceiling:** NOCA-1.2-E2B (`UD-Q4_K_XL`, `~5.33 bpw`) runs with `--spec assistant` (`Q8_0` drafter) by default because live multimodal verification showed `--spec ngram` and `--spec ngram+assistant` corrupt tool-call JSON and pixel coordinates on `gemma4-mac-infer`, whereas `--spec assistant` matches `--spec none` (`~1.4–2.1 s` end-to-end multimodal click turn, `~103–124 ms` vision encode at `560`/`1120` soft tokens). Set `NOCA_SPEC_MODE` only if testing newer engine builds.
- **Fast commands:** Unambiguous commands (`scroll up/down`, `stop`, `pause`, `resume`, `mute`, `unmute`, `guide mode`, `act mode`, `clear annotations`, `speed fast|balanced|deliberate`) bypass the model completely and dispatch in under `5 ms`. App-launch phrases (`open <app>`) stay on the model route rather than executing shell `open`.
- **Single-screen supervision:** Start in Guide mode before granting Act mode. High-stakes actions trigger a fail-closed confirmation prompt; timeout, disconnect, or mouse/key takeover always rejects execution.
- **No media persistence:** Screen frames live only in RAM (latest-frame overwrite slot; stale frames are dropped). SQLite (`~/.local/state/noca-dive/audit.sqlite3`, mode `0600`) stores only transcript summaries, action metadata, confirmation decisions, and latency figures.
