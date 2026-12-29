"""Skydive-style full-duplex async session orchestrator for NOCA Dive."""

from __future__ import annotations

import asyncio
from collections import deque
import logging
import time
from typing import Any, Awaitable, Callable
import uuid

from . import __version__
from .fast_router import match_fast_command
from .gemma4_client import Gemma4Client, Gemma4Error
from .ledger import AuditLedger
from .loop_detect import detect_tool_call_loop
from .noca_adapter import (
    build_dive_tools,
    compact_history,
    computer_use_system_prompt,
    format_user_observation,
    translate_tool_calls,
)
from .protocol import (
    COORDINATE_SCALE_PIXELS,
    CoordinateContractError,
    CropMeta,
    FrameMeta,
    VALID_ACTION_SPEEDS,
    VALID_CONFIRM_DECISIONS,
    VALID_MODES,
    VALID_VOICE_MODES,
    now_ms,
)
from .safety import RISK_TIER2_BLOCK, RISK_TIER2_CONFIRM, screen_action_batch
from .server import BridgeClientConn
from .tinyasr_client import TinyAsrClient
from .tts_client import TtsClient

LOG = logging.getLogger("noca_dive_bridge.orchestrator")

BroadcastFn = Callable[[str, dict[str, Any], str], Awaitable[None]]


class SessionOrchestrator:
    """Coordinates live frames, TinyASR, dual-route fast commands, NOCA-1.2-E2B, safety gate, and SQLite audit."""

    def __init__(
        self,
        *,
        broadcast: BroadcastFn,
        ledger: AuditLedger,
        model_client: Gemma4Client,
        asr_client: TinyAsrClient | None = None,
        tts_client: TtsClient | None = None,
        confirm_timeout_ms: int = 30_000,
        command_timeout_s: float = 15.0,
        inspect_timeout_s: float = 5.0,
        dry_run: bool = False,
        max_task_steps: int = 24,
        model_spec_mode: str = "assistant",
    ) -> None:
        self._broadcast = broadcast
        self.ledger = ledger
        self.model_client = model_client
        self.asr_client = asr_client
        self.tts_client = tts_client
        self.confirm_timeout_ms = max(50, int(confirm_timeout_ms))
        self.command_timeout_s = command_timeout_s
        self.inspect_timeout_s = inspect_timeout_s
        self.max_task_steps = max(1, int(max_task_steps))
        self.model_spec_mode = model_spec_mode

        self.session_id = ""
        self.state = "idle"
        self.mode = "guide"
        self.action_speed = "balanced"
        self.voice_mode = "ptt"
        self.muted = False
        self.paused = False
        self.dry_run = dry_run
        self.model_ready = False
        self.asr_ready = False
        self.asr_degraded_reason = ""
        self.tts_ready = False
        self.tts_degraded_reason = ""
        self.tts_voice = "amelia"
        self.tts_rate = 1.0
        self.tts_muted = False
        self.tts_speaking = False
        self.active_task = ""
        self.active_batch_id = ""
        self.last_route = ""
        self.last_latency_ms = 0.0
        self.vlm_calls = 0
        self.fast_commands = 0
        self.dropped_stale_frames = 0
        self.warning = ""

        # Latest-frame overwrite slot (drops stale frames instead of queuing lag).
        self._latest_frame: FrameMeta | None = None
        self._frame_consumed = True
        self._frame_event = asyncio.Event()
        self._frame_seq = 0

        # Active async loop and awaiting futures.
        self._task_runner: asyncio.Task[None] | None = None
        self._pending_confirms: dict[str, asyncio.Future[tuple[str, str]]] = {}
        self._pending_results: dict[str, asyncio.Future[dict[str, Any]]] = {}
        self._pending_inspects: dict[str, asyncio.Future[CropMeta | None]] = {}
        self._recent_tool_sigs: list[str] = []
        self._previous_ops: list[str] = []
        self._messages: list[dict[str, Any]] = []
        self._screen_text_hints: deque[str] = deque(maxlen=8)
        self._last_asr_partial = ""
        self._connected_clients: set[BridgeClientConn] = set()
        self.permissions: dict[str, bool] = {}

    def health_snapshot(self) -> dict[str, Any]:
        degraded: list[str] = []
        if not self.model_ready:
            degraded.append("model_unavailable")
        if not self.asr_ready:
            degraded.append("asr_unavailable")
        if not self.tts_ready:
            degraded.append("tts_unavailable")
        return {
            "ok": True,
            "service": "noca-dive-bridge",
            "version": __version__,
            "model_ready": self.model_ready,
            "asr_ready": self.asr_ready,
            "tts_ready": self.tts_ready,
            "session_active": bool(self.session_id),
            "degraded": degraded,
        }

    def status_snapshot(self) -> dict[str, Any]:
        return {
            "state": self.state,
            "mode": self.mode,
            "action_speed": self.action_speed,
            "voice_mode": self.voice_mode,
            "muted": self.muted,
            "paused": self.paused,
            "dry_run": self.dry_run,
            "model_ready": self.model_ready,
            "asr_ready": self.asr_ready,
            "asr_degraded_reason": self.asr_degraded_reason,
            "tts_ready": self.tts_ready,
            "tts_degraded_reason": self.tts_degraded_reason,
            "tts_voice": self.tts_voice,
            "tts_rate": self.tts_rate,
            "tts_muted": self.tts_muted,
            "tts_speaking": self.tts_speaking,
            "active_task": self.active_task,
            "queue_depth": 1 if (self._latest_frame is not None and not self._frame_consumed) else 0,
            "dropped_stale_frames": self.dropped_stale_frames,
            "last_route": self.last_route,
            "last_latency_ms": round(self.last_latency_ms, 2),
            "vlm_calls": self.vlm_calls,
            "fast_commands": self.fast_commands,
            "active_batch_id": self.active_batch_id,
            "warning": self.warning,
            "permissions": dict(self.permissions),
        }

    async def refresh_model_ready(self) -> bool:
        self.model_ready = await self.model_client.is_ready()
        return self.model_ready

    async def _emit(self, event_type: str, payload: dict[str, Any]) -> None:
        await self._broadcast(event_type, payload, self.session_id)

    async def _emit_status(self) -> None:
        await self._emit("status.update", self.status_snapshot())

    async def handle_asr_event(self, event_type: str, payload: dict[str, Any]) -> None:
        if event_type == "asr.ready":
            self.asr_ready = True
            self.asr_degraded_reason = ""
        elif event_type == "asr.error":
            code = str(payload.get("code", ""))
            # Dead-mic alert warns the user without falsely marking an active daemon disconnected.
            if code != "mic_silent":
                self.asr_ready = False
            self.asr_degraded_reason = str(payload.get("message", "TinyASR unavailable"))
        elif event_type == "asr.partial":
            self._last_asr_partial = str(payload.get("text", ""))
        elif event_type == "asr.vad" and payload.get("event") == "speech_start" and not self.muted:
            if self.tts_client is not None and self.tts_speaking:
                await self.tts_client.stop_speaking("vad_barge_in")
        await self._emit(event_type, payload)
        await self._emit_status()

        if event_type == "asr.final" and not self.muted:
            text = str(payload.get("text", "")).strip()
            if text:
                await self._handle_user_utterance(
                    text,
                    source="voice",
                    utterance_id=str(payload.get("utterance_id", "")),
                )

    async def handle_tts_event(self, event_type: str, payload: dict[str, Any]) -> None:
        if event_type == "tts.ready":
            self.tts_ready = True
            self.tts_degraded_reason = ""
            if isinstance(payload.get("voice"), str):
                self.tts_voice = payload["voice"]
            if isinstance(payload.get("rate"), (int, float)):
                self.tts_rate = float(payload["rate"])
            if "muted" in payload:
                self.tts_muted = bool(payload["muted"])
        elif event_type == "tts.state":
            if isinstance(payload.get("voice"), str):
                self.tts_voice = payload["voice"]
            if isinstance(payload.get("rate"), (int, float)):
                self.tts_rate = float(payload["rate"])
            if "muted" in payload:
                self.tts_muted = bool(payload["muted"])
            self.tts_speaking = payload.get("state") == "speaking"
        elif event_type == "tts.chunk":
            self.tts_speaking = True
        elif event_type in {"tts.done", "tts.stopped"}:
            self.tts_speaking = False
        elif event_type == "tts.error":
            code = str(payload.get("code", ""))
            if code in {"binary_missing", "model_missing", "daemon_not_running", "connect_failed", "daemon_exited"}:
                self.tts_ready = False
            self.tts_degraded_reason = str(payload.get("message", "NeuTTS unavailable"))
            self.tts_speaking = False
        await self._emit(event_type, payload)
        if event_type != "tts.chunk":
            await self._emit_status()

    async def _speak_if_enabled(self, text: str, *, reason: str, interrupt: bool = False) -> None:
        if self.tts_client is None or not self.tts_ready or self.tts_muted or not text.strip():
            return
        utt_id = f"tts_{uuid.uuid4().hex[:8]}"
        sent = await self.tts_client.speak(text, utterance_id=utt_id, interrupt=interrupt)
        if sent and self.session_id:
            self.ledger.log_event(
                session_id=self.session_id,
                event_type="tts.speak",
                route="tts",
                summary=f"[{reason}] {text[:240]}",
                metadata={"utterance_id": utt_id, "voice": self.tts_voice, "rate": self.tts_rate},
            )

    async def handle_client_event(self, conn: BridgeClientConn, event: dict[str, Any]) -> None:
        self._connected_clients.add(conn)
        ev_type = event["type"]
        payload = event["payload"]

        if ev_type == "session.hello":
            await self._on_session_hello(conn, payload)
        elif ev_type == "session.control":
            await self._on_session_control(payload)
        elif ev_type == "session.end":
            await self._end_session(str(payload.get("reason", "user_stop")))
        elif ev_type == "frame.capture":
            self._on_frame_capture(payload)
        elif ev_type == "inspect.result":
            self._on_inspect_result(payload)
        elif ev_type == "input.text.append":
            text = str(payload.get("text", "")).strip()
            if text and payload.get("submit", True):
                await self._handle_user_utterance(
                    text,
                    source=str(payload.get("source", "typed")),
                    utterance_id=str(payload.get("input_id", "")),
                )
        elif ev_type == "computer.command.results":
            self._on_command_results(payload)
        elif ev_type == "safety.confirm_response":
            self._on_confirm_response(payload)
        elif ev_type == "takeover.abort":
            await self._on_takeover_abort(payload)
        elif ev_type == "audit.request":
            req_id = str(payload.get("request_id", ""))
            limit = int(payload.get("limit", 50))
            entries = self.ledger.recent_entries(limit=limit, session_id=self.session_id or None)
            await conn.send("audit.response", {"request_id": req_id, "entries": entries}, self.session_id)
        else:
            await conn.send(
                "agent.text",
                {"role": "warning", "text": f"Unknown IPC event ignored: {ev_type}"},
                self.session_id,
            )

    async def handle_client_disconnect(self, conn: BridgeClientConn) -> None:
        self._connected_clients.discard(conn)
        if not self._connected_clients:
            self._reject_all_confirmations("disconnect")
            await self._cancel_active_task("client_disconnect")
            if self.session_id:
                self.ledger.end_session(self.session_id, "client_disconnect")

    async def _on_session_hello(self, conn: BridgeClientConn, payload: dict[str, Any]) -> None:
        mode = str(payload.get("mode", self.mode)).lower()
        if mode in VALID_MODES:
            self.mode = mode
        speed = str(payload.get("action_speed", self.action_speed)).lower()
        if speed in VALID_ACTION_SPEEDS:
            self.action_speed = speed
        vmode = str(payload.get("voice_mode", self.voice_mode)).lower()
        if vmode in VALID_VOICE_MODES:
            self.voice_mode = vmode
        if "dry_run" in payload:
            self.dry_run = bool(payload["dry_run"])
        perms = payload.get("permissions")
        if isinstance(perms, dict):
            self.permissions = {
                str(k): bool(v)
                for k, v in perms.items()
                if k in {"screen_recording", "accessibility", "microphone"}
            }

        if not self.session_id:
            self.session_id = f"sess_{uuid.uuid4().hex[:12]}"
            self.ledger.start_session(
                session_id=self.session_id,
                mode=self.mode,
                voice_mode=self.voice_mode,
                action_speed=self.action_speed,
                dry_run=self.dry_run,
                model_name=self.model_client.model_name,
            )
            self.ledger.log_event(
                session_id=self.session_id,
                event_type="session.created",
                summary=f"Session started (mode={self.mode}, dry_run={self.dry_run})",
                route="control",
            )

        await self.refresh_model_ready()
        if self.asr_client is not None:
            self.asr_ready = self.asr_client.ready
            self.asr_degraded_reason = self.asr_client.degraded_reason
        if self.tts_client is not None:
            self.tts_ready = self.tts_client.ready
            self.tts_degraded_reason = self.tts_client.degraded_reason
            self.tts_voice = self.tts_client.voice
            self.tts_rate = self.tts_client.rate
            self.tts_muted = self.tts_client.muted

        created = {
            "session_id": self.session_id,
            "mode": self.mode,
            "action_speed": self.action_speed,
            "voice_mode": self.voice_mode,
            "muted": self.muted,
            "dry_run": self.dry_run,
            "coordinate_scale": COORDINATE_SCALE_PIXELS,
            "model": {
                "name": self.model_client.model_name,
                "spec_mode": self.model_spec_mode,
                "ready": self.model_ready,
                "endpoint": self.model_client.base_url,
                "context_policy": "physics_only",
                "thinking": True,
            },
            "asr": {
                "engine": "tinyasr",
                "ready": self.asr_ready,
                "degraded_reason": self.asr_degraded_reason,
            },
            "tts": {
                "engine": "neutts-mini-1",
                "ready": self.tts_ready,
                "voice": self.tts_voice,
                "rate": self.tts_rate,
                "muted": self.tts_muted,
                "degraded_reason": self.tts_degraded_reason,
            },
            "safety": {
                "confirm_timeout_ms": self.confirm_timeout_ms,
                "default_decision": "reject",
            },
            "retention": {
                "raw_video": False,
                "raw_frames": False,
                "raw_audio": False,
            },
        }
        await conn.send("session.created", created, self.session_id)
        await self._emit_status()

    async def _on_session_control(self, payload: dict[str, Any]) -> None:
        action = str(payload.get("action", "")).strip()
        value = payload.get("value")

        if action == "set_mode" and str(value) in VALID_MODES:
            self.mode = str(value)
            if self.mode == "guide":
                await self._cancel_active_task("switched_to_guide")
        elif action == "set_action_speed" and str(value) in VALID_ACTION_SPEEDS:
            self.action_speed = str(value)
        elif action == "set_voice_mode" and str(value) in VALID_VOICE_MODES:
            self.voice_mode = str(value)
            if self.asr_client is not None:
                await self.asr_client.send_command("set_mode", mode=self.voice_mode)
        elif action in {"start_ptt", "stop_ptt"}:
            if action == "start_ptt" and self.tts_client is not None and self.tts_speaking:
                await self.tts_client.stop_speaking("ptt_barge_in")
            if self.asr_client is not None:
                await self.asr_client.send_command(action)
            self.state = "listening" if action == "start_ptt" else ("paused" if self.paused else "idle")
        elif action == "mute":
            self.muted = True
            if self.asr_client is not None:
                await self.asr_client.send_command("mute")
        elif action == "unmute":
            self.muted = False
            if self.asr_client is not None:
                await self.asr_client.send_command("unmute")
        elif action == "pause":
            self.paused = True
            self.state = "paused"
            if self.tts_client is not None:
                await self.tts_client.stop_speaking("pause")
            await self._cancel_active_task("paused")
        elif action == "resume":
            self.paused = False
            self.state = "idle"
        elif action == "stop":
            self.paused = False
            self.state = "idle"
            self.active_task = ""
            if self.tts_client is not None:
                await self.tts_client.stop_speaking("stop")
            self._reject_all_confirmations("takeover")
            await self._cancel_active_task("user_stop")
            await self._emit("annotations.clear", {"reason": "stop"})
        elif action == "clear_annotations":
            await self._emit("annotations.clear", {"reason": "user"})
        elif action == "reset_task":
            self._previous_ops.clear()
            self._messages.clear()
            self._recent_tool_sigs.clear()
            self.active_task = ""
            await self._emit("annotations.clear", {"reason": "new_turn"})
        elif action == "set_asr_bias" and isinstance(value, (list, dict)):
            if self.asr_client is not None:
                if isinstance(value, list):
                    await self.asr_client.set_bias(terms=[str(t) for t in value])
                else:
                    terms = value.get("terms")
                    await self.asr_client.set_bias(
                        terms=[str(t) for t in terms] if isinstance(terms, list) else None,
                        title=str(value["title"]) if "title" in value else None,
                        description=str(value["description"]) if "description" in value else None,
                        caption=str(value["caption"]) if "caption" in value else None,
                        score=float(value["score"]) if "score" in value else None,
                    )
        elif action == "set_tts_voice" and isinstance(value, str) and value.strip():
            self.tts_voice = value.strip()
            if self.tts_client is not None:
                await self.tts_client.set_voice(self.tts_voice)
        elif action == "set_tts_rate" and isinstance(value, (int, float)) and not isinstance(value, bool):
            self.tts_rate = max(0.75, min(1.75, float(value)))
            if self.tts_client is not None:
                await self.tts_client.set_rate(self.tts_rate)
        elif action == "tts_mute":
            self.tts_muted = True
            self.tts_speaking = False
            if self.tts_client is not None:
                await self.tts_client.mute()
        elif action == "tts_unmute":
            self.tts_muted = False
            if self.tts_client is not None:
                await self.tts_client.unmute()
        elif action == "tts_stop":
            self.tts_speaking = False
            if self.tts_client is not None:
                await self.tts_client.stop_speaking("user_stop")
        elif action == "update_permissions" and isinstance(value, dict):
            self.permissions = {
                str(k): bool(v)
                for k, v in value.items()
                if k in {"screen_recording", "accessibility", "microphone"}
            }
        elif action == "ping":
            pass
        else:
            return

        self.ledger.log_event(
            session_id=self.session_id,
            event_type="session.control",
            route="fast",
            summary=f"control:{action}" + (f"={value}" if value is not None else ""),
        )
        await self._emit_status()

    async def _end_session(self, reason: str) -> None:
        self._reject_all_confirmations("disconnect")
        await self._cancel_active_task(reason)
        if self.session_id:
            self.ledger.end_session(self.session_id, reason)
        await self._emit("session.end", {"reason": reason})
        self.session_id = ""
        self.state = "idle"

    def _on_frame_capture(self, payload: dict[str, Any]) -> None:
        try:
            frame = FrameMeta.from_payload(payload)
        except (CoordinateContractError, ValueError) as exc:
            self.warning = f"Rejected invalid frame.capture: {exc}"
            LOG.warning("%s", self.warning)
            return
        if not self._frame_consumed and self._latest_frame is not None:
            self.dropped_stale_frames += 1
        self._latest_frame = frame
        self._frame_consumed = False
        self._frame_seq += 1
        # Optional untrusted text hint if OCR/accessibility summary passed alongside frame.
        hint = payload.get("screen_text_hint")
        if isinstance(hint, str) and hint.strip():
            self._screen_text_hints.append(hint.strip()[:1000])
        self._frame_event.set()

    def _on_inspect_result(self, payload: dict[str, Any]) -> None:
        inspect_id = str(payload.get("inspect_id", ""))
        fut = self._pending_inspects.pop(inspect_id, None)
        if fut is None or fut.done():
            return
        if not payload.get("ok", False):
            fut.set_result(None)
            return
        try:
            fut.set_result(CropMeta.from_payload(payload))
        except (CoordinateContractError, ValueError) as exc:
            LOG.warning("invalid inspect.result %s: %s", inspect_id, exc)
            fut.set_result(None)

    def _on_command_results(self, payload: dict[str, Any]) -> None:
        batch_id = str(payload.get("batch_id", ""))
        fut = self._pending_results.pop(batch_id, None)
        if fut is not None and not fut.done():
            fut.set_result(payload)

    def _on_confirm_response(self, payload: dict[str, Any]) -> None:
        confirm_id = str(payload.get("confirm_id", ""))
        decision = str(payload.get("decision", "reject")).lower()
        decided_by = str(payload.get("decided_by", "user")).lower()
        if decision not in VALID_CONFIRM_DECISIONS:
            decision = "reject"
        fut = self._pending_confirms.pop(confirm_id, None)
        if fut is not None and not fut.done():
            fut.set_result((decision, decided_by))

    async def _on_takeover_abort(self, payload: dict[str, Any]) -> None:
        reason = str(payload.get("reason", "user_takeover"))
        delta_px = float(payload.get("delta_px", 0.0))
        discarded = self.active_batch_id
        if self.tts_client is not None:
            await self.tts_client.stop_speaking(f"takeover:{reason}")
        self._reject_all_confirmations("takeover")
        self._abort_pending_results(reason)
        await self._cancel_active_task(f"takeover:{reason}")
        self.paused = True
        self.state = "paused"
        self.warning = f"Paused after human takeover ({reason})."
        self.ledger.log_event(
            session_id=self.session_id,
            event_type="takeover.abort",
            route="fast",
            summary=f"Takeover abort ({reason}, delta_px={delta_px:.1f}, discarded={discarded})",
            decision="aborted",
        )
        await self._emit_status()

    def _reject_all_confirmations(self, decided_by: str) -> None:
        for cid, fut in list(self._pending_confirms.items()):
            if not fut.done():
                fut.set_result(("reject", decided_by))
            self._pending_confirms.pop(cid, None)

    def _abort_pending_results(self, reason: str) -> None:
        for bid, fut in list(self._pending_results.items()):
            if not fut.done():
                fut.set_result({"batch_id": bid, "aborted": True, "abort_reason": reason, "results": []})
            self._pending_results.pop(bid, None)
        for iid, fut in list(self._pending_inspects.items()):
            if not fut.done():
                fut.set_result(None)
            self._pending_inspects.pop(iid, None)

    async def _cancel_active_task(self, reason: str) -> None:
        task = self._task_runner
        if task is not None and not task.done():
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass
        self._task_runner = None
        self.active_batch_id = ""
        if self.state in {"thinking", "acting", "confirming"}:
            self.state = "paused" if self.paused else "idle"
        LOG.debug("cancelled active task: %s", reason)

    async def _handle_user_utterance(self, text: str, *, source: str, utterance_id: str) -> None:
        t0 = time.monotonic()
        if not self.session_id:
            self.session_id = f"sess_{uuid.uuid4().hex[:12]}"
            self.ledger.start_session(
                session_id=self.session_id,
                mode=self.mode,
                voice_mode=self.voice_mode,
                action_speed=self.action_speed,
                dry_run=self.dry_run,
                model_name=self.model_client.model_name,
            )

        fast = match_fast_command(text)
        if fast is not None:
            await self._execute_fast_command(fast, raw_text=text, source=source, t0=t0)
            return

        if self.paused and source == "voice":
            await self._emit(
                "agent.text",
                {"role": "status", "text": "Session is paused. Say 'resume' or press Resume to act."},
            )
            return

        # Model route (cancel prior loop before launching new task).
        await self._cancel_active_task("superseded_by_new_input")
        self.paused = False
        self.active_task = text
        self.last_route = "model"
        self._recent_tool_sigs.clear()
        self._previous_ops.clear()
        self._messages = [{"role": "system", "content": computer_use_system_prompt(self.mode)}]
        self.ledger.log_event(
            session_id=self.session_id,
            event_type="task.start",
            route="model",
            summary=f"[{source}] {text[:300]}",
        )
        self._task_runner = asyncio.create_task(
            self._run_task_loop(text),
            name=f"noca-task-{utterance_id or 'live'}",
        )

    async def _execute_fast_command(self, fast: Any, *, raw_text: str, source: str, t0: float) -> None:
        self.fast_commands += 1
        self.last_route = "fast"

        if fast.control_action:
            await self._on_session_control({"action": fast.control_action, "value": fast.control_value})
        if fast.clear_annotations:
            await self._emit("annotations.clear", {"reason": "fast_command"})

        cmd_dispatched = False
        if fast.computer_command is not None:
            if self.mode == "guide":
                await self._emit(
                    "agent.text",
                    {"role": "warning", "text": "Guide mode is read-only; switch to Act mode to scroll."},
                )
            else:
                batch_id = f"fast_{uuid.uuid4().hex[:8]}"
                frame = self._latest_frame
                coord_meta = (
                    frame.coord_header()
                    if frame is not None
                    else {
                        "coordinate_scale": COORDINATE_SCALE_PIXELS,
                        "source_frame_id": "",
                        "capture_width_px": 1,
                        "capture_height_px": 1,
                        "display_id": 0,
                        "display_origin_x_pt": 0.0,
                        "display_origin_y_pt": 0.0,
                        "display_width_pt": 1.0,
                        "display_height_pt": 1.0,
                        "backing_scale": 1.0,
                    }
                )
                await self._emit(
                    "computer.commands",
                    {
                        "batch_id": batch_id,
                        "route": "fast",
                        "mode": self.mode,
                        "action_speed": self.action_speed,
                        **coord_meta,
                        "commands": [fast.computer_command],
                    },
                )
                cmd_dispatched = True

        latency_ms = (time.monotonic() - t0) * 1000.0
        self.last_latency_ms = latency_ms
        if fast.message:
            await self._emit("agent.text", {"role": "status", "text": fast.message})
        self.ledger.log_event(
            session_id=self.session_id,
            event_type="fast_command",
            route="fast",
            summary=f"[{source}] {raw_text} -> {fast.name} (dispatched={cmd_dispatched})",
            latency_ms=latency_ms,
        )
        self.ledger.log_latency(
            session_id=self.session_id,
            stage="fast_dispatch",
            route="fast",
            latency_ms=latency_ms,
            detail=fast.name,
        )
        await self._emit_status()

    async def _wait_for_frame(self, timeout_s: float = 3.0) -> FrameMeta | None:
        if self._latest_frame is not None and not self._frame_consumed:
            self._frame_consumed = True
            return self._latest_frame
        if self._latest_frame is not None:
            return self._latest_frame
        self._frame_event.clear()
        try:
            await asyncio.wait_for(self._frame_event.wait(), timeout=timeout_s)
        except asyncio.TimeoutError:
            return None
        self._frame_consumed = True
        return self._latest_frame

    async def _request_confirmation(
        self,
        *,
        batch_id: str,
        risk_tier: str,
        categories: list[str],
        reasons: list[str],
        summary: str,
        untrusted_screen_flag: bool,
        commands: list[dict[str, Any]],
    ) -> tuple[str, str]:
        confirm_id = f"cfm_{uuid.uuid4().hex[:8]}"
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[tuple[str, str]] = loop.create_future()
        self._pending_confirms[confirm_id] = fut
        self.state = "confirming"
        await self._emit_status()
        await self._emit(
            "safety.confirm_request",
            {
                "confirm_id": confirm_id,
                "batch_id": batch_id,
                "risk_tier": risk_tier,
                "categories": categories,
                "summary": summary,
                "reason": " ".join(reasons),
                "untrusted_screen_flag": untrusted_screen_flag,
                "proposed_commands": commands,
                "timeout_ms": self.confirm_timeout_ms,
                "default_decision": "reject",
                "expires_at_ms": now_ms() + self.confirm_timeout_ms,
            },
        )
        await self._speak_if_enabled(f"Approval needed. {summary}", reason="safety_confirm", interrupt=True)
        try:
            decision, decided_by = await asyncio.wait_for(fut, timeout=self.confirm_timeout_ms / 1000.0)
        except asyncio.TimeoutError:
            self._pending_confirms.pop(confirm_id, None)
            decision, decided_by = ("reject", "timeout")

        self.ledger.log_confirmation(
            confirm_id=confirm_id,
            session_id=self.session_id,
            batch_id=batch_id,
            risk_tier=risk_tier,
            categories=categories,
            summary=summary,
            untrusted_screen_flag=untrusted_screen_flag,
            decision=decision,
            decided_by=decided_by,
        )
        return decision, decided_by

    async def _run_task_loop(self, goal: str) -> None:
        pending_crop: CropMeta | None = None
        try:
            for step_idx in range(self.max_task_steps):
                if self.paused:
                    break
                frame = await self._wait_for_frame(timeout_s=3.0)
                if frame is None:
                    self.warning = "Waiting for screen frame from desktop client."
                    await self._emit("agent.text", {"role": "warning", "text": self.warning})
                    self.state = "idle"
                    await self._emit_status()
                    return

                self._frame_consumed = True
                self.state = "thinking"
                await self._emit_status()

                state_id = f"st_{frame.frame_id}_{step_idx}"
                had_crop = pending_crop is not None
                user_parts = format_user_observation(
                    task_goal=goal,
                    frame=frame,
                    state_id=state_id,
                    previous_ops=self._previous_ops,
                    crop=pending_crop,
                )
                pending_crop = None
                self._messages.append({"role": "user", "content": user_parts})
                self._messages = compact_history(self._messages, frame=frame)

                t0 = time.monotonic()
                try:
                    result = await self.model_client.chat(
                        messages=self._messages,
                        tools=build_dive_tools(mode=self.mode),
                        vision_tier=1120 if had_crop else 560,
                        priority=0,
                        stream=True,
                    )
                except Gemma4Error as exc:
                    self.model_ready = False
                    self.state = "error"
                    self.warning = str(exc)
                    await self._emit("agent.text", {"role": "error", "text": f"Model error: {exc}"})
                    self.ledger.log_event(
                        session_id=self.session_id,
                        event_type="model.error",
                        route="model",
                        summary=str(exc),
                        ok=False,
                    )
                    await self._emit_status()
                    return

                self.model_ready = True
                self.vlm_calls += 1
                self.last_latency_ms = result.latency_ms
                self.ledger.log_latency(
                    session_id=self.session_id,
                    stage="model_turn",
                    route="model",
                    latency_ms=result.latency_ms,
                    detail=result.finish_reason,
                )

                if result.loop_aborted:
                    self.warning = f"Stopped runaway model repetition ({result.loop_kind})."
                    await self._emit("agent.text", {"role": "warning", "text": self.warning})
                    self.ledger.log_event(
                        session_id=self.session_id,
                        event_type="loop_detected",
                        route="model",
                        summary=self.warning,
                        latency_ms=result.latency_ms,
                        ok=False,
                    )
                    self.state = "idle"
                    await self._emit_status()
                    return

                try:
                    turn = translate_tool_calls(
                        result.output.tool_calls,
                        frame=frame,
                        fallback_content=result.output.content,
                    )
                except (CoordinateContractError, ValueError) as exc:
                    self.warning = f"Rejected invalid model action: {exc}"
                    await self._emit("agent.text", {"role": "warning", "text": self.warning})
                    self.ledger.log_event(
                        session_id=self.session_id,
                        event_type="contract_rejected",
                        route="model",
                        summary=str(exc),
                        ok=False,
                    )
                    self.state = "idle"
                    await self._emit_status()
                    return

                self._recent_tool_sigs.extend(turn.tool_signatures)
                tloop = detect_tool_call_loop(self._recent_tool_sigs)
                if tloop.detected:
                    self.warning = "Stopped repeated identical tool calls."
                    await self._emit("agent.text", {"role": "warning", "text": self.warning})
                    self.state = "idle"
                    await self._emit_status()
                    return

                # Record assistant turn cleanly in history (metadata text only, zero image duplication).
                self._messages.append({
                    "role": "assistant",
                    "content": turn.agent_text or "",
                    "tool_calls": result.output.tool_calls,
                })

                if turn.ink_primitives:
                    await self._emit(
                        "ink",
                        {
                            "ink_id": f"ink_{uuid.uuid4().hex[:8]}",
                            "replace": turn.ink_replace,
                            "ttl_ms": turn.ink_ttl_ms,
                            **frame.coord_header(),
                            "primitives": turn.ink_primitives,
                        },
                    )
                    self._previous_ops.append(f"drew {len(turn.ink_primitives)} ink annotation(s)")

                if turn.agent_text:
                    await self._emit("agent.text", {"role": "coach", "text": turn.agent_text})
                    await self._speak_if_enabled(turn.agent_text, reason="coach", interrupt=True)

                if turn.inspect_requests:
                    req = turn.inspect_requests[0]
                    inspect_id = f"ins_{uuid.uuid4().hex[:8]}"
                    req["inspect_id"] = inspect_id
                    loop = asyncio.get_running_loop()
                    fut: asyncio.Future[CropMeta | None] = loop.create_future()
                    self._pending_inspects[inspect_id] = fut
                    await self._emit("inspect.request", req)
                    try:
                        pending_crop = await asyncio.wait_for(fut, timeout=self.inspect_timeout_s)
                    except asyncio.TimeoutError:
                        self._pending_inspects.pop(inspect_id, None)
                        pending_crop = None
                    self._previous_ops.append(f"inspected ({req['x']},{req['y']},{req['width']}x{req['height']})")
                    continue

                if turn.computer_commands:
                    if self.mode == "guide":
                        self.warning = "Guide mode blocked actuating command(s)."
                        await self._emit(
                            "agent.text",
                            {"role": "warning", "text": self.warning},
                        )
                        self.ledger.log_event(
                            session_id=self.session_id,
                            event_type="guide_mode_rejected",
                            route="model",
                            summary=f"Rejected {len(turn.computer_commands)} command(s) in Guide mode",
                            decision="rejected",
                        )
                        break

                    batch_id = f"bat_{uuid.uuid4().hex[:8]}"
                    verdict = screen_action_batch(
                        turn.computer_commands,
                        model_reason=f"{result.output.reasoning}\n{turn.agent_text}",
                        screen_text="\n".join(self._screen_text_hints),
                        user_utterance=goal,
                        mode=self.mode,
                    )
                    if verdict.risk_tier == RISK_TIER2_BLOCK:
                        self.state = "blocked"
                        self.warning = verdict.summary
                        self.ledger.log_confirmation(
                            confirm_id=f"blk_{uuid.uuid4().hex[:8]}",
                            session_id=self.session_id,
                            batch_id=batch_id,
                            risk_tier=verdict.risk_tier,
                            categories=verdict.categories,
                            summary=verdict.summary,
                            untrusted_screen_flag=verdict.untrusted_screen_flag,
                            decision="reject",
                            decided_by="safety_gate",
                        )
                        self.ledger.log_event(
                            session_id=self.session_id,
                            event_type="safety.blocked",
                            route="model",
                            summary=verdict.summary,
                            risk_tier=verdict.risk_tier,
                            decision="blocked",
                            ok=False,
                        )
                        await self._emit("agent.text", {"role": "warning", "text": verdict.summary})
                        await self._emit_status()
                        return

                    if verdict.risk_tier == RISK_TIER2_CONFIRM:
                        decision, decided_by = await self._request_confirmation(
                            batch_id=batch_id,
                            risk_tier=verdict.risk_tier,
                            categories=verdict.categories,
                            reasons=verdict.reasons,
                            summary=verdict.summary,
                            untrusted_screen_flag=verdict.untrusted_screen_flag,
                            commands=turn.computer_commands,
                        )
                        if decision != "approve" or decided_by != "user":
                            msg = f"Action rejected ({decided_by})."
                            self.warning = msg
                            self.ledger.log_event(
                                session_id=self.session_id,
                                event_type="safety.rejected",
                                route="model",
                                summary=f"{verdict.summary} -> {decision} ({decided_by})",
                                risk_tier=verdict.risk_tier,
                                decision=decision,
                                ok=False,
                            )
                            await self._emit("agent.text", {"role": "warning", "text": msg})
                            if decision == "reject_and_stop":
                                self.paused = True
                                self.state = "paused"
                            else:
                                self.state = "idle"
                            await self._emit_status()
                            return

                    self.state = "acting"
                    self.active_batch_id = batch_id
                    if verdict.needs_confirmation:
                        self.ledger.log_event(
                            session_id=self.session_id,
                            event_type="safety.approved",
                            route="model",
                            summary=f"Approved {verdict.summary}",
                            risk_tier=verdict.risk_tier,
                            decision="approve",
                        )
                    await self._emit_status()

                    loop = asyncio.get_running_loop()
                    res_fut: asyncio.Future[dict[str, Any]] = loop.create_future()
                    self._pending_results[batch_id] = res_fut
                    await self._emit(
                        "computer.commands",
                        {
                            "batch_id": batch_id,
                            "route": "model",
                            "mode": self.mode,
                            "action_speed": self.action_speed,
                            **frame.coord_header(),
                            "commands": turn.computer_commands,
                        },
                    )
                    try:
                        cmd_res = await asyncio.wait_for(res_fut, timeout=self.command_timeout_s)
                    except asyncio.TimeoutError:
                        self._pending_results.pop(batch_id, None)
                        cmd_res = {"batch_id": batch_id, "aborted": True, "abort_reason": "timeout", "results": []}
                    self.active_batch_id = ""
                    step_ms = (time.monotonic() - t0) * 1000.0
                    self.last_latency_ms = step_ms

                    aborted = bool(cmd_res.get("aborted", False))
                    ok_all = (not aborted) and all(bool(r.get("ok", False)) for r in cmd_res.get("results", []))
                    self.ledger.log_event(
                        session_id=self.session_id,
                        event_type="computer.commands",
                        route="model",
                        summary=f"Executed {len(turn.computer_commands)} cmd(s) ok={ok_all} aborted={aborted}",
                        risk_tier=verdict.risk_tier,
                        decision="approved" if verdict.needs_confirmation else "allowed",
                        latency_ms=step_ms,
                        ok=ok_all,
                        metadata={
                            "batch_id": batch_id,
                            "coordinate_scale": COORDINATE_SCALE_PIXELS,
                            "frame_id": frame.frame_id,
                            "capture_width_px": frame.capture_width_px,
                            "capture_height_px": frame.capture_height_px,
                            "aborted": aborted,
                            "commands": [
                                {k: v for k, v in c.items() if k in {"cmd_id", "kind", "x", "y", "button", "clicks", "direction"}}
                                for c in turn.computer_commands
                            ],
                        },
                    )
                    self._previous_ops.append(
                        f"ran {len(turn.computer_commands)} action(s) on {frame.frame_id} ok={ok_all}"
                    )
                    if aborted:
                        self.state = "paused"
                        await self._emit_status()
                        return
                    if turn.terminated:
                        # Handle NOCA-1.2 TOOL-ITS quirk: wait for next check only if failed; else finish cleanly.
                        break
                    await asyncio.sleep(0.05)
                    continue

                if turn.wait_seconds > 0:
                    await asyncio.sleep(turn.wait_seconds)
                    self._previous_ops.append(f"waited {turn.wait_seconds:.1f}s")
                    continue

                if turn.terminated or turn.request_fresh_screenshot is False:
                    break

            self.state = "paused" if self.paused else "idle"
            await self._emit_status()
        except asyncio.CancelledError:
            self.active_batch_id = ""
            raise
