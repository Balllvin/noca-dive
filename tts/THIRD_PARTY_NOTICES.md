# Third-Party Notices (`noca-neutts`)

`noca-neutts` bundles and executes the unmodified **NeuTTS Mini 1** WebAssembly runtime (`neutts-web.mjs` and `neutts-web.wasm`) and downloads pinned model weights and voice presets from Hugging Face (`brevitech/neutts-mini-1-web`), matching Crystal's verified manifest.

## 1. NeuTTS Mini 1 Model and WASM Runtime

- **Upstream model**: `neuphonic/neutts-mini-1` (`github.com/neuphonic/neutts` v2.0), distributed in quantized GGUF + Emscripten WASM form via `https://huggingface.co/brevitech/neutts-mini-1-web/resolve/main/`.
- **License**: **NeuTTS Open License v1.1** (Neuphonic Limited, Last Updated 22 December 2026). Full verbatim license text is preserved at [vendor/LICENSE.neutts](vendor/LICENSE.neutts). Full transitive third-party notices bundled with the WASM runtime are preserved at [vendor/THIRD_PARTY_NOTICES.neutts.md](vendor/THIRD_PARTY_NOTICES.neutts.md).
- **Commercial Use Threshold (Section 5)**: Free for research use and commercial use by individuals or Legal Entities whose annual revenue does **not** exceed **US$1,000,000** (`"Threshold"`). Commercial use of the Work, Derivative Works, or Outputs by a Legal Entity exceeding US$1,000,000 annual revenue is **not** licensed under NeuTTS Open License v1.1 and requires a separate paid license from Neuphonic Limited. Qualified Non-Profit Organizations remain exempt from the Threshold for Non-Commercial or Research Purposes (Section 5(c)).
- **Modifications / Telemetry**: Vendored unmodified (identical SHA-256 to Crystal `packages/web-core/vendor/speech/`). Static scan confirms zero telemetry, zero analytics, and zero runtime network calls in `neutts-web.mjs`; `neutts-web.wasm` contains only text-normalizer URL prefixes (`http://`, `https://`) and `/zh_g2p.bin` error text.

### Pinned Runtime & Model Checksums (SHA-256)

| File | Location | Bytes | SHA-256 |
|---|---|---|---|
| `neutts-web.mjs` | `tts/vendor/neutts-web.mjs` | `63,775` | `1c36ea0e5718971cc8ee16a4d65a3421b511c972df5962b34a42112cc4c841a2` |
| `neutts-web.wasm` | `tts/vendor/neutts-web.wasm` | `6,009,927` | `ea488a7ad3733ed4e4f94b59c30ce657dbbdf06a5f97a1d3c9856f8b781a61d1` |
| `LICENSE.neutts` | `tts/vendor/LICENSE.neutts` | `11,078` | `bd94b97b12bd2f5f70a2d54b51e74a4a9cc057f18684f51492b51f2a8fef2fe9` |
| `THIRD_PARTY_NOTICES.neutts.md` | `tts/vendor/THIRD_PARTY_NOTICES.neutts.md` | `63,391` | `33415dde15f4f1ddaf701138dd5f83cfc2cf56be1609d281b3e08c506a531ff1` |
| `neutts-backbone-q8_0.gguf` | `~/models/neutts-mini-1/` | `54,083,840` | `03385d49ed39ff33cb560cb996b4d687c2bd504d9f9cc4bc1e829ee6deb7c119` |
| `neutts-decoder-q8_0.gguf` | `~/models/neutts-mini-1/` | `24,452,704` | `3d08dd4dc9ba827b15aa14dc6e3f84bf5fee78d72f4e70ceb204090025bdc72d` |
| `zh_g2p.bin.gz` *(optional, lazy)* | `~/models/neutts-mini-1/` | `4,884,685` | `b14c0e672cf3c17425fcc1fd390e50ec93907f293b28c916b35e287bc27963af` |

## 2. Voice Presets (`CC0-1.0` defaults & optional `CC-BY-4.0` catalog)

Default installed English voices (no attribution required, credited below):

- `amelia` (`voices/amelia.mtv`, `88,376 B`, `70269ae8443989c559e65ff56c9d2e30bc9dd5f64bd411f4cc375f782011a48e`) — **CC0-1.0**, Mozilla Common Voice.
- `oscar` (`voices/oscar.mtv`, `92,468 B`, `f6f6fb0b23b112ea6f15754173840f7dfae21c7cbd416ca0c99349084175caf8`) — **CC0-1.0**, Mozilla Common Voice.

Optional multilingual catalog voices listed in `lib/voices.mjs` (not downloaded by default; fetch individually from `https://huggingface.co/brevitech/neutts-mini-1-web/resolve/main/voices/<id>.mtv` when needed):

- **FR**: `camille`, `chloe`, `louis` — **CC-BY-4.0**, Google FLEURS.
- **DE**: `felix`, `jonas`, `lena` — **CC-BY-4.0**, Google FLEURS.
- **ES**: `carmen`, `diego`, `lucia` — **CC-BY-4.0**, Google FLEURS.
- **PT**: `beatriz`, `rafael` — **CC-BY-4.0**, Google FLEURS.
- **IT**: `giulia`, `marco` — **CC-BY-4.0**, Google FLEURS.
- **KO**: `junho`, `minji` — **CC-BY-4.0**, Google FLEURS.
- **ZH**: `wei`, `mei`, `hao` — **CC-BY-4.0**, Google FLEURS (also requires optional `zh_g2p.bin.gz`).

If redistributing any Google FLEURS voice, retain the **CC-BY-4.0** attribution above.

## 3. Provenance of Ported Helpers

`lib/text.mjs` (`spokenText()`, `splitSpeechChunks()`) and `lib/voices.mjs` (pinned asset manifest and voice catalog) are ported from Crystal (`packages/web-core/src/speech/{tts,tts_voices}.ts`) so NOCA Dive stays standalone with zero runtime dependency on Crystal.
