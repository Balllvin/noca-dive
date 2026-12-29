#!/usr/bin/env node
import { writeFileSync } from "node:fs";
import { Worker } from "node:worker_threads";
import { fileURLToPath } from "node:url";
import { DEFAULT_VENDOR_DIR, NeuTtsDaemon } from "../lib/daemon.mjs";
import {
  DEFAULT_IDLE_UNLOAD_MS,
  DEFAULT_RATE,
  defaultModelDir,
  defaultSocketPath,
  makeEnvelope,
  rssMb,
  serializeEnvelope,
  validateRate,
} from "../lib/protocol.mjs";
import { splitSpeechChunks, spokenText } from "../lib/text.mjs";
import { clampTtsSpeed, DEFAULT_VOICE_ID, findVoice, listVoices } from "../lib/voices.mjs";
import { durationMsFromS16Bytes, encodeWavS16le } from "../lib/wav.mjs";

const WORKER_SCRIPT = fileURLToPath(new URL("../lib/synth-worker.mjs", import.meta.url));

function parseArgs(argv) {
  const opts = {
    daemon: false,
    preload: false,
    listVoices: false,
    socket: defaultSocketPath(),
    modelDir: defaultModelDir(),
    vendorDir: DEFAULT_VENDOR_DIR,
    voice: DEFAULT_VOICE_ID,
    rate: DEFAULT_RATE,
    idleUnloadMs: DEFAULT_IDLE_UNLOAD_MS,
    text: null,
    out: null,
    seed: 42,
    lang: null,
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`missing value for ${arg}`);
      return argv[++i];
    };
    switch (arg) {
      case "--daemon": opts.daemon = true; break;
      case "--preload": opts.preload = true; break;
      case "--list-voices": opts.listVoices = true; break;
      case "--socket": opts.socket = next(); break;
      case "--model-dir": opts.modelDir = next(); break;
      case "--vendor-dir": opts.vendorDir = next(); break;
      case "--voice": opts.voice = next(); break;
      case "--lang": opts.lang = next(); break;
      case "--text": opts.text = next(); break;
      case "--out": opts.out = next(); break;
      case "--rate": {
        const val = Number(next());
        const checked = validateRate(val);
        if (!checked.ok) throw new Error(checked.message);
        opts.rate = clampTtsSpeed(checked.value);
        break;
      }
      case "--idle-unload-ms": {
        const val = Number(next());
        if (!Number.isFinite(val) || val < 0) throw new Error(`invalid --idle-unload-ms: ${val}`);
        opts.idleUnloadMs = Math.trunc(val);
        break;
      }
      case "--seed": {
        const val = Number(next());
        if (!Number.isFinite(val)) throw new Error(`invalid --seed: ${val}`);
        opts.seed = Math.trunc(val);
        break;
      }
      case "--help":
      case "-h":
        printUsage();
        process.exit(0);
      default:
        throw new Error(`unknown argument: ${arg}`);
    }
  }
  return opts;
}

function printUsage() {
  process.stdout.write(
    [
      "Usage:",
      "  noca-neutts --text \"Hello\" --voice amelia --out /tmp/out.wav [--rate 1.0]",
      "  noca-neutts --daemon [--socket <path>] [--model-dir <dir>] [--voice amelia] [--rate 1.0] [--idle-unload-ms 60000] [--preload]",
      "  noca-neutts --list-voices",
      "",
    ].join("\n"),
  );
}

function emitCliError(code, message) {
  process.stdout.write(serializeEnvelope(makeEnvelope("tts.error", 1, "", { code, message })));
  process.exitCode = 1;
}

async function runCliSynth(opts) {
  if (typeof opts.text !== "string" || opts.text.trim().length === 0) {
    throw new Error("CLI mode requires --text \"...\" and --out <path.wav>");
  }
  if (!opts.out) {
    throw new Error("CLI mode requires --out <path.wav>");
  }
  const voice = findVoice(opts.voice);
  if (!voice) {
    emitCliError("bad_voice", `unknown voice id: ${JSON.stringify(opts.voice)}`);
    return;
  }

  const lang = opts.lang || voice.language;
  const cleaned = spokenText(opts.text);
  const chunks = splitSpeechChunks(cleaned, lang);
  if (chunks.length === 0) {
    throw new Error("no speakable text left after markdown stripping");
  }

  const cancelSab = new SharedArrayBuffer(4);
  const cancelWord = new Int32Array(cancelSab);
  Atomics.store(cancelWord, 0, 1);

  const worker = new Worker(WORKER_SCRIPT, {
    workerData: {
      vendorDir: opts.vendorDir,
      modelDir: opts.modelDir,
      cancelSab,
    },
  });

  const pcmChunks = [];
  let loadMs = 0;
  let synthMs = 0;
  let firstChunkMs = null;
  let synthStartMs = 0;

  try {
    for (let i = 0; i < chunks.length; i += 1) {
      const gen = i + 1;
      Atomics.store(cancelWord, 0, gen);
      const t0 = performance.now();
      if (i === 0) synthStartMs = t0;

      const msg = await new Promise((resolve, reject) => {
        const cleanup = () => {
          worker.off("message", onMsg);
          worker.off("error", onErr);
        };
        const onErr = (err) => {
          cleanup();
          reject(err);
        };
        const onMsg = (m) => {
          if (m.type === "chunk" && m.gen === gen) {
            if (firstChunkMs === null) firstChunkMs = performance.now();
            pcmChunks.push(Buffer.from(m.pcm));
            return;
          }
          if (m.type === "done" && m.gen === gen) {
            cleanup();
            resolve(m);
            return;
          }
          if (m.type === "error" && m.gen === gen) {
            cleanup();
            const err = new Error(m.message);
            err.code = m.code;
            reject(err);
          }
        };
        worker.on("message", onMsg);
        worker.once("error", onErr);
        worker.postMessage({
          type: "speak",
          gen,
          voiceId: voice.id,
          lang,
          text: chunks[i],
          seed: opts.seed,
        });
      });

      const elapsed = performance.now() - t0;
      loadMs += msg.loadMs || 0;
      synthMs += Math.max(0, elapsed - (msg.loadMs || 0));
    }

    const wav = encodeWavS16le(pcmChunks);
    writeFileSync(opts.out, wav);
    const audioBytes = wav.byteLength - 44;
    const audioMs = durationMsFromS16Bytes(audioBytes);
    const rtf = audioMs > 0 ? Math.round((synthMs / audioMs) * 10_000) / 10_000 : 0;
    const ttfaMs = firstChunkMs !== null ? Math.round((firstChunkMs - synthStartMs) * 100) / 100 : 0;

    process.stdout.write(
      JSON.stringify({
        ok: true,
        out: opts.out,
        voice: voice.id,
        rate: opts.rate,
        sample_rate: 24000,
        channels: 1,
        format: "s16le",
        chunks: chunks.length,
        bytes: wav.byteLength,
        audio_ms: audioMs,
        load_ms: Math.round(loadMs * 100) / 100,
        synth_ms: Math.round(synthMs * 100) / 100,
        ttfa_ms: ttfaMs,
        rtf,
        rss_mb_loaded: rssMb(),
        note: "rate is metadata for pitch-preserving client playback (NeuTTS w_speak has no native rate param)",
      }) + "\n",
    );
  } finally {
    await worker.terminate();
  }
}

async function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (err) {
    emitCliError("bad_command", err.message);
    return;
  }

  if (opts.listVoices) {
    process.stdout.write(JSON.stringify(listVoices(), null, 2) + "\n");
    return;
  }

  if (opts.daemon) {
    const daemon = new NeuTtsDaemon({
      ...opts,
      socketPath: opts.socket,
    });
    const onSignal = () => {
      void daemon.shutdown("signal");
    };
    process.once("SIGINT", onSignal);
    process.once("SIGTERM", onSignal);
    try {
      await daemon.start();
    } catch (err) {
      emitCliError("load_error", err.message);
    }
    return;
  }

  try {
    await runCliSynth(opts);
  } catch (err) {
    emitCliError(err.code || "synth_error", err.message);
  }
}

void main();
