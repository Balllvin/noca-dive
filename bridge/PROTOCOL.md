# NOCA Dive Bridge IPC Protocol (v1)

Canonical wire contract between `desktop/` (`NOCA Dive.app`), `bridge/` (`noca-dive-bridge`), and `asr/` (`noca-tinyasr`).

## Transport

- **Desktop <-> Bridge (primary):** Unix Domain Socket carrying newline-delimited UTF-8 JSON (NDJSON, one JSON object per `\n`).
  - Default socket path: `$NOCA_DIVE_SOCKET`, else `$HOME/.local/state/noca-dive/run/bridge.sock`.
  - Directory mode `0700`, socket mode `0600` (same-UID OS access control; no unauthenticated TCP listener).
  - Max single line size: `16 MiB` (sized for base64 JPEG/PNG `frame.capture` and `inspect.result` payloads; larger lines are rejected with `error.payload_too_large` and never silently truncated).
  - Ordered, full-duplex delivery per connection.
- **Health / status (read-only):** HTTP/1.1 bound strictly to `127.0.0.1` (`$NOCA_DIVE_HTTP_PORT`, default `18220`).
  - `GET /health` -> `{ "ok": true, "service": "noca-dive-bridge", "version": "0.1.0", "model_ready": bool, "asr_ready": bool, "tts_ready": bool, "session_active": bool, "degraded": [str] }`
  - `GET /status` -> full session, engine, ASR, TTS, latency, and safety summary (zero raw media, zero secrets).
- **Bridge <-> TinyASR:** Bridge connects as client to `noca-tinyasr`'s Unix domain socket (or spawns `noca-tinyasr --daemon`). Exact TinyASR message details live in `asr/PROTOCOL.md`; bridge forwards `asr.*` events verbatim to connected desktop clients and relays voice control commands (`start_ptt`, `stop_ptt`, `set_mode`, `set_bias`, `mute`, `unmute`, `ping`, `quit`).
- **Bridge <-> NeuTTS:** Bridge connects as client to `noca-neutts`'s Unix domain socket (or spawns `noca-neutts --daemon`). Exact NeuTTS message details live in `tts/PROTOCOL.md`; bridge forwards `tts.*` events verbatim to connected desktop clients and relays TTS control commands (`speak`, `stop`, `set_voice`, `set_rate`, `mute`, `unmute`, `unload`, `ping`, `quit`).

## Envelope

Every NDJSON line is a JSON object with this envelope:

```json
{
  "v": 1,
  "type": "<event.name>",
  "seq": 42,
  "session_id": "sess_...",
  "ts_ms": 1798549571123,
  "payload": {}
}
```

- `v`: protocol version integer (`1`).
- `seq`: strictly monotonic integer assigned by the sender per connection (starts at `1`).
- `session_id`: empty string `""` before `session.created`; populated on all subsequent events.
- `ts_ms`: Unix epoch milliseconds integer (monotonic deltas also carried inside `frame.capture` / latency fields).
- `payload`: event-specific JSON object (always an object, never `null`).

## Coordinate Contract

All screen coordinates use **`coordinate_scale: "pixels"`** in the exact pixel space of the referenced captured frame (`capture_width_px` x `capture_height_px`). The bridge never falls back to a 1000-grid or normalized `[0, 1]` coordinates.

Every frame-relative object carries:

```json
{
  "coordinate_scale": "pixels",
  "source_frame_id": "frm_000123",
  "display_id": 1,
  "capture_width_px": 1728,
  "capture_height_px": 1117,
  "display_origin_x_pt": 0.0,
  "display_origin_y_pt": 0.0,
  "display_width_pt": 1728.0,
  "display_height_pt": 1117.0,
  "backing_scale": 2.0
}
```

Desktop conversion from `capture_px` to macOS global display points (`pt`):

```text
x_pt = display_origin_x_pt + (x_px * display_width_pt / capture_width_px)
y_pt = display_origin_y_pt + (y_px * display_height_pt / capture_height_px)
```

For `inspect.result` crops, predictions inside crop pixel space `(cx, cy)` map back to full `capture_px` via:

```text
x_px = crop_origin_x_px + (cx * crop_source_width_px / crop_image_width_px)
y_px = crop_origin_y_px + (cy * crop_source_height_px / crop_image_height_px)
```

## Events

### 1. Session Lifecycle and Control

- **`session.hello`** (`desktop -> bridge`)
  ```json
  {
    "client": "noca-dive-desktop",
    "client_version": "0.1.0",
    "platform": "macos",
    "mode": "guide",
    "action_speed": "balanced",
    "voice_mode": "ptt",
    "dry_run": false,
    "permissions": {
      "screen_recording": true,
      "accessibility": true,
      "microphone": true
    },
    "display": {
      "display_id": 1,
      "display_origin_x_pt": 0.0,
      "display_origin_y_pt": 0.0,
      "display_width_pt": 1728.0,
      "display_height_pt": 1117.0,
      "backing_scale": 2.0
    }
  }
  ```

- **`session.created`** (`bridge -> desktop`)
  ```json
  {
    "session_id": "sess_01...",
    "mode": "guide",
    "policy_preset": "guide_only",
    "active_task_id": "",
    "action_speed": "balanced",
    "voice_mode": "ptt",
    "muted": false,
    "dry_run": false,
    "coordinate_scale": "pixels",
    "model": {
      "name": "NOCA-1.2-E2B",
      "spec_mode": "assistant",
      "ready": true,
      "endpoint": "http://127.0.0.1:18210",
      "context_policy": "physics_only",
      "thinking": true
    },
    "asr": {
      "engine": "tinyasr",
      "ready": false,
      "degraded_reason": "noca-tinyasr not running"
    },
    "safety": {
      "confirm_timeout_ms": 30000,
      "default_decision": "reject"
    },
    "retention": {
      "raw_video": false,
      "raw_frames": false,
      "raw_audio": false
    }
  }
  ```

- **`session.control`** (`desktop -> bridge`)
  - `action`: one of:
    - `"set_mode"` (`value`: `"guide"` | `"act"`)
    - `"set_action_speed"` (`value`: `"deliberate"` | `"balanced"` | `"fast"`)
    - `"set_voice_mode"` (`value`: `"ptt"` | `"vad"`)
    - `"start_ptt"`, `"stop_ptt"`, `"mute"`, `"unmute"`
    - `"pause"`, `"resume"`, `"stop"`, `"clear_annotations"`, `"reset_task"`, `"ping"`
    - `"update_permissions"` (`value`: `{screen_recording, accessibility, microphone}`)
    - `"set_asr_bias"` (`value`: `[str, ...]`, desktop UI context-biasing terms)
    - `"set_tts_voice"` (`value`: `"amelia"` | `"oscar"` | verified NeuTTS voice id)
    - `"set_tts_rate"` (`value`: float clamped to `0.75..1.75`)
    - `"tts_mute"`, `"tts_unmute"`, `"tts_stop"`
  - Example: `{ "action": "set_mode", "value": "act" }`

- **`session.end`** (`desktop -> bridge` or `bridge -> desktop`)
  - `{ "reason": "user_quit" | "user_stop" | "bridge_shutdown" | "error" }`

- **`status.update`** (`bridge -> desktop`)
  ```json
  {
    "state": "idle",
    "mode": "guide",
    "action_speed": "balanced",
    "voice_mode": "ptt",
    "muted": false,
    "paused": false,
    "dry_run": false,
    "model_ready": true,
    "asr_ready": false,
    "asr_degraded_reason": "",
    "active_task": "",
    "active_task_id": "",
    "policy_preset": "guide_only",
    "queue_depth": 0,
    "dropped_stale_frames": 0,
    "last_route": "fast",
    "last_latency_ms": 1.2,
    "vlm_calls": 0,
    "fast_commands": 1,
    "active_batch_id": "",
    "warning": ""
  }
  ```
  `state` values: `"idle" | "listening" | "thinking" | "acting" | "confirming" | "paused" | "blocked" | "error"`.

- **`agent.text`** (`bridge -> desktop`)
  ```json
  {
    "text": "Click Export in the top right toolbar.",
    "role": "coach",
    "fg_color": "#FFFFFF",
    "bg_color": "#111827E6",
    "ttl_ms": 8000
  }
  ```
  `role` values: `"coach" | "status" | "warning" | "error"`.

### 2. Perception and Inspection

- **`frame.capture`** (`desktop -> bridge`)
  - Bridge keeps only the **latest** pending frame (drops stale frames rather than queuing lag) and never writes image bytes to disk or SQLite by default.
  ```json
  {
    "frame_id": "frm_000123",
    "display_id": 1,
    "mime_type": "image/jpeg",
    "data_base64": "...",
    "coordinate_scale": "pixels",
    "capture_width_px": 1728,
    "capture_height_px": 1117,
    "display_origin_x_pt": 0.0,
    "display_origin_y_pt": 0.0,
    "display_width_pt": 1728.0,
    "display_height_pt": 1117.0,
    "backing_scale": 2.0,
    "change_score": 0.14,
    "monotonic_ms": 9841223
  }
  ```

- **`inspect.request`** (`bridge -> desktop`)
  ```json
  {
    "inspect_id": "ins_0004",
    "source_frame_id": "frm_000123",
    "display_id": 1,
    "coordinate_scale": "pixels",
    "x": 420,
    "y": 112,
    "width": 240,
    "height": 140,
    "reason": "read small toolbar label"
  }
  ```

- **`inspect.result`** (`desktop -> bridge`)
  ```json
  {
    "inspect_id": "ins_0004",
    "source_frame_id": "frm_000123",
    "display_id": 1,
    "ok": true,
    "error": "",
    "mime_type": "image/png",
    "data_base64": "...",
    "coordinate_scale": "pixels",
    "crop_origin_x_px": 420,
    "crop_origin_y_px": 112,
    "crop_source_width_px": 240,
    "crop_source_height_px": 140,
    "crop_image_width_px": 480,
    "crop_image_height_px": 280,
    "capture_width_px": 1728,
    "capture_height_px": 1117,
    "display_origin_x_pt": 0.0,
    "display_origin_y_pt": 0.0,
    "display_width_pt": 1728.0,
    "display_height_pt": 1117.0,
    "backing_scale": 2.0
  }
  ```

### 3. Input (Text and TinyASR Voice)

- **`input.text.append`** (`desktop -> bridge`)
  ```json
  {
    "input_id": "txt_0009",
    "text": "scroll down",
    "submit": true,
    "source": "typed"
  }
  ```

- **`asr.ready`** (`bridge -> desktop`, forwarded from TinyASR)
  `{ "engine": "tinyasr", "model": "...", "mode": "ptt", "muted": false, "sample_rate": 16000, "load_ms": 0.0, "rss_mb": 0.0 }`
- **`asr.vad`** (`bridge -> desktop`)
  `{ "event": "speech_start" | "speech_end", "prob": 0.91, "timestamp_ms": 0 }`
- **`asr.partial`** (`bridge -> desktop`)
  `{ "utterance_id": "utt_1", "text": "Open my spread", "language": "en", "latency_ms": 112.0 }`
- **`asr.final`** (`bridge -> desktop`)
  `{ "utterance_id": "utt_1", "text": "Open my spreadsheet and bold the header row.", "language": "en", "words": [{"word": "Open", "start_ms": 0, "end_ms": 210}], "audio_ms": 2250.0, "decode_ms": 29.1, "rtf": 0.0129, "latency_ms": 29.1 }`
- **`asr.state`** (`bridge -> desktop`)
  `{ "mode": "ptt", "muted": false, "ptt_active": false, "language": "en", "vad_threshold": 0.5, "vad_off_threshold": 0.35, "silence_hangover_ms": 700, "in_speech": false, "rss_mb": 81.0 }`
- **`asr.pong`** (`bridge -> desktop`)
  `{ "ok": true, "mode": "ptt", "muted": false, "ptt_active": false, "mic_ready": true, "language": "en", "rss_mb": 81.2, "uptime_ms": 4120 }`
- **`asr.error`** (`bridge -> desktop`)
  `{ "code": "binary_missing" | "model_missing" | "load_error" | "mic_error" | "mic_silent" | "muted" | "bad_mode" | "bad_command" | "decode_error" | "daemon_exited", "message": "..." }`

### 3b. Speech Output (NeuTTS Mini 1)

See `tts/PROTOCOL.md` for full daemon semantics (`--daemon`, `SharedArrayBuffer` barge-in, 60 s idle `worker.terminate()`).

- **`tts.ready`** (`bridge -> desktop`, forwarded from NeuTTS)
  `{ "engine": "neutts-mini-1", "version": "2.0", "voice": "amelia", "voices": [{"id":"amelia","label":"Amelia (EN)","language":"en","license":"CC0-1.0","installed":true}], "rate": 1.0, "muted": false, "sample_rate": 24000, "channels": 1, "format": "s16le", "worker_loaded": false, "vendor_ok": true, "model_ok": true, "zh_g2p_installed": false, "idle_unload_ms": 60000, "rss_mb": 46.2 }`
- **`tts.chunk`** (`bridge -> desktop`)
  `{ "utterance_id": "tts_1", "chunk_index": 0, "sample_rate": 24000, "channels": 1, "format": "s16le", "pcm_b64": "...", "text": "Click Export PDF.", "duration_ms": 940.0, "voice": "amelia", "rate": 1.0 }`
- **`tts.done`** (`bridge -> desktop`)
  `{ "utterance_id": "tts_1", "audio_ms": 940.0, "synth_ms": 310.0, "load_ms": 95.6, "ttfa_ms": 221.0, "rtf": 0.28, "chunks": 1, "voice": "amelia", "rate": 1.0 }`
- **`tts.stopped`** (`bridge -> desktop`)
  `{ "utterance_id": "tts_1", "reason": "barge_in", "dropped_chunks": 1 }`
- **`tts.state`** (`bridge -> desktop`)
  `{ "state": "idle" | "loading" | "ready" | "speaking" | "unloaded" | "error", "worker_loaded": true, "loaded_voice": "amelia", "voice": "amelia", "rate": 1.0, "muted": false, "active_utterance_id": null, "queue_depth": 0, "idle_unload_ms": 60000, "zh_g2p_loaded": false, "rss_mb": 0.0 }`
- **`tts.pong`** (`bridge -> desktop`)
  `{ "ok": true, "worker_loaded": true, "voice": "amelia", "loaded_voice": "amelia", "rate": 1.0, "muted": false, "speaking": false, "queue_depth": 0, "rss_mb": 0.0, "uptime_ms": 0 }`
- **`tts.error`** (`bridge -> desktop`)
  `{ "code": "binary_missing" | "model_missing" | "voice_missing" | "zh_g2p_missing" | "bad_voice" | "bad_rate" | "bad_command" | "muted" | "hash_mismatch" | "load_error" | "synth_error" | "daemon_exited", "message": "..." }`

### 4. Actions, Overlays, and Results

- **`computer.commands`** (`bridge -> desktop`)
  - Every batch is already cleared by the synchronous safety gate.
  - Desktop MUST reject all actuating commands when `mode == "guide"` and return `ok: false, error: "guide_mode_readonly"`.
  ```json
  {
    "batch_id": "bat_0007",
    "route": "model",
    "mode": "act",
    "action_speed": "balanced",
    "coordinate_scale": "pixels",
    "source_frame_id": "frm_000123",
    "display_id": 1,
    "capture_width_px": 1728,
    "capture_height_px": 1117,
    "display_origin_x_pt": 0.0,
    "display_origin_y_pt": 0.0,
    "display_width_pt": 1728.0,
    "display_height_pt": 1117.0,
    "backing_scale": 2.0,
    "commands": [
      {
        "cmd_id": "cmd_1",
        "kind": "click",
        "button": "left",
        "x": 812,
        "y": 440,
        "clicks": 1
      }
    ]
  }
  ```
  Supported `kind` values:
  - `"move"`: `x`, `y`
  - `"click"` (`left_click`, `right_click`, `double_click`, `triple_click`, `middle_click` normalized to `click` with `button` and `clicks`): `x`, `y`, `button` (`"left" | "right" | "middle"`), `clicks` (`1..3`)
  - `"mouse_down"` / `"mouse_up"`: `x`, `y`, `button`
  - `"drag"`: `x`, `y`, `to_x`, `to_y`, `button` (optional `path`: `[[x,y], ...]`)
  - `"scroll"`: `x`, `y`, `delta_x`, `delta_y` (or `direction`: `"up" | "down" | "left" | "right"`, `amount`)
  - `"type"`: `text` (Unicode string)
  - `"key"`: `key` (single key name, e.g. `"Return"`, `"Escape"`, `"Tab"`)
  - `"hotkey"`: `keys` (e.g. `["Command", "b"]`)
  - `"wait"`: `ms`

- **`computer.command.results`** (`desktop -> bridge`)
  ```json
  {
    "batch_id": "bat_0007",
    "aborted": false,
    "abort_reason": "",
    "results": [
      {
        "cmd_id": "cmd_1",
        "ok": true,
        "dry_run": false,
        "error": "",
        "duration_ms": 18.4,
        "mapped_x_pt": 812.0,
        "mapped_y_pt": 440.0
      }
    ]
  }
  ```

- **`ink`** (`bridge -> desktop`)
  ```json
  {
    "ink_id": "ink_0003",
    "replace": false,
    "ttl_ms": 6000,
    "coordinate_scale": "pixels",
    "source_frame_id": "frm_000123",
    "display_id": 1,
    "capture_width_px": 1728,
    "capture_height_px": 1117,
    "display_origin_x_pt": 0.0,
    "display_origin_y_pt": 0.0,
    "display_width_pt": 1728.0,
    "display_height_pt": 1117.0,
    "backing_scale": 2.0,
    "primitives": [
      { "kind": "ellipse", "x": 812, "y": 440, "rx": 28, "ry": 18, "stroke": "#22C55E", "fill": "#22C55E22", "line_width": 2.5 },
      { "kind": "rect", "x": 760, "y": 410, "width": 104, "height": 60, "stroke": "#3B82F6", "fill": "", "line_width": 2.0 },
      { "kind": "arrow", "x": 700, "y": 380, "to_x": 790, "to_y": 428, "stroke": "#F59E0B", "line_width": 2.5 },
      { "kind": "label", "x": 640, "y": 356, "text": "Bold header", "fg_color": "#FFFFFF", "bg_color": "#111827E6" },
      { "kind": "pill", "x": 640, "y": 320, "text": "Step 1 of 3", "fg_color": "#FFFFFF", "bg_color": "#0F172AE6" },
      { "kind": "path", "points": [[100, 100], [160, 140], [220, 130]], "stroke": "#A855F7", "line_width": 2.0 },
      { "kind": "pulse", "x": 812, "y": 440, "radius": 24, "stroke": "#38BDF8" }
    ]
  }
  ```

- **`annotations.clear`** (`bridge -> desktop`)
  `{ "reason": "fast_command" | "new_turn" | "takeover" | "stop" | "user" }`

### 5. Safety Gate and Human Takeover

- **`safety.confirm_request`** (`bridge -> desktop`)
  ```json
  {
    "confirm_id": "cfm_0002",
    "batch_id": "bat_0008",
    "risk_tier": "tier2_confirm",
    "policy_rule": "safety_tier2_confirm",
    "policy_preset": "allow_all",
    "categories": ["safety_tier2_confirm"],
    "summary": "Delete files using rm -rf",
    "reason": "Matched destructive shell/delete rule.",
    "untrusted_screen_flag": false,
    "proposed_commands": [
      { "cmd_id": "cmd_1", "kind": "type", "text": "rm -rf ~/Downloads/old" }
    ],
    "timeout_ms": 30000,
    "default_decision": "reject",
    "expires_at_ms": 1798549601123
  }
  ```
  - On timeout or disconnect, the bridge ALWAYS enforces `reject` (fail-closed). High-stakes actions are never auto-approved.

- **`safety.confirm_response`** (`desktop -> bridge`)
  ```json
  {
    "confirm_id": "cfm_0002",
    "decision": "approve",
    "decided_by": "user"
  }
  ```
  `decision`: `"approve" | "reject" | "reject_and_stop"`.
  `decided_by`: `"user" | "timeout" | "takeover" | "disconnect"`.

- **`takeover.abort`** (`desktop -> bridge` or `bridge -> desktop`)
  ```json
  {
    "reason": "mouse_move" | "keypress" | "double_esc" | "hotkey_stop" | "hud_stop" | "user_takeover",
    "discarded_batch_id": "bat_0007",
    "delta_px": 14.2
  }
  ```
  When received by bridge, bridge immediately cancels any in-flight generation/dispatch, rejects pending `safety.confirm_request`s with `decided_by: "takeover"`, emits `annotations.clear` if requested, and transitions to `"paused"`.

### 6. Sandbox Policy and Task Spawner (Phase 4)

- **`policy.set`** (`desktop -> bridge`)
  `{ "preset": "guide_only" | "stay_on_site" | "app_scoped" | "read_only_browser" | "allow_all", "allowed_domains"?: [str], "blocked_domains"?: [str], "allowed_apps"?: [str], "max_steps"?: int, "allow_click"?: bool, "allow_type"?: bool, "allow_scroll"?: bool, "allow_hotkeys"?: bool, "allow_navigation"?: bool, "allow_app_switch"?: bool, "allow_downloads"?: bool, "allow_uploads"?: bool, "allow_external_comms"?: bool, "allow_shell"?: bool, "allow_file_delete"?: bool }`
- **`policy.get`** (`desktop -> bridge`)
  `{}`
- **`policy.status`** (`bridge -> desktop`)
  `{ "policy": { ...SandboxPolicy fields... } }`
- **`task.spawn`** (`desktop/CLI -> bridge`)
  `{ "goal": str, "kind": "turn" | "task", "policy"?: { ...SandboxPolicy fields... }, "max_steps"?: int }`
  Invalid `policy` JSON or an unknown preset fails closed with an `agent.text` error event (`role: "error"`) instead of falling back to the active policy.
- **`task.pause` / `task.resume` / `task.cancel` / `task.status`** (`desktop/CLI -> bridge`)
  `{ "task_id": "tsk_0001" }`
- **`task.steer`** (`desktop/CLI -> bridge`)
  `{ "task_id": "tsk_0001", "note": "use Q4 sheet instead" }`
- **`task.list`** (`desktop/CLI -> bridge` and `bridge -> desktop`)
  Request `{}`; response `{ "tasks": [TaskRecord, ...] }`.
- **`task.status`** (`bridge -> desktop`)
  `{ "task_id": "tsk_0001", "goal": str, "kind": "turn" | "task", "policy": {...}, "policy_preset": str, "step_count": int, "max_steps": int, "status": "queued" | "running" | "paused" | "confirming" | "completed" | "failed" | "blocked" | "cancelled", "last_summary": str, "created_at_ms": int, "updated_at_ms": int, "timeline"?: [{ "step": int, "ts_ms": int, "kind": str, "summary": str, "policy_rule": str, "ok": bool }] }`

Connections on `bridge.sock` that do not send `session.hello` are treated as ephemeral CLI callers, so disconnecting after `task.spawn` or `task.list` does not cancel active tasks or end the desktop session.

### 7. Audit Drawer Read API

- **`audit.request`** (`desktop -> bridge`)
  `{ "request_id": "aud_1", "limit": 50 }`
- **`audit.response`** (`bridge -> desktop`)
  `{ "request_id": "aud_1", "entries": [{ "id": 1, "ts_ms": 0, "session_id": "", "event_type": "", "route": "", "summary": "", "risk_tier": "", "decision": "", "latency_ms": 0.0, "ok": true }] }`
