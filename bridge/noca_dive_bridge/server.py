"""Unix Domain Socket NDJSON server and read-only localhost HTTP health/status server."""

from __future__ import annotations

import asyncio
import json
import logging
import os
from pathlib import Path
import socket
import stat
from typing import Any, Awaitable, Callable

from . import __version__
from .protocol import MAX_LINE_BYTES, ProtocolError, decode_event, encode_event

LOG = logging.getLogger("noca_dive_bridge.server")

ClientSendFn = Callable[[str, dict[str, Any], str], Awaitable[None]]


def default_socket_path() -> Path:
    env = os.environ.get("NOCA_DIVE_SOCKET")
    if env:
        return Path(env)
    return Path.home() / ".local" / "state" / "noca-dive" / "run" / "bridge.sock"


def _ensure_secure_parent(sock_path: Path) -> None:
    sock_path.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(sock_path.parent, 0o700)
    if sock_path.exists() or sock_path.is_symlink():
        st = sock_path.lstat()
        if not stat.S_ISSOCK(st.st_mode):
            raise RuntimeError(f"refusing to unlink non-socket path: {sock_path}")
        sock_path.unlink()


class BridgeClientConn:
    """Single connected desktop client on the Unix domain socket."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.reader = reader
        self.writer = writer
        self.seq = 0
        self.closed = False
        self._write_lock = asyncio.Lock()

    async def send(self, event_type: str, payload: dict[str, Any], session_id: str = "") -> None:
        if self.closed:
            return
        async with self._write_lock:
            if self.closed:
                return
            self.seq += 1
            raw = encode_event(event_type, payload, seq=self.seq, session_id=session_id)
            try:
                self.writer.write(raw)
                await self.writer.drain()
            except (ConnectionError, OSError):
                self.closed = True

    async def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        try:
            self.writer.close()
            await self.writer.wait_closed()
        except (ConnectionError, OSError):
            pass


class BridgeServer:
    """Owns the 0600 Unix domain NDJSON socket and read-only 127.0.0.1 HTTP status server."""

    def __init__(
        self,
        *,
        socket_path: Path,
        http_host: str,
        http_port: int,
        on_event: Callable[[BridgeClientConn, dict[str, Any]], Awaitable[None]],
        on_disconnect: Callable[[BridgeClientConn], Awaitable[None]],
        get_health: Callable[[], dict[str, Any]],
        get_status: Callable[[], dict[str, Any]],
    ) -> None:
        self.socket_path = socket_path
        self.http_host = http_host
        self.http_port = http_port
        self._on_event = on_event
        self._on_disconnect = on_disconnect
        self._get_health = get_health
        self._get_status = get_status
        self._unix_server: asyncio.AbstractServer | None = None
        self._http_server: asyncio.AbstractServer | None = None
        self._clients: set[BridgeClientConn] = set()
        self._client_tasks: set[asyncio.Task[None]] = set()
        self.bound_http_port: int = http_port

    async def start(self) -> None:
        if self.http_host not in {"127.0.0.1", "::1", "localhost"}:
            raise ValueError(f"HTTP status server must bind to loopback only, got {self.http_host!r}")
        _ensure_secure_parent(self.socket_path)
        self._unix_server = await asyncio.start_unix_server(
            self._handle_unix_client,
            path=str(self.socket_path),
            limit=MAX_LINE_BYTES + 1024,
        )
        os.chmod(self.socket_path, 0o600)

        if self.http_port >= 0:
            self._http_server = await asyncio.start_server(
                self._handle_http_client,
                host=self.http_host,
                port=self.http_port,
                family=socket.AF_INET6 if self.http_host == "::1" else socket.AF_INET,
            )
            socks = self._http_server.sockets or []
            if socks:
                self.bound_http_port = int(socks[0].getsockname()[1])

        LOG.info(
            "bridge listening unix=%s http=http://%s:%d version=%s",
            self.socket_path,
            self.http_host,
            self.bound_http_port,
            __version__,
        )

    async def broadcast(self, event_type: str, payload: dict[str, Any], session_id: str = "") -> None:
        for client in list(self._clients):
            await client.send(event_type, payload, session_id=session_id)
            if client.closed:
                self._clients.discard(client)

    @property
    def client_count(self) -> int:
        return len(self._clients)

    async def _read_ndjson_line(self, reader: asyncio.StreamReader) -> bytes | None:
        try:
            line = await reader.readuntil(b"\n")
            return line[:-1]
        except asyncio.IncompleteReadError as exc:
            if not exc.partial:
                return None
            return exc.partial
        except asyncio.LimitOverrunError:
            raise ProtocolError("payload_too_large")

    async def _handle_unix_client(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        conn = BridgeClientConn(reader, writer)
        self._clients.add(conn)
        task = asyncio.current_task()
        if task is not None:
            self._client_tasks.add(task)
        try:
            while not conn.closed:
                try:
                    raw = await self._read_ndjson_line(reader)
                except ProtocolError as exc:
                    await conn.send(
                        "agent.text",
                        {"role": "error", "text": f"IPC error: {exc}", "code": "payload_too_large"},
                    )
                    break
                if raw is None:
                    break
                if not raw.strip():
                    continue
                try:
                    event = decode_event(raw)
                except ProtocolError as exc:
                    await conn.send(
                        "agent.text",
                        {"role": "error", "text": f"Invalid IPC event: {exc}", "code": "protocol_error"},
                    )
                    continue
                await self._on_event(conn, event)
        finally:
            self._clients.discard(conn)
            try:
                await conn.close()
                await self._on_disconnect(conn)
            finally:
                if task is not None:
                    self._client_tasks.discard(task)

    async def _handle_http_client(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            raw_req = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=5.0)
        except (asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, OSError):
            writer.close()
            return

        first_line = raw_req.split(b"\r\n", 1)[0].decode("latin-1", errors="replace")
        parts = first_line.split(" ")
        method = parts[0] if parts else ""
        target = parts[1].split("?", 1)[0] if len(parts) > 1 else "/"

        if method != "GET":
            code, reason, body = 405, "Method Not Allowed", {"error": "method_not_allowed"}
        elif target == "/health":
            code, reason, body = 200, "OK", self._get_health()
        elif target == "/status":
            code, reason, body = 200, "OK", self._get_status()
        else:
            code, reason, body = 404, "Not Found", {"error": "not_found"}

        payload = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        headers = (
            f"HTTP/1.1 {code} {reason}\r\n"
            f"Content-Type: application/json; charset=utf-8\r\n"
            f"Content-Length: {len(payload)}\r\n"
            "Cache-Control: no-store\r\n"
            "X-Content-Type-Options: nosniff\r\n"
            "Connection: close\r\n\r\n"
        ).encode("ascii")
        try:
            writer.write(headers + payload)
            await writer.drain()
        except (ConnectionError, OSError):
            pass
        finally:
            try:
                writer.close()
                await writer.wait_closed()
            except (ConnectionError, OSError):
                pass

    async def stop(self) -> None:
        for client in list(self._clients):
            await client.close()
        self._clients.clear()
        pending = [t for t in self._client_tasks if t is not asyncio.current_task()]
        if pending:
            await asyncio.gather(*pending, return_exceptions=True)
        self._client_tasks.clear()
        if self._unix_server is not None:
            self._unix_server.close()
            await self._unix_server.wait_closed()
            self._unix_server = None
        if self._http_server is not None:
            self._http_server.close()
            await self._http_server.wait_closed()
            self._http_server = None
        try:
            if self.socket_path.exists() and stat.S_ISSOCK(self.socket_path.lstat().st_mode):
                self.socket_path.unlink()
        except OSError:
            pass
