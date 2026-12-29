"""Real NeuTTS Mini 1 subprocess/IPC client (zero mock fallbacks).

Connects to `noca-neutts --daemon` over its 0600 Unix domain NDJSON socket,
optionally spawning the daemon when both runtime script/binary and model
directory exist. If either is missing, emits an explicit `tts.error` and stays
in degraded silent mode (never falls back to cloud TTS or macOS `say`).
"""

from __future__ import annotations

import asyncio
import json
import logging
from pathlib import Path
from typing import Any, Awaitable, Callable

from .protocol import encode_event

LOG = logging.getLogger("noca_dive_bridge.tts")

DEFAULT_TTS_SCRIPT = Path("/Users/alvin/src/noca-dive/tts/bin/noca-neutts.mjs")
DEFAULT_TTS_BIN = Path("/Users/alvin/src/noca-dive/tts/bin/noca-neutts")
DEFAULT_TTS_MODEL_DIR = Path("/Users/alvin/models/neutts-mini-1")
DEFAULT_TTS_SOCKET = Path.home() / ".local" / "state" / "noca-dive" / "run" / "tts.sock"

TtsEventCallback = Callable[[str, dict[str, Any]], Awaitable[None]]

_CONTROL_COMMANDS = frozenset({
    "speak",
    "stop",
    "set_voice",
    "set_rate",
    "mute",
    "unmute",
    "preload",
    "unload",
    "ping",
    "quit",
})


class TtsClient:
    """Connects to or supervises the standalone `noca-neutts` daemon over NDJSON IPC."""

    def __init__(
        self,
        *,
        on_event: TtsEventCallback,
        socket_path: Path = DEFAULT_TTS_SOCKET,
        binary_path: Path | None = None,
        model_dir: Path = DEFAULT_TTS_MODEL_DIR,
        node_bin: str = "node",
        spawn: bool = False,
        default_voice: str = "amelia",
        default_rate: float = 1.0,
    ) -> None:
        self.on_event = on_event
        self.socket_path = socket_path
        self.binary_path = binary_path or (
            DEFAULT_TTS_BIN if DEFAULT_TTS_BIN.exists() else DEFAULT_TTS_SCRIPT
        )
        self.model_dir = model_dir
        self.node_bin = node_bin
        self.spawn = spawn
        self.voice = default_voice
        self.rate = max(0.75, min(1.75, float(default_rate)))
        self.muted = False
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
            return ("binary_missing", f"noca-neutts not found at {self.binary_path}")
        if not self.model_dir.exists() or not any(self.model_dir.iterdir()):
            return ("model_missing", f"NeuTTS Mini 1 model files not found in {self.model_dir}")
        return None

    async def start(self) -> None:
        self._stopping = False
        if not self.socket_path.exists():
            err = self.availability_error()
            if err is not None:
                code, msg = err
                self.ready = False
                self.degraded_reason = msg
                await self.on_event("tts.error", {"code": code, "message": msg})
                return
            if not self.spawn:
                msg = f"noca-neutts socket not active at {self.socket_path}"
                self.ready = False
                self.degraded_reason = msg
                await self.on_event("tts.error", {"code": "daemon_not_running", "message": msg})
                return
            await self._spawn_daemon()

        await self._connect_and_listen()

    async def _spawn_daemon(self) -> None:
        self.socket_path.parent.mkdir(parents=True, exist_ok=True)
        if self.binary_path.suffix in {".mjs", ".js"}:
            cmd = [self.node_bin, str(self.binary_path)]
        else:
            cmd = [str(self.binary_path)]
        cmd += [
            "--daemon",
            "--socket", str(self.socket_path),
            "--model-dir", str(self.model_dir),
            "--voice", self.voice,
            "--rate", str(self.rate),
        ]
        LOG.info("spawning NeuTTS subprocess: %s", " ".join(cmd))
        self._proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        for _ in range(80):
            if self.socket_path.exists():
                return
            if self._proc.returncode is not None:
                stderr = (
                    (await self._proc.stderr.read()).decode("utf-8", errors="replace")
                    if self._proc.stderr
                    else ""
                )
                raise RuntimeError(
                    f"noca-neutts exited early ({self._proc.returncode}): {stderr[:300]}"
                )
            await asyncio.sleep(0.05)

    async def _connect_and_listen(self) -> None:
        try:
            self._reader, self._writer = await asyncio.open_unix_connection(
                str(self.socket_path),
                limit=8 * 1024 * 1024,
            )
        except OSError as exc:
            msg = f"cannot connect to NeuTTS socket {self.socket_path}: {exc}"
            self.ready = False
            self.degraded_reason = msg
            await self.on_event("tts.error", {"code": "connect_failed", "message": msg})
            return
        self._read_task = asyncio.create_task(self._read_loop(), name="neutts-read")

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
                    LOG.warning("ignoring non-JSON NeuTTS line: %s", text[:160])
                    continue
                if not isinstance(msg, dict):
                    continue
                ev_type = str(msg.get("type") or msg.get("event") or "")
                payload = msg.get("payload") if isinstance(msg.get("payload"), dict) else {
                    k: v for k, v in msg.items() if k not in {"type", "event"}
                }
                if ev_type == "tts.ready":
                    self.ready = True
                    self.degraded_reason = ""
                    sid = msg.get("session_id")
                    if isinstance(sid, str) and sid:
                        self._session_id = sid
                    if isinstance(payload.get("voice"), str):
                        self.voice = payload["voice"]
                    if isinstance(payload.get("rate"), (int, float)):
                        self.rate = max(0.75, min(1.75, float(payload["rate"])))
                elif ev_type == "tts.state":
                    if isinstance(payload.get("voice"), str):
                        self.voice = payload["voice"]
                    if isinstance(payload.get("rate"), (int, float)):
                        self.rate = max(0.75, min(1.75, float(payload["rate"])))
                    if "muted" in payload:
                        self.muted = bool(payload["muted"])
                elif ev_type == "tts.error":
                    self.degraded_reason = str(payload.get("message", ""))
                if ev_type.startswith("tts."):
                    await self.on_event(ev_type, payload)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            self.degraded_reason = f"NeuTTS stream error: {exc}"
            await self.on_event("tts.error", {"code": "stream_error", "message": self.degraded_reason})
        finally:
            self.ready = False
            if not self._stopping:
                msg = "noca-neutts disconnected"
                self.degraded_reason = msg
                await self.on_event("tts.error", {"code": "daemon_exited", "message": msg})

    async def send_command(self, cmd: str, **kwargs: Any) -> bool:
        if cmd not in _CONTROL_COMMANDS:
            raise ValueError(f"unsupported NeuTTS command: {cmd!r}")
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

    async def speak(
        self,
        text: str,
        *,
        utterance_id: str,
        voice: str | None = None,
        rate: float | None = None,
        stream: bool = True,
        interrupt: bool = False,
    ) -> bool:
        if not text.strip() or self.muted or not self.ready:
            return False
        return await self.send_command(
            "speak",
            utterance_id=utterance_id,
            text=text,
            voice=voice or self.voice,
            rate=max(0.75, min(1.75, float(self.rate if rate is None else rate))),
            stream=stream,
            interrupt=interrupt,
        )

    async def stop_speaking(self, reason: str = "barge_in") -> bool:
        return await self.send_command("stop", reason=reason)

    async def set_voice(self, voice: str) -> bool:
        self.voice = voice
        return await self.send_command("set_voice", voice=voice)

    async def set_rate(self, rate: float) -> bool:
        clamped = max(0.75, min(1.75, float(rate)))
        self.rate = clamped
        return await self.send_command("set_rate", rate=clamped)

    async def mute(self) -> bool:
        self.muted = True
        return await self.send_command("mute")

    async def unmute(self) -> bool:
        self.muted = False
        return await self.send_command("unmute")

    async def unload(self) -> bool:
        return await self.send_command("unload")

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
