"""CLI entry point for the NOCA Dive Runtime Bridge."""

from __future__ import annotations

import argparse
import asyncio
import logging
from pathlib import Path
import signal
import sys

from .gemma4_client import Gemma4Client
from .ledger import AuditLedger
from .orchestrator import SessionOrchestrator
from .server import BridgeServer, default_socket_path
from .tinyasr_client import (
    DEFAULT_TINYASR_BIN,
    DEFAULT_TINYASR_MODEL_DIR,
    DEFAULT_TINYASR_SOCKET,
    TinyAsrClient,
)
from .tts_client import (
    DEFAULT_TTS_MODEL_DIR,
    DEFAULT_TTS_SCRIPT,
    DEFAULT_TTS_SOCKET,
    TtsClient,
)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="NOCA Dive Runtime Bridge")
    p.add_argument("--socket", type=Path, default=default_socket_path())
    p.add_argument("--http-host", default="127.0.0.1")
    p.add_argument("--http-port", type=int, default=18220)
    p.add_argument("--model-url", default="http://127.0.0.1:18210")
    p.add_argument("--model-name", default="NOCA-1.2-E2B")
    p.add_argument("--spec-mode", default="assistant")
    p.add_argument("--asr-socket", type=Path, default=DEFAULT_TINYASR_SOCKET)
    p.add_argument("--asr-bin", type=Path, default=DEFAULT_TINYASR_BIN)
    p.add_argument("--asr-model-dir", type=Path, default=DEFAULT_TINYASR_MODEL_DIR)
    p.add_argument("--spawn-asr", action="store_true")
    p.add_argument("--disable-asr", action="store_true")
    p.add_argument("--tts-socket", type=Path, default=DEFAULT_TTS_SOCKET)
    p.add_argument("--tts-script", type=Path, default=DEFAULT_TTS_SCRIPT)
    p.add_argument("--tts-model-dir", type=Path, default=DEFAULT_TTS_MODEL_DIR)
    p.add_argument("--tts-voice", default="amelia")
    p.add_argument("--tts-rate", type=float, default=1.0)
    p.add_argument("--spawn-tts", action="store_true")
    p.add_argument("--disable-tts", action="store_true")
    p.add_argument(
        "--db",
        type=Path,
        default=Path.home() / ".local" / "state" / "noca-dive" / "audit.sqlite3",
    )
    p.add_argument("--confirm-timeout-ms", type=int, default=30_000)
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--log-level", default="INFO")
    return p.parse_args(argv)


async def run_bridge(args: argparse.Namespace) -> int:
    logging.basicConfig(
        level=getattr(logging, args.log_level.upper(), logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    ledger = AuditLedger(args.db)
    model_client = Gemma4Client(base_url=args.model_url, model_name=args.model_name)

    server_holder: list[BridgeServer] = []

    async def broadcast(event_type: str, payload: dict, session_id: str) -> None:
        if server_holder:
            await server_holder[0].broadcast(event_type, payload, session_id=session_id)

    orch = SessionOrchestrator(
        broadcast=broadcast,
        ledger=ledger,
        model_client=model_client,
        confirm_timeout_ms=args.confirm_timeout_ms,
        dry_run=args.dry_run,
        model_spec_mode=args.spec_mode,
    )

    asr_client: TinyAsrClient | None = None
    if not args.disable_asr:
        asr_client = TinyAsrClient(
            on_event=orch.handle_asr_event,
            socket_path=args.asr_socket,
            binary_path=args.asr_bin,
            model_dir=args.asr_model_dir,
            spawn=args.spawn_asr,
        )
        orch.asr_client = asr_client

    tts_client: TtsClient | None = None
    if not args.disable_tts:
        tts_client = TtsClient(
            on_event=orch.handle_tts_event,
            socket_path=args.tts_socket,
            binary_path=args.tts_script,
            model_dir=args.tts_model_dir,
            spawn=args.spawn_tts,
            default_voice=args.tts_voice,
            default_rate=args.tts_rate,
        )
        orch.tts_client = tts_client

    server = BridgeServer(
        socket_path=args.socket,
        http_host=args.http_host,
        http_port=args.http_port,
        on_event=orch.handle_client_event,
        on_disconnect=orch.handle_client_disconnect,
        get_health=orch.health_snapshot,
        get_status=orch.status_snapshot,
    )
    server_holder.append(server)

    await orch.refresh_model_ready()
    await server.start()
    if asr_client is not None:
        await asr_client.start()
    if tts_client is not None:
        await tts_client.start()

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass

    await stop_event.wait()
    if tts_client is not None:
        await tts_client.stop()
    if asr_client is not None:
        await asr_client.stop()
    await server.stop()
    ledger.close()
    return 0


def main(argv: list[str] | None = None) -> None:
    args = parse_args(argv)
    sys.exit(asyncio.run(run_bridge(args)))


if __name__ == "__main__":
    main()
