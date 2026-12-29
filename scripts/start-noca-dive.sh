#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:$HOME/.swiftly/bin:$PATH"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${NOCA_DIVE_STATE_DIR:-$HOME/.local/state/noca-dive}"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/logs"
BRIDGE_SOCK="${NOCA_DIVE_SOCKET:-$RUN_DIR/bridge.sock}"
ASR_SOCK="${NOCA_DIVE_ASR_SOCKET:-$RUN_DIR/tinyasr.sock}"
TTS_SOCK="${NOCA_DIVE_TTS_SOCKET:-$RUN_DIR/tts.sock}"
HTTP_PORT="${NOCA_DIVE_HTTP_PORT:-18220}"
MODEL_PORT="${NOCA_DIVE_MODEL_PORT:-18210}"
MODEL_HOST="127.0.0.1"
DB_PATH="${NOCA_DIVE_DB:-$STATE_DIR/audit.sqlite3}"

ENGINE_BIN="${NOCA_ENGINE_BIN:-/Users/alvin/src/gemma4-mac-infer/build/gemma4-mac-infer}"
SHADERS_DIR="${NOCA_SHADERS_DIR:-/Users/alvin/src/gemma4-mac-infer/shaders}"
MODEL_PATH="${NOCA_MODEL_PATH:-/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/NOCA-1.2-E2B-UD-Q4_K_XL.gguf}"
MMPROJ_PATH="${NOCA_MMPROJ_PATH:-/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/mmproj-NOCA-1.2-E2B-F16.gguf}"
ASSISTANT_PATH="${NOCA_ASSISTANT_PATH:-/Users/alvin/src/noca-1.1/train/runs/noca12_assistant_export/NOCA-1.2-E2B-assistant-Q8_0.gguf}"
ASR_BIN="${NOCA_TINYASR_BIN:-$ROOT_DIR/asr/target/release/noca-tinyasr}"
ASR_MODEL_DIR="${NOCA_TINYASR_MODEL_DIR:-/Users/alvin/models/tinyasr}"
ASR_BIAS_TERMS="${NOCA_TINYASR_BIAS_TERMS:-export,PDF,spreadsheet,header row,bold,annotations,Guide,Act,Safari,Finder}"
TTS_SCRIPT="${NOCA_TTS_SCRIPT:-$ROOT_DIR/tts/bin/noca-neutts.mjs}"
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
    --skip-desktop) SKIP_DESKTOP=1; shift ;;
    --no-audio) NO_AUDIO=1; shift ;;
    --status) MODE="status"; shift ;;
    --stop) MODE="stop"; shift ;;
    --socket) BRIDGE_SOCK="$2"; shift 2 ;;
    --http-port) HTTP_PORT="$2"; shift 2 ;;
    --model-port) MODEL_PORT="$2"; shift 2 ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/start-noca-dive.sh [options]
  --dry-run        Print planned commands and run safe dry-run checks without side effects.
  --skip-model     Do not start gemma4-mac-infer (use existing server if running).
  --skip-asr       Do not start noca-tinyasr.
  --skip-tts       Do not start noca-neutts.
  --no-audio       Pass --no-audio to NOCA Dive.app (silent audio decode test mode).
  --skip-desktop   Do not open NOCA Dive.app.
  --status         Print status of engine, TinyASR, bridge, and desktop app.
  --stop           Stop PID-tracked NOCA Dive processes cleanly.
  --socket PATH    Override bridge Unix domain socket path.
  --http-port N    Override bridge read-only HTTP port (default 18220).
  --model-port N   Override gemma4-mac-infer port (default 18210).
EOF
      exit 0
      ;;
    *) echo "Unknown flag: $1" >&2; exit 2 ;;
  esac
done

pick_python() {
  for cand in /opt/homebrew/bin/python3 python3.13 python3.12 python3; do
    if command -v "$cand" >/dev/null 2>&1; then
      if "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
        command -v "$cand"
        return 0
      fi
    fi
  done
  command -v python3
}

PYTHON_BIN="$(pick_python)"
NODE_BIN="$(command -v /opt/homebrew/bin/node || command -v node || true)"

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

# Default to --spec assistant (opt-in NOCA_SPEC_MODE=ngram+assistant warns of
# live multimodal tool-call corruption observed in gemma4-mac-infer).
SPEC_MODE="${NOCA_SPEC_MODE:-assistant}"

ENGINE_CMD=(
  "$ENGINE_BIN"
  --model "$MODEL_PATH"
  --mmproj "$MMPROJ_PATH"
  --shaders "$SHADERS_DIR"
  --spec "$SPEC_MODE"
  --assistant-model "$ASSISTANT_PATH"
  --spec-block-len 4
  --mem-budget-gb 0
  --kv-type int8
  --max-seq-len 0
  --host "$MODEL_HOST"
  --port "$MODEL_PORT"
)

ASR_CMD=(
  "$ASR_BIN"
  --daemon
  --socket "$ASR_SOCK"
  --model-dir "$ASR_MODEL_DIR"
  --mode ptt
  --bias-terms "$ASR_BIAS_TERMS"
)

TTS_CMD=(
  "${NODE_BIN:-node}"
  "$TTS_SCRIPT"
  --daemon
  --socket "$TTS_SOCK"
  --model-dir "$TTS_MODEL_DIR"
  --voice "$TTS_VOICE"
  --rate "$TTS_RATE"
)

BRIDGE_CMD=(
  "$PYTHON_BIN" -m noca_dive_bridge
  --socket "$BRIDGE_SOCK"
  --http-port "$HTTP_PORT"
  --model-url "http://$MODEL_HOST:$MODEL_PORT"
  --spec-mode "$SPEC_MODE"
  --asr-socket "$ASR_SOCK"
  --asr-bin "$ASR_BIN"
  --asr-model-dir "$ASR_MODEL_DIR"
  --tts-socket "$TTS_SOCK"
  --tts-script "$TTS_SCRIPT"
  --tts-model-dir "$TTS_MODEL_DIR"
  --tts-voice "$TTS_VOICE"
  --tts-rate "$TTS_RATE"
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
  echo "[dry-run] python=$PYTHON_BIN"
  echo "[dry-run] node=${NODE_BIN:-missing}"
  echo "[dry-run] engine_cmd: ${ENGINE_CMD[*]}"
  echo "[dry-run] engine_present=$([[ -x "$ENGINE_BIN" ]] && echo yes || echo no)"
  echo "[dry-run] model_present=$([[ -f "$MODEL_PATH" ]] && echo yes || echo no)"
  echo "[dry-run] mmproj_present=$([[ -f "$MMPROJ_PATH" ]] && echo yes || echo no)"
  echo "[dry-run] assistant_present=$([[ -f "$ASSISTANT_PATH" ]] && echo yes || echo no)"
  echo "[dry-run] asr_cmd: ${ASR_CMD[*]}"
  echo "[dry-run] asr_present=$([[ -x "$ASR_BIN" ]] && echo yes || echo no)"
  echo "[dry-run] asr_models_present=$([[ -d "$ASR_MODEL_DIR" ]] && echo yes || echo no)"
  echo "[dry-run] tts_cmd: ${TTS_CMD[*]}"
  echo "[dry-run] tts_present=$([[ -f "$TTS_SCRIPT" && -n "$NODE_BIN" ]] && echo yes || echo no)"
  echo "[dry-run] tts_models_present=$([[ -d "$TTS_MODEL_DIR" ]] && echo yes || echo no)"
  echo "[dry-run] bridge_cmd: PYTHONPATH=$ROOT_DIR/bridge ${BRIDGE_CMD[*]}"
  echo "[dry-run] app_bundle=$APP_BUNDLE present=$([[ -d "$APP_BUNDLE" ]] && echo yes || echo no)"
  PYTHONPATH="$ROOT_DIR/bridge" "$PYTHON_BIN" -c 'import noca_dive_bridge; print("[dry-run] bridge_import=ok version=" + noca_dive_bridge.__version__)'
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
    echo "starting gemma4-mac-infer on $MODEL_HOST:$MODEL_PORT..."
    nohup "${ENGINE_CMD[@]}" >"$LOG_DIR/model.log" 2>&1 &
    echo $! >"$RUN_DIR/model.pid"
    for _ in $(seq 1 120); do
      if curl -fsS --max-time 1 "http://$MODEL_HOST:$MODEL_PORT/health" >/dev/null 2>&1; then
        echo "model ready"
        break
      fi
      pid_alive "$RUN_DIR/model.pid" || { echo "model exited early; see $LOG_DIR/model.log" >&2; exit 1; }
      sleep 0.5
    done
  fi
fi

# 2. Start noca-tinyasr if available (degrades honestly to text-only if absent).
if [[ "$SKIP_ASR" -eq 0 ]]; then
  if [[ -x "$ASR_BIN" && -d "$ASR_MODEL_DIR" ]]; then
    if ! pid_alive "$RUN_DIR/asr.pid"; then
      echo "starting noca-tinyasr on $ASR_SOCK..."
      nohup "${ASR_CMD[@]}" >"$LOG_DIR/asr.log" 2>&1 &
      echo $! >"$RUN_DIR/asr.pid"
      sleep 0.3
    fi
  else
    echo "TinyASR unavailable (bin=$ASR_BIN, models=$ASR_MODEL_DIR); bridge will report degraded text-only mode"
  fi
fi

# 2b. Start noca-neutts if available (degrades honestly to silent text-only mode if absent).
if [[ "$SKIP_TTS" -eq 0 ]]; then
  if [[ -n "$NODE_BIN" && -f "$TTS_SCRIPT" && -d "$TTS_MODEL_DIR" ]]; then
    if ! pid_alive "$RUN_DIR/tts.pid"; then
      echo "starting noca-neutts on $TTS_SOCK..."
      nohup "${TTS_CMD[@]}" >"$LOG_DIR/tts.log" 2>&1 &
      echo $! >"$RUN_DIR/tts.pid"
      sleep 0.3
    fi
  else
    echo "NeuTTS unavailable (node=${NODE_BIN:-missing}, script=$TTS_SCRIPT, models=$TTS_MODEL_DIR); bridge will report degraded silent mode"
  fi
fi

# 3. Start bridge.
if ! pid_alive "$RUN_DIR/bridge.pid"; then
  echo "starting noca-dive-bridge (socket=$BRIDGE_SOCK http=127.0.0.1:$HTTP_PORT)..."
  PYTHONPATH="$ROOT_DIR/bridge" nohup "${BRIDGE_CMD[@]}" >"$LOG_DIR/bridge.log" 2>&1 &
  echo $! >"$RUN_DIR/bridge.pid"
  for _ in $(seq 1 50); do
    if curl -fsS --max-time 1 "http://127.0.0.1:$HTTP_PORT/health" >/dev/null 2>&1; then
      echo "bridge ready"
      break
    fi
    pid_alive "$RUN_DIR/bridge.pid" || { echo "bridge exited early; see $LOG_DIR/bridge.log" >&2; exit 1; }
    sleep 0.1
  done
fi

# 4. Launch native macOS desktop HUD if built.
if [[ "$SKIP_DESKTOP" -eq 0 ]]; then
  if [[ -d "$APP_BUNDLE" ]]; then
    echo "opening $APP_BUNDLE"
    OPEN_ARGS=(--socket "$BRIDGE_SOCK")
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
