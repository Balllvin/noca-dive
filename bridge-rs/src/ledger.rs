//! Dedicated background SQLite audit writer via macOS SDK libsqlite3 (zero crates, 0600, zero raw media).

use std::ffi::{CStr, CString};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::ptr;
use std::sync::mpsc::{self, Sender};
use std::thread;

use crate::json::{self, Json};
use crate::protocol::now_ms;

const SQLITE_OK: i32 = 0;
const SQLITE_ROW: i32 = 100;
const SQLITE_OPEN_READWRITE: i32 = 0x0000_0002;
const SQLITE_OPEN_CREATE: i32 = 0x0000_0004;
const SQLITE_TRANSIENT: isize = -1;

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open_v2(filename: *const i8, pp_db: *mut *mut std::ffi::c_void, flags: i32, z_vfs: *const i8) -> i32;
    fn sqlite3_close(db: *mut std::ffi::c_void) -> i32;
    fn sqlite3_exec(
        db: *mut std::ffi::c_void,
        sql: *const i8,
        cb: Option<extern "C" fn() -> i32>,
        arg: *mut std::ffi::c_void,
        err: *mut *mut i8,
    ) -> i32;
    fn sqlite3_free(ptr: *mut std::ffi::c_void);
    fn sqlite3_prepare_v2(
        db: *mut std::ffi::c_void,
        z_sql: *const i8,
        n_byte: i32,
        pp_stmt: *mut *mut std::ffi::c_void,
        pz_tail: *mut *const i8,
    ) -> i32;
    fn sqlite3_step(stmt: *mut std::ffi::c_void) -> i32;
    fn sqlite3_finalize(stmt: *mut std::ffi::c_void) -> i32;
    fn sqlite3_bind_text(
        stmt: *mut std::ffi::c_void,
        idx: i32,
        val: *const i8,
        n: i32,
        destructor: isize,
    ) -> i32;
    fn sqlite3_bind_int64(stmt: *mut std::ffi::c_void, idx: i32, val: i64) -> i32;
    fn sqlite3_bind_double(stmt: *mut std::ffi::c_void, idx: i32, val: f64) -> i32;
    fn sqlite3_column_int64(stmt: *mut std::ffi::c_void, col: i32) -> i64;
    fn sqlite3_column_double(stmt: *mut std::ffi::c_void, col: i32) -> f64;
    fn sqlite3_column_text(stmt: *mut std::ffi::c_void, col: i32) -> *const i8;
}

const FORBIDDEN_MEDIA_KEYS: &[&str] = &[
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
];

pub fn validate_no_raw_media(val: &Json) -> Result<(), String> {
    match val {
        Json::Obj(map) => {
            for (k, v) in map {
                let lk = k.to_ascii_lowercase();
                if FORBIDDEN_MEDIA_KEYS.iter().any(|bad| lk == *bad) {
                    return Err(format!("forbidden media key {k:?} rejected by audit ledger"));
                }
                validate_no_raw_media(v)?;
            }
        }
        Json::Arr(items) => {
            for v in items {
                validate_no_raw_media(v)?;
            }
        }
        Json::Str(s) => {
            let trimmed = s.trim_start();
            let low = trimmed.get(..trimmed.len().min(32)).unwrap_or(trimmed).to_ascii_lowercase();
            if low.starts_with("data:image/") || low.starts_with("data:audio/") || low.starts_with("data:video/") {
                return Err("inline media data URI rejected by audit ledger".into());
            }
        }
        _ => {}
    }
    Ok(())
}

enum DbMsg {
    StartSession {
        session_id: String,
        mode: String,
        voice_mode: String,
        action_speed: String,
        dry_run: bool,
        model_name: String,
    },
    EndSession {
        session_id: String,
        reason: String,
    },
    LogEvent {
        session_id: String,
        event_type: String,
        route: String,
        summary: String,
        risk_tier: String,
        decision: String,
        latency_ms: f64,
        ok: bool,
        meta_json: String,
    },
    LogConfirm {
        confirm_id: String,
        session_id: String,
        batch_id: String,
        risk_tier: String,
        categories_json: String,
        summary: String,
        untrusted: bool,
        decision: String,
        decided_by: String,
    },
    LogLatency {
        session_id: String,
        stage: String,
        route: String,
        latency_ms: f64,
        detail: String,
    },
    RecentEntries {
        limit: i64,
        session_id: Option<String>,
        reply: Sender<Vec<Json>>,
    },
    Flush(Sender<()>),
    Shutdown,
}

fn exec_sql(db: *mut std::ffi::c_void, sql: &str) -> Result<(), String> {
    let csql = CString::new(sql).map_err(|_| "sql NUL")?;
    let mut err_ptr: *mut i8 = ptr::null_mut();
    let rc = unsafe { sqlite3_exec(db, csql.as_ptr(), None, ptr::null_mut(), &mut err_ptr) };
    if rc != SQLITE_OK {
        let msg = if !err_ptr.is_null() {
            let s = unsafe { CStr::from_ptr(err_ptr).to_string_lossy().into_owned() };
            unsafe { sqlite3_free(err_ptr as *mut std::ffi::c_void) };
            s
        } else {
            format!("sqlite error {rc}")
        };
        return Err(msg);
    }
    Ok(())
}

fn bind_str(stmt: *mut std::ffi::c_void, idx: i32, s: &str) {
    let bytes = s.as_bytes();
    let max = bytes.len().min(2000);
    unsafe {
        sqlite3_bind_text(stmt, idx, bytes.as_ptr() as *const i8, max as i32, SQLITE_TRANSIENT);
    }
}

fn open_db(path: &Path) -> Result<*mut std::ffi::c_void, String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir ledger dir: {e}"))?;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }
    let cpath = CString::new(path.to_string_lossy().as_bytes()).map_err(|_| "bad db path")?;
    let mut db: *mut std::ffi::c_void = ptr::null_mut();
    let rc = unsafe {
        sqlite3_open_v2(cpath.as_ptr(), &mut db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, ptr::null())
    };
    if rc != SQLITE_OK || db.is_null() {
        return Err(format!("sqlite3_open_v2 failed: {rc}"));
    }
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    exec_sql(
        db,
        "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=NORMAL;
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
         );",
    )?;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    Ok(db)
}

#[derive(Clone)]
pub struct AuditLedger {
    tx: Sender<DbMsg>,
}

impl AuditLedger {
    pub fn open(path: &Path) -> Result<Self, String> {
        let db = open_db(path)? as usize;
        let (tx, rx) = mpsc::channel::<DbMsg>();
        thread::Builder::new()
            .name("noca-sqlite".into())
            .spawn(move || {
                let db = db as *mut std::ffi::c_void;
                while let Ok(msg) = rx.recv() {
                    match msg {
                        DbMsg::StartSession { session_id, mode, voice_mode, action_speed, dry_run, model_name } => {
                            let sql = CString::new(
                                "INSERT OR REPLACE INTO sessions (session_id,started_at_ms,mode,voice_mode,action_speed,dry_run,model_name) VALUES (?,?,?,?,?,?,?)",
                            ).unwrap();
                            let mut stmt: *mut std::ffi::c_void = ptr::null_mut();
                            if unsafe { sqlite3_prepare_v2(db, sql.as_ptr(), -1, &mut stmt, ptr::null_mut()) } == SQLITE_OK {
                                bind_str(stmt, 1, &session_id);
                                unsafe { sqlite3_bind_int64(stmt, 2, now_ms()); }
                                bind_str(stmt, 3, &mode);
                                bind_str(stmt, 4, &voice_mode);
                                bind_str(stmt, 5, &action_speed);
                                unsafe { sqlite3_bind_int64(stmt, 6, dry_run as i64); }
                                bind_str(stmt, 7, &model_name);
                                unsafe { sqlite3_step(stmt); sqlite3_finalize(stmt); }
                            }
                        }
                        DbMsg::EndSession { session_id, reason } => {
                            let sql = CString::new("UPDATE sessions SET ended_at_ms=?, end_reason=? WHERE session_id=?").unwrap();
                            let mut stmt: *mut std::ffi::c_void = ptr::null_mut();
                            if unsafe { sqlite3_prepare_v2(db, sql.as_ptr(), -1, &mut stmt, ptr::null_mut()) } == SQLITE_OK {
                                unsafe { sqlite3_bind_int64(stmt, 1, now_ms()); }
                                bind_str(stmt, 2, &reason);
                                bind_str(stmt, 3, &session_id);
                                unsafe { sqlite3_step(stmt); sqlite3_finalize(stmt); }
                            }
                        }
                        DbMsg::LogEvent { session_id, event_type, route, summary, risk_tier, decision, latency_ms, ok, meta_json } => {
                            let sql = CString::new(
                                "INSERT INTO audit_events (ts_ms,session_id,event_type,route,summary,risk_tier,decision,latency_ms,ok,metadata_json) VALUES (?,?,?,?,?,?,?,?,?,?)",
                            ).unwrap();
                            let mut stmt: *mut std::ffi::c_void = ptr::null_mut();
                            if unsafe { sqlite3_prepare_v2(db, sql.as_ptr(), -1, &mut stmt, ptr::null_mut()) } == SQLITE_OK {
                                unsafe { sqlite3_bind_int64(stmt, 1, now_ms()); }
                                bind_str(stmt, 2, &session_id);
                                bind_str(stmt, 3, &event_type);
                                bind_str(stmt, 4, &route);
                                bind_str(stmt, 5, &summary);
                                bind_str(stmt, 6, &risk_tier);
                                bind_str(stmt, 7, &decision);
                                unsafe { sqlite3_bind_double(stmt, 8, latency_ms); }
                                unsafe { sqlite3_bind_int64(stmt, 9, ok as i64); }
                                bind_str(stmt, 10, &meta_json);
                                unsafe { sqlite3_step(stmt); sqlite3_finalize(stmt); }
                            }
                        }
                        DbMsg::LogConfirm { confirm_id, session_id, batch_id, risk_tier, categories_json, summary, untrusted, decision, decided_by } => {
                            let sql = CString::new(
                                "INSERT OR REPLACE INTO confirmations (confirm_id,session_id,batch_id,ts_ms,risk_tier,categories_json,summary,untrusted_screen_flag,decision,decided_by,decided_at_ms) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                            ).unwrap();
                            let mut stmt: *mut std::ffi::c_void = ptr::null_mut();
                            let ts = now_ms();
                            if unsafe { sqlite3_prepare_v2(db, sql.as_ptr(), -1, &mut stmt, ptr::null_mut()) } == SQLITE_OK {
                                bind_str(stmt, 1, &confirm_id);
                                bind_str(stmt, 2, &session_id);
                                bind_str(stmt, 3, &batch_id);
                                unsafe { sqlite3_bind_int64(stmt, 4, ts); }
                                bind_str(stmt, 5, &risk_tier);
                                bind_str(stmt, 6, &categories_json);
                                bind_str(stmt, 7, &summary);
                                unsafe { sqlite3_bind_int64(stmt, 8, untrusted as i64); }
                                bind_str(stmt, 9, &decision);
                                bind_str(stmt, 10, &decided_by);
                                unsafe { sqlite3_bind_int64(stmt, 11, ts); }
                                unsafe { sqlite3_step(stmt); sqlite3_finalize(stmt); }
                            }
                        }
                        DbMsg::LogLatency { session_id, stage, route, latency_ms, detail } => {
                            let sql = CString::new(
                                "INSERT INTO latency_metrics (ts_ms,session_id,stage,route,latency_ms,detail) VALUES (?,?,?,?,?,?)",
                            ).unwrap();
                            let mut stmt: *mut std::ffi::c_void = ptr::null_mut();
                            if unsafe { sqlite3_prepare_v2(db, sql.as_ptr(), -1, &mut stmt, ptr::null_mut()) } == SQLITE_OK {
                                unsafe { sqlite3_bind_int64(stmt, 1, now_ms()); }
                                bind_str(stmt, 2, &session_id);
                                bind_str(stmt, 3, &stage);
                                bind_str(stmt, 4, &route);
                                unsafe { sqlite3_bind_double(stmt, 5, latency_ms); }
                                bind_str(stmt, 6, &detail);
                                unsafe { sqlite3_step(stmt); sqlite3_finalize(stmt); }
                            }
                        }
                        DbMsg::RecentEntries { limit, session_id, reply } => {
                            let mut rows = Vec::new();
                            let query = if session_id.is_some() {
                                "SELECT id,ts_ms,session_id,event_type,route,summary,risk_tier,decision,latency_ms,ok FROM audit_events WHERE session_id=? ORDER BY id DESC LIMIT ?"
                            } else {
                                "SELECT id,ts_ms,session_id,event_type,route,summary,risk_tier,decision,latency_ms,ok FROM audit_events ORDER BY id DESC LIMIT ?"
                            };
                            let csql = CString::new(query).unwrap();
                            let mut stmt: *mut std::ffi::c_void = ptr::null_mut();
                            if unsafe { sqlite3_prepare_v2(db, csql.as_ptr(), -1, &mut stmt, ptr::null_mut()) } == SQLITE_OK {
                                if let Some(ref sid) = session_id {
                                    bind_str(stmt, 1, sid);
                                    unsafe { sqlite3_bind_int64(stmt, 2, limit.clamp(1, 200)); }
                                } else {
                                    unsafe { sqlite3_bind_int64(stmt, 1, limit.clamp(1, 200)); }
                                }
                                while unsafe { sqlite3_step(stmt) } == SQLITE_ROW {
                                    let col_s = |c: i32| -> String {
                                        let p = unsafe { sqlite3_column_text(stmt, c) };
                                        if p.is_null() {
                                            String::new()
                                        } else {
                                            unsafe { CStr::from_ptr(p).to_string_lossy().into_owned() }
                                        }
                                    };
                                    rows.push(json::obj(vec![
                                        ("id", Json::Num(unsafe { sqlite3_column_int64(stmt, 0) } as f64)),
                                        ("ts_ms", Json::Num(unsafe { sqlite3_column_int64(stmt, 1) } as f64)),
                                        ("session_id", Json::Str(col_s(2))),
                                        ("event_type", Json::Str(col_s(3))),
                                        ("route", Json::Str(col_s(4))),
                                        ("summary", Json::Str(col_s(5))),
                                        ("risk_tier", Json::Str(col_s(6))),
                                        ("decision", Json::Str(col_s(7))),
                                        ("latency_ms", Json::Num(unsafe { sqlite3_column_double(stmt, 8) })),
                                        ("ok", Json::Bool(unsafe { sqlite3_column_int64(stmt, 9) } != 0)),
                                    ]));
                                }
                                unsafe { sqlite3_finalize(stmt); }
                            }
                            let _ = reply.send(rows);
                        }
                        DbMsg::Flush(done) => {
                            let _ = done.send(());
                        }
                        DbMsg::Shutdown => break,
                    }
                }
                unsafe { sqlite3_close(db); }
            })
            .map_err(|e| format!("spawn sqlite thread: {e}"))?;
        Ok(Self { tx })
    }

    pub fn start_session(&self, session_id: &str, mode: &str, voice_mode: &str, action_speed: &str, dry_run: bool, model_name: &str) {
        let _ = self.tx.send(DbMsg::StartSession {
            session_id: session_id.to_string(),
            mode: mode.to_string(),
            voice_mode: voice_mode.to_string(),
            action_speed: action_speed.to_string(),
            dry_run,
            model_name: model_name.to_string(),
        });
    }

    pub fn end_session(&self, session_id: &str, reason: &str) {
        let _ = self.tx.send(DbMsg::EndSession {
            session_id: session_id.to_string(),
            reason: reason.to_string(),
        });
    }

    pub fn log_event(
        &self,
        session_id: &str,
        event_type: &str,
        route: &str,
        summary: &str,
        risk_tier: &str,
        decision: &str,
        latency_ms: f64,
        ok: bool,
        meta: Json,
    ) -> Result<(), String> {
        validate_no_raw_media(&meta)?;
        let _ = self.tx.send(DbMsg::LogEvent {
            session_id: session_id.to_string(),
            event_type: event_type.to_string(),
            route: route.to_string(),
            summary: summary.to_string(),
            risk_tier: risk_tier.to_string(),
            decision: decision.to_string(),
            latency_ms,
            ok,
            meta_json: meta.to_json_string(),
        });
        Ok(())
    }

    pub fn log_confirmation(
        &self,
        confirm_id: &str,
        session_id: &str,
        batch_id: &str,
        risk_tier: &str,
        categories: &[&str],
        summary: &str,
        untrusted: bool,
        decision: &str,
        decided_by: &str,
    ) {
        let cats = Json::Arr(categories.iter().map(|c| Json::Str((*c).to_string())).collect());
        let _ = self.tx.send(DbMsg::LogConfirm {
            confirm_id: confirm_id.to_string(),
            session_id: session_id.to_string(),
            batch_id: batch_id.to_string(),
            risk_tier: risk_tier.to_string(),
            categories_json: cats.to_json_string(),
            summary: summary.to_string(),
            untrusted,
            decision: decision.to_string(),
            decided_by: decided_by.to_string(),
        });
    }

    pub fn log_latency(&self, session_id: &str, stage: &str, route: &str, latency_ms: f64, detail: &str) {
        let _ = self.tx.send(DbMsg::LogLatency {
            session_id: session_id.to_string(),
            stage: stage.to_string(),
            route: route.to_string(),
            latency_ms,
            detail: detail.to_string(),
        });
    }

    pub fn recent_entries(&self, limit: i64, session_id: Option<&str>) -> Vec<Json> {
        let (rtx, rrx) = mpsc::channel();
        if self.tx.send(DbMsg::RecentEntries {
            limit,
            session_id: session_id.map(str::to_string),
            reply: rtx,
        }).is_err() {
            return Vec::new();
        }
        rrx.recv().unwrap_or_default()
    }

    pub fn flush(&self) {
        let (tx, rx) = mpsc::channel();
        if self.tx.send(DbMsg::Flush(tx)).is_ok() {
            let _ = rx.recv();
        }
    }

    pub fn shutdown(&self) {
        let _ = self.tx.send(DbMsg::Shutdown);
    }
}
