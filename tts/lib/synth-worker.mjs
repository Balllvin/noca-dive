import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { parentPort, workerData } from "node:worker_threads";
import { float32ToS16leBuffer } from "./wav.mjs";
import {
  AssetError,
  findVoice,
  readOptionalZhG2p,
  readVerifiedAsset,
  TTS_MODEL_ASSETS,
  VENDOR_ASSETS,
} from "./voices.mjs";

const { vendorDir, modelDir, cancelSab } = workerData;
const cancelWord = new Int32Array(cancelSab);

let engine = null;
let loadedVoiceId = null;
let zhG2pLoaded = false;
let activeCancelGen = 0;

function engineError(mod) {
  return mod.ccall("w_error", "string", [], []) || "NeuTTS engine error.";
}

function safeUnlink(fs, path) {
  try {
    fs.unlink(path);
  } catch {
    // Missing on first load.
  }
}

function safeMkdir(fs, path) {
  try {
    fs.mkdir(path);
  } catch {
    // Already exists.
  }
}

function isCancelled(gen) {
  return Atomics.load(cancelWord, 0) !== gen;
}

function emit(msg, transferList = []) {
  parentPort.postMessage(msg, transferList);
}

async function ensureEngine() {
  if (engine) return { mod: engine, loadMs: 0 };
  const t0 = performance.now();

  readVerifiedAsset(vendorDir, VENDOR_ASSETS.runtime, "binary_missing");
  const wasmBuf = readVerifiedAsset(vendorDir, VENDOR_ASSETS.wasm, "binary_missing");
  const backboneBuf = readVerifiedAsset(modelDir, TTS_MODEL_ASSETS.backbone, "model_missing");
  const decoderBuf = readVerifiedAsset(modelDir, TTS_MODEL_ASSETS.decoder, "model_missing");

  const moduleUrl = pathToFileURL(join(vendorDir, VENDOR_ASSETS.runtime.file)).href;
  const { default: createEngine } = await import(moduleUrl);

  const mod = await createEngine({
    wasmBinary: wasmBuf,
    locateFile: (p) => join(vendorDir, p.endsWith(".wasm") ? VENDOR_ASSETS.wasm.file : p),
    onAudio: (pcm) => {
      if (activeCancelGen === 0 || isCancelled(activeCancelGen)) return false;
      const pcmBuf = float32ToS16leBuffer(pcm);
      const copy = new Uint8Array(pcmBuf.buffer, pcmBuf.byteOffset, pcmBuf.byteLength).slice();
      emit(
        {
          type: "chunk",
          gen: activeCancelGen,
          pcm: copy.buffer,
          byteLength: copy.byteLength,
        },
        [copy.buffer],
      );
      return true;
    },
  });

  mod.FS.writeFile("/b.gguf", new Uint8Array(backboneBuf), { canOwn: true });
  mod.FS.writeFile("/d.gguf", new Uint8Array(decoderBuf), { canOwn: true });
  if (mod.ccall("w_open", "number", ["string", "string"], ["/b.gguf", "/d.gguf"]) !== 0) {
    throw new AssetError("load_error", engineError(mod));
  }

  engine = mod;
  const loadMs = Math.round((performance.now() - t0) * 100) / 100;
  return { mod, loadMs };
}

function ensureZhG2p(mod) {
  if (zhG2pLoaded) return;
  const raw = readOptionalZhG2p(modelDir);
  safeMkdir(mod.FS, "/data");
  mod.FS.writeFile("/data/zh_g2p.bin", new Uint8Array(raw), { canOwn: true });
  zhG2pLoaded = true;
}

function ensureVoice(mod, voice) {
  if (loadedVoiceId === voice.id) return;
  const buf = readVerifiedAsset(modelDir, voice.asset, "voice_missing");
  safeUnlink(mod.FS, "/voice.mtv");
  mod.FS.writeFile("/voice.mtv", new Uint8Array(buf), { canOwn: true });
  const rc = mod.ccall(
    "w_voice",
    "number",
    ["string", "string", "string"],
    ["/voice.mtv", voice.transcript, voice.language],
  );
  if (rc !== 0) {
    throw new AssetError("load_error", engineError(mod));
  }
  loadedVoiceId = voice.id;
}

parentPort.on("message", async (msg) => {
  const { type, gen, voiceId, lang, text, seed } = msg;
  try {
    const voice = findVoice(voiceId);
    if (!voice) {
      throw new AssetError("bad_voice", `unknown voice id: ${JSON.stringify(voiceId)}`);
    }

    const { mod, loadMs } = await ensureEngine();
    const targetLang = (lang || voice.language || "en").toLowerCase();
    if (targetLang.startsWith("zh")) {
      ensureZhG2p(mod);
    }
    ensureVoice(mod, voice);

    if (type === "preload") {
      emit({
        type: "ready",
        gen,
        loadMs,
        loadedVoice: loadedVoiceId,
        zhG2pLoaded,
      });
      return;
    }

    if (type === "speak") {
      if (isCancelled(gen)) {
        emit({ type: "done", gen, cancelled: true, loadMs, loadedVoice: loadedVoiceId, zhG2pLoaded });
        return;
      }
      activeCancelGen = gen;
      const rc = mod.ccall("w_speak", "number", ["string", "string", "number"], [
        text,
        targetLang,
        typeof seed === "number" ? seed : 42,
      ]);
      const cancelled = isCancelled(gen);
      activeCancelGen = 0;

      if (rc < 0 && !cancelled) {
        throw new AssetError("synth_error", engineError(mod));
      }
      emit({
        type: "done",
        gen,
        cancelled,
        loadMs,
        loadedVoice: loadedVoiceId,
        zhG2pLoaded,
      });
    }
  } catch (err) {
    activeCancelGen = 0;
    const code = err instanceof AssetError ? err.code : "synth_error";
    const message = err instanceof Error ? err.message : String(err);
    emit({ type: "error", gen, code, message });
  }
});
