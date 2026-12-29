import assert from "node:assert/strict";
import { mkdtempSync, rmSync, statSync } from "node:fs";
import { createConnection } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { DEFAULT_VENDOR_DIR, NeuTtsDaemon } from "../lib/daemon.mjs";
import {
  defaultModelDir,
  makeEnvelope,
  parseCommandLine,
  validateRate,
} from "../lib/protocol.mjs";
import {
  clampTtsSpeed,
  DEFAULT_VOICE_ID,
  findVoice,
  listVoices,
  readVerifiedAsset,
  TTS_MODEL_ASSETS,
  TTS_VOICES,
  VENDOR_ASSETS,
} from "../lib/voices.mjs";
import { durationMsFromS16Bytes, encodeWavS16le, float32ToS16leBuffer } from "../lib/wav.mjs";

test("envelope parser validates v1 contract and rejects malformed lines", () => {
  const ok = parseCommandLine(JSON.stringify({ v: 1, type: "set_rate", seq: 2, session_id: "s", payload: { rate: 1.25 } }));
  assert.equal(ok.ok, true);
  assert.equal(ok.command.type, "set_rate");
  assert.equal(ok.command.payload.rate, 1.25);

  const noVersion = parseCommandLine(JSON.stringify({ type: "ping" }));
  assert.equal(noVersion.ok, true);
  assert.deepEqual(noVersion.command.payload, {});

  assert.equal(parseCommandLine("{bad").ok, false);
  assert.equal(parseCommandLine(JSON.stringify({ v: 2, type: "ping" })).ok, false);
  assert.equal(parseCommandLine(JSON.stringify({ v: 1, type: "ping", payload: [] })).ok, false);
  assert.equal(parseCommandLine(JSON.stringify({ v: 1, payload: {} })).ok, false);
  assert.throws(() => makeEnvelope("tts.state", 1, "s", null), TypeError);
});

test("rate validation enforces 0.75..1.75 and clampTtsSpeed rounds to 0.05", () => {
  assert.equal(validateRate(0.75).ok, true);
  assert.equal(validateRate(1.75).ok, true);
  assert.equal(validateRate(0.74).ok, false);
  assert.equal(validateRate(1.76).ok, false);
  assert.equal(validateRate(Number.NaN).ok, false);
  assert.equal(validateRate("1.0").ok, false);

  assert.equal(clampTtsSpeed(0.5), 0.75);
  assert.equal(clampTtsSpeed(2.5), 1.75);
  assert.equal(clampTtsSpeed(1.13), 1.15);
  assert.equal(clampTtsSpeed(undefined), 1.0);
});

test("WAV encoder emits valid 24 kHz mono s16le header and clamps samples", () => {
  const f32 = new Float32Array([-2.0, -0.5, 0, 0.5, 2.0, Number.NaN]);
  const pcm = float32ToS16leBuffer(f32);
  assert.equal(pcm.byteLength, 12);
  assert.equal(pcm.readInt16LE(0), -32768);
  assert.equal(pcm.readInt16LE(2), -16384);
  assert.equal(pcm.readInt16LE(4), 0);
  assert.equal(pcm.readInt16LE(6), 16384);
  assert.equal(pcm.readInt16LE(8), 32767);
  assert.equal(pcm.readInt16LE(10), 0);

  const wav = encodeWavS16le([pcm], 24000, 1);
  assert.equal(wav.toString("ascii", 0, 4), "RIFF");
  assert.equal(wav.readUInt32LE(4), 36 + 12);
  assert.equal(wav.toString("ascii", 8, 12), "WAVE");
  assert.equal(wav.readUInt16LE(20), 1);
  assert.equal(wav.readUInt16LE(22), 1);
  assert.equal(wav.readUInt32LE(24), 24000);
  assert.equal(wav.readUInt32LE(28), 48000);
  assert.equal(wav.readUInt16LE(34), 16);
  assert.equal(wav.readUInt32LE(40), 12);
  assert.equal(durationMsFromS16Bytes(48000, 24000, 1), 1000);
});

test("voice catalog and pinned vendor/model SHA-256 hashes match local files", () => {
  assert.equal(TTS_VOICES.length, 20);
  assert.equal(DEFAULT_VOICE_ID, "amelia");
  assert.deepEqual(
    listVoices({ includeAttributed: false }).map((v) => v.id),
    ["amelia", "oscar"],
  );
  assert.equal(listVoices({ language: "zh-CN" }).length, 3);
  assert.equal(findVoice("missing"), null);

  for (const asset of Object.values(VENDOR_ASSETS)) {
    assert.ok(readVerifiedAsset(DEFAULT_VENDOR_DIR, asset, "binary_missing").byteLength === asset.bytes);
  }
  const modelDir = defaultModelDir();
  assert.equal(readVerifiedAsset(modelDir, TTS_MODEL_ASSETS.backbone, "model_missing").byteLength, TTS_MODEL_ASSETS.backbone.bytes);
  assert.equal(readVerifiedAsset(modelDir, TTS_MODEL_ASSETS.decoder, "model_missing").byteLength, TTS_MODEL_ASSETS.decoder.bytes);
  assert.equal(readVerifiedAsset(modelDir, findVoice("amelia").asset, "voice_missing").byteLength, 88_376);
  assert.equal(readVerifiedAsset(modelDir, findVoice("oscar").asset, "voice_missing").byteLength, 92_468);
});

function connectJsonClient(socketPath) {
  const sock = createConnection(socketPath);
  const events = [];
  const waiters = [];
  let buf = "";
  sock.setEncoding("utf8");
  sock.on("data", (chunk) => {
    buf += chunk;
    let idx;
    while ((idx = buf.indexOf("\n")) !== -1) {
      const line = buf.slice(0, idx);
      buf = buf.slice(idx + 1);
      if (!line.trim()) continue;
      const ev = JSON.parse(line);
      events.push(ev);
      for (let i = waiters.length - 1; i >= 0; i -= 1) {
        if (waiters[i].pred(ev)) {
          const [w] = waiters.splice(i, 1);
          w.resolve(ev);
        }
      }
    }
  });
  return {
    sock,
    events,
    send(type, payload = {}) {
      sock.write(JSON.stringify({ v: 1, type, seq: 1, session_id: "", ts_ms: Date.now(), payload }) + "\n");
    },
    waitFor(pred, timeoutMs = 15_000) {
      const hit = events.find(pred);
      if (hit) return Promise.resolve(hit);
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          const i = waiters.indexOf(entry);
          if (i >= 0) waiters.splice(i, 1);
          reject(new Error(`timeout waiting for event (${timeoutMs} ms); seen: ${events.map((e) => e.type).join(",")}`));
        }, timeoutMs);
        const entry = {
          pred,
          resolve(ev) {
            clearTimeout(timer);
            resolve(ev);
          },
        };
        waiters.push(entry);
      });
    },
    close() {
      sock.destroy();
    },
  };
}

test("daemon socket permissions, state controls, markdown-only speak, missing zh_g2p error, and mid-stream stop/unload", async () => {
  const dir = mkdtempSync(join(tmpdir(), "noca-neutts-test-"));
  const sockDir = join(dir, "run");
  const sockPath = join(sockDir, "tts.sock");
  let exitedCode = null;

  const origWrite = process.stdout.write.bind(process.stdout);
  const stdoutLines = [];
  process.stdout.write = (chunk) => {
    stdoutLines.push(String(chunk));
    return true;
  };

  const daemon = new NeuTtsDaemon({
    socketPath: sockPath,
    modelDir: defaultModelDir(),
    idleUnloadMs: 60_000,
    onExit: (code) => {
      exitedCode = code;
    },
  });

  try {
    await daemon.start();
    assert.equal(statSync(sockDir).mode & 0o777, 0o700);
    assert.equal(statSync(sockPath).mode & 0o777, 0o600);
    const stdoutReady = JSON.parse(stdoutLines[0]);
    assert.equal(stdoutReady.type, "tts.ready");
    assert.equal(stdoutReady.v, 1);
    assert.equal(stdoutReady.payload.worker_loaded, false);

    const client = connectJsonClient(sockPath);
    try {
      const ready = await client.waitFor((e) => e.type === "tts.ready");
      assert.equal(ready.payload.sample_rate, 24000);
      assert.equal(ready.payload.vendor_ok, true);
      assert.equal(ready.payload.model_ok, true);

      client.send("ping");
      const pong = await client.waitFor((e) => e.type === "tts.pong");
      assert.equal(pong.payload.ok, true);
      assert.equal(pong.payload.voice, "amelia");

      client.send("set_rate", { rate: 2.0 });
      const badRate = await client.waitFor((e) => e.type === "tts.error" && e.payload.code === "bad_rate");
      assert.ok(badRate.payload.message.includes("0.75"));

      client.send("set_rate", { rate: 1.23 });
      const rateState = await client.waitFor((e) => e.type === "tts.state" && e.payload.rate === 1.25);
      assert.equal(rateState.payload.rate, 1.25);

      client.send("set_voice", { voice: "oscar" });
      await client.waitFor((e) => e.type === "tts.state" && e.payload.voice === "oscar");

      client.send("set_voice", { voice: "wei" });
      await client.waitFor((e) => e.type === "tts.error" && (e.payload.code === "voice_missing" || e.payload.code === "zh_g2p_missing"));

      client.send("mute");
      await client.waitFor((e) => e.type === "tts.state" && e.payload.muted === true);
      client.send("speak", { utterance_id: "u_muted", text: "Should not speak" });
      await client.waitFor((e) => e.type === "tts.error" && e.payload.code === "muted" && e.payload.utterance_id === "u_muted");
      client.send("unmute");
      await client.waitFor((e) => e.type === "tts.state" && e.payload.muted === false);

      client.send("speak", { utterance_id: "u_empty", text: "```sh\necho hi\n```" });
      const emptyDone = await client.waitFor((e) => e.type === "tts.done" && e.payload.utterance_id === "u_empty");
      assert.equal(emptyDone.payload.chunks, 0);

      client.send("speak", {
        utterance_id: "u_stop",
        text: "First sentence explains how to open the spreadsheet window cleanly. Second sentence explains how to select the header row and apply bold formatting before exporting the final document as a PDF file.",
        voice: "amelia",
        stream: true,
      });
      await client.waitFor((e) => e.type === "tts.chunk" && e.payload.utterance_id === "u_stop");
      client.send("stop", { reason: "barge_in" });
      const stopped = await client.waitFor((e) => e.type === "tts.stopped" && e.payload.utterance_id === "u_stop");
      assert.equal(stopped.payload.reason, "barge_in");
      await new Promise((r) => setTimeout(r, 250));
      assert.equal(
        client.events.some((e) => e.type === "tts.done" && e.payload.utterance_id === "u_stop"),
        false,
      );

      client.send("unload");
      const unloaded = await client.waitFor((e) => e.type === "tts.state" && e.payload.state === "unloaded");
      assert.equal(unloaded.payload.worker_loaded, false);

      client.send("quit");
      await client.waitFor((e) => e.type === "tts.state" && e.payload.stopping === true);
    } finally {
      client.close();
    }
    await new Promise((r) => setTimeout(r, 100));
    assert.equal(exitedCode, 0);
  } finally {
    process.stdout.write = origWrite;
    await daemon.shutdown("test_cleanup");
    rmSync(dir, { recursive: true, force: true });
  }
});

test("CLI executable spawns daemon cleanly and answers ping + quit", async () => {
  const { spawn } = await import("node:child_process");
  const { fileURLToPath } = await import("node:url");
  const binPath = fileURLToPath(new URL("../bin/noca-neutts.mjs", import.meta.url));
  const dir = mkdtempSync(join(tmpdir(), "noca-neutts-cli-"));
  const sockPath = join(dir, "tts.sock");
  const proc = spawn(binPath, ["--daemon", "--socket", sockPath], {
    stdio: ["ignore", "pipe", "pipe"],
  });
  let client;
  try {
    let out = "";
    const ready = await new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error(`stdout ready timeout; out=${out}`)), 5000);
      proc.stdout.on("data", (d) => {
        out += d.toString();
        const nl = out.indexOf("\n");
        if (nl !== -1) {
          clearTimeout(t);
          resolve(JSON.parse(out.slice(0, nl)));
        }
      });
      proc.once("exit", (code) => {
        clearTimeout(t);
        reject(new Error(`daemon exited early (${code}); out=${out}`));
      });
    });
    assert.equal(ready.type, "tts.ready");
    assert.equal(ready.payload.socket, sockPath);
    client = connectJsonClient(sockPath);
    await client.waitFor((e) => e.type === "tts.ready");
    client.send("ping");
    const pong = await client.waitFor((e) => e.type === "tts.pong");
    assert.equal(pong.payload.ok, true);
    client.send("quit");
    const code = await new Promise((resolve) => proc.once("exit", resolve));
    assert.equal(code, 0);
  } finally {
    client?.close();
    if (proc.exitCode === null) proc.kill("SIGTERM");
    rmSync(dir, { recursive: true, force: true });
  }
});
