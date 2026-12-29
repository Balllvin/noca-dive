#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${NOCA_DIVE_STATE_DIR:-$HOME/.local/state/noca-dive}"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/logs"

BRIDGE_BIN="${NOCA_BRIDGE_BIN:-$ROOT_DIR/bridge-rs/target/release/noca-dive-core}"
BRIDGE_SOCK="${NOCA_DIVE_SOCKET:-$RUN_DIR/bridge.sock}"
BRIDGE_BIN_SOCK="${NOCA_DIVE_BIN_SOCKET:-$RUN_DIR/bridge.bin.sock}"
FRAME_SHM="${NOCA_DIVE_FRAME_SHM:-/ndf_noca01}"
TTS_SHM="${NOCA_DIVE_TTS_SHM:-/nda_noca01}"
ASR_SOCK="${NOCA_DIVE_ASR_SOCKET:-$RUN_DIR/tinyasr.sock}"
ASR_BIN_SOCK="${NOCA_DIVE_ASR_BIN_SOCKET:-$RUN_DIR/tinyasr.bin.sock}"
TTS_SOCK="${NOCA_DIVE_TTS_SOCKET:-$RUN_DIR/tts.sock}"
TTS_BIN_SOCK="${NOCA_DIVE_TTS_BIN_SOCKET:-$RUN_DIR/tts.bin.sock}"
ENGINE_SOCK="${NOCA_ENGINE_UNIX_SOCK:-$RUN_DIR/engine.sock}"
HTTP_PORT="${NOCA_DIVE_HTTP_PORT:-18220}"
MODEL_PORT="${NOCA_DIVE_MODEL_PORT:-18210}"
MODEL_HOST="127.0.0.1"
DB_PATH="${NOCA_DIVE_DB:-$STATE_DIR/audit.sqlite3}"

ENGINE_BIN="${NOCA_ENGINE_BIN:-/Users/alvin/src/gemma4-mac-infer/build/gemma4-mac-infer}"
SHADERS_DIR="${NOCA_SHADERS_DIR:-/Users/alvin/src/gemma4-mac-infer/shaders}"
MODEL_PATH="${NOCA_MODEL_PATH:-/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/NOCA-1.2-E2B-UD-Q4_K_XL.gguf}"
MMPROJ_PATH="${NOCA_MMPROJ_PATH:-/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/mmproj-NOCA-1.2-E2B-F16.gguf}"
ASSISTANT_PATH="${NOCA_ASSISTANT_PATH:-/Users/alvin/src/noca-1.1/train/runs/noca12_assistant_export/NOCA-1.2-E2B-assistant-Q8_0.gguf}"
SPEC_MODE="${NOCA_SPEC_MODE:-assistant}"
SPEC_BLOCK_LEN="${NOCA_SPEC_BLOCK_LEN:-6}"

ASR_BIN="${NOCA_TINYASR_BIN:-$ROOT_DIR/asr/target/release/noca-tinyasr}"
ASR_MODEL_DIR="${NOCA_DIVE_ASR_MODEL_DIR:-/Users/alvin/models/tinyasr}"
ASR_BIAS_TERMS="${NOCA_TINYASR_BIAS_TERMS:-export,PDF,spreadsheet,header row,bold,annotations,Guide,Act,Safari,Finder}"

TTS_NATIVE_BIN="${NOCA_TTS_NATIVE_BIN:-$ROOT_DIR/tts-native/noca-neutts-native}"
TTS_WASM_SCRIPT="${NOCA_TTS_SCRIPT:-$ROOT_DIR/tts/bin/noca-neutts.mjs}"
TTS_MODEL_DIR="${NOCA_DIVE_TTS_MODEL_DIR:-/Users/alvin/models/neutts-mini-1}"
TTS_VOICE="${NOCA_TTS_VOICE:-amelia}"
TTS_RATE="${NOCA_TTS_RATE:-1.0}"
APP_BUNDLE="${NOCA_DIVE_APP:-$ROOT_DIR/desktop/dist/NOCA Dive.app}"

MODE="run"
DRY_RUN=0
SKIP_MODEL=0
SKIP_ASR=0
SKIP_TTS=0
SKIP_DESKTOP=0
NO_AUDIO=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --skip-model) SKIP_MODEL=1; shift ;;
    --skip-asr) SKIP_ASR=1; shift ;;
    --skip-tts) SKIP_TTS=1; shift ;;
    --no-audio) NO_AUDIO=1; shift ;;
    --skip-desktop) SKIP_DESKTOP=1; shift ;;
    --status) MODE="status"; shift ;;
    --stop) MODE="stop"; shift ;;
    --socket) BRIDGE_SOCK="$2"; shift 2 ;;
    --bin-socket) BRIDGE_BIN_SOCK="$2"; shift 2 ;;
    --http-port) HTTP_PORT="$2"; shift 2 ;;
    --model-port) MODEL_PORT="$2"; shift 2 ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/start-noca-dive.sh [options]
  --dry-run        Print planned zero-Python native launch commands without side effects.
  --skip-model     Do not start gemma4-mac-infer (use existing server if running).
  --skip-asr       Do not start noca-tinyasr.
  --skip-tts       Do not start noca-neutts-native (or WASM fallback).
  --no-audio       Pass --no-audio to NOCA Dive.app (silent audio decode test mode).
  --skip-desktop   Do not open NOCA Dive.app.
  --status         Print status of engine, TinyASR, NeuTTS, Rust bridge, and app.
  --stop           Stop PID-tracked NOCA Dive processes cleanly.
  --socket PATH    Override compat NDJSON Unix socket path.
  --bin-socket P   Override binary NDB2 Unix socket path.
  --http-port N    Override read-only HTTP port (default 18220).
  --model-port N   Override gemma4-mac-infer port (default 18210).
EOF
      exit 0
      ;;
    *) echo "Unknown flag: $1" >&2; exit 2 ;;
  esac
done

pid_alive() {
  local pf="$1"
  [[ -f "$pf" ]] || return 1
  local pid
  pid="$(cat "$pf" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

show_status() {
  echo "state_dir=$STATE_DIR"
  for name in model asr tts bridge; do
    if pid_alive "$RUN_DIR/$name.pid"; then
      echo "$name=running pid=$(cat "$RUN_DIR/$name.pid")"
    else
      echo "$name=stopped"
    fi
  done
  if curl -fsS --max-time 1 "http://$MODEL_HOST:$MODEL_PORT/health" >/dev/null 2>&1; then
    echo "model_health=ok (http://$MODEL_HOST:$MODEL_PORT/health)"
  else
    echo "model_health=down"
  fi
  if curl -fsS --max-time 1 "http://127.0.0.1:$HTTP_PORT/health" 2>/dev/null; then
    echo ""
  else
    echo "bridge_health=down"
  fi
}

stop_all() {
  for name in bridge tts asr model; do
    local pf="$RUN_DIR/$name.pid"
    if pid_alive "$pf"; then
      local pid
      pid="$(cat "$pf")"
      echo "stopping $name (pid $pid)"
      kill -TERM "$pid" 2>/dev/null || true
      for _ in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
      kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$pf"
  done
}

if [[ "$MODE" == "status" ]]; then
  show_status
  exit 0
fi

if [[ "$MODE" == "stop" ]]; then
  stop_all
  exit 0
fi

mkdir -p "$RUN_DIR" "$LOG_DIR"
chmod 700 "$STATE_DIR" "$RUN_DIR" "$LOG_DIR"

ENGINE_CMD=(
  "$ENGINE_BIN"
  --model "$MODEL_PATH"
  --mmproj "$MMPROJ_PATH"
  --shaders "$SHADERS_DIR"
  --spec "$SPEC_MODE"
  --assistant-model "$ASSISTANT_PATH"
  --spec-block-len "$SPEC_BLOCK_LEN"
  --mem-budget-gb 0
  --kv-type int8
  --max-seq-len 0
  --host "$MODEL_HOST"
  --port "$MODEL_PORT"
  --unix-sock "$ENGINE_SOCK"
)

ASR_CMD=(
  "$ASR_BIN"
  --daemon
  --socket "$ASR_SOCK"
  --binary-sock "$ASR_BIN_SOCK"
  --model-dir "$ASR_MODEL_DIR"
  --mode ptt
  --bias-terms "$ASR_BIAS_TERMS"
)

if [[ -x "$TTS_NATIVE_BIN" ]]; then
  TTS_KIND="native-c11"
  TTS_CMD=(
    "$TTS_NATIVE_BIN"
    --daemon
    --socket "$TTS_SOCK"
    --bin-sock "$TTS_BIN_SOCK"
    --shm-pcm "$TTS_SHM"
    --preload
    --warm-cache
  )
else
  TTS_KIND="wasm-fallback"
  NODE_BIN="$(command -v /opt/homebrew/bin/node || command -v node || true)"
  TTS_CMD=(
    "${NODE_BIN:-node}"
    "$TTS_WASM_SCRIPT"
    --daemon
    --socket "$TTS_SOCK"
    --model-dir "$TTS_MODEL_DIR"
    --voice "$TTS_VOICE"
    --rate "$TTS_RATE"
  )
fi

BRIDGE_CMD=(
  "$BRIDGE_BIN"
  --socket "$BRIDGE_SOCK"
  --bin-socket "$BRIDGE_BIN_SOCK"
  --http-port "$HTTP_PORT"
  --frame-shm "$FRAME_SHM"
  --tts-shm "$TTS_SHM"
  --model-url "http://$MODEL_HOST:$MODEL_PORT"
  --engine-unix-sock "$ENGINE_SOCK"
  --spec-mode "$SPEC_MODE"
  --asr-socket "$ASR_SOCK"
  --tts-socket "$TTS_SOCK"
  --db "$DB_PATH"
)
if [[ "$DRY_RUN" -eq 1 ]]; then
  BRIDGE_CMD+=(--dry-run)
fi
if [[ "$SKIP_ASR" -eq 1 ]]; then
  BRIDGE_CMD+=(--disable-asr)
fi
if [[ "$SKIP_TTS" -eq 1 ]]; then
  BRIDGE_CMD+=(--disable-tts)
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] runtime=zero-python-native"
  echo "[dry-run] engine_cmd: ${ENGINE_CMD[*]}"
  echo "[dry-run] engine_present=$([[ -x "$ENGINE_BIN" ]] && echo yes || echo no)"
  echo "[dry-run] model_present=$([[ -f "$MODEL_PATH" ]] && echo yes || echo no)"
  echo "[dry-run] mmproj_present=$([[ -f "$MMPROJ_PATH" ]] && echo yes || echo no)"
  echo "[dry-run] assistant_present=$([[ -f "$ASSISTANT_PATH" ]] && echo yes || echo no)"
  echo "[dry-run] asr_cmd: ${ASR_CMD[*]}"
  echo "[dry-run] asr_present=$([[ -x "$ASR_BIN" ]] && echo yes || echo no)"
  echo "[dry-run] asr_models_present=$([[ -d "$ASR_MODEL_DIR" ]] && echo yes || echo no)"
  echo "[dry-run] tts_kind=$TTS_KIND"
  echo "[dry-run] tts_cmd: ${TTS_CMD[*]}"
  echo "[dry-run] tts_present=$([[ -x "$TTS_NATIVE_BIN" || -f "$TTS_WASM_SCRIPT" ]] && echo yes || echo no)"
  echo "[dry-run] tts_models_present=$([[ -d "$TTS_MODEL_DIR" ]] && echo yes || echo no)"
  echo "[dry-run] bridge_cmd: ${BRIDGE_CMD[*]}"
  echo "[dry-run] bridge_present=$([[ -x "$BRIDGE_BIN" ]] && echo yes || echo no)"
  echo "[dry-run] app_bundle=$APP_BUNDLE present=$([[ -d "$APP_BUNDLE" ]] && echo yes || echo no)"
  exit 0
fi

# 1. Start gemma4-mac-infer unless skipped or already listening.
if [[ "$SKIP_MODEL" -eq 0 ]]; then
  if curl -fsS --max-time 1 "http://$MODEL_HOST:$MODEL_PORT/health" >/dev/null 2>&1; then
    echo "model already healthy on http://$MODEL_HOST:$MODEL_PORT"
  else
    [[ -x "$ENGINE_BIN" ]] || { echo "missing gemma4-mac-infer binary: $ENGINE_BIN" >&2; exit 1; }
    [[ -f "$MODEL_PATH" ]] || { echo "missing NOCA-1.2-E2B model: $MODEL_PATH" >&2; exit 1; }
    [[ -f "$MMPROJ_PATH" ]] || { echo "missing mmproj: $MMPROJ_PATH" >&2; exit 1; }
    [[ -f "$ASSISTANT_PATH" ]] || { echo "missing assistant drafter: $ASSISTANT_PATH" >&2; exit 1; }
    echo "starting gemma4-mac-infer on $MODEL_HOST:$MODEL_PORT (unix=$ENGINE_SOCK)..."
    nohup "${ENGINE_CMD[@]}" >"$LOG_DIR/model.log" 2>&1 &
    echo $! >"$RUN_DIR/model.pid"
    for _ in $(seq 1 120); do
      if curl -fsS --max-time 1 "http://$MODEL_HOST:$MODEL_PORT/health" >/dev/null 2>&1; then
        echo "model ready"
        break
      fi
      pid_alive "$RUN_DIR/model.pid" || { echo "model exited early; see $LOG_DIR/model.log" >&2; exit 1; }
      sleep 0.25
    done
  fi
fi

# 2. Start noca-tinyasr if available.
if [[ "$SKIP_ASR" -eq 0 ]]; then
  if [[ -x "$ASR_BIN" && -d "$ASR_MODEL_DIR" ]]; then
    if ! pid_alive "$RUN_DIR/asr.pid"; then
      echo "starting noca-tinyasr (ndjson=$ASR_SOCK bin=$ASR_BIN_SOCK)..."
      nohup "${ASR_CMD[@]}" >"$LOG_DIR/asr.log" 2>&1 &
      echo $! >"$RUN_DIR/asr.pid"
      sleep 0.2
    fi
  else
    echo "TinyASR unavailable (bin=$ASR_BIN, models=$ASR_MODEL_DIR); bridge will report degraded text-only mode"
  fi
fi

# 2b. Start noca-neutts-native (or WASM fallback) if available.
if [[ "$SKIP_TTS" -eq 0 ]]; then
  if [[ -d "$TTS_MODEL_DIR" && ( -x "$TTS_NATIVE_BIN" || -f "$TTS_WASM_SCRIPT" ) ]]; then
    if ! pid_alive "$RUN_DIR/tts.pid"; then
      echo "starting NeuTTS ($TTS_KIND, sock=$TTS_SOCK)..."
      nohup "${TTS_CMD[@]}" >"$LOG_DIR/tts.log" 2>&1 &
      echo $! >"$RUN_DIR/tts.pid"
      sleep 0.2
    fi
  else
    echo "NeuTTS unavailable (models=$TTS_MODEL_DIR); bridge will report degraded silent mode"
  fi
fi

# 3. Start pure Rust noca-dive-core bridge.
[[ -x "$BRIDGE_BIN" ]] || { echo "missing noca-dive-core binary: $BRIDGE_BIN (run 'make build')" >&2; exit 1; }
if ! pid_alive "$RUN_DIR/bridge.pid"; then
  echo "starting noca-dive-core (bin=$BRIDGE_BIN_SOCK ndjson=$BRIDGE_SOCK http=127.0.0.1:$HTTP_PORT)..."
  nohup "${BRIDGE_CMD[@]}" >"$LOG_DIR/bridge.log" 2>&1 &
  echo $! >"$RUN_DIR/bridge.pid"
  for _ in $(seq 1 50); do
    if curl -fsS --max-time 1 "http://127.0.0.1:$HTTP_PORT/health" >/dev/null 2>&1; then
      echo "bridge ready"
      break
    fi
    pid_alive "$RUN_DIR/bridge.pid" || { echo "bridge exited early; see $LOG_DIR/bridge.log" >&2; exit 1; }
    sleep 0.05
  done
fi

# 4. Launch native macOS desktop HUD if built.
if [[ "$SKIP_DESKTOP" -eq 0 ]]; then
  if [[ -d "$APP_BUNDLE" ]]; then
    echo "opening $APP_BUNDLE"
    OPEN_ARGS=(--socket "$BRIDGE_SOCK" --fast-ipc --bin-socket "$BRIDGE_BIN_SOCK" --frame-shm "$FRAME_SHM" --tts-shm "$TTS_SHM")
    if [[ "$DRY_RUN" -eq 1 ]]; then
      OPEN_ARGS+=(--dry-run)
    fi
    if [[ "$NO_AUDIO" -eq 1 ]]; then
      OPEN_ARGS+=(--no-audio)
    fi
    open -a "$APP_BUNDLE" --args "${OPEN_ARGS[@]}"
  else
    echo "desktop app bundle not found at $APP_BUNDLE (run 'make bundle' first)"
  fi
fi

show_status
