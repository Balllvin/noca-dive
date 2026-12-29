# NOCA Dive Native NeuTTS Mini 1 (`noca-neutts-native`)

Standalone, zero-dependency **pure C11 + ARM64 NEON dotprod + Apple Accelerate** engine for **NeuTTS Mini 1** (`neutts-backbone-q8_0.gguf` + `neutts-decoder-q8_0.gguf` + CC0 `amelia.mtv` / `oscar.mtv`), replacing Node + single-threaded Emscripten WASM with zero external runtime libraries (`Accelerate.framework` and `libSystem.B.dylib` only) and zero telemetry.

## Build & Test

```bash
cd /Users/alvin/src/noca-dive/tts-native
make all test check-deps
```

Compiler flags: `-O3 -std=c11 -march=armv8.6-a+dotprod+fp16 -Wall -Wextra -Werror` (explicitly avoids Apple clang 21 `-mcpu=native` SME register-save miscompilation that clobbers callee-saved registers across `Accelerate` calls).

## CLI & Daemon Modes

- **CLI**: `./noca-neutts-native --text "..." --voice amelia|oscar --out out.wav [--seed 42] [--rate 0.75..1.75] [--no-trim] [--threads 4]`
- **Bench**: `./noca-neutts-native --bench [--threads 4] [--warm-cache]`
- **Daemon**: `./noca-neutts-native --daemon [--socket <ndjson>] [--bin-sock <ndb2>] [--shm-pcm </nda_name>] [--preload] [--warm-cache] [--idle-unload-ms 60000] [--threads 4]`

Defaults: `model-dir` = `$NOCA_DIVE_TTS_MODEL_DIR` or `~/models/neutts-mini-1`; `threads` = `4`; sockets `0600` in `0700` dir; POSIX SHM `0600` (`< 31 B` macOS name).

## Zero-Copy Binary IPC + SHM PCM Ring (`bridge-rs/FAST_PROTOCOL.md` v2)

Structs are compile-time verified with `_Static_assert` in `include/fast_proto.h`:
- Frame header: `NdFrameHeader` (`16 B`, `magic = 0x4E444232 "NDB2"`).
- SHM PCM header: `NdShmPcmHeader` (`64 B`, `magic = 0x4E445043 "NDPC"`, `version = 2`, `24000 Hz`, mono, `s16le`, `1 MiB` power-of-two SPSC ring).
- Chunk/notify header: `NdPcmHeader` (`32 B`: `utterance_id`, `generation`, `chunk_index`, `sample_rate`, `byte_len`, `channels`, `format`).
- Inbound urgent controls: `ND_KIND_FAST_CMD` (`16 B`, opcodes `STOP=1`, `MUTE=4`, `UNMUTE=5`, `TTS_STOP=13`) and `ND_KIND_TAKEOVER_ABORT` atomically bump `generation` and advance `read_pos = write_pos` in `<0.1 ms`.
- Outbound PCM: writes raw `24 kHz` mono `s16le` bytes straight into SHM ring + emits `ND_KIND_TTS_PCM_NOTIFY` (`0x0011`), or sends `ND_KIND_TTS_PCM_CHUNK` (`0x0010`) inline when `--shm-pcm` is omitted. Zero base64 and zero JSON serialization on PCM chunks in binary mode.
- Compatibility NDJSON socket (`--socket`) speaks the v1 `tts.*` envelope documented in `../tts/PROTOCOL.md`.

## Phrase Cache & Memory Release

- Built-in LRU phrase cache (`128` entries, `32 MiB` cap) keyed by `(voice, normalized_text)` (lowercased, collapsed whitespace, stripped trailing `.!?`). `--warm-cache` pre-renders 11 recurring desktop phrases (`"Guide mode"`, `"Act mode"`, `"Stopped"`, `"Paused"`, `"Resumed"`, `"Muted"`, `"Unmuted"`, `"Annotations cleared"`, `"Scrolling down"`, `"Scrolling up"`, `"Ready"`).
- `unload` (and `--idle-unload-ms`) calls `munmap` on both GGUFs, frees voice/decoder state and workspace arenas (`0 MB` active model buffers), and clears the phrase cache.

## License

Runs the unmodified NeuTTS Mini 1 weights under **NeuTTS Open License v1.1** (Neuphonic Limited, US$1,000,000 annual revenue commercial threshold) with **CC0-1.0** voices `amelia` and `oscar`. See `../tts/THIRD_PARTY_NOTICES.md` and `../tts/vendor/LICENSE.neutts`.
