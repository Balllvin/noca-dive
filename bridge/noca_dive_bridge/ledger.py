"""Local SQLite task & audit ledger with strict zero-raw-media enforcement."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import time
from typing import Any

# Forbidden payload keys so raw screen video, screenshots, or mic audio can never hit disk.
_FORBIDDEN_MEDIA_KEYS = frozenset({
    "data_base64",
    "data_b64",
    "image_base64",
    "image_bytes",
    "frame_bytes",
    "screenshot",
    "screenshot_bytes",
    "audio_pcm",
    "audio_bytes",
    "audio_b64",
    "audio_base64",
    "pcm_b64",
    "pcm_base64",
    "tts_audio",
    "video_bytes",
    "video_frame",
    "raw_media",
})


class MediaRetentionError(ValueError):
    """Raised if caller attempts to store raw video, screenshot, or audio data."""


def _sanitize_meta(obj: Any) -> Any:
    if isinstance(obj, (bytes, bytearray, memoryview)):
        raise MediaRetentionError("binary media blobs are prohibited in the SQLite audit ledger")
    if isinstance(obj, dict):
        cleaned: dict[str, Any] = {}
        for k, v in obj.items():
            lk = str(k).lower()
            if lk in _FORBIDDEN_MEDIA_KEYS:
                raise MediaRetentionError(f"forbidden media key {k!r} rejected by audit ledger")
            cleaned[str(k)] = _sanitize_meta(v)
        return cleaned
    if isinstance(obj, list):
        return [_sanitize_meta(item) for item in obj]
    if isinstance(obj, str):
        low = obj.lstrip()[:32].lower()
        if low.startswith(("data:image/", "data:audio/", "data:video/")):
            raise MediaRetentionError("inline media data URI rejected by audit ledger")
        return obj[:2000]
    return obj


class AuditLedger:
    """WAL-mode SQLite ledger storing text transcripts, actions, decisions, and latencies only."""

    def __init__(self, db_path: str | Path) -> None:
        self.db_path = Path(db_path)
        if str(db_path) != ":memory:":
            self.db_path.parent.mkdir(parents=True, exist_ok=True)
            os.chmod(self.db_path.parent, 0o700)
        self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        if str(db_path) != ":memory:" and self.db_path.exists():
            os.chmod(self.db_path, 0o600)
        self._init_schema()

    def _init_schema(self) -> None:
        self._conn.executescript(
            """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;

            CREATE TABLE IF NOT EXISTS sessions (
                session_id TEXT PRIMARY KEY,
                started_at_ms INTEGER NOT NULL,
                ended_at_ms INTEGER,
                mode TEXT NOT NULL,
                voice_mode TEXT NOT NULL,
                action_speed TEXT NOT NULL,
                dry_run INTEGER NOT NULL,
                model_name TEXT NOT NULL,
                end_reason TEXT DEFAULT ''
            );

            CREATE TABLE IF NOT EXISTS audit_events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts_ms INTEGER NOT NULL,
                session_id TEXT NOT NULL,
                event_type TEXT NOT NULL,
                route TEXT NOT NULL DEFAULT '',
                summary TEXT NOT NULL DEFAULT '',
                risk_tier TEXT NOT NULL DEFAULT '',
                decision TEXT NOT NULL DEFAULT '',
                latency_ms REAL NOT NULL DEFAULT 0.0,
                ok INTEGER NOT NULL DEFAULT 1,
                metadata_json TEXT NOT NULL DEFAULT '{}'
            );

            CREATE INDEX IF NOT EXISTS idx_audit_ts ON audit_events(ts_ms DESC);
            CREATE INDEX IF NOT EXISTS idx_audit_session ON audit_events(session_id, id DESC);

            CREATE TABLE IF NOT EXISTS confirmations (
                confirm_id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                batch_id TEXT NOT NULL,
                ts_ms INTEGER NOT NULL,
                risk_tier TEXT NOT NULL,
                categories_json TEXT NOT NULL,
                summary TEXT NOT NULL,
                untrusted_screen_flag INTEGER NOT NULL,
                decision TEXT NOT NULL,
                decided_by TEXT NOT NULL,
                decided_at_ms INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS latency_metrics (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts_ms INTEGER NOT NULL,
                session_id TEXT NOT NULL,
                stage TEXT NOT NULL,
                route TEXT NOT NULL,
                latency_ms REAL NOT NULL,
                detail TEXT NOT NULL DEFAULT ''
            );
            """
        )
        self._conn.commit()
        if str(self.db_path) != ":memory:" and self.db_path.exists():
            os.chmod(self.db_path, 0o600)

    def start_session(
        self,
        *,
        session_id: str,
        mode: str,
        voice_mode: str,
        action_speed: str,
        dry_run: bool,
        model_name: str,
        ts_ms: int | None = None,
    ) -> None:
        now = int(time.time() * 1000) if ts_ms is None else ts_ms
        self._conn.execute(
            """
            INSERT OR REPLACE INTO sessions
                (session_id, started_at_ms, mode, voice_mode, action_speed, dry_run, model_name)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (session_id, now, mode, voice_mode, action_speed, int(dry_run), model_name),
        )
        self._conn.commit()

    def end_session(self, session_id: str, reason: str, ts_ms: int | None = None) -> None:
        now = int(time.time() * 1000) if ts_ms is None else ts_ms
        self._conn.execute(
            "UPDATE sessions SET ended_at_ms = ?, end_reason = ? WHERE session_id = ?",
            (now, reason[:200], session_id),
        )
        self._conn.commit()

    def log_event(
        self,
        *,
        session_id: str,
        event_type: str,
        summary: str,
        route: str = "",
        risk_tier: str = "",
        decision: str = "",
        latency_ms: float = 0.0,
        ok: bool = True,
        metadata: dict[str, Any] | None = None,
        ts_ms: int | None = None,
    ) -> int:
        clean_meta = _sanitize_meta(metadata or {})
        now = int(time.time() * 1000) if ts_ms is None else ts_ms
        cur = self._conn.execute(
            """
            INSERT INTO audit_events
                (ts_ms, session_id, event_type, route, summary, risk_tier, decision, latency_ms, ok, metadata_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                now,
                session_id,
                event_type[:100],
                route[:40],
                summary[:500],
                risk_tier[:40],
                decision[:40],
                float(latency_ms),
                int(bool(ok)),
                json.dumps(clean_meta, ensure_ascii=False, separators=(",", ":")),
            ),
        )
        self._conn.commit()
        return int(cur.lastrowid)

    def log_confirmation(
        self,
        *,
        confirm_id: str,
        session_id: str,
        batch_id: str,
        risk_tier: str,
        categories: list[str],
        summary: str,
        untrusted_screen_flag: bool,
        decision: str,
        decided_by: str,
        ts_ms: int | None = None,
    ) -> None:
        now = int(time.time() * 1000) if ts_ms is None else ts_ms
        self._conn.execute(
            """
            INSERT OR REPLACE INTO confirmations
                (confirm_id, session_id, batch_id, ts_ms, risk_tier, categories_json,
                 summary, untrusted_screen_flag, decision, decided_by, decided_at_ms)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                confirm_id,
                session_id,
                batch_id,
                now,
                risk_tier,
                json.dumps(categories),
                summary[:500],
                int(bool(untrusted_screen_flag)),
                decision,
                decided_by,
                now,
            ),
        )
        self._conn.commit()

    def log_latency(
        self,
        *,
        session_id: str,
        stage: str,
        route: str,
        latency_ms: float,
        detail: str = "",
        ts_ms: int | None = None,
    ) -> None:
        now = int(time.time() * 1000) if ts_ms is None else ts_ms
        self._conn.execute(
            """
            INSERT INTO latency_metrics (ts_ms, session_id, stage, route, latency_ms, detail)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (now, session_id, stage[:64], route[:32], float(latency_ms), detail[:200]),
        )
        self._conn.commit()

    def recent_entries(self, limit: int = 50, session_id: str | None = None) -> list[dict[str, Any]]:
        clamped = max(1, min(200, int(limit)))
        if session_id:
            rows = self._conn.execute(
                """
                SELECT id, ts_ms, session_id, event_type, route, summary, risk_tier, decision, latency_ms, ok
                FROM audit_events WHERE session_id = ? ORDER BY id DESC LIMIT ?
                """,
                (session_id, clamped),
            ).fetchall()
        else:
            rows = self._conn.execute(
                """
                SELECT id, ts_ms, session_id, event_type, route, summary, risk_tier, decision, latency_ms, ok
                FROM audit_events ORDER BY id DESC LIMIT ?
                """,
                (clamped,),
            ).fetchall()
        return [
            {
                "id": int(r["id"]),
                "ts_ms": int(r["ts_ms"]),
                "session_id": r["session_id"],
                "event_type": r["event_type"],
                "route": r["route"],
                "summary": r["summary"],
                "risk_tier": r["risk_tier"],
                "decision": r["decision"],
                "latency_ms": float(r["latency_ms"]),
                "ok": bool(r["ok"]),
            }
            for r in rows
        ]

    def close(self) -> None:
        self._conn.close()
