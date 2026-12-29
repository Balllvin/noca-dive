"""HTTP/SSE client and launcher spec for gemma4-mac-infer serving NOCA-1.2-E2B."""

from __future__ import annotations

import asyncio
from dataclasses import dataclass
import http.client
import json
import logging
from pathlib import Path
from typing import Any, Callable
from urllib.parse import urlparse

from .loop_detect import detect_repetition_loop
from .noca_adapter import ParsedModelOutput, parse_gemma4_output

LOG = logging.getLogger("noca_dive_bridge.gemma4")

DEFAULT_ENGINE_BIN = Path("/Users/alvin/src/gemma4-mac-infer/build/gemma4-mac-infer")
DEFAULT_SHADERS_DIR = Path("/Users/alvin/src/gemma4-mac-infer/shaders")
DEFAULT_MODEL_PATH = Path(
    "/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/NOCA-1.2-E2B-UD-Q4_K_XL.gguf"
)
DEFAULT_MMPROJ_PATH = Path(
    "/Users/alvin/src/noca-1.1/train/runs/noca12_polish_export/mmproj-NOCA-1.2-E2B-F16.gguf"
)
DEFAULT_ASSISTANT_PATH = Path(
    "/Users/alvin/src/noca-1.1/train/runs/noca12_assistant_export/NOCA-1.2-E2B-assistant-Q8_0.gguf"
)


@dataclass(frozen=True)
class Gemma4ServerSpec:
    """Canonical physics-only launch config for NOCA-1.2-E2B.

    Uses --spec assistant by default: live multimodal tests showed --spec ngram
    and --spec ngram+assistant corrupt tool-call JSON/coordinates in
    gemma4-mac-infer, whereas --spec assistant matches --spec none verbatim.
    """

    engine_bin: Path = DEFAULT_ENGINE_BIN
    model_path: Path = DEFAULT_MODEL_PATH
    mmproj_path: Path = DEFAULT_MMPROJ_PATH
    shaders_dir: Path = DEFAULT_SHADERS_DIR
    assistant_model: Path = DEFAULT_ASSISTANT_PATH
    spec_mode: str = "assistant"
    spec_block_len: int = 4
    kv_type: str = "int8"
    mem_budget_gb: int = 0
    max_seq_len: int = 0
    host: str = "127.0.0.1"
    port: int = 18210

    def to_argv(self) -> list[str]:
        if self.mem_budget_gb != 0 or self.max_seq_len != 0:
            raise ValueError("physics-only rule requires mem_budget_gb=0 and max_seq_len=0")
        argv = [
            str(self.engine_bin),
            "--model", str(self.model_path),
            "--mmproj", str(self.mmproj_path),
            "--shaders", str(self.shaders_dir),
            "--spec", self.spec_mode,
        ]
        if self.spec_mode in {"assistant", "ngram+assistant"}:
            argv += ["--assistant-model", str(self.assistant_model)]
        argv += [
            "--spec-block-len", str(self.spec_block_len),
            "--mem-budget-gb", "0",
            "--kv-type", self.kv_type,
            "--max-seq-len", "0",
            "--host", self.host,
            "--port", str(self.port),
        ]
        return argv


class Gemma4Error(RuntimeError):
    """Raised on HTTP, connection, or loop-termination failures talking to gemma4-mac-infer."""


@dataclass
class ChatResult:
    output: ParsedModelOutput
    raw_text: str
    finish_reason: str
    loop_aborted: bool = False
    loop_kind: str = ""
    latency_ms: float = 0.0


def _build_conn(base_url: str, timeout_s: float) -> tuple[http.client.HTTPConnection, str]:
    parsed = urlparse(base_url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    cls = http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
    return cls(host, port, timeout=timeout_s), parsed.path.rstrip("/")


class Gemma4Client:
    """Async wrapper around gemma4-mac-infer HTTP/SSE endpoints.

    Always sends Content-Length (never chunked transfer, which g4_server.c rejects
    with HTTP 400), omits max_tokens (physics-only unlimited output), enables
    Natural Thinking, and stops genuine runaways only via detect_repetition_loop().
    """

    def __init__(
        self,
        base_url: str = "http://127.0.0.1:18210",
        model_name: str = "NOCA-1.2-E2B",
        request_timeout_s: float = 120.0,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.model_name = model_name
        self.request_timeout_s = request_timeout_s

    def _get_json_sync(self, path: str, timeout_s: float = 3.0) -> dict[str, Any]:
        conn, prefix = _build_conn(self.base_url, timeout_s)
        try:
            conn.request("GET", prefix + path, headers={"Accept": "application/json"})
            resp = conn.getresponse()
            body = resp.read()
            if resp.status >= 400:
                raise Gemma4Error(f"GET {path} returned {resp.status}: {body[:200]!r}")
            return json.loads(body.decode("utf-8"))
        finally:
            conn.close()

    async def health(self, timeout_s: float = 2.0) -> dict[str, Any]:
        return await asyncio.to_thread(self._get_json_sync, "/health", timeout_s)

    async def is_ready(self) -> bool:
        try:
            data = await self.health(timeout_s=1.5)
            return bool(data.get("ok", True)) and data.get("status", "ok") != "error"
        except Exception:
            return False

    async def metrics(self) -> dict[str, Any]:
        return await asyncio.to_thread(self._get_json_sync, "/metrics?format=json", 3.0)

    async def offload(self) -> dict[str, Any]:
        return await asyncio.to_thread(self._get_json_sync, "/v1/admin/offload", 5.0)

    async def onload(self) -> dict[str, Any]:
        return await asyncio.to_thread(self._get_json_sync, "/v1/admin/onload", 10.0)

    def _chat_sync(
        self,
        *,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]] | None,
        vision_tier: int,
        priority: int,
        stream: bool,
        on_delta: Callable[[str], None] | None,
    ) -> ChatResult:
        import time

        t0 = time.monotonic()
        body_obj: dict[str, Any] = {
            "model": self.model_name,
            "messages": messages,
            "stream": stream,
            "enable_thinking": True,
            "think_budget": -1,
            "repeat_penalty": 1.0,
        }
        if tools:
            body_obj["tools"] = tools
        # Intentionally omit max_tokens: physics-only unlimited output.
        raw_body = json.dumps(body_obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        headers = {
            "Content-Type": "application/json",
            "Content-Length": str(len(raw_body)),
            "Accept": "text/event-stream" if stream else "application/json",
            "X-Sun-Priority": str(max(0, min(3, priority))),
            "X-Vision-Tier": "1120" if vision_tier >= 1120 else "560",
        }
        conn, prefix = _build_conn(self.base_url, self.request_timeout_s)
        try:
            conn.request("POST", prefix + "/v1/chat/completions", body=raw_body, headers=headers)
            resp = conn.getresponse()
            if resp.status >= 400:
                err = resp.read().decode("utf-8", errors="replace")[:400]
                raise Gemma4Error(f"POST /v1/chat/completions HTTP {resp.status}: {err}")

            if not stream:
                data = json.loads(resp.read().decode("utf-8"))
                choice = (data.get("choices") or [{}])[0]
                msg = choice.get("message") or {}
                output = ParsedModelOutput(
                    reasoning=str(msg.get("reasoning_content") or ""),
                    content=str(msg.get("content") or ""),
                    tool_calls=list(msg.get("tool_calls") or []),
                )
                return ChatResult(
                    output=output,
                    raw_text=output.content,
                    finish_reason=str(choice.get("finish_reason") or "stop"),
                    latency_ms=(time.monotonic() - t0) * 1000.0,
                )

            acc: list[str] = []
            acc_len = 0
            finish_reason = "stop"
            loop_aborted = False
            loop_kind = ""
            while True:
                line_b = resp.readline()
                if not line_b:
                    break
                line = line_b.decode("utf-8", errors="replace").strip()
                if not line.startswith("data:"):
                    continue
                payload_s = line[5:].strip()
                if payload_s == "[DONE]":
                    break
                try:
                    ev = json.loads(payload_s)
                except json.JSONDecodeError:
                    continue
                choice = (ev.get("choices") or [{}])[0]
                delta = choice.get("delta") or {}
                piece = delta.get("content")
                if isinstance(piece, str) and piece:
                    acc.append(piece)
                    acc_len += len(piece)
                    if on_delta is not None:
                        on_delta(piece)
                    if acc_len >= 160:
                        det = detect_repetition_loop("".join(acc))
                        if det.detected:
                            loop_aborted = True
                            loop_kind = det.kind
                            finish_reason = "loop_detected"
                            break
                if choice.get("finish_reason"):
                    finish_reason = str(choice["finish_reason"])

            raw_text = "".join(acc)
            return ChatResult(
                output=parse_gemma4_output(raw_text),
                raw_text=raw_text,
                finish_reason=finish_reason,
                loop_aborted=loop_aborted,
                loop_kind=loop_kind,
                latency_ms=(time.monotonic() - t0) * 1000.0,
            )
        except OSError as exc:
            raise Gemma4Error(f"gemma4-mac-infer connection error: {exc}") from exc
        finally:
            conn.close()

    async def chat(
        self,
        *,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]] | None = None,
        vision_tier: int = 560,
        priority: int = 0,
        stream: bool = True,
        on_delta: Callable[[str], None] | None = None,
    ) -> ChatResult:
        return await asyncio.to_thread(
            self._chat_sync,
            messages=messages,
            tools=tools,
            vision_tier=vision_tier,
            priority=priority,
            stream=stream,
            on_delta=on_delta,
        )
