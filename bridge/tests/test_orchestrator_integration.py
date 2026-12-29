"""End-to-end async integration tests for bridge server, orchestrator, mocked gemma4 SSE, and TinyASR socket."""

from __future__ import annotations

import asyncio
import http.server
import json
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from noca_dive_bridge.gemma4_client import Gemma4Client
from noca_dive_bridge.ledger import AuditLedger
from noca_dive_bridge.orchestrator import SessionOrchestrator
from noca_dive_bridge.protocol import decode_event, encode_event
from noca_dive_bridge.server import BridgeServer
from noca_dive_bridge.tinyasr_client import TinyAsrClient
from noca_dive_bridge.tts_client import TtsClient


class _MockGemmaServer:
    def __init__(self, responses: list[str]) -> None:
        self.responses = list(responses)
        self.requests: list[tuple[dict, dict]] = []
        self._idx = 0
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                if self.path == "/health":
                    body = b'{"ok":true}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

            def do_POST(self) -> None:
                # Enforce non-chunked Content-Length like real g4_server.c.
                if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
                    self.send_response(400)
                    self.end_headers()
                    return
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length)
                body = json.loads(raw.decode("utf-8"))
                parent.requests.append((dict(self.headers), body))
                text = parent.responses[min(parent._idx, len(parent.responses) - 1)]
                parent._idx += 1

                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for i in range(0, len(text), 40):
                    chunk = text[i : i + 40]
                    ev = {"choices": [{"index": 0, "delta": {"content": chunk}, "finish_reason": None}]}
                    try:
                        self.wfile.write(f"data: {json.dumps(ev)}\n\n".encode("utf-8"))
                        self.wfile.flush()
                    except (BrokenPipeError, ConnectionResetError):
                        return
                done_ev = {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]}
                try:
                    self.wfile.write(f"data: {json.dumps(done_ev)}\n\ndata: [DONE]\n\n".encode("utf-8"))
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    return

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._srv.server_address[1]
        self._thread = threading.Thread(target=self._srv.serve_forever, daemon=True)

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()


class _FakeDesktopClient:
    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.reader: asyncio.StreamReader | None = None
        self.writer: asyncio.StreamWriter | None = None
        self.seq = 0
        self.events: list[dict] = []

    async def connect(self) -> None:
        self.reader, self.writer = await asyncio.open_unix_connection(str(self.sock_path), limit=16 * 1024 * 1024)

    async def send(self, event_type: str, payload: dict, session_id: str = "") -> None:
        assert self.writer is not None
        self.seq += 1
        self.writer.write(encode_event(event_type, payload, seq=self.seq, session_id=session_id))
        await self.writer.drain()

    async def wait_for(self, event_type: str, timeout_s: float = 3.0) -> dict:
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            for i, ev in enumerate(self.events):
                if ev["type"] == event_type:
                    return self.events.pop(i)
            assert self.reader is not None
            rem = max(0.05, deadline - time.monotonic())
            line = await asyncio.wait_for(self.reader.readline(), timeout=rem)
            if not line:
                raise AssertionError(f"socket closed waiting for {event_type}")
            ev = decode_event(line.rstrip(b"\n"))
            if ev["type"] == event_type:
                return ev
            self.events.append(ev)
        raise AssertionError(f"timeout waiting for {event_type}; seen={[e['type'] for e in self.events]}")

    async def close(self) -> None:
        if self.writer is not None:
            self.writer.close()
            await self.writer.wait_closed()


class TestOrchestratorIntegration(unittest.IsolatedAsyncioTestCase):
    async def _start_stack(
        self,
        tmp: str,
        responses: list[str],
        *,
        confirm_timeout_ms: int = 200,
        asr_socket: Path | None = None,
        tts_socket: Path | None = None,
    ) -> tuple[_MockGemmaServer, BridgeServer, SessionOrchestrator, AuditLedger, _FakeDesktopClient]:
        gemma = _MockGemmaServer(responses)
        gemma.start()
        sock = Path(tmp) / "bridge.sock"
        db = Path(tmp) / "audit.sqlite3"
        ledger = AuditLedger(db)
        srv_holder: list[BridgeServer] = []

        async def broadcast(ev_type: str, payload: dict, session_id: str) -> None:
            await srv_holder[0].broadcast(ev_type, payload, session_id=session_id)

        orch = SessionOrchestrator(
            broadcast=broadcast,
            ledger=ledger,
            model_client=Gemma4Client(base_url=gemma.url),
            confirm_timeout_ms=confirm_timeout_ms,
        )
        if asr_socket is not None:
            orch.asr_client = TinyAsrClient(
                on_event=orch.handle_asr_event,
                socket_path=asr_socket,
                binary_path=Path(tmp) / "nonexistent-noca-tinyasr",
                model_dir=Path(tmp) / "empty-models",
                spawn=False,
            )
        if tts_socket is not None:
            orch.tts_client = TtsClient(
                on_event=orch.handle_tts_event,
                socket_path=tts_socket,
                binary_path=Path(tmp) / "nonexistent-noca-neutts.mjs",
                model_dir=Path(tmp) / "empty-tts-models",
                spawn=False,
            )

        server = BridgeServer(
            socket_path=sock,
            http_host="127.0.0.1",
            http_port=0,
            on_event=orch.handle_client_event,
            on_disconnect=orch.handle_client_disconnect,
            get_health=orch.health_snapshot,
            get_status=orch.status_snapshot,
        )
        srv_holder.append(server)
        await server.start()
        if orch.asr_client is not None:
            await orch.asr_client.start()
        if orch.tts_client is not None:
            await orch.tts_client.start()
        client = _FakeDesktopClient(sock)
        await client.connect()
        return gemma, server, orch, ledger, client

    async def _send_frame(self, client: _FakeDesktopClient, frame_id: str, session_id: str) -> None:
        await client.send(
            "frame.capture",
            {
                "frame_id": frame_id,
                "display_id": 1,
                "mime_type": "image/jpeg",
                "data_base64": "ZmFrZV9mcmFtZQ==",
                "coordinate_scale": "pixels",
                "capture_width_px": 1920,
                "capture_height_px": 1080,
                "display_origin_x_pt": 0.0,
                "display_origin_y_pt": 0.0,
                "display_width_pt": 1920.0,
                "display_height_pt": 1080.0,
                "backing_scale": 2.0,
            },
            session_id=session_id,
        )

    async def test_fast_commands_zero_vlm_and_health_http(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            gemma, server, orch, ledger, client = await self._start_stack(tmp, [])
            try:
                await client.send("session.hello", {"mode": "act", "dry_run": True})
                created = await client.wait_for("session.created")
                sid = created["session_id"]
                self.assertEqual(created["payload"]["coordinate_scale"], "pixels")

                t0 = time.monotonic()
                await client.send("input.text.append", {"text": "scroll down", "submit": True}, sid)
                cmd = await client.wait_for("computer.commands")
                dt_ms = (time.monotonic() - t0) * 1000.0
                self.assertLess(dt_ms, 50.0)
                self.assertEqual(cmd["payload"]["route"], "fast")
                self.assertEqual(orch.vlm_calls, 0)
                self.assertEqual(len(gemma.requests), 0)

                await client.send("input.text.append", {"text": "clear annotations", "submit": True}, sid)
                await client.wait_for("annotations.clear")

                await client.send(
                    "session.control",
                    {"action": "update_permissions", "value": {"screen_recording": True, "accessibility": False, "microphone": True}},
                    sid,
                )
                deadline = time.monotonic() + 1.0
                while time.monotonic() < deadline and not orch.permissions:
                    await asyncio.sleep(0.01)
                self.assertEqual(
                    orch.permissions,
                    {"screen_recording": True, "accessibility": False, "microphone": True},
                )

                health = await asyncio.to_thread(
                    lambda: json.loads(urllib.request.urlopen(f"http://127.0.0.1:{server.bound_http_port}/health").read())
                )
                self.assertTrue(health["ok"])
                self.assertTrue(health["model_ready"])
            finally:
                await client.close()
                await server.stop()
                ledger.close()
                gemma.stop()

    async def test_guide_mode_blocks_actuation_and_renders_ink(self) -> None:
        resp = (
            "<|channel>thought\nGuide user to Export.<channel|>"
            '<|tool_call>call:draw_ink{primitives:[{kind:<|"|>ellipse<|"|>,x:800,y:120,rx:30,ry:18}]}<tool_call|>'
            '<|tool_call>call:computer_action{state_id:<|"|>s1<|"|>,actions:[{action:<|"|>click<|"|>,target:{point:{space:<|"|>capture_px<|"|>,x:800,y:120}}}]}<tool_call|>'
        )
        with tempfile.TemporaryDirectory() as tmp:
            gemma, server, orch, ledger, client = await self._start_stack(tmp, [resp])
            try:
                await client.send("session.hello", {"mode": "guide", "dry_run": True})
                sid = (await client.wait_for("session.created"))["session_id"]
                await self._send_frame(client, "frm_1", sid)
                await self._send_frame(client, "frm_2", sid)
                await self._send_frame(client, "frm_3", sid)
                await client.send("input.text.append", {"text": "Show me Export", "submit": True}, sid)
                ink = await client.wait_for("ink")
                self.assertEqual(ink["payload"]["coordinate_scale"], "pixels")
                self.assertEqual(ink["payload"]["primitives"][0]["kind"], "ellipse")
                warn = await client.wait_for("agent.text")
                self.assertIn("Guide mode", warn["payload"]["text"])
                # Confirm zero computer.commands leaked in Guide mode.
                self.assertFalse(any(e["type"] == "computer.commands" for e in client.events))
                self.assertGreaterEqual(orch.dropped_stale_frames, 2)
                # Confirm physics-only request invariants.
                hdrs, body = gemma.requests[0]
                self.assertNotIn("max_tokens", body)
                self.assertTrue(body["enable_thinking"])
                self.assertEqual(body["think_budget"], -1)
                self.assertEqual(body["repeat_penalty"], 1.0)
                self.assertIn("Content-Length", hdrs)
            finally:
                await client.close()
                await server.stop()
                ledger.close()
                gemma.stop()

    async def test_safety_confirm_timeout_fails_closed_and_approve_executes(self) -> None:
        danger = (
            "<|channel>thought\nRun cleanup command.<channel|>"
            '<|tool_call>call:computer_action{state_id:<|"|>s1<|"|>,actions:[{action:<|"|>type_text<|"|>,target:{focused:true},text:<|"|>rm -rf ~/Downloads/old<|"|>}]}<tool_call|>'
        )
        with tempfile.TemporaryDirectory() as tmp:
            gemma, server, orch, ledger, client = await self._start_stack(tmp, [danger, danger], confirm_timeout_ms=150)
            try:
                await client.send("session.hello", {"mode": "act", "dry_run": True})
                sid = (await client.wait_for("session.created"))["session_id"]
                await self._send_frame(client, "frm_10", sid)

                # 1. Timeout -> fail-closed reject.
                await client.send("input.text.append", {"text": "Clean old downloads", "submit": True}, sid)
                cfm1 = await client.wait_for("safety.confirm_request")
                self.assertEqual(cfm1["payload"]["default_decision"], "reject")
                warn = await client.wait_for("agent.text")
                self.assertIn("timeout", warn["payload"]["text"])
                self.assertFalse(any(e["type"] == "computer.commands" for e in client.events))

                # 2. Explicit user approve -> executes once.
                await client.send("input.text.append", {"text": "Clean old downloads again", "submit": True}, sid)
                cfm2 = await client.wait_for("safety.confirm_request")
                await client.send(
                    "safety.confirm_response",
                    {"confirm_id": cfm2["payload"]["confirm_id"], "decision": "approve", "decided_by": "user"},
                    sid,
                )
                cmd = await client.wait_for("computer.commands")
                client.events.clear()
                await client.send(
                    "computer.command.results",
                    {"batch_id": cmd["payload"]["batch_id"], "aborted": False, "results": [{"cmd_id": "cmd_1", "ok": True}]},
                    sid,
                )
                # Wait for orchestrator to finish logging and return to idle.
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline:
                    st = await client.wait_for("status.update", timeout_s=1.0)
                    if st["payload"]["state"] == "idle" and st["payload"]["active_batch_id"] == "":
                        break
                entries = ledger.recent_entries(limit=20, session_id=sid)
                self.assertTrue(any(e["event_type"] == "safety.rejected" for e in entries))
                self.assertTrue(any(e["event_type"] == "safety.approved" for e in entries))
                self.assertTrue(any(e["event_type"] == "computer.commands" for e in entries))
            finally:
                await client.close()
                await server.stop()
                ledger.close()
                gemma.stop()

    async def test_takeover_abort_and_tinyasr_socket_relay(self) -> None:
        danger = (
            '<|tool_call>call:computer_action{state_id:<|"|>s1<|"|>,actions:[{action:<|"|>type_text<|"|>,target:{focused:true},text:<|"|>rm -rf ~/Downloads/old<|"|>}]}<tool_call|>'
        )
        with tempfile.TemporaryDirectory() as tmp:
            asr_sock = Path(tmp) / "tinyasr.sock"
            received_cmds: list[dict] = []
            asr_writer_holder: list[asyncio.StreamWriter] = []

            async def handle_asr(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
                asr_writer_holder.append(writer)
                try:
                    writer.write(b'{"type":"asr.ready","payload":{"engine":"tinyasr","mode":"ptt","muted":false}}\n')
                    await writer.drain()
                    while True:
                        line = await reader.readline()
                        if not line:
                            break
                        msg = json.loads(line.decode("utf-8"))
                        received_cmds.append(msg)
                        if msg.get("type") == "quit":
                            break
                finally:
                    writer.close()
                    try:
                        await writer.wait_closed()
                    except OSError:
                        pass

            asr_srv = await asyncio.start_unix_server(handle_asr, path=str(asr_sock))
            gemma, server, orch, ledger, client = await self._start_stack(
                tmp, [danger], confirm_timeout_ms=5000, asr_socket=asr_sock
            )
            try:
                await client.send("session.hello", {"mode": "act", "dry_run": True})
                sid = (await client.wait_for("session.created"))["session_id"]
                await self._send_frame(client, "frm_20", sid)

                # Wait for TinyASR ready then emit partial + final fast command.
                deadline = time.monotonic() + 2.0
                while not orch.asr_ready and time.monotonic() < deadline:
                    await asyncio.sleep(0.02)
                self.assertTrue(orch.asr_ready)
                w = asr_writer_holder[0]
                w.write(b'{"type":"asr.partial","payload":{"utterance_id":"u1","text":"scroll"}}\n')
                w.write(b'{"type":"asr.final","payload":{"utterance_id":"u1","text":"scroll down"}}\n')
                await w.drain()
                fast_cmd = await client.wait_for("computer.commands")
                self.assertEqual(fast_cmd["payload"]["route"], "fast")
                self.assertEqual(orch.vlm_calls, 0)

                # Mute relays to TinyASR using v1 envelope.
                await client.send("session.control", {"action": "mute"}, sid)
                deadline = time.monotonic() + 2.0
                while not any(c.get("type") == "mute" and c.get("v") == 1 for c in received_cmds) and time.monotonic() < deadline:
                    await asyncio.sleep(0.02)
                self.assertTrue(any(c.get("type") == "mute" and c.get("v") == 1 for c in received_cmds))

                # Takeover abort cancels pending confirmation fail-closed.
                await client.send("input.text.append", {"text": "Delete old folder", "submit": True}, sid)
                await client.wait_for("safety.confirm_request")
                client.events.clear()
                await client.send("takeover.abort", {"reason": "mouse_move", "delta_px": 14.5}, sid)
                deadline = time.monotonic() + 2.0
                paused_seen = False
                while time.monotonic() < deadline:
                    st = await client.wait_for("status.update", timeout_s=1.0)
                    if st["payload"]["state"] == "paused":
                        paused_seen = True
                        break
                self.assertTrue(paused_seen)
                entries = ledger.recent_entries(limit=20, session_id=sid)
                self.assertTrue(any(e["event_type"] == "takeover.abort" for e in entries))
                self.assertFalse(any(e["event_type"] == "computer.commands" for e in entries))
            finally:
                if orch.asr_client is not None:
                    await orch.asr_client.stop()
                asr_srv.close()
                await asr_srv.wait_closed()
                await client.close()
                await server.stop()
                ledger.close()
                gemma.stop()

    async def test_inspect_loop_and_loop_detection_and_missing_asr(self) -> None:
        ins = '<|tool_call>call:zoom_screenshot{observation_id:<|"|>frm_1<|"|>,x:100,y:100,width:200,height:100,reason:<|"|>read label<|"|>}<tool_call|>'
        done = '<|tool_call>call:terminate{status:<|"|>completed<|"|>,conclusion:<|"|>Done reading label.<|"|>,evidence:[<|"|>frm_1<|"|>]}<tool_call|>'
        loop_txt = "Repeating the exact same thought loop forever. " * 12

        with tempfile.TemporaryDirectory() as tmp:
            gemma, server, orch, ledger, client = await self._start_stack(
                tmp, [ins, done, loop_txt], asr_socket=Path(tmp) / "missing-asr.sock"
            )
            try:
                self.assertFalse(orch.asr_ready)
                self.assertIn("not found", orch.asr_degraded_reason)

                await client.send("session.hello", {"mode": "act", "dry_run": True})
                sid = (await client.wait_for("session.created"))["session_id"]
                await self._send_frame(client, "frm_1", sid)
                await client.send("input.text.append", {"text": "Read tiny label", "submit": True}, sid)
                req = await client.wait_for("inspect.request")
                await client.send(
                    "inspect.result",
                    {
                        "inspect_id": req["payload"]["inspect_id"],
                        "source_frame_id": "frm_1",
                        "ok": True,
                        "mime_type": "image/png",
                        "data_base64": "ZmFrZV9jcm9w",
                        "coordinate_scale": "pixels",
                        "crop_origin_x_px": 100,
                        "crop_origin_y_px": 100,
                        "crop_source_width_px": 200,
                        "crop_source_height_px": 100,
                        "crop_image_width_px": 400,
                        "crop_image_height_px": 200,
                        "capture_width_px": 1920,
                        "capture_height_px": 1080,
                    },
                    sid,
                )
                msg = await client.wait_for("agent.text")
                self.assertIn("Done reading label", msg["payload"]["text"])
                # Verify inspect turn used QA vision tier 1120.
                self.assertEqual(gemma.requests[1][0].get("X-Vision-Tier"), "1120")

                # Trigger runaway loop detection.
                await client.send("input.text.append", {"text": "Cause loop", "submit": True}, sid)
                warn = await client.wait_for("agent.text")
                self.assertIn("repetition", warn["payload"]["text"].lower())
            finally:
                await client.close()
                await server.stop()
                ledger.close()
                gemma.stop()

    async def test_tts_relay_barge_in_bias_and_mic_silent(self) -> None:
        coach_resp = '<|tool_call>call:terminate{status:<|"|>completed<|"|>,conclusion:<|"|>Click Export PDF.<|"|>,evidence:[<|"|>frm_1<|"|>]}<tool_call|>'
        with tempfile.TemporaryDirectory() as tmp:
            asr_sock = Path(tmp) / "tinyasr.sock"
            tts_sock = Path(tmp) / "tts.sock"
            asr_cmds: list[dict] = []
            tts_cmds: list[dict] = []
            asr_writer: list[asyncio.StreamWriter] = []
            tts_writer: list[asyncio.StreamWriter] = []

            async def handle_asr(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
                asr_writer.append(writer)
                try:
                    writer.write(b'{"v":1,"type":"asr.ready","seq":1,"session_id":"asr_1","ts_ms":1,"payload":{"engine":"tinyasr"}}\n')
                    await writer.drain()
                    while line := await reader.readline():
                        msg = json.loads(line.decode("utf-8"))
                        asr_cmds.append(msg)
                        if msg.get("type") == "quit":
                            break
                finally:
                    writer.close()

            async def handle_tts(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
                tts_writer.append(writer)
                try:
                    writer.write(b'{"v":1,"type":"tts.ready","seq":1,"session_id":"tts_1","ts_ms":1,"payload":{"engine":"neutts-mini-1","voice":"amelia","rate":1.0,"muted":false}}\n')
                    await writer.drain()
                    while line := await reader.readline():
                        msg = json.loads(line.decode("utf-8"))
                        tts_cmds.append(msg)
                        if msg.get("type") == "speak":
                            writer.write(b'{"v":1,"type":"tts.chunk","seq":2,"session_id":"tts_1","ts_ms":2,"payload":{"utterance_id":"u1","chunk_index":0,"sample_rate":24000,"channels":1,"format":"s16le","pcm_b64":"AAAA","text":"Click Export PDF.","duration_ms":200.0}}\n')
                            await writer.drain()
                        if msg.get("type") == "quit":
                            break
                finally:
                    writer.close()

            asr_srv = await asyncio.start_unix_server(handle_asr, path=str(asr_sock))
            tts_srv = await asyncio.start_unix_server(handle_tts, path=str(tts_sock))
            gemma, server, orch, ledger, client = await self._start_stack(
                tmp, [coach_resp], asr_socket=asr_sock, tts_socket=tts_sock
            )
            try:
                await client.send("session.hello", {"mode": "guide", "dry_run": True})
                sid = (await client.wait_for("session.created"))["session_id"]
                await self._send_frame(client, "frm_1", sid)

                deadline = time.monotonic() + 2.0
                while (not orch.asr_ready or not orch.tts_ready) and time.monotonic() < deadline:
                    await asyncio.sleep(0.02)
                self.assertTrue(orch.asr_ready)
                self.assertTrue(orch.tts_ready)

                # set_asr_bias relays to TinyASR.
                await client.send("session.control", {"action": "set_asr_bias", "value": ["Export", "PDF"]}, sid)
                # mic_silent keeps asr_ready=True while warning.
                asr_writer[0].write(b'{"v":1,"type":"asr.error","seq":2,"session_id":"asr_1","ts_ms":2,"payload":{"code":"mic_silent","peak":0.0,"duration_ms":2000,"message":"Microphone silent for 2 s"}}\n')
                await asr_writer[0].drain()
                err_ev = await client.wait_for("asr.error")
                self.assertEqual(err_ev["payload"]["code"], "mic_silent")
                self.assertTrue(orch.asr_ready)

                # Coaching text triggers tts.speak and relays tts.chunk without storing pcm_b64 in SQLite.
                await client.send("input.text.append", {"text": "Where is Export PDF?", "submit": True}, sid)
                chunk = await client.wait_for("tts.chunk")
                self.assertEqual(chunk["payload"]["pcm_b64"], "AAAA")
                self.assertTrue(any(c.get("type") == "speak" for c in tts_cmds))
                self.assertTrue(orch.tts_speaking)

                # VAD speech_start triggers barge-in stop on TTS.
                asr_writer[0].write(b'{"v":1,"type":"asr.vad","seq":3,"session_id":"asr_1","ts_ms":3,"payload":{"event":"speech_start","prob":0.95,"timestamp_ms":100}}\n')
                await asr_writer[0].drain()
                deadline = time.monotonic() + 2.0
                while not any(c.get("type") == "stop" for c in tts_cmds) and time.monotonic() < deadline:
                    await asyncio.sleep(0.02)
                self.assertTrue(any(c.get("type") == "stop" for c in tts_cmds))
                self.assertTrue(any(c.get("type") == "set_bias" for c in asr_cmds))

                # Confirm zero pcm_b64 strings persisted anywhere in SQLite.
                db_bytes = ledger.db_path.read_bytes()
                self.assertNotIn(b"pcm_b64", db_bytes)
                self.assertNotIn(b"AAAA", db_bytes)
            finally:
                if orch.tts_client is not None:
                    await orch.tts_client.stop()
                if orch.asr_client is not None:
                    await orch.asr_client.stop()
                asr_srv.close()
                tts_srv.close()
                await asr_srv.wait_closed()
                await tts_srv.wait_closed()
                await client.close()
                await server.stop()
                ledger.close()
                gemma.stop()


if __name__ == "__main__":
    unittest.main()
