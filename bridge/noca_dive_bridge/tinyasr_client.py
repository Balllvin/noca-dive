"""Real Telegram TinyASR subprocess/IPC client (zero mock fallbacks).

Connects to `noca-tinyasr` over its Unix domain NDJSON socket, optionally
spawning the daemon when both binary and model directory exist. If either is
missing, emits an explicit `asr.error` and stays in degraded text-only mode.
"""

from __future__ import annotations

import asyncio
import json
import logging
from pathlib import Path
from typing import Any, Awaitable, Callable

from .protocol import encode_event

LOG = logging.getLogger("noca_dive_bridge.tinyasr")

DEFAULT_TINYASR_BIN = Path("/Users/alvin/src/noca-dive/asr/target/release/noca-tinyasr")
DEFAULT_TINYASR_MODEL_DIR = Path("/Users/alvin/models/tinyasr")
DEFAULT_TINYASR_SOCKET = Path.home() / ".local" / "state" / "noca-dive" / "run" / "tinyasr.sock"

AsrEventCallback = Callable[[str, dict[str, Any]], Awaitable[None]]

DEFAULT_BIAS_TERMS = (
    "export",
    "PDF",
    "spreadsheet",
    "header row",
    "bold",
    "annotations",
    "Guide",
    "Act",
    "Safari",
    "Finder",
)

_CONTROL_COMMANDS = frozenset({
    "start_ptt",
    "stop_ptt",
    "set_mode",
    "set_bias",
    "mute",
    "unmute",
    "ping",
    "quit",
})


class TinyAsrClient:
    """Connects to or supervises the GPL-3.0 `noca-tinyasr` process over IPC."""

    def __init__(
        self,
        *,
        on_event: AsrEventCallback,
        socket_path: Path = DEFAULT_TINYASR_SOCKET,
        binary_path: Path = DEFAULT_TINYASR_BIN,
        model_dir: Path = DEFAULT_TINYASR_MODEL_DIR,
        spawn: bool = False,
        initial_mode: str = "ptt",
        bias_terms: tuple[str, ...] | list[str] = DEFAULT_BIAS_TERMS,
        bias_score: float = 0.0,
    ) -> None:
        self.on_event = on_event
        self.socket_path = socket_path
        self.binary_path = binary_path
        self.model_dir = model_dir
        self.spawn = spawn
        self.initial_mode = initial_mode
        self.bias_terms = [t.strip() for t in bias_terms if t and t.strip()]
        self.bias_score = max(0.0, float(bias_score))
        self.ready = False
        self.degraded_reason = ""
        self._proc: asyncio.subprocess.Process | None = None
        self._reader: asyncio.StreamReader | None = None
        self._writer: asyncio.StreamWriter | None = None
        self._read_task: asyncio.Task[None] | None = None
        self._stopping = False
        self._seq = 0
        self._session_id = ""

    def availability_error(self) -> tuple[str, str] | None:
        if self.socket_path.exists():
            return None
        if not self.binary_path.exists():
            return ("binary_missing", f"noca-tinyasr binary not found at {self.binary_path}")
        if not self.model_dir.exists() or not any(self.model_dir.iterdir()):
            return ("model_missing", f"TinyASR model files not found in {self.model_dir}")
        return None

    async def start(self) -> None:
        self._stopping = False
        if not self.socket_path.exists():
            err = self.availability_error()
            if err is not None:
                code, msg = err
                self.ready = False
                self.degraded_reason = msg
                await self.on_event("asr.error", {"code": code, "message": msg})
                return
            if not self.spawn:
                msg = f"noca-tinyasr socket not active at {self.socket_path}"
                self.ready = False
                self.degraded_reason = msg
                await self.on_event("asr.error", {"code": "daemon_not_running", "message": msg})
                return
            await self._spawn_daemon()

        await self._connect_and_listen()

    async def _spawn_daemon(self) -> None:
        self.socket_path.parent.mkdir(parents=True, exist_ok=True)
        cmd = [
            str(self.binary_path),
            "--daemon",
            "--socket", str(self.socket_path),
            "--model-dir", str(self.model_dir),
            "--mode", self.initial_mode,
        ]
        if self.bias_terms:
            cmd += ["--bias-terms", ",".join(self.bias_terms)]
            if self.bias_score > 0.0:
                cmd += ["--bias-score", str(self.bias_score)]
        LOG.info("spawning TinyASR subprocess: %s", " ".join(cmd))
        self._proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        for _ in range(50):
            if self.socket_path.exists():
                return
            if self._proc.returncode is not None:
                stderr = (await self._proc.stderr.read()).decode("utf-8", errors="replace") if self._proc.stderr else ""
                raise RuntimeError(f"noca-tinyasr exited early ({self._proc.returncode}): {stderr[:300]}")
            await asyncio.sleep(0.1)

    async def _connect_and_listen(self) -> None:
        try:
            self._reader, self._writer = await asyncio.open_unix_connection(str(self.socket_path))
        except OSError as exc:
            msg = f"cannot connect to TinyASR socket {self.socket_path}: {exc}"
            self.ready = False
            self.degraded_reason = msg
            await self.on_event("asr.error", {"code": "connect_failed", "message": msg})
            return
        self._read_task = asyncio.create_task(self._read_loop(), name="tinyasr-read")

    async def _read_loop(self) -> None:
        assert self._reader is not None
        try:
            while not self._stopping:
                line = await self._reader.readline()
                if not line:
                    break
                text = line.decode("utf-8", errors="replace").strip()
                if not text:
                    continue
                try:
                    msg = json.loads(text)
                except json.JSONDecodeError:
                    LOG.warning("ignoring non-JSON TinyASR line: %s", text[:160])
                    continue
                if not isinstance(msg, dict):
                    continue
                ev_type = str(msg.get("type") or msg.get("event") or "")
                payload = msg.get("payload") if isinstance(msg.get("payload"), dict) else {
                    k: v for k, v in msg.items() if k not in {"type", "event"}
                }
                if ev_type == "asr.ready":
                    self.ready = True
                    self.degraded_reason = ""
                    sid = msg.get("session_id")
                    if isinstance(sid, str) and sid:
                        self._session_id = sid
                elif ev_type == "asr.error":
                    self.degraded_reason = str(payload.get("message", ""))
                if ev_type.startswith("asr."):
                    await self.on_event(ev_type, payload)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            self.degraded_reason = f"TinyASR stream error: {exc}"
            await self.on_event("asr.error", {"code": "stream_error", "message": self.degraded_reason})
        finally:
            self.ready = False
            if not self._stopping:
                msg = "noca-tinyasr disconnected"
                self.degraded_reason = msg
                await self.on_event("asr.error", {"code": "daemon_exited", "message": msg})

    async def send_command(self, cmd: str, **kwargs: Any) -> bool:
        if cmd not in _CONTROL_COMMANDS:
            raise ValueError(f"unsupported TinyASR command: {cmd!r}")
        if self._writer is None or self._writer.is_closing():
            return False
        self._seq += 1
        raw = encode_event(cmd, dict(kwargs), seq=self._seq, session_id=self._session_id)
        try:
            self._writer.write(raw)
            await self._writer.drain()
            return True
        except (ConnectionError, OSError):
            self.ready = False
            return False

    async def set_bias(
        self,
        *,
        terms: list[str] | None = None,
        title: str | None = None,
        description: str | None = None,
        caption: str | None = None,
        score: float | None = None,
    ) -> bool:
        payload: dict[str, Any] = {}
        if terms is not None:
            self.bias_terms = [t.strip() for t in terms if isinstance(t, str) and t.strip()]
            payload["terms"] = self.bias_terms
        if title is not None:
            payload["title"] = title
        if description is not None:
            payload["description"] = description
        if caption is not None:
            payload["caption"] = caption
        if score is not None and score >= 0.0:
            self.bias_score = float(score)
            payload["score"] = self.bias_score
        return await self.send_command("set_bias", **payload)

    async def stop(self) -> None:
        self._stopping = True
        if self._writer is not None and not self._writer.is_closing():
            await self.send_command("quit")
            try:
                self._writer.close()
                await self._writer.wait_closed()
            except (ConnectionError, OSError):
                pass
            self._writer = None
        if self._read_task is not None:
            self._read_task.cancel()
            try:
                await self._read_task
            except asyncio.CancelledError:
                pass
            self._read_task = None
        if self._proc is not None and self._proc.returncode is None:
            self._proc.terminate()
            try:
                await asyncio.wait_for(self._proc.wait(), timeout=3.0)
            except asyncio.TimeoutError:
                self._proc.kill()
                await self._proc.wait()
        self._proc = None
        self.ready = False
