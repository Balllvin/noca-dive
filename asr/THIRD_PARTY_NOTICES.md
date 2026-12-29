# Third-Party Notices (`noca-dive/asr`)

## Process Isolation & License Boundary

`noca-tinyasr` (`/Users/alvin/src/noca-dive/asr/target/release/noca-tinyasr`) is a standalone executable licensed under **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)** because it links upstream Telegram **TinyASR**.

- Neither `desktop/` (`NocaDive.app`) nor `bridge/` (`noca-dive-bridge`) links `libtinyasr.a` or compiles TinyASR source code.
- Communication happens exclusively over NDJSON messages on a local Unix domain socket (or subprocess stdout/stdin), maintaining a clean OS process boundary.
- If `noca-tinyasr` or the TinyASR model files are distributed externally, recipients must receive the Corresponding Source (including `upstream/` and `src/`), license texts (`upstream/LICENSE` and `upstream/LICENSE-EXCEPTION.md`), and attribution notices required by GPL-3.0.

## Upstream Source

- **Name**: `tinyasr` (`v0.1.0`, API version `10`)
- **Author**: Dmytro Karaush (`@dkaraush`) / Telegram Messenger
- **Repository**: https://github.com/dkaraush/tinyasr
- **Pinned Commit**: `8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0` (sparse-cloned unmodified into `/Users/alvin/src/noca-dive/asr/upstream/`)
- **License**: `GPL-3.0-or-later` (`upstream/LICENSE`) with additional permission under GPL v3 Section 7 for app store / digital distribution platforms (`upstream/LICENSE-EXCEPTION.md`).

## Model Files (`/Users/alvin/models/tinyasr/`)

- **Repository**: https://huggingface.co/TelegramMessenger/TinyASR
- **Pinned Revision**: `fd84d0d9d53869464859e521b7e783ddae89f056`
- **License**: `GPL-3.0-or-later` (with `LICENSE-EXCEPTION.md` for app store distribution)

| File | Local Path | Compressed `.gz` SHA256 (verified vs HF LFS & Crystal `config.ts`) | Uncompressed SHA256 | Size (uncompressed) |
|---|---|---|---|---|
| `en-ru-uk.tzf` (from `models/en-ru-uk.tzf.gz`) | `/Users/alvin/models/tinyasr/en-ru-uk.tzf` | `5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53` (EXACT match) | `78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69` | 36.49 MiB (38,257,705 B) |
| `silero_vad.onnx` (from `models/silero_vad.onnx.gz`) | `/Users/alvin/models/tinyasr/silero_vad.onnx` | `4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13` (EXACT match) | `f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31` | 2.10 MiB (2,204,103 B) |
| `tinylid.bin` (from `models/tinylid.bin.gz`, optional — not used by Crystal) | `/Users/alvin/models/tinyasr/tinylid.bin` | `40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876` (HF LFS) | `fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc` | 4.24 MiB (4,443,098 B) |
| `tinypar.tpar` (from `models/tinypar.tpar.gz`, optional) | `/Users/alvin/models/tinyasr/tinypar.tpar` | `cc84c450dd4e4fd84932e09f1e4154cced22ce2026a2e949d26ceeca072a4d50` (EXACT match) | `0a1d94dd4580a67ba3a38946ff66681e2640bf02e411604410a12b6103896ac9` | 0.77 MiB (809,036 B) |

Crystal parity notes (`serv1:/home/balllvin/src/crystal/packages/web-core/src/speech/`, read-only reference only — zero runtime dependency on `crystal`):
- `TINYASR_REPO_COMMIT = 8bdecc4` and `TINYASR_HF_COMMIT = fd84d0d9d53869464859e521b7e783ddae89f056` match identically.
- `beam = 4` default, `tinypar.tpar` enabled when present, context biasing (`set_context` / `set_context_phrases`), and 2 s zero-peak mic check (`32,000` samples, `peak < 0.001`) match Crystal.
- `tinylid.bin` remains optional (loaded only if present in `--model-dir` for `--lang auto`).
- Native ARM64 NEON (`noca-tinyasr`) is used instead of Crystal's browser WASM build (`~113x RT` full-context vs WASM).

## Dataset & Component Attributions (from Upstream README)

- **Training corpus**: TinyASR models were trained primarily on [YODAS v3](https://huggingface.co/datasets/espnet/yodas3) (ESPnet, **CC BY 3.0**), a corpus of Creative Commons-licensed YouTube audio; see the dataset card for per-source attribution.
- **Voice Activity Detection**: [Silero VAD](https://github.com/snakers4/silero-vad) (**MIT License**).
- **Rust wrapper dependencies** (`Cargo.toml` / `Cargo.lock`): `cpal` (Apache-2.0), `libc` (MIT OR Apache-2.0), `serde` / `serde_json` (MIT OR Apache-2.0).
