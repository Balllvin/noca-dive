import { homedir } from "node:os";
import { join } from "node:path";

export const PROTOCOL_VERSION = 1;
export const DEFAULT_SAMPLE_RATE = 24000;
export const DEFAULT_CHANNELS = 1;
export const DEFAULT_PCM_FORMAT = "s16le";
export const MIN_RATE = 0.75;
export const MAX_RATE = 1.75;
export const DEFAULT_RATE = 1.0;
export const DEFAULT_IDLE_UNLOAD_MS = 60_000;
export const MAX_LINE_BYTES = 16 * 1024 * 1024;

export function defaultSocketPath() {
  const env = process.env.NOCA_DIVE_TTS_SOCKET;
  if (env && env.trim().length > 0) return env.trim();
  return join(homedir(), ".local", "state", "noca-dive", "run", "tts.sock");
}

export function defaultModelDir() {
  const env = process.env.NOCA_DIVE_TTS_MODEL_DIR;
  if (env && env.trim().length > 0) return env.trim();
  return join(homedir(), "models", "neutts-mini-1");
}

export function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function makeEnvelope(type, seq, sessionId, payload, tsMs = Date.now()) {
  if (!isPlainObject(payload)) {
    throw new TypeError(`envelope payload for ${type} must be a plain object`);
  }
  return {
    v: PROTOCOL_VERSION,
    type,
    seq,
    session_id: sessionId,
    ts_ms: tsMs,
    payload,
  };
}

export function serializeEnvelope(envelope) {
  return `${JSON.stringify(envelope)}\n`;
}

export function parseCommandLine(rawLine) {
  const trimmed = rawLine.trim();
  if (!trimmed) return { ok: false, code: "bad_command", message: "empty line" };

  let obj;
  try {
    obj = JSON.parse(trimmed);
  } catch (err) {
    return { ok: false, code: "bad_command", message: `invalid JSON: ${err.message}` };
  }

  if (!isPlainObject(obj)) {
    return { ok: false, code: "bad_command", message: "command envelope must be a JSON object" };
  }
  if (obj.v !== undefined && obj.v !== PROTOCOL_VERSION) {
    return {
      ok: false,
      code: "bad_command",
      message: `unsupported protocol version: ${JSON.stringify(obj.v)} (expected ${PROTOCOL_VERSION})`,
    };
  }
  if (typeof obj.type !== "string" || obj.type.length === 0) {
    return { ok: false, code: "bad_command", message: "command envelope missing string field 'type'" };
  }
  if (obj.payload !== undefined && !isPlainObject(obj.payload)) {
    return { ok: false, code: "bad_command", message: "command payload must be a JSON object" };
  }

  return {
    ok: true,
    command: {
      v: PROTOCOL_VERSION,
      type: obj.type,
      seq: typeof obj.seq === "number" ? obj.seq : 0,
      session_id: typeof obj.session_id === "string" ? obj.session_id : "",
      payload: obj.payload ?? {},
    },
  };
}

export function validateRate(value) {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    return { ok: false, message: `rate must be a finite number in [${MIN_RATE}, ${MAX_RATE}]` };
  }
  if (value < MIN_RATE || value > MAX_RATE) {
    return { ok: false, message: `rate ${value} out of range [${MIN_RATE}, ${MAX_RATE}]` };
  }
  return { ok: true, value };
}

export function rssMb() {
  return Math.round((process.memoryUsage.rss() / (1024 * 1024)) * 100) / 100;
}
