# Third-Party Notices

NOCA Dive keeps copyleft and third-party speech runtimes behind standalone process boundaries over NDJSON Unix domain sockets (`0600`). Neither `bridge/` nor `desktop/` links `libtinyasr.a` or embeds `neutts-web.wasm`.

## Telegram TinyASR (`asr/`, subprocess IPC boundary)

- Upstream repo: `https://github.com/dkaraush/tinyasr` at commit `8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0` (`8bdecc4`).
- Model pack: `https://huggingface.co/TelegramMessenger/TinyASR` revision `fd84d0d9d53869464859e521b7e783ddae89f056`.
- License: **GPL-3.0-or-later** with Section 7 app-store exception (see `asr/THIRD_PARTY_NOTICES.md` and upstream `LICENSE` / `LICENSE-EXCEPTION.md`).
- Crystal-aligned model assets (gzipped SHA-256 on Hugging Face):
  - `en-ru-uk.tzf.gz`: `33,400,935 B`, sha256 `5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53`
  - `silero_vad.onnx.gz`: `1,936,861 B`, sha256 `4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13`
  - `tinypar.tpar.gz` (optional): `714,826 B`, sha256 `cc84c450dd4e4fd84932e09f1e4154cced22ce2026a2e949d26ceeca072a4d50`
- Local raw-file SHA-256 checksums live in `/Users/alvin/models/tinyasr/SHA256SUMS.txt`.
- Silero VAD (`silero_vad.onnx`): **MIT License**.
- Note: `tinylid.bin` is optional in local `noca-tinyasr` and is not used in Crystal's `speech/` inventory.

## NeuTTS Mini 1 (`tts/`, standalone Node Worker IPC subprocess)

- Upstream model & runtime: `neuphonic/neutts-mini-1` (v2.0) via `https://huggingface.co/brevitech/neutts-mini-1-web`.
- Runtime files (vendored unmodified from `crystal` `packages/web-core/vendor/speech/`):
  - `neutts-web.mjs`: `63,775 B`, sha256 `1c36ea0e5718971cc8ee16a4d65a3421b511c972df5962b34a42112cc4c841a2`
  - `neutts-web.wasm`: `6,009,927 B`, sha256 `ea488a7ad3733ed4e4f94b59c30ce657dbbdf06a5f97a1d3c9856f8b781a61d1`
  - Zero telemetry confirmed: `neutts-web.mjs` contains zero external URL, analytics, or WebSocket references; `neutts-web.wasm` contains only text-normalizer URL literals (`https://`, `http://`, `www.`) and `/zh_g2p.bin` error text.
- Model assets (downloaded locally to `/Users/alvin/models/neutts-mini-1/`):
  - `neutts-backbone-q8_0.gguf`: `54,083,840 B`, sha256 `03385d49ed39ff33cb560cb996b4d687c2bd504d9f9cc4bc1e829ee6deb7c119`
  - `neutts-decoder-q8_0.gguf`: `24,452,704 B`, sha256 `3d08dd4dc9ba827b15aa14dc6e3f84bf5fee78d72f4e70ceb204090025bdc72d`
  - `zh_g2p.bin.gz` (optional, lazy Mandarin G2P): `4,884,685 B`, sha256 `b14c0e672cf3c17425fcc1fd390e50ec93907f293b28c916b35e287bc27963af`
- License: **NeuTTS Open License v1.1** (Neuphonic Limited, updated 22 Dec 2026; see `tts/THIRD_PARTY_NOTICES.md` and `LICENSE.neutts`).
  - Commercial Use Threshold (Section 1 & Section 5): Commercial use of the model, derivative works, or outputs is permitted for individuals and legal entities whose annual revenue does **not** exceed **US$1,000,000**. Exceeding that threshold requires a separate license from Neuphonic Limited (with a Section 5(c) non-profit research exception).
  - Redistribution (Section 4): Include a copy of `LICENSE.neutts`, retain copyright/attribution/NOTICE files, and mark modified files prominently.
- Voice catalog (`neutts-voices` 2.0):
  - **CC0-1.0** (Mozilla Common Voice) default English voices: `amelia` (`voices/amelia.mtv`, `88,376 B`, sha256 `70269ae8443989c559e65ff56c9d2e30bc9dd5f64bd411f4cc375f782011a48e`) and `oscar` (`voices/oscar.mtv`, `92,468 B`, sha256 `f6f6fb0b23b112ea6f15754173840f7dfae21c7cbd416ca0c99349084175caf8`).
  - **CC-BY-4.0** (Google FLEURS) multilingual voices (18 voices across `fr`, `de`, `es`, `pt`, `it`, `ko`, `zh`); see `tts/THIRD_PARTY_NOTICES.md` for per-voice attribution and SHA-256 digests.

## Local Inference Engine and NOCA Contracts

- `gemma4-mac-infer` (`/Users/alvin/src/gemma4-mac-infer/`): **Apache License 2.0**.
- `NOCA-1.2-E2B` weights (`balllvin/NOCA-1.2-E2B-GGUF`) and NVIDIA/NOCA v0.0.2 prompt/schema references: **Apache License 2.0** (NVIDIA CORPORATION & AFFILIATES copyright notices retained where applicable).
