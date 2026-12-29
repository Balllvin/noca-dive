import { existsSync, chmodSync, mkdirSync, unlinkSync } from "node:fs";
import { createServer } from "node:net";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { Worker } from "node:worker_threads";
import {
  DEFAULT_CHANNELS,
  DEFAULT_IDLE_UNLOAD_MS,
  DEFAULT_PCM_FORMAT,
  DEFAULT_RATE,
  DEFAULT_SAMPLE_RATE,
  MAX_LINE_BYTES,
  makeEnvelope,
  parseCommandLine,
  rssMb,
  serializeEnvelope,
  validateRate,
} from "./protocol.mjs";
import { splitSpeechChunks, spokenText } from "./text.mjs";
import {
  clampTtsSpeed,
  DEFAULT_VOICE_ID,
  findVoice,
  inspectLocalAssets,
  TTS_MODEL_ASSETS,
  TTS_MODEL_BASE_URL,
} from "./voices.mjs";
import { durationMsFromS16Bytes } from "./wav.mjs";

const WORKER_SCRIPT = fileURLToPath(new URL("./synth-worker.mjs", import.meta.url));
export const DEFAULT_VENDOR_DIR = fileURLToPath(new URL("../vendor", import.meta.url));

function ensureParentDir(socketPath) {
  const dir = dirname(socketPath);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(dir, 0o700);
}

function removeIfExists(path) {
  try {
    unlinkSync(path);
  } catch (err) {
    if (err?.code !== "ENOENT") throw err;
  }
}

function round2(n) {
  return Math.round(n * 100) / 100;
}

function round4(n) {
  return Math.round(n * 10_000) / 10_000;
}

export class NeuTtsDaemon {
  constructor(opts = {}) {
    this.socketPath = opts.socketPath;
    this.modelDir = opts.modelDir;
    this.vendorDir = opts.vendorDir ?? DEFAULT_VENDOR_DIR;
    this.voice = opts.voice ?? DEFAULT_VOICE_ID;
    this.rate = clampTtsSpeed(opts.rate ?? DEFAULT_RATE);
    this.idleUnloadMs = opts.idleUnloadMs ?? DEFAULT_IDLE_UNLOAD_MS;
    this.preloadOnStart = Boolean(opts.preload);
    this.sessionId = `tts_${Date.now()}`;
    this.startedAt = Date.now();
    this.seq = 0;

    this.muted = false;
    this.state = "idle";
    this.worker = null;
    this.workerBusy = false;
    this.workerLoaded = false;
    this.loadedVoice = null;
    this.zhG2pLoaded = false;
    this.shuttingDown = false;
    this.idleTimer = null;

    this.cancelSab = new SharedArrayBuffer(4);
    this.cancelWord = new Int32Array(this.cancelSab);
    this.cancelGen = 1;
    Atomics.store(this.cancelWord, 0, this.cancelGen);

    this.utteranceSeq = 0;
    this.activeJob = null;
    this.activeWorkerGen = 0;
    this.activeWorkerJob = null;
    this.queue = [];

    this.server = null;
    this.clients = new Set();
    this.onExit = opts.onExit ?? ((code) => process.exit(code));
  }

  nextEnv(type, payload) {
    this.seq += 1;
    return makeEnvelope(type, this.seq, this.sessionId, payload);
  }

  broadcast(type, payload) {
    const line = serializeEnvelope(this.nextEnv(type, payload));
    for (const sock of this.clients) {
      if (!sock.destroyed) sock.write(line);
    }
    return line;
  }

  reply(sock, type, payload) {
    const line = serializeEnvelope(this.nextEnv(type, payload));
    if (sock && !sock.destroyed) sock.write(line);
    return line;
  }

  statePayload(extra = {}) {
    return {
      state: this.state,
      worker_loaded: this.workerLoaded,
      loaded_voice: this.loadedVoice,
      voice: this.voice,
      rate: this.rate,
      muted: this.muted,
      active_utterance_id: this.activeJob ? this.activeJob.utteranceId : null,
      queue_depth: this.queue.length,
      idle_unload_ms: this.idleUnloadMs,
      zh_g2p_loaded: this.zhG2pLoaded,
      rss_mb: rssMb(),
      ...extra,
    };
  }

  readyPayload() {
    const assets = inspectLocalAssets(this.vendorDir, this.modelDir);
    return {
      engine: "neutts-mini-1",
      version: "2.0",
      model_dir: this.modelDir,
      voice: this.voice,
      voices: assets.voices,
      rate: this.rate,
      muted: this.muted,
      sample_rate: DEFAULT_SAMPLE_RATE,
      channels: DEFAULT_CHANNELS,
      format: DEFAULT_PCM_FORMAT,
      worker_loaded: this.workerLoaded,
      vendor_ok: assets.vendorOk,
      model_ok: assets.modelOk,
      zh_g2p_installed: assets.zhG2pInstalled,
      idle_unload_ms: this.idleUnloadMs,
      rss_mb: rssMb(),
      pid: process.pid,
      socket: this.socketPath,
    };
  }

  emitState(extra = {}) {
    return this.broadcast("tts.state", this.statePayload(extra));
  }

  clearIdleTimer() {
    if (this.idleTimer !== null) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
  }

  scheduleIdleTimer() {
    this.clearIdleTimer();
    if (!this.worker || this.activeJob || this.queue.length > 0 || this.idleUnloadMs <= 0) {
      return;
    }
    this.idleTimer = setTimeout(() => {
      this.idleTimer = null;
      if (!this.activeJob && this.queue.length === 0 && this.worker) {
        void this.unloadWorker("idle");
      }
    }, this.idleUnloadMs);
    this.idleTimer.unref?.();
  }

  spawnWorker() {
    if (this.worker) return this.worker;
    const worker = new Worker(WORKER_SCRIPT, {
      workerData: {
        vendorDir: this.vendorDir,
        modelDir: this.modelDir,
        cancelSab: this.cancelSab,
      },
    });
    worker.on("message", (msg) => {
      if (this.worker === worker) this.onWorkerMessage(msg);
    });
    worker.on("error", (err) => {
      if (this.worker !== worker) return;
      this.worker = null;
      this.workerBusy = false;
      this.workerLoaded = false;
      this.loadedVoice = null;
      this.zhG2pLoaded = false;
      this.state = "error";
      const job = this.activeJob;
      this.activeJob = null;
      this.activeWorkerJob = null;
      this.broadcast("tts.error", {
        code: "synth_error",
        message: err.message || "TTS worker crashed",
        ...(job ? { utterance_id: job.utteranceId } : {}),
      });
      this.emitState();
    });
    worker.on("exit", () => {
      if (this.worker === worker) {
        this.worker = null;
        this.workerBusy = false;
        this.workerLoaded = false;
        this.loadedVoice = null;
        this.zhG2pLoaded = false;
      }
    });
    this.worker = worker;
    return worker;
  }

  async unloadWorker(reason = "unload") {
    this.clearIdleTimer();
    if (this.activeJob || this.queue.length > 0) {
      this.stopAll(reason);
    }
    const existing = this.worker;
    this.worker = null;
    this.workerBusy = false;
    this.activeWorkerJob = null;
    this.activeWorkerGen = 0;
    if (existing) {
      await existing.terminate();
    }
    this.workerLoaded = false;
    this.loadedVoice = null;
    this.zhG2pLoaded = false;
    if (!this.shuttingDown) {
      this.state = "unloaded";
      this.emitState({ unload_reason: reason });
    }
  }

  stopAll(reason = "stop") {
    this.cancelGen += 1;
    Atomics.store(this.cancelWord, 0, this.cancelGen);

    const droppedUtterances = this.queue.length;
    this.queue = [];

    const active = this.activeJob;
    this.activeJob = null;
    if (active) {
      const droppedChunks =
        (active.chunks.length - active.chunkIndex) +
        active.bufferedChunks.length +
        droppedUtterances;
      this.state = this.workerLoaded ? "ready" : "idle";
      this.broadcast("tts.stopped", {
        utterance_id: active.utteranceId,
        reason,
        dropped_chunks: Math.max(0, droppedChunks),
      });
      this.emitState();
      this.scheduleIdleTimer();
      return;
    }

    if (droppedUtterances > 0 || reason === "stop" || reason === "barge_in") {
      this.broadcast("tts.stopped", {
        utterance_id: null,
        reason,
        dropped_chunks: droppedUtterances,
      });
    }
    if (!this.shuttingDown) {
      this.scheduleIdleTimer();
    }
  }

  onWorkerMessage(msg) {
    const job = this.activeWorkerJob;
    if (msg.gen !== this.activeWorkerGen) {
      return;
    }

    if (msg.type === "ready") {
      this.workerBusy = false;
      this.activeWorkerJob = null;
      this.workerLoaded = true;
      this.loadedVoice = msg.loadedVoice;
      this.zhG2pLoaded = Boolean(msg.zhG2pLoaded);
      this.state = "ready";
      this.emitState({ load_ms: msg.loadMs });
      this.drainQueue();
      return;
    }

    if (msg.type === "chunk") {
      if (!job || this.activeJob !== job) {
        return;
      }
      const pcmBuf = Buffer.from(msg.pcm);
      if (job.synthStartMs === null) {
        job.synthStartMs = job.dispatchStartMs;
      }
      if (job.firstChunkMs === null) {
        job.firstChunkMs = performance.now();
      }
      job.audioBytes += pcmBuf.byteLength;
      if (job.stream) {
        const durMs = durationMsFromS16Bytes(pcmBuf.byteLength);
        this.broadcast("tts.chunk", {
          utterance_id: job.utteranceId,
          chunk_index: job.emittedChunks,
          sample_rate: DEFAULT_SAMPLE_RATE,
          channels: DEFAULT_CHANNELS,
          format: DEFAULT_PCM_FORMAT,
          pcm_b64: pcmBuf.toString("base64"),
          text: job.chunks[job.chunkIndex],
          duration_ms: durMs,
          voice: job.voice,
          rate: job.rate,
        });
        job.emittedChunks += 1;
      } else {
        job.bufferedChunks.push({
          pcmBuf,
          text: job.chunks[job.chunkIndex],
        });
      }
      return;
    }

    if (msg.type === "done") {
      this.workerBusy = false;
      this.activeWorkerJob = null;
      if (msg.loadedVoice) {
        this.workerLoaded = true;
        this.loadedVoice = msg.loadedVoice;
        this.zhG2pLoaded = Boolean(msg.zhG2pLoaded);
      }
      if (msg.loadMs > 0 && job) {
        job.totalLoadMs += msg.loadMs;
      }

      if (!job || this.activeJob !== job || msg.cancelled) {
        this.drainQueue();
        return;
      }

      const elapsedMs = performance.now() - job.dispatchStartMs;
      const pureSynthMs = Math.max(0, elapsedMs - msg.loadMs);
      job.totalSynthMs += pureSynthMs;
      job.chunkIndex += 1;

      if (job.chunkIndex < job.chunks.length) {
        this.dispatchChunk(job);
        return;
      }

      if (!job.stream) {
        for (const item of job.bufferedChunks) {
          this.broadcast("tts.chunk", {
            utterance_id: job.utteranceId,
            chunk_index: job.emittedChunks,
            sample_rate: DEFAULT_SAMPLE_RATE,
            channels: DEFAULT_CHANNELS,
            format: DEFAULT_PCM_FORMAT,
            pcm_b64: item.pcmBuf.toString("base64"),
            text: item.text,
            duration_ms: durationMsFromS16Bytes(item.pcmBuf.byteLength),
            voice: job.voice,
            rate: job.rate,
          });
          job.emittedChunks += 1;
        }
        job.bufferedChunks = [];
      }

      const audioMs = durationMsFromS16Bytes(job.audioBytes);
      const synthMs = round2(job.totalSynthMs);
      const rtf = audioMs > 0 ? round4(synthMs / audioMs) : 0;
      const ttfaMs =
        job.firstChunkMs !== null
          ? round2(job.firstChunkMs - job.utteranceStartMs)
          : synthMs;

      this.activeJob = null;
      this.state = "ready";
      this.broadcast("tts.done", {
        utterance_id: job.utteranceId,
        audio_ms: audioMs,
        synth_ms: synthMs,
        load_ms: round2(job.totalLoadMs),
        ttfa_ms: ttfaMs,
        rtf,
        chunks: job.emittedChunks,
        voice: job.voice,
        rate: job.rate,
      });
      this.emitState();
      this.drainQueue();
      return;
    }

    if (msg.type === "error") {
      this.workerBusy = false;
      this.activeWorkerJob = null;
      const active = this.activeJob;
      if (active === job) this.activeJob = null;
      this.state = "error";
      this.broadcast("tts.error", {
        code: msg.code || "synth_error",
        message: msg.message || "TTS error",
        ...(job ? { utterance_id: job.utteranceId } : {}),
      });
      this.emitState();
      this.drainQueue();
    }
  }

  dispatchChunk(job) {
    this.clearIdleTimer();
    const worker = this.spawnWorker();
    const gen = ++this.cancelGen;
    Atomics.store(this.cancelWord, 0, gen);
    this.activeWorkerGen = gen;
    this.activeWorkerJob = job;
    this.workerBusy = true;
    job.dispatchStartMs = performance.now();
    this.state = this.workerLoaded ? "speaking" : "loading";
    worker.postMessage({
      type: "speak",
      gen,
      voiceId: job.voice,
      lang: job.lang,
      text: job.chunks[job.chunkIndex],
      seed: job.seed,
    });
  }

  dispatchPreload(voiceId) {
    if (this.workerBusy || this.activeJob) return;
    const voice = findVoice(voiceId);
    if (!voice) return;
    this.clearIdleTimer();
    const worker = this.spawnWorker();
    const gen = ++this.cancelGen;
    Atomics.store(this.cancelWord, 0, gen);
    this.activeWorkerGen = gen;
    this.activeWorkerJob = null;
    this.workerBusy = true;
    this.state = "loading";
    this.emitState();
    worker.postMessage({
      type: "preload",
      gen,
      voiceId: voice.id,
      lang: voice.language,
    });
  }

  drainQueue() {
    if (this.shuttingDown || this.workerBusy || this.activeJob) return;
    const next = this.queue.shift();
    if (!next) {
      this.scheduleIdleTimer();
      return;
    }
    this.activeJob = next;
    next.utteranceStartMs = performance.now();
    this.state = this.workerLoaded ? "speaking" : "loading";
    this.emitState();
    this.dispatchChunk(next);
  }

  validateVoiceInstalled(voiceId, sock, utteranceId) {
    const voice = findVoice(voiceId);
    if (!voice) {
      this.reply(sock, "tts.error", {
        code: "bad_voice",
        message: `unknown voice id: ${JSON.stringify(voiceId)}`,
        ...(utteranceId ? { utterance_id: utteranceId } : {}),
      });
      return null;
    }
    const voicePath = join(this.modelDir, voice.asset.file);
    if (!existsSync(voicePath)) {
      this.reply(sock, "tts.error", {
        code: "voice_missing",
        message: `voice file missing: ${voicePath} (${TTS_MODEL_BASE_URL}${voice.asset.file}, sha256 ${voice.asset.sha256})`,
        ...(utteranceId ? { utterance_id: utteranceId } : {}),
      });
      return null;
    }
    if (voice.language.startsWith("zh")) {
      const gz = join(this.modelDir, TTS_MODEL_ASSETS.zhG2p.file);
      const raw = join(this.modelDir, "zh_g2p.bin");
      if (!existsSync(gz) && !existsSync(raw)) {
        this.reply(sock, "tts.error", {
          code: "zh_g2p_missing",
          message: `Chinese voice '${voice.id}' requires ${TTS_MODEL_ASSETS.zhG2p.file} in ${this.modelDir} (${TTS_MODEL_BASE_URL}${TTS_MODEL_ASSETS.zhG2p.file})`,
          ...(utteranceId ? { utterance_id: utteranceId } : {}),
        });
        return null;
      }
    }
    return voice;
  }

  handleCommand(sock, cmd) {
    const p = cmd.payload;
    switch (cmd.type) {
      case "ping": {
        this.reply(sock, "tts.pong", {
          ok: true,
          worker_loaded: this.workerLoaded,
          voice: this.voice,
          loaded_voice: this.loadedVoice,
          rate: this.rate,
          muted: this.muted,
          speaking: Boolean(this.activeJob),
          queue_depth: this.queue.length,
          rss_mb: rssMb(),
          uptime_ms: Date.now() - this.startedAt,
        });
        return;
      }

      case "set_voice": {
        if (typeof p.voice !== "string" || p.voice.trim().length === 0) {
          this.reply(sock, "tts.error", { code: "bad_voice", message: "set_voice requires non-empty string 'voice'" });
          return;
        }
        const voice = this.validateVoiceInstalled(p.voice, sock);
        if (!voice) return;
        this.voice = voice.id;
        this.emitState();
        return;
      }

      case "set_rate": {
        const checked = validateRate(p.rate);
        if (!checked.ok) {
          this.reply(sock, "tts.error", { code: "bad_rate", message: checked.message });
          return;
        }
        this.rate = clampTtsSpeed(checked.value);
        this.emitState();
        return;
      }

      case "mute": {
        this.muted = true;
        if (this.activeJob || this.queue.length > 0) {
          this.stopAll("mute");
        } else {
          this.emitState();
        }
        return;
      }

      case "unmute": {
        this.muted = false;
        this.emitState();
        return;
      }

      case "stop": {
        const reason = typeof p.reason === "string" && p.reason.length > 0 ? p.reason : "stop";
        this.stopAll(reason);
        return;
      }

      case "preload": {
        const voiceId = typeof p.voice === "string" ? p.voice : this.voice;
        const voice = this.validateVoiceInstalled(voiceId, sock);
        if (!voice) return;
        this.voice = voice.id;
        this.dispatchPreload(voice.id);
        return;
      }

      case "unload": {
        void this.unloadWorker("unload");
        return;
      }

      case "speak": {
        const utteranceId =
          typeof p.utterance_id === "string" && p.utterance_id.length > 0
            ? p.utterance_id
            : `utt_${++this.utteranceSeq}`;
        if (this.muted) {
          this.reply(sock, "tts.error", {
            code: "muted",
            message: "TTS is muted",
            utterance_id: utteranceId,
          });
          return;
        }
        if (typeof p.text !== "string") {
          this.reply(sock, "tts.error", {
            code: "bad_command",
            message: "speak requires string field 'text'",
            utterance_id: utteranceId,
          });
          return;
        }

        const voiceId = typeof p.voice === "string" && p.voice.trim().length > 0 ? p.voice : this.voice;
        const voice = this.validateVoiceInstalled(voiceId, sock, utteranceId);
        if (!voice) return;

        let rate = this.rate;
        if (p.rate !== undefined) {
          const checked = validateRate(p.rate);
          if (!checked.ok) {
            this.reply(sock, "tts.error", {
              code: "bad_rate",
              message: checked.message,
              utterance_id: utteranceId,
            });
            return;
          }
          rate = clampTtsSpeed(checked.value);
        }

        const stream = p.stream === undefined ? true : Boolean(p.stream);
        const interrupt = Boolean(p.interrupt);
        const seed = typeof p.seed === "number" && Number.isFinite(p.seed) ? Math.trunc(p.seed) : 42;
        const lang = typeof p.lang === "string" && p.lang.trim().length > 0 ? p.lang.trim() : voice.language;

        const cleaned = spokenText(p.text);
        const chunks = splitSpeechChunks(cleaned, lang);
        if (chunks.length === 0) {
          this.broadcast("tts.done", {
            utterance_id: utteranceId,
            audio_ms: 0,
            synth_ms: 0,
            load_ms: 0,
            ttfa_ms: 0,
            rtf: 0,
            chunks: 0,
            voice: voice.id,
            rate,
          });
          return;
        }

        if (interrupt && (this.activeJob || this.queue.length > 0)) {
          this.stopAll("barge_in");
        }

        this.queue.push({
          utteranceId,
          voice: voice.id,
          lang,
          rate,
          stream,
          seed,
          chunks,
          chunkIndex: 0,
          emittedChunks: 0,
          bufferedChunks: [],
          audioBytes: 0,
          totalLoadMs: 0,
          totalSynthMs: 0,
          utteranceStartMs: 0,
          dispatchStartMs: 0,
          synthStartMs: null,
          firstChunkMs: null,
        });
        this.drainQueue();
        return;
      }

      case "quit": {
        void this.shutdown("quit");
        return;
      }

      default: {
        this.reply(sock, "tts.error", {
          code: "bad_command",
          message: `unknown command: ${cmd.type}`,
        });
      }
    }
  }

  attachClient(sock) {
    this.clients.add(sock);
    let buf = Buffer.alloc(0);

    this.reply(sock, "tts.ready", this.readyPayload());

    sock.on("data", (chunk) => {
      buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);
      while (true) {
        const nl = buf.indexOf(0x0a);
        if (nl === -1) {
          if (buf.length > MAX_LINE_BYTES) {
            this.reply(sock, "tts.error", {
              code: "bad_command",
              message: `line exceeds max ${MAX_LINE_BYTES} bytes`,
            });
            buf = Buffer.alloc(0);
          }
          break;
        }
        const lineBuf = buf.subarray(0, nl);
        buf = buf.subarray(nl + 1);
        if (lineBuf.length > MAX_LINE_BYTES) {
          this.reply(sock, "tts.error", {
            code: "bad_command",
            message: `line exceeds max ${MAX_LINE_BYTES} bytes`,
          });
          continue;
        }
        const line = lineBuf.toString("utf8");
        if (!line.trim()) continue;
        const parsed = parseCommandLine(line);
        if (!parsed.ok) {
          this.reply(sock, "tts.error", {
            code: parsed.code,
            message: parsed.message,
          });
          continue;
        }
        this.handleCommand(sock, parsed.command);
      }
    });

    sock.on("close", () => {
      this.clients.delete(sock);
    });
    sock.on("error", () => {
      this.clients.delete(sock);
    });
  }

  async start() {
    ensureParentDir(this.socketPath);
    removeIfExists(this.socketPath);

    await new Promise((resolve, reject) => {
      const server = createServer((sock) => this.attachClient(sock));
      server.once("error", reject);
      server.listen(this.socketPath, () => {
        chmodSync(this.socketPath, 0o600);
        this.server = server;
        resolve();
      });
    });

    const readyLine = serializeEnvelope(this.nextEnv("tts.ready", this.readyPayload()));
    process.stdout.write(readyLine);

    if (this.preloadOnStart) {
      this.dispatchPreload(this.voice);
    }
  }

  async shutdown(reason = "quit") {
    if (this.shuttingDown) return;
    this.shuttingDown = true;
    this.clearIdleTimer();
    if (this.activeJob || this.queue.length > 0) {
      this.stopAll(reason);
    }
    this.emitState({ stopping: true, reason });
    const existing = this.worker;
    this.worker = null;
    if (existing) {
      await existing.terminate();
    }
    for (const sock of this.clients) {
      sock.end();
    }
    this.clients.clear();
    if (this.server) {
      await new Promise((resolve) => this.server.close(() => resolve()));
      this.server = null;
    }
    removeIfExists(this.socketPath);
    this.onExit(0);
  }
}
