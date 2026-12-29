//! Full-duplex zero-copy session orchestrator for noca-dive-core (pure Rust).

use std::collections::HashMap;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crate::fast_router::{match_fast_command, match_fast_opcode, FastAction};
use crate::gemma4_client::Gemma4Client;
use crate::ipc_clients::SubprocessIpcClient;
use crate::json::{self, Json};
use crate::ledger::AuditLedger;
use crate::noca_adapter::{
    build_dive_tools_json, compact_history, computer_use_system_prompt, translate_tool_calls,
};
use crate::protocol::{
    as_bytes, decode_envelope, encode_envelope, now_ms, read_struct, NdAsrEventBin, NdFastCmd,
    NdFrameHeader, NdFrameMeta, NdInspectMeta, NdPcmHeader, NdTakeoverAbort, FLAG_RAW_BINARY,
    FLAG_URGENT, KIND_ASR_EVENT_BIN, KIND_FAST_CMD, KIND_FRAME_READY, KIND_INSPECT_READY, KIND_JSON_EVENT,
    KIND_TAKEOVER_ABORT, KIND_TTS_PCM_NOTIFY, MAX_LINE_BYTES, NDB2_MAGIC,
};
use crate::sandbox::{evaluate_action_batch, PolicyContext, PolicyDecision, PolicyPreset, SandboxPolicy};
use crate::shm::{FrameShm, PcmRingShm};
use crate::tasks::{TaskManager, TaskStatus};

pub struct OrchestratorConfig {
    pub ndjson_socket: PathBuf,
    pub bin_socket: PathBuf,
    pub http_port: u16,
    pub confirm_timeout_ms: u64,
    pub dry_run: bool,
    #[allow(dead_code)]
    pub model_spec_mode: String,
    pub frame_shm: Arc<FrameShm>,
    pub tts_shm: Arc<PcmRingShm>,
}

enum ClientTx {
    Ndjson(Arc<Mutex<(UnixStream, i64)>>, Arc<AtomicBool>),
    Binary(Arc<Mutex<(UnixStream, u32)>>),
}

impl ClientTx {
    fn mark_session(&self) {
        if let ClientTx::Ndjson(_, is_sess) = self {
            is_sess.store(true, Ordering::Release);
        }
    }

    fn is_session(&self) -> bool {
        match self {
            ClientTx::Ndjson(_, is_sess) => is_sess.load(Ordering::Acquire),
            ClientTx::Binary(_) => true,
        }
    }

    fn send_json(&self, event_type: &str, payload: Json, session_id: &str) -> bool {
        match self {
            ClientTx::Ndjson(m, _) => {
                let mut g = m.lock().unwrap();
                g.1 += 1;
                let Ok(line) = encode_envelope(event_type, payload, g.1, session_id) else {
                    return false;
                };
                g.0.write_all(line.as_bytes()).is_ok()
                    && g.0.write_all(b"\n").is_ok()
                    && g.0.flush().is_ok()
            }
            ClientTx::Binary(m) => {
                let mut g = m.lock().unwrap();
                g.1 = g.1.wrapping_add(1);
                let Ok(line) = encode_envelope(event_type, payload, g.1 as i64, session_id) else {
                    return false;
                };
                let bytes = line.as_bytes();
                let hdr = NdFrameHeader {
                    magic: NDB2_MAGIC,
                    kind: KIND_JSON_EVENT,
                    flags: 0,
                    payload_len: bytes.len() as u32,
                    seq: g.1,
                };
                g.0.write_all(as_bytes(&hdr)).is_ok()
                    && g.0.write_all(bytes).is_ok()
                    && g.0.flush().is_ok()
            }
        }
    }

    fn send_binary(&self, kind: u16, flags: u16, payload: &[u8]) -> bool {
        match self {
            ClientTx::Ndjson(_, _) => false,
            ClientTx::Binary(m) => {
                let mut g = m.lock().unwrap();
                g.1 = g.1.wrapping_add(1);
                let hdr = NdFrameHeader {
                    magic: NDB2_MAGIC,
                    kind,
                    flags,
                    payload_len: payload.len() as u32,
                    seq: g.1,
                };
                g.0.write_all(as_bytes(&hdr)).is_ok()
                    && g.0.write_all(payload).is_ok()
                    && g.0.flush().is_ok()
            }
        }
    }
}

struct SessionState {
    session_id: String,
    state: String,
    mode: String,
    action_speed: String,
    voice_mode: String,
    muted: bool,
    paused: bool,
    dry_run: bool,
    model_ready: bool,
    asr_ready: bool,
    asr_degraded_reason: String,
    tts_ready: bool,
    tts_degraded_reason: String,
    tts_voice: String,
    tts_rate: f64,
    tts_muted: bool,
    tts_speaking: bool,
    active_task: String,
    active_task_id: String,
    active_batch_id: String,
    active_policy: SandboxPolicy,
    current_url: String,
    current_app: String,
    last_route: String,
    last_latency_us: f64,
    vlm_calls: u64,
    fast_commands: u64,
    dropped_stale_frames: u64,
    prefill_warms: u64,
    warning: String,
    permissions: HashMap<String, bool>,
    latest_frame: Option<NdFrameMeta>,
    latest_frame_b64: String,
    latest_frame_mime: String,
    frame_consumed: bool,
    last_partial_spec: String,
    fast_latencies_us: Vec<f64>,
    screen_text_hints: Vec<String>,
    pending_confirms: HashMap<String, Sender<(String, String)>>,
    pending_results: HashMap<String, Sender<Json>>,
    pending_inspects: HashMap<String, Sender<Option<Json>>>,
    task_cancel: Arc<AtomicBool>,
}

pub struct Orchestrator {
    pub cfg: OrchestratorConfig,
    pub ledger: AuditLedger,
    pub model: Arc<Gemma4Client>,
    pub asr: Option<Arc<SubprocessIpcClient>>,
    pub tts: Option<Arc<SubprocessIpcClient>>,
    pub tasks: TaskManager,
    state: Mutex<SessionState>,
    clients: Mutex<Vec<ClientTx>>,
    confirm_seq: AtomicU64,
    batch_seq: AtomicU64,
    tts_seq: AtomicU64,
}

fn percentile(vals: &[f64], p: f64) -> f64 {
    if vals.is_empty() {
        return 0.0;
    }
    let mut s = vals.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let idx = ((s.len() as f64 - 1.0) * p).round().clamp(0.0, (s.len() - 1) as f64) as usize;
    s[idx]
}

fn make_session_id() -> String {
    format!("sess_{:x}", now_ms() as u64)
}

impl Orchestrator {
    pub fn new(
        cfg: OrchestratorConfig,
        ledger: AuditLedger,
        model: Arc<Gemma4Client>,
        asr: Option<Arc<SubprocessIpcClient>>,
        tts: Option<Arc<SubprocessIpcClient>>,
    ) -> Arc<Self> {
        let model_ready = model.is_ready();
        let dry_run = cfg.dry_run;
        Arc::new(Self {
            cfg,
            ledger,
            model,
            asr,
            tts,
            tasks: TaskManager::new(),
            state: Mutex::new(SessionState {
                session_id: String::new(),
                state: "idle".into(),
                mode: "guide".into(),
                action_speed: "balanced".into(),
                voice_mode: "ptt".into(),
                muted: false,
                paused: false,
                dry_run,
                model_ready,
                asr_ready: false,
                asr_degraded_reason: String::new(),
                tts_ready: false,
                tts_degraded_reason: String::new(),
                tts_voice: "amelia".into(),
                tts_rate: 1.0,
                tts_muted: false,
                tts_speaking: false,
                active_task: String::new(),
                active_task_id: String::new(),
                active_batch_id: String::new(),
                active_policy: SandboxPolicy::from_preset(PolicyPreset::GuideOnly),
                current_url: String::new(),
                current_app: String::new(),
                last_route: String::new(),
                last_latency_us: 0.0,
                vlm_calls: 0,
                fast_commands: 0,
                dropped_stale_frames: 0,
                prefill_warms: 0,
                warning: String::new(),
                permissions: HashMap::new(),
                latest_frame: None,
                latest_frame_b64: String::new(),
                latest_frame_mime: "image/jpeg".into(),
                frame_consumed: true,
                last_partial_spec: String::new(),
                fast_latencies_us: Vec::with_capacity(256),
                screen_text_hints: Vec::new(),
                pending_confirms: HashMap::new(),
                pending_results: HashMap::new(),
                pending_inspects: HashMap::new(),
                task_cancel: Arc::new(AtomicBool::new(false)),
            }),
            clients: Mutex::new(Vec::new()),
            confirm_seq: AtomicU64::new(0),
            batch_seq: AtomicU64::new(0),
            tts_seq: AtomicU64::new(0),
        })
    }

    pub fn health_snapshot(&self) -> Json {
        let st = self.state.lock().unwrap();
        let mut degraded = Vec::new();
        if !st.model_ready {
            degraded.push(Json::Str("model_unavailable".into()));
        }
        if !st.asr_ready {
            degraded.push(Json::Str("asr_unavailable".into()));
        }
        if !st.tts_ready {
            degraded.push(Json::Str("tts_unavailable".into()));
        }
        json::obj(vec![
            ("ok", Json::Bool(true)),
            ("service", Json::Str("noca-dive-core".into())),
            ("version", Json::Str("0.2.0".into())),
            ("runtime", Json::Str("rust-native-zero-copy".into())),
            ("model_ready", Json::Bool(st.model_ready)),
            ("asr_ready", Json::Bool(st.asr_ready)),
            ("tts_ready", Json::Bool(st.tts_ready)),
            ("session_active", Json::Bool(!st.session_id.is_empty())),
            ("degraded", Json::Arr(degraded)),
        ])
    }

    pub fn status_snapshot(&self) -> Json {
        let st = self.state.lock().unwrap();
        let perms = st
            .permissions
            .iter()
            .map(|(k, v)| (k.clone(), Json::Bool(*v)))
            .collect();
        json::obj(vec![
            ("state", Json::Str(st.state.clone())),
            ("mode", Json::Str(st.mode.clone())),
            ("action_speed", Json::Str(st.action_speed.clone())),
            ("voice_mode", Json::Str(st.voice_mode.clone())),
            ("muted", Json::Bool(st.muted)),
            ("paused", Json::Bool(st.paused)),
            ("dry_run", Json::Bool(st.dry_run)),
            ("model_ready", Json::Bool(st.model_ready)),
            ("asr_ready", Json::Bool(st.asr_ready)),
            ("asr_degraded_reason", Json::Str(st.asr_degraded_reason.clone())),
            ("tts_ready", Json::Bool(st.tts_ready)),
            ("tts_degraded_reason", Json::Str(st.tts_degraded_reason.clone())),
            ("tts_voice", Json::Str(st.tts_voice.clone())),
            ("tts_rate", Json::Num(st.tts_rate)),
            ("tts_muted", Json::Bool(st.tts_muted)),
            ("tts_speaking", Json::Bool(st.tts_speaking)),
            ("active_task", Json::Str(st.active_task.clone())),
            ("active_task_id", Json::Str(st.active_task_id.clone())),
            ("policy_preset", Json::Str(st.active_policy.preset.as_str().into())),
            ("active_batch_id", Json::Str(st.active_batch_id.clone())),
            ("queue_depth", Json::Num(if st.latest_frame.is_some() && !st.frame_consumed { 1.0 } else { 0.0 })),
            ("dropped_stale_frames", Json::Num(st.dropped_stale_frames as f64)),
            ("prefill_warms", Json::Num(st.prefill_warms as f64)),
            ("last_route", Json::Str(st.last_route.clone())),
            ("last_latency_ms", Json::Num(st.last_latency_us / 1000.0)),
            ("fast_p50_us", Json::Num(percentile(&st.fast_latencies_us, 0.50))),
            ("fast_p99_us", Json::Num(percentile(&st.fast_latencies_us, 0.99))),
            ("vlm_calls", Json::Num(st.vlm_calls as f64)),
            ("fast_commands", Json::Num(st.fast_commands as f64)),
            ("warning", Json::Str(st.warning.clone())),
            ("permissions", Json::Obj(perms)),
            ("frame_shm", Json::Str(self.cfg.frame_shm.name.clone())),
            ("tts_shm", Json::Str(self.cfg.tts_shm.name.clone())),
        ])
    }

    fn broadcast_json(&self, event_type: &str, payload: Json) {
        let sid = self.state.lock().unwrap().session_id.clone();
        let mut clients = self.clients.lock().unwrap();
        clients.retain(|c| c.send_json(event_type, payload.clone(), &sid));
    }

    fn emit_status(&self) {
        self.broadcast_json("status.update", self.status_snapshot());
    }

    fn barge_in_tts(&self, reason: &str) {
        let _gen = self.cfg.tts_shm.flush_barge_in();
        {
            let mut st = self.state.lock().unwrap();
            st.tts_speaking = false;
        }
        if let Some(ref tts) = self.tts {
            let _ = tts.send("stop", json::obj(vec![("reason", Json::Str(reason.into()))]));
        }
        let hdr = NdPcmHeader {
            utterance_id: 0,
            generation: self.cfg.tts_shm.generation(),
            chunk_index: 0,
            sample_rate: 24000,
            byte_len: 0,
            channels: 1,
            format: 1,
        };
        let clients = self.clients.lock().unwrap();
        for c in clients.iter() {
            let _ = c.send_binary(KIND_TTS_PCM_NOTIFY, FLAG_URGENT, as_bytes(&hdr));
        }
    }

    #[allow(dead_code)]
    pub fn push_raw_tts_pcm(&self, utterance_id: u64, chunk_index: u32, pcm: &[u8]) {
        let (written, gen) = self.cfg.tts_shm.push(pcm);
        if written == 0 {
            return;
        }
        let hdr = NdPcmHeader {
            utterance_id,
            generation: gen,
            chunk_index,
            sample_rate: 24000,
            byte_len: written as u32,
            channels: 1,
            format: 1,
        };
        let clients = self.clients.lock().unwrap();
        for c in clients.iter() {
            let _ = c.send_binary(KIND_TTS_PCM_NOTIFY, FLAG_RAW_BINARY, as_bytes(&hdr));
        }
    }

    pub fn set_asr_error(&self, code: &str, msg: &str) {
        let mut st = self.state.lock().unwrap();
        if code != "mic_silent" {
            st.asr_ready = false;
        }
        st.asr_degraded_reason = msg.to_string();
        drop(st);
        self.broadcast_json(
            "asr.error",
            json::obj(vec![
                ("code", Json::Str(code.into())),
                ("message", Json::Str(msg.into())),
            ]),
        );
    }

    pub fn set_tts_error(&self, code: &str, msg: &str) {
        let mut st = self.state.lock().unwrap();
        if matches!(code, "binary_missing" | "model_missing" | "daemon_not_running" | "connect_failed" | "daemon_exited") {
            st.tts_ready = false;
        }
        st.tts_degraded_reason = msg.to_string();
        st.tts_speaking = false;
        drop(st);
        self.broadcast_json(
            "tts.error",
            json::obj(vec![
                ("code", Json::Str(code.into())),
                ("message", Json::Str(msg.into())),
            ]),
        );
    }

    pub fn handle_asr_event(self: &Arc<Self>, ev_type: &str, payload: Json) {
        let mut trigger_text: Option<String> = None;
        let mut trigger_barge_in = false;
        let mut partial_spec: Option<String> = None;
        {
            let mut st = self.state.lock().unwrap();
            match ev_type {
                "asr.ready" => {
                    st.asr_ready = true;
                    st.asr_degraded_reason.clear();
                }
                "asr.error" => {
                    let code = payload.get_str("code").unwrap_or("");
                    if code != "mic_silent" {
                        st.asr_ready = false;
                    }
                    st.asr_degraded_reason = payload.get_str("message").unwrap_or("TinyASR error").into();
                }
                "asr.vad" => {
                    if payload.get_str("event") == Some("speech_start") && !st.muted && st.tts_speaking {
                        trigger_barge_in = true;
                    }
                }
                "asr.partial" => {
                    if !st.muted {
                        if let Some(txt) = payload.get_str("text") {
                            if txt.len() >= 12 && txt != st.last_partial_spec {
                                st.last_partial_spec = txt.to_string();
                                partial_spec = Some(txt.to_string());
                            }
                        }
                    }
                }
                "asr.final" => {
                    if !st.muted {
                        if let Some(txt) = payload.get_str("text").map(str::trim).filter(|s| !s.is_empty()) {
                            trigger_text = Some(txt.to_string());
                        }
                    }
                }
                _ => {}
            }
        }
        if trigger_barge_in {
            self.barge_in_tts("vad_barge_in");
        }
        if partial_spec.is_some() {
            self.speculative_warm_latest_frame();
        }
        self.broadcast_json(ev_type, payload);
        self.emit_status();
        if let Some(txt) = trigger_text {
            self.handle_utterance(&txt, "voice");
        }
    }

    pub fn handle_tts_event(&self, ev_type: &str, payload: Json) {
        {
            let mut st = self.state.lock().unwrap();
            match ev_type {
                "tts.ready" => {
                    st.tts_ready = true;
                    st.tts_degraded_reason.clear();
                    if let Some(v) = payload.get_str("voice") {
                        st.tts_voice = v.into();
                    }
                    if let Some(r) = payload.get_f64("rate") {
                        st.tts_rate = r.clamp(0.75, 1.75);
                    }
                    if let Some(m) = payload.get_bool("muted") {
                        st.tts_muted = m;
                    }
                }
                "tts.state" => {
                    if let Some(v) = payload.get_str("voice") {
                        st.tts_voice = v.into();
                    }
                    if let Some(r) = payload.get_f64("rate") {
                        st.tts_rate = r.clamp(0.75, 1.75);
                    }
                    if let Some(m) = payload.get_bool("muted") {
                        st.tts_muted = m;
                    }
                    st.tts_speaking = payload.get_str("state") == Some("speaking");
                }
                "tts.chunk" => st.tts_speaking = true,
                "tts.done" | "tts.stopped" => st.tts_speaking = false,
                "tts.error" => {
                    let code = payload.get_str("code").unwrap_or("");
                    if matches!(code, "binary_missing" | "model_missing" | "daemon_not_running" | "connect_failed" | "daemon_exited") {
                        st.tts_ready = false;
                    }
                    st.tts_degraded_reason = payload.get_str("message").unwrap_or("NeuTTS error").into();
                    st.tts_speaking = false;
                }
                _ => {}
            }
        }
        self.broadcast_json(ev_type, payload);
        if ev_type != "tts.chunk" {
            self.emit_status();
        }
    }

    fn speak_if_enabled(&self, text: &str, reason: &str) {
        let (enabled, sid, voice, rate) = {
            let st = self.state.lock().unwrap();
            (st.tts_ready && !st.tts_muted && !text.trim().is_empty(), st.session_id.clone(), st.tts_voice.clone(), st.tts_rate)
        };
        if !enabled {
            return;
        }
        let Some(ref tts) = self.tts else { return };
        let utt_id = format!("tts_{}", self.tts_seq.fetch_add(1, Ordering::Relaxed) + 1);
        let sent = tts.send(
            "speak",
            json::obj(vec![
                ("utterance_id", Json::Str(utt_id.clone())),
                ("text", Json::Str(text.to_string())),
                ("voice", Json::Str(voice.clone())),
                ("rate", Json::Num(rate)),
                ("stream", Json::Bool(true)),
                ("interrupt", Json::Bool(true)),
            ]),
        );
        if sent && !sid.is_empty() {
            let _ = self.ledger.log_event(
                &sid,
                "tts.speak",
                "tts",
                &format!("[{reason}] {}", text.chars().take(240).collect::<String>()),
                "",
                "",
                0.0,
                true,
                json::obj(vec![
                    ("utterance_id", Json::Str(utt_id)),
                    ("voice", Json::Str(voice)),
                    ("rate", Json::Num(rate)),
                ]),
            );
        }
    }

    fn speculative_warm_latest_frame(&self) {
        let should = {
            let st = self.state.lock().unwrap();
            !st.paused && st.model_ready && st.latest_frame.is_some()
        };
        if !should {
            return;
        }
        let model = Arc::clone(&self.model);
        let shm = Arc::clone(&self.cfg.frame_shm);
        let warmed = shm.read_active(|meta, px| model.warm_prefix_and_frame(&meta, px)).unwrap_or(false);
        if warmed {
            self.state.lock().unwrap().prefill_warms += 1;
        }
    }

    fn handle_frame_ready(&self, meta: NdFrameMeta) {
        let mut st = self.state.lock().unwrap();
        if !st.frame_consumed && st.latest_frame.is_some() {
            st.dropped_stale_frames += 1;
        }
        st.latest_frame = Some(meta);
        st.latest_frame_b64.clear(); // Zero-copy SHM path!
        st.frame_consumed = false;
        let warm = !st.paused && st.model_ready;
        drop(st);
        if warm {
            self.speculative_warm_latest_frame();
        }
    }

    fn handle_takeover_abort(&self, reason: &str, delta_px: f32) {
        self.barge_in_tts(&format!("takeover:{reason}"));
        let (sid, active_tid, discarded, confirms, results, inspects) = {
            let mut st = self.state.lock().unwrap();
            st.task_cancel.store(true, Ordering::Release);
            st.paused = true;
            st.state = "paused".into();
            st.warning = format!("Paused after human takeover ({reason}).");
            let tid = st.active_task_id.clone();
            let disc = std::mem::take(&mut st.active_batch_id);
            let c: Vec<_> = st.pending_confirms.drain().map(|(_, tx)| tx).collect();
            let r: Vec<_> = st.pending_results.drain().map(|(_, tx)| tx).collect();
            let i: Vec<_> = st.pending_inspects.drain().map(|(_, tx)| tx).collect();
            (st.session_id.clone(), tid, disc, c, r, i)
        };
        if !active_tid.is_empty() {
            if let Some(rec) = self.tasks.cancel(&active_tid, &format!("Takeover abort ({reason}).")) {
                self.broadcast_json("task.status", rec.to_json(false));
            }
        }
        for tx in confirms {
            let _ = tx.send(("reject".into(), "takeover".into()));
        }
        for tx in results {
            let _ = tx.send(json::obj(vec![
                ("aborted", Json::Bool(true)),
                ("abort_reason", Json::Str(reason.into())),
                ("results", Json::Arr(vec![])),
            ]));
        }
        for tx in inspects {
            let _ = tx.send(None);
        }
        let _ = self.ledger.log_event(
            &sid,
            "takeover.abort",
            "fast",
            &format!("Takeover abort ({reason}, delta_px={delta_px:.1}, discarded={discarded})"),
            "",
            "aborted",
            0.0,
            true,
            json::obj(vec![]),
        );
        self.emit_status();
    }

    fn execute_fast_action(&self, act: FastAction, raw_text: &str, source: &str, t0: Instant) {
        let (sid, mode, speed, frame_opt, allow_scroll, preset) = {
            let mut st = self.state.lock().unwrap();
            st.fast_commands += 1;
            st.last_route = "fast".into();
            (
                st.session_id.clone(),
                st.mode.clone(),
                st.action_speed.clone(),
                st.latest_frame,
                st.active_policy.allow_scroll,
                st.active_policy.preset,
            )
        };

        let mut clear_ann = false;
        let mut cmd_to_emit: Option<Json> = None;

        match act {
            FastAction::Stop => {
                self.barge_in_tts("stop");
                let (tid, confirms, results) = {
                    let mut st = self.state.lock().unwrap();
                    st.task_cancel.store(true, Ordering::Release);
                    st.paused = false;
                    st.state = "idle".into();
                    let tid = std::mem::take(&mut st.active_task_id);
                    st.active_task.clear();
                    st.active_batch_id.clear();
                    (
                        tid,
                        st.pending_confirms.drain().map(|(_, tx)| tx).collect::<Vec<_>>(),
                        st.pending_results.drain().map(|(_, tx)| tx).collect::<Vec<_>>(),
                    )
                };
                if !tid.is_empty() {
                    if let Some(rec) = self.tasks.cancel(&tid, "Stopped by user.") {
                        self.broadcast_json("task.status", rec.to_json(false));
                    }
                }
                for tx in confirms {
                    let _ = tx.send(("reject".into(), "takeover".into()));
                }
                for tx in results {
                    let _ = tx.send(json::obj(vec![("aborted", Json::Bool(true)), ("results", Json::Arr(vec![]))]));
                }
                clear_ann = true;
            }
            FastAction::Pause => {
                self.barge_in_tts("pause");
                let tid = {
                    let mut st = self.state.lock().unwrap();
                    st.paused = true;
                    st.state = "paused".into();
                    st.active_task_id.clone()
                };
                if !tid.is_empty() {
                    if let Some(rec) = self.tasks.pause(&tid) {
                        self.broadcast_json("task.status", rec.to_json(false));
                    }
                }
            }
            FastAction::Resume => {
                let tid = {
                    let mut st = self.state.lock().unwrap();
                    st.paused = false;
                    st.state = "idle".into();
                    st.active_task_id.clone()
                };
                if !tid.is_empty() {
                    if let Some(rec) = self.tasks.resume(&tid) {
                        self.broadcast_json("task.status", rec.to_json(false));
                    }
                }
            }
            FastAction::Mute => {
                self.state.lock().unwrap().muted = true;
                if let Some(ref asr) = self.asr {
                    let _ = asr.send("mute", json::obj(vec![]));
                }
            }
            FastAction::Unmute => {
                self.state.lock().unwrap().muted = false;
                if let Some(ref asr) = self.asr {
                    let _ = asr.send("unmute", json::obj(vec![]));
                }
            }
            FastAction::ClearAnnotations => clear_ann = true,
            FastAction::SetMode(m) => {
                let mut st = self.state.lock().unwrap();
                st.mode = m.into();
                if m == "guide" {
                    st.active_policy = SandboxPolicy::from_preset(PolicyPreset::GuideOnly);
                    st.task_cancel.store(true, Ordering::Release);
                } else if st.active_policy.preset == PolicyPreset::GuideOnly {
                    st.active_policy = SandboxPolicy::from_preset(PolicyPreset::AllowAll);
                }
            }
            FastAction::SetSpeed(sp) => {
                self.state.lock().unwrap().action_speed = sp.into();
            }
            FastAction::StartPtt => {
                self.barge_in_tts("ptt_barge_in");
                self.state.lock().unwrap().state = "listening".into();
                if let Some(ref asr) = self.asr {
                    let _ = asr.send("start_ptt", json::obj(vec![]));
                }
            }
            FastAction::StopPtt => {
                let mut st = self.state.lock().unwrap();
                st.state = if st.paused { "paused".into() } else { "idle".into() };
                if let Some(ref asr) = self.asr {
                    let _ = asr.send("stop_ptt", json::obj(vec![]));
                }
            }
            FastAction::TtsStop => self.barge_in_tts("user_stop"),
            FastAction::Scroll { direction, dx, dy, amount } => {
                if mode == "guide" || preset == PolicyPreset::GuideOnly || !allow_scroll {
                    self.broadcast_json(
                        "agent.text",
                        json::obj(vec![
                            ("role", Json::Str("warning".into())),
                            ("text", Json::Str("Scrolling is disabled by the active policy.".into())),
                        ]),
                    );
                } else {
                    let batch_id = format!("fast_{}", self.batch_seq.fetch_add(1, Ordering::Relaxed) + 1);
                    let (w, h, fid, did, ox, oy, dw, dh, bs) = match frame_opt {
                        Some(m) => (
                            m.capture_width_px,
                            m.capture_height_px,
                            format!("frm_{}", m.frame_seq),
                            m.display_id,
                            m.display_origin_x_pt as f64,
                            m.display_origin_y_pt as f64,
                            m.display_width_pt as f64,
                            m.display_height_pt as f64,
                            m.backing_scale as f64,
                        ),
                        None => (1, 1, String::new(), 0, 0.0, 0.0, 1.0, 1.0, 1.0),
                    };
                    cmd_to_emit = Some(json::obj(vec![
                        ("batch_id", Json::Str(batch_id)),
                        ("route", Json::Str("fast".into())),
                        ("mode", Json::Str(mode)),
                        ("action_speed", Json::Str(speed)),
                        ("coordinate_scale", Json::Str("pixels".into())),
                        ("source_frame_id", Json::Str(fid)),
                        ("display_id", Json::Num(did as f64)),
                        ("capture_width_px", Json::Num(w as f64)),
                        ("capture_height_px", Json::Num(h as f64)),
                        ("display_origin_x_pt", Json::Num(ox)),
                        ("display_origin_y_pt", Json::Num(oy)),
                        ("display_width_pt", Json::Num(dw)),
                        ("display_height_pt", Json::Num(dh)),
                        ("backing_scale", Json::Num(bs)),
                        (
                            "commands",
                            Json::Arr(vec![json::obj(vec![
                                ("cmd_id", Json::Str(format!("fast_scroll_{direction}"))),
                                ("kind", Json::Str("scroll".into())),
                                ("direction", Json::Str(direction.into())),
                                ("amount", Json::Num(amount as f64)),
                                ("delta_x", Json::Num(dx as f64)),
                                ("delta_y", Json::Num(dy as f64)),
                            ])]),
                        ),
                    ]));
                }
            }
        }

        if clear_ann {
            self.broadcast_json(
                "annotations.clear",
                json::obj(vec![("reason", Json::Str("fast_command".into()))]),
            );
        }
        if let Some(cmd) = cmd_to_emit {
            self.broadcast_json("computer.commands", cmd);
        }
        let us = t0.elapsed().as_secs_f64() * 1_000_000.0;
        {
            let mut st = self.state.lock().unwrap();
            st.last_latency_us = us;
            if st.fast_latencies_us.len() >= 1024 {
                st.fast_latencies_us.remove(0);
            }
            st.fast_latencies_us.push(us);
        }
        self.broadcast_json(
            "agent.text",
            json::obj(vec![
                ("role", Json::Str("status".into())),
                ("text", Json::Str(act.message().into())),
            ]),
        );
        let _ = self.ledger.log_event(
            &sid,
            "fast_command",
            "fast",
            &format!("[{source}] {raw_text} -> {}", act.name()),
            "",
            "",
            us / 1000.0,
            true,
            json::obj(vec![]),
        );
        self.emit_status();
    }

    fn handle_utterance(self: &Arc<Self>, text: &str, source: &str) {
        let t0 = Instant::now();
        {
            let mut st = self.state.lock().unwrap();
            if st.session_id.is_empty() {
                st.session_id = make_session_id();
                self.ledger.start_session(&st.session_id, &st.mode, &st.voice_mode, &st.action_speed, st.dry_run, &self.model.cfg.model_name);
            }
        }
        if let Some(act) = match_fast_command(text) {
            self.execute_fast_action(act, text, source, t0);
            return;
        }
        let paused_voice = {
            let st = self.state.lock().unwrap();
            st.paused && source == "voice"
        };
        if paused_voice {
            self.broadcast_json(
                "agent.text",
                json::obj(vec![
                    ("role", Json::Str("status".into())),
                    ("text", Json::Str("Session is paused. Say 'resume' or press Resume to act.".into())),
                ]),
            );
            return;
        }
        let policy = self.state.lock().unwrap().active_policy.clone();
        self.spawn_task_internal(text, "turn", policy, source);
    }

    fn spawn_task_internal(self: &Arc<Self>, goal: &str, kind: &str, policy: SandboxPolicy, source: &str) -> crate::tasks::TaskRecord {
        let rec = if kind == "task" {
            self.tasks.spawn_task(goal, policy.clone())
        } else {
            self.tasks.spawn_turn(goal, policy.clone())
        };
        let cancel = Arc::new(AtomicBool::new(false));
        let sid = {
            let mut st = self.state.lock().unwrap();
            if st.session_id.is_empty() {
                st.session_id = make_session_id();
                self.ledger.start_session(&st.session_id, &st.mode, &st.voice_mode, &st.action_speed, st.dry_run, &self.model.cfg.model_name);
            }
            st.task_cancel.store(true, Ordering::Release);
            st.task_cancel = Arc::clone(&cancel);
            st.paused = false;
            st.active_task = goal.to_string();
            st.active_task_id = rec.task_id.clone();
            st.active_policy = policy.clone();
            st.mode = if policy.preset == PolicyPreset::GuideOnly { "guide".into() } else { "act".into() };
            st.last_route = "model".into();
            st.last_partial_spec.clear();
            st.session_id.clone()
        };
        let _ = self.ledger.log_event(
            &sid,
            "task.start",
            "model",
            &format!("[{source}:{}:{}:{}] {goal}", rec.task_id, rec.kind, rec.policy.preset.as_str()),
            "",
            "",
            0.0,
            true,
            json::obj(vec![
                ("task_id", Json::Str(rec.task_id.clone())),
                ("policy_preset", Json::Str(rec.policy.preset.as_str().into())),
            ]),
        );
        self.broadcast_json("task.status", rec.to_json(true));
        self.emit_status();
        let me = Arc::clone(self);
        let goal_s = goal.to_string();
        let tid = rec.task_id.clone();
        let _ = thread::Builder::new()
            .name(format!("noca-{tid}"))
            .spawn(move || me.run_task_loop(tid, goal_s, policy, cancel));
        rec
    }

    fn run_task_loop(&self, task_id: String, goal: String, policy: SandboxPolicy, cancel: Arc<AtomicBool>) {
        let mode = if policy.preset == PolicyPreset::GuideOnly { "guide".to_string() } else { "act".to_string() };
        let mut messages = vec![json::obj(vec![
            ("role", Json::Str("system".into())),
            ("content", Json::Str(computer_use_system_prompt(&mode))),
        ])];
        let mut prev_ops: Vec<String> = Vec::new();
        let mut recent_sigs: Vec<String> = Vec::new();
        let max_steps = policy.max_steps as usize;

        let mut aborted_any = false;
        for step in 0..max_steps {
            loop {
                if cancel.load(Ordering::Acquire) {
                    self.tasks.finish(&task_id, TaskStatus::Cancelled, "Cancelled.");
                    if let Some(r) = self.tasks.get(&task_id) {
                        self.broadcast_json("task.status", r.to_json(false));
                    }
                    return;
                }
                let paused_task = self.tasks.get(&task_id).map(|r| r.status == TaskStatus::Paused).unwrap_or(false);
                if !paused_task {
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
            if let Some(note) = self.tasks.take_steer(&task_id) {
                prev_ops.push(format!("User steer: {note}"));
                messages.push(json::obj(vec![
                    ("role", Json::Str("user".into())),
                    ("content", Json::Str(format!("Additional user guidance: {note}"))),
                ]));
            }
            let (frame_opt, b64, mime, sid) = {
                let mut st = self.state.lock().unwrap();
                st.frame_consumed = true;
                (st.latest_frame, st.latest_frame_b64.clone(), st.latest_frame_mime.clone(), st.session_id.clone())
            };
            let Some(frame) = frame_opt else {
                let msg = "Waiting for screen frame from desktop client.";
                self.state.lock().unwrap().warning = msg.into();
                self.tasks.finish(&task_id, TaskStatus::Failed, msg);
                if let Some(r) = self.tasks.get(&task_id) {
                    self.broadcast_json("task.status", r.to_json(false));
                }
                self.broadcast_json("agent.text", json::obj(vec![("role", Json::Str("warning".into())), ("text", Json::Str(msg.into()))]));
                self.state.lock().unwrap().state = "idle".into();
                self.emit_status();
                return;
            };
            {
                let mut st = self.state.lock().unwrap();
                st.state = "thinking".into();
            }
            self.emit_status();

            let mut parts = Vec::new();
            let use_raw_unix = b64.is_empty() && self.model.cfg.unix_sock.is_some();
            if use_raw_unix {
                parts.push(json::obj(vec![
                    ("type", Json::Str("image_url".into())),
                    ("image_url", json::obj(vec![("url", Json::Str("raw://latest".into()))])),
                    ("vision_tier", Json::Num(560.0)),
                ]));
            } else if !b64.is_empty() {
                parts.push(json::obj(vec![
                    ("type", Json::Str("image_url".into())),
                    ("image_url", json::obj(vec![("url", Json::Str(format!("data:{mime};base64,{b64}")))])),
                    ("vision_tier", Json::Num(560.0)),
                ]));
            }
            let prev_txt = if prev_ops.is_empty() {
                "None".into()
            } else {
                prev_ops.iter().enumerate().map(|(i, o)| format!("Step {}: {o}", i + 1)).collect::<Vec<_>>().join("\n")
            };
            parts.push(json::obj(vec![
                ("type", Json::Str("text".into())),
                (
                    "text",
                    Json::Str(format!(
                        "Task: {goal}\n\nObservation: frm_{} (state_id=st_{}_{step}, geometry={}x{}, coordinate_scale=pixels)\nPrevious operations:\n{prev_txt}",
                        frame.frame_seq, frame.frame_seq, frame.capture_width_px, frame.capture_height_px
                    )),
                ),
            ]));
            messages.push(json::obj(vec![("role", Json::Str("user".into())), ("content", Json::Arr(parts))]));
            compact_history(&mut messages, &frame, 6);

            let tools = build_dive_tools_json(&mode);
            let chat_res = if use_raw_unix {
                self.model.chat_unix_ndb2(&messages, Some(&tools), &cancel)
            } else {
                self.model.chat_sse(&messages, Some(&tools), 560, 0, &cancel)
            };
            let res = match chat_res {
                Ok(r) => r,
                Err(err) => {
                    let mut st = self.state.lock().unwrap();
                    st.model_ready = false;
                    st.state = "error".into();
                    st.warning = err.clone();
                    drop(st);
                    self.tasks.finish(&task_id, TaskStatus::Failed, &err);
                    if let Some(r) = self.tasks.get(&task_id) {
                        self.broadcast_json("task.status", r.to_json(false));
                    }
                    self.broadcast_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Model error: {err}")))]));
                    let _ = self.ledger.log_event(&sid, "model.error", "model", &err, "", "", 0.0, false, json::obj(vec![]));
                    self.emit_status();
                    return;
                }
            };
            if cancel.load(Ordering::Acquire) {
                self.tasks.finish(&task_id, TaskStatus::Cancelled, "Cancelled.");
                if let Some(r) = self.tasks.get(&task_id) {
                    self.broadcast_json("task.status", r.to_json(false));
                }
                return;
            }
            {
                let mut st = self.state.lock().unwrap();
                st.model_ready = true;
                st.vlm_calls += 1;
                st.last_latency_us = res.latency_ms * 1000.0;
            }
            self.ledger.log_latency(&sid, "model_turn", "model", res.latency_ms, &res.finish_reason);

            if res.loop_aborted {
                let msg = format!("Stopped runaway model repetition ({}).", res.loop_kind);
                let mut st = self.state.lock().unwrap();
                st.warning = msg.clone();
                st.state = "idle".into();
                drop(st);
                self.tasks.finish(&task_id, TaskStatus::Failed, &msg);
                if let Some(r) = self.tasks.get(&task_id) {
                    self.broadcast_json("task.status", r.to_json(false));
                }
                self.broadcast_json("agent.text", json::obj(vec![("role", Json::Str("warning".into())), ("text", Json::Str(msg.clone()))]));
                let _ = self.ledger.log_event(&sid, "loop_detected", "model", &msg, "", "", res.latency_ms, false, json::obj(vec![]));
                self.emit_status();
                return;
            }

            let turn = match translate_tool_calls(&res.output.tool_calls, &frame, &res.output.content) {
                Ok(t) => t,
                Err(err) => {
                    let msg = format!("Rejected invalid model action: {err}");
                    let mut st = self.state.lock().unwrap();
                    st.warning = msg.clone();
                    st.state = "idle".into();
                    drop(st);
                    self.tasks.finish(&task_id, TaskStatus::Failed, &msg);
                    if let Some(r) = self.tasks.get(&task_id) {
                        self.broadcast_json("task.status", r.to_json(false));
                    }
                    self.broadcast_json("agent.text", json::obj(vec![("role", Json::Str("warning".into())), ("text", Json::Str(msg))]));
                    let _ = self.ledger.log_event(&sid, "contract_rejected", "model", &err, "", "", res.latency_ms, false, json::obj(vec![]));
                    self.emit_status();
                    return;
                }
            };

            recent_sigs.extend(turn.tool_signatures.clone());
            if recent_sigs.len() >= 3 {
                let n = recent_sigs.len();
                if recent_sigs[n - 1] == recent_sigs[n - 2] && recent_sigs[n - 2] == recent_sigs[n - 3] {
                    let msg = "Stopped repeated identical tool calls.";
                    self.state.lock().unwrap().warning = msg.into();
                    self.state.lock().unwrap().state = "idle".into();
                    self.tasks.finish(&task_id, TaskStatus::Failed, msg);
                    if let Some(r) = self.tasks.get(&task_id) {
                        self.broadcast_json("task.status", r.to_json(false));
                    }
                    self.emit_status();
                    return;
                }
            }

            if !turn.ink_primitives.is_empty() {
                self.broadcast_json(
                    "ink",
                    json::obj(vec![
                        ("ink_id", Json::Str(format!("ink_{}", now_ms()))),
                        ("replace", Json::Bool(turn.ink_replace)),
                        ("ttl_ms", Json::Num(turn.ink_ttl_ms as f64)),
                        ("coordinate_scale", Json::Str("pixels".into())),
                        ("source_frame_id", Json::Str(format!("frm_{}", frame.frame_seq))),
                        ("display_id", Json::Num(frame.display_id as f64)),
                        ("capture_width_px", Json::Num(frame.capture_width_px as f64)),
                        ("capture_height_px", Json::Num(frame.capture_height_px as f64)),
                        ("display_origin_x_pt", Json::Num(frame.display_origin_x_pt as f64)),
                        ("display_origin_y_pt", Json::Num(frame.display_origin_y_pt as f64)),
                        ("display_width_pt", Json::Num(frame.display_width_pt as f64)),
                        ("display_height_pt", Json::Num(frame.display_height_pt as f64)),
                        ("backing_scale", Json::Num(frame.backing_scale as f64)),
                        ("primitives", Json::Arr(turn.ink_primitives.clone())),
                    ]),
                );
                prev_ops.push(format!("drew {} ink primitive(s)", turn.ink_primitives.len()));
            }
            if !turn.agent_text.is_empty() {
                self.broadcast_json(
                    "agent.text",
                    json::obj(vec![
                        ("role", Json::Str("coach".into())),
                        ("text", Json::Str(turn.agent_text.clone())),
                    ]),
                );
                self.speak_if_enabled(&turn.agent_text, "coach");
            }

            if !turn.computer_commands.is_empty() {
                let batch_id = format!("bat_{}", self.batch_seq.fetch_add(1, Ordering::Relaxed) + 1);
                let (screen_hint, cur_url, cur_app) = {
                    let st = self.state.lock().unwrap();
                    (st.screen_text_hints.join("\n"), st.current_url.clone(), st.current_app.clone())
                };
                let pctx = PolicyContext {
                    current_url: cur_url,
                    current_app: cur_app,
                    on_screen_text: screen_hint,
                    user_utterance: goal.clone(),
                    model_reason: format!("{}\n{}", res.output.reasoning, turn.agent_text),
                    step_index: step as u32,
                    ..Default::default()
                };
                let decision = evaluate_action_batch(&policy, &turn.computer_commands, &pctx);
                if decision.decision == PolicyDecision::Block {
                    let mut st = self.state.lock().unwrap();
                    st.state = "blocked".into();
                    st.warning = decision.reason.clone();
                    drop(st);
                    self.tasks.record_step(&task_id, "blocked", &decision.reason, decision.policy_rule, false);
                    self.tasks.finish(&task_id, TaskStatus::Blocked, &decision.reason);
                    if let Some(r) = self.tasks.get(&task_id) {
                        self.broadcast_json("task.status", r.to_json(false));
                    }
                    self.ledger.log_confirmation(
                        &format!("blk_{}", now_ms()),
                        &sid,
                        &batch_id,
                        decision.risk_tier.as_str(),
                        &[decision.policy_rule],
                        &decision.reason,
                        decision.untrusted_screen_flag,
                        "reject",
                        "sandbox_policy",
                    );
                    let _ = self.ledger.log_event(&sid, "sandbox.blocked", "model", &decision.reason, decision.risk_tier.as_str(), "blocked", 0.0, false, json::obj(vec![
                        ("policy_rule", Json::Str(decision.policy_rule.into())),
                        ("policy_preset", Json::Str(policy.preset.as_str().into())),
                    ]));
                    self.broadcast_json("agent.text", json::obj(vec![("role", Json::Str("warning".into())), ("text", Json::Str(decision.reason))]));
                    self.emit_status();
                    return;
                }
                if decision.decision == PolicyDecision::Confirm {
                    let confirm_id = format!("cfm_{}", self.confirm_seq.fetch_add(1, Ordering::Relaxed) + 1);
                    let (ctx, crx) = mpsc::channel();
                    {
                        let mut st = self.state.lock().unwrap();
                        st.pending_confirms.insert(confirm_id.clone(), ctx);
                        st.state = "confirming".into();
                    }
                    self.tasks.set_status(&task_id, TaskStatus::Confirming);
                    if let Some(r) = self.tasks.get(&task_id) {
                        self.broadcast_json("task.status", r.to_json(false));
                    }
                    self.emit_status();
                    self.broadcast_json(
                        "safety.confirm_request",
                        json::obj(vec![
                            ("confirm_id", Json::Str(confirm_id.clone())),
                            ("batch_id", Json::Str(batch_id.clone())),
                            ("risk_tier", Json::Str(decision.risk_tier.as_str().into())),
                            ("policy_rule", Json::Str(decision.policy_rule.into())),
                            ("policy_preset", Json::Str(policy.preset.as_str().into())),
                            ("categories", Json::Arr(vec![Json::Str(decision.policy_rule.into())])),
                            ("summary", Json::Str(decision.reason.clone())),
                            ("reason", Json::Str(decision.reason.clone())),
                            ("untrusted_screen_flag", Json::Bool(decision.untrusted_screen_flag)),
                            ("proposed_commands", Json::Arr(turn.computer_commands.clone())),
                            ("timeout_ms", Json::Num(self.cfg.confirm_timeout_ms as f64)),
                            ("default_decision", Json::Str("reject".into())),
                            ("expires_at_ms", Json::Num((now_ms() + self.cfg.confirm_timeout_ms as i64) as f64)),
                        ]),
                    );
                    self.speak_if_enabled(&format!("Approval needed. {}", decision.reason), "safety_confirm");

                    let (cdec, decided_by) = crx
                        .recv_timeout(Duration::from_millis(self.cfg.confirm_timeout_ms))
                        .unwrap_or_else(|_| {
                            self.state.lock().unwrap().pending_confirms.remove(&confirm_id);
                            ("reject".into(), "timeout".into())
                        });
                    self.ledger.log_confirmation(&confirm_id, &sid, &batch_id, decision.risk_tier.as_str(), &[decision.policy_rule], &decision.reason, decision.untrusted_screen_flag, &cdec, &decided_by);
                    if cdec != "approve" || decided_by != "user" {
                        let msg = format!("Action rejected ({decided_by}).");
                        let mut st = self.state.lock().unwrap();
                        st.warning = msg.clone();
                        st.state = if cdec == "reject_and_stop" { st.paused = true; "paused".into() } else { "idle".into() };
                        drop(st);
                        self.tasks.finish(&task_id, if cdec == "reject_and_stop" { TaskStatus::Cancelled } else { TaskStatus::Blocked }, &msg);
                        if let Some(r) = self.tasks.get(&task_id) {
                            self.broadcast_json("task.status", r.to_json(false));
                        }
                        let _ = self.ledger.log_event(&sid, "safety.rejected", "model", &msg, decision.risk_tier.as_str(), &cdec, 0.0, false, json::obj(vec![]));
                        self.broadcast_json("agent.text", json::obj(vec![("role", Json::Str("warning".into())), ("text", Json::Str(msg))]));
                        self.emit_status();
                        return;
                    }
                    self.tasks.set_status(&task_id, TaskStatus::Running);
                    let _ = self.ledger.log_event(&sid, "safety.approved", "model", &decision.reason, decision.risk_tier.as_str(), "approve", 0.0, true, json::obj(vec![]));
                }
                let verdict_tier = decision.risk_tier;
                let verdict_confirm = decision.decision == PolicyDecision::Confirm;

                let (rtx, rrx) = mpsc::channel();
                let speed = {
                    let mut st = self.state.lock().unwrap();
                    st.state = "acting".into();
                    st.active_batch_id = batch_id.clone();
                    st.pending_results.insert(batch_id.clone(), rtx);
                    st.action_speed.clone()
                };
                self.emit_status();
                self.broadcast_json(
                    "computer.commands",
                    json::obj(vec![
                        ("batch_id", Json::Str(batch_id.clone())),
                        ("route", Json::Str("model".into())),
                        ("mode", Json::Str(mode.clone())),
                        ("action_speed", Json::Str(speed)),
                        ("coordinate_scale", Json::Str("pixels".into())),
                        ("source_frame_id", Json::Str(format!("frm_{}", frame.frame_seq))),
                        ("display_id", Json::Num(frame.display_id as f64)),
                        ("capture_width_px", Json::Num(frame.capture_width_px as f64)),
                        ("capture_height_px", Json::Num(frame.capture_height_px as f64)),
                        ("display_origin_x_pt", Json::Num(frame.display_origin_x_pt as f64)),
                        ("display_origin_y_pt", Json::Num(frame.display_origin_y_pt as f64)),
                        ("display_width_pt", Json::Num(frame.display_width_pt as f64)),
                        ("display_height_pt", Json::Num(frame.display_height_pt as f64)),
                        ("backing_scale", Json::Num(frame.backing_scale as f64)),
                        ("commands", Json::Arr(turn.computer_commands.clone())),
                    ]),
                );
                let cmd_res = rrx.recv_timeout(Duration::from_secs(15)).unwrap_or_else(|_| {
                    self.state.lock().unwrap().pending_results.remove(&batch_id);
                    json::obj(vec![("aborted", Json::Bool(true)), ("results", Json::Arr(vec![]))])
                });
                self.state.lock().unwrap().active_batch_id.clear();
                let aborted = cmd_res.get_bool("aborted").unwrap_or(false);
                let _ = self.ledger.log_event(
                    &sid,
                    "computer.commands",
                    "model",
                    &format!("Executed {} cmd(s) aborted={aborted}", turn.computer_commands.len()),
                    verdict_tier.as_str(),
                    if verdict_confirm { "approved" } else { "allowed" },
                    res.latency_ms,
                    !aborted,
                    json::obj(vec![
                        ("batch_id", Json::Str(batch_id)),
                        ("coordinate_scale", Json::Str("pixels".into())),
                    ]),
                );
                self.tasks.record_step(&task_id, "action", &format!("Ran {} cmd(s) aborted={aborted}", turn.computer_commands.len()), "policy_allow", !aborted);
                if let Some(r) = self.tasks.get(&task_id) {
                    self.broadcast_json("task.status", r.to_json(false));
                }
                if aborted || turn.terminated {
                    aborted_any = aborted;
                    break;
                }
                prev_ops.push(format!("ran {} action(s)", turn.computer_commands.len()));
                continue;
            }
            if turn.wait_seconds > 0.0 {
                thread::sleep(Duration::from_secs_f64(turn.wait_seconds.min(5.0)));
                continue;
            }
            break;
        }
        let final_status = if cancel.load(Ordering::Acquire) || aborted_any {
            TaskStatus::Cancelled
        } else {
            TaskStatus::Completed
        };
        let final_msg = if aborted_any { "Aborted." } else { "Finished." };
        self.tasks.finish(&task_id, final_status, final_msg);
        if let Some(r) = self.tasks.get(&task_id) {
            self.broadcast_json("task.status", r.to_json(false));
        }
        {
            let mut st = self.state.lock().unwrap();
            st.active_batch_id.clear();
            st.state = if st.paused { "paused".into() } else { "idle".into() };
        }
        self.emit_status();
    }

    fn handle_json_event(self: &Arc<Self>, tx: &ClientTx, ev_type: &str, payload: Json) {
        match ev_type {
            "session.hello" => {
                tx.mark_session();
                let model_ready = self.model.is_ready();
                let created = {
                    let mut st = self.state.lock().unwrap();
                    if let Some(m) = payload.get_str("mode").filter(|s| matches!(*s, "guide" | "act")) {
                        st.mode = m.into();
                    }
                    if let Some(s) = payload.get_str("action_speed").filter(|s| matches!(*s, "deliberate" | "balanced" | "fast")) {
                        st.action_speed = s.into();
                    }
                    if let Some(v) = payload.get_str("voice_mode").filter(|s| matches!(*s, "ptt" | "vad")) {
                        st.voice_mode = v.into();
                    }
                    if let Some(dr) = payload.get_bool("dry_run") {
                        st.dry_run = dr;
                    }
                    if let Some(perms) = payload.get("permissions").and_then(|p| p.as_obj()) {
                        for (k, v) in perms {
                            if let (true, Some(b)) = (matches!(k.as_str(), "screen_recording" | "accessibility" | "microphone"), v.as_bool()) {
                                st.permissions.insert(k.clone(), b);
                            }
                        }
                    }
                    if st.session_id.is_empty() {
                        st.session_id = make_session_id();
                        self.ledger.start_session(&st.session_id, &st.mode, &st.voice_mode, &st.action_speed, st.dry_run, &self.model.cfg.model_name);
                    }
                    st.model_ready = model_ready;
                    if let Some(ref asr) = self.asr {
                        st.asr_ready = asr.is_connected();
                    }
                    if let Some(ref tts) = self.tts {
                        st.tts_ready = tts.is_connected();
                    }
                    json::obj(vec![
                        ("session_id", Json::Str(st.session_id.clone())),
                        ("mode", Json::Str(st.mode.clone())),
                        ("policy_preset", Json::Str(st.active_policy.preset.as_str().into())),
                        ("active_task_id", Json::Str(st.active_task_id.clone())),
                        ("action_speed", Json::Str(st.action_speed.clone())),
                        ("voice_mode", Json::Str(st.voice_mode.clone())),
                        ("muted", Json::Bool(st.muted)),
                        ("dry_run", Json::Bool(st.dry_run)),
                        ("coordinate_scale", Json::Str("pixels".into())),
                        ("fast_ipc", json::obj(vec![
                            ("bin_socket", Json::Str(self.cfg.bin_socket.to_string_lossy().into())),
                            ("frame_shm", Json::Str(self.cfg.frame_shm.name.clone())),
                            ("tts_shm", Json::Str(self.cfg.tts_shm.name.clone())),
                        ])),
                        ("model", json::obj(vec![
                            ("name", Json::Str(self.model.cfg.model_name.clone())),
                            ("spec_mode", Json::Str(self.model.cfg.spec_mode.clone())),
                            ("ready", Json::Bool(st.model_ready)),
                            ("endpoint", Json::Str(format!("http://{}:{}", self.model.cfg.host, self.model.cfg.port))),
                            ("context_policy", Json::Str("physics_only".into())),
                            ("thinking", Json::Bool(true)),
                        ])),
                        ("asr", json::obj(vec![
                            ("engine", Json::Str("tinyasr".into())),
                            ("ready", Json::Bool(st.asr_ready)),
                            ("degraded_reason", Json::Str(st.asr_degraded_reason.clone())),
                        ])),
                        ("tts", json::obj(vec![
                            ("engine", Json::Str("neutts-mini-1".into())),
                            ("ready", Json::Bool(st.tts_ready)),
                            ("voice", Json::Str(st.tts_voice.clone())),
                            ("rate", Json::Num(st.tts_rate)),
                            ("muted", Json::Bool(st.tts_muted)),
                            ("degraded_reason", Json::Str(st.tts_degraded_reason.clone())),
                        ])),
                        ("safety", json::obj(vec![
                            ("confirm_timeout_ms", Json::Num(self.cfg.confirm_timeout_ms as f64)),
                            ("default_decision", Json::Str("reject".into())),
                        ])),
                        ("retention", json::obj(vec![
                            ("raw_video", Json::Bool(false)),
                            ("raw_frames", Json::Bool(false)),
                            ("raw_audio", Json::Bool(false)),
                        ])),
                    ])
                };
                let sid = self.state.lock().unwrap().session_id.clone();
                let _ = tx.send_json("session.created", created, &sid);
                self.emit_status();
            }
            "session.control" => self.handle_control(&payload),
            "policy.set" => {
                match SandboxPolicy::from_json(&payload) {
                    Ok(policy) => {
                        let sid = {
                            let mut st = self.state.lock().unwrap();
                            st.mode = if policy.preset == PolicyPreset::GuideOnly { "guide".into() } else { "act".into() };
                            st.active_policy = policy.clone();
                            st.session_id.clone()
                        };
                        let _ = tx.send_json("policy.status", json::obj(vec![("policy", policy.to_json())]), &sid);
                        self.emit_status();
                    }
                    Err(err) => {
                        let sid = self.state.lock().unwrap().session_id.clone();
                        let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Invalid policy: {err}")))]), &sid);
                    }
                }
            }
            "policy.get" => {
                let (sid, p) = {
                    let st = self.state.lock().unwrap();
                    (st.session_id.clone(), st.active_policy.to_json())
                };
                let _ = tx.send_json("policy.status", json::obj(vec![("policy", p)]), &sid);
            }
            "task.spawn" => {
                let goal = payload.get_str("goal").unwrap_or("").trim().to_string();
                if goal.is_empty() {
                    let sid = self.state.lock().unwrap().session_id.clone();
                    let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str("Task goal cannot be empty.".into()))]), &sid);
                    return;
                }
                let kind = if payload.get_str("kind") == Some("task") { "task" } else { "turn" };
                let mut policy = if let Some(pjson) = payload.get("policy") {
                    match SandboxPolicy::from_json(pjson) {
                        Ok(p) => p,
                        Err(err) => {
                            let sid = self.state.lock().unwrap().session_id.clone();
                            let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Invalid task policy: {err}")))]), &sid);
                            return;
                        }
                    }
                } else {
                    self.state.lock().unwrap().active_policy.clone()
                };
                if let Some(ms) = payload.get_i64("max_steps") {
                    policy.max_steps = ms.clamp(1, 200) as u32;
                }
                let _rec = self.spawn_task_internal(&goal, kind, policy, "task_api");
            }
            "task.pause" => {
                let tid = payload.get_str("task_id").unwrap_or("");
                if let Some(rec) = self.tasks.pause(tid) {
                    self.broadcast_json("task.status", rec.to_json(false));
                } else {
                    let sid = self.state.lock().unwrap().session_id.clone();
                    let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Unknown task_id: {tid}")))]), &sid);
                }
            }
            "task.resume" => {
                let tid = payload.get_str("task_id").unwrap_or("");
                if let Some(rec) = self.tasks.resume(tid) {
                    self.broadcast_json("task.status", rec.to_json(false));
                } else {
                    let sid = self.state.lock().unwrap().session_id.clone();
                    let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Unknown task_id: {tid}")))]), &sid);
                }
            }
            "task.steer" => {
                let tid = payload.get_str("task_id").unwrap_or("");
                let note = payload.get_str("note").unwrap_or("");
                if let Some(rec) = self.tasks.steer(tid, note) {
                    self.broadcast_json("task.status", rec.to_json(true));
                } else {
                    let sid = self.state.lock().unwrap().session_id.clone();
                    let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Unknown task_id: {tid}")))]), &sid);
                }
            }
            "task.cancel" => {
                let tid = payload.get_str("task_id").unwrap_or("");
                let cancel_active = self.state.lock().unwrap().active_task_id == tid;
                if cancel_active {
                    self.state.lock().unwrap().task_cancel.store(true, Ordering::Release);
                    self.barge_in_tts("task_cancel");
                }
                if let Some(rec) = self.tasks.cancel(tid, "Cancelled by user.") {
                    self.broadcast_json("task.status", rec.to_json(false));
                } else {
                    let sid = self.state.lock().unwrap().session_id.clone();
                    let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Unknown task_id: {tid}")))]), &sid);
                }
            }
            "task.status" => {
                let tid = payload.get_str("task_id").unwrap_or("");
                let sid = self.state.lock().unwrap().session_id.clone();
                if let Some(rec) = self.tasks.get(tid) {
                    let _ = tx.send_json("task.status", rec.to_json(true), &sid);
                } else {
                    let _ = tx.send_json("agent.text", json::obj(vec![("role", Json::Str("error".into())), ("text", Json::Str(format!("Unknown task_id: {tid}")))]), &sid);
                }
            }
            "task.list" => {
                let list = Json::Arr(self.tasks.list().into_iter().map(|r| r.to_json(false)).collect());
                let sid = self.state.lock().unwrap().session_id.clone();
                let _ = tx.send_json("task.list", json::obj(vec![("tasks", list)]), &sid);
            }
            "frame.capture" => {
                if payload.get_str("coordinate_scale") != Some("pixels") {
                    self.state.lock().unwrap().warning = "Rejected frame.capture without coordinate_scale='pixels'".into();
                    return;
                }
                let w = payload.get_i64("capture_width_px").unwrap_or(0) as u32;
                let h = payload.get_i64("capture_height_px").unwrap_or(0) as u32;
                if w == 0 || h == 0 {
                    return;
                }
                let meta = NdFrameMeta {
                    frame_seq: now_ms() as u64,
                    monotonic_ns: (payload.get_i64("monotonic_ms").unwrap_or(0) as u64) * 1_000_000,
                    slot_idx: 0,
                    display_id: payload.get_i64("display_id").unwrap_or(0) as u32,
                    capture_width_px: w,
                    capture_height_px: h,
                    stride_bytes: w * 4,
                    pixel_format: 1,
                    dirty_x: 0,
                    dirty_y: 0,
                    dirty_w: w,
                    dirty_h: h,
                    display_origin_x_pt: payload.get_f64("display_origin_x_pt").unwrap_or(0.0) as f32,
                    display_origin_y_pt: payload.get_f64("display_origin_y_pt").unwrap_or(0.0) as f32,
                    display_width_pt: payload.get_f64("display_width_pt").unwrap_or(w as f64) as f32,
                    display_height_pt: payload.get_f64("display_height_pt").unwrap_or(h as f64) as f32,
                    backing_scale: payload.get_f64("backing_scale").unwrap_or(1.0) as f32,
                    change_score: payload.get_f64("change_score").unwrap_or(0.0) as f32,
                    data_len: 0,
                    flags: 1,
                };
                let mut st = self.state.lock().unwrap();
                if !st.frame_consumed && st.latest_frame.is_some() {
                    st.dropped_stale_frames += 1;
                }
                st.latest_frame = Some(meta);
                st.latest_frame_b64 = payload.get_str("data_base64").unwrap_or("").to_string();
                st.latest_frame_mime = payload.get_str("mime_type").unwrap_or("image/jpeg").to_string();
                st.frame_consumed = false;
                if let Some(hint) = payload.get_str("screen_text_hint").filter(|s| !s.is_empty()) {
                    if st.screen_text_hints.len() >= 8 {
                        st.screen_text_hints.remove(0);
                    }
                    st.screen_text_hints.push(hint.chars().take(1000).collect());
                }
                if let Some(url) = payload.get_str("current_url") {
                    st.current_url = url.to_string();
                }
                if let Some(app) = payload.get_str("current_app") {
                    st.current_app = app.to_string();
                }
            }
            "input.text.append" => {
                if payload.get_bool("submit").unwrap_or(true) {
                    if let Some(txt) = payload.get_str("text").map(str::trim).filter(|s| !s.is_empty()) {
                        let src = payload.get_str("source").unwrap_or("typed");
                        self.handle_utterance(txt, src);
                    }
                }
            }
            "computer.command.results" => {
                let bid = payload.get_str("batch_id").unwrap_or("");
                if let Some(rtx) = self.state.lock().unwrap().pending_results.remove(bid) {
                    let _ = rtx.send(payload);
                }
            }
            "inspect.result" => {
                let iid = payload.get_str("inspect_id").unwrap_or("");
                if let Some(itx) = self.state.lock().unwrap().pending_inspects.remove(iid) {
                    let _ = itx.send(Some(payload));
                }
            }
            "safety.confirm_response" => {
                let cid = payload.get_str("confirm_id").unwrap_or("");
                let dec = payload.get_str("decision").unwrap_or("reject");
                let dec = if matches!(dec, "approve" | "reject" | "reject_and_stop") { dec } else { "reject" };
                let by = payload.get_str("decided_by").unwrap_or("user");
                if let Some(ctx) = self.state.lock().unwrap().pending_confirms.remove(cid) {
                    let _ = ctx.send((dec.into(), by.into()));
                }
            }
            "takeover.abort" => {
                let reason = payload.get_str("reason").unwrap_or("user_takeover");
                let dpx = payload.get_f64("delta_px").unwrap_or(0.0) as f32;
                self.handle_takeover_abort(reason, dpx);
            }
            "audit.request" => {
                let req_id = payload.get_str("request_id").unwrap_or("").to_string();
                let limit = payload.get_i64("limit").unwrap_or(50);
                let sid = self.state.lock().unwrap().session_id.clone();
                let entries = self.ledger.recent_entries(limit, if sid.is_empty() { None } else { Some(&sid) });
                let _ = tx.send_json(
                    "audit.response",
                    json::obj(vec![
                        ("request_id", Json::Str(req_id)),
                        ("entries", Json::Arr(entries)),
                    ]),
                    &sid,
                );
            }
            "session.end" => {
                let reason = payload.get_str("reason").unwrap_or("user_stop");
                let sid = {
                    let mut st = self.state.lock().unwrap();
                    st.task_cancel.store(true, Ordering::Release);
                    let old = std::mem::take(&mut st.session_id);
                    st.state = "idle".into();
                    old
                };
                if !sid.is_empty() {
                    self.ledger.end_session(&sid, reason);
                }
                self.broadcast_json("session.end", json::obj(vec![("reason", Json::Str(reason.into()))]));
            }
            _ => {}
        }
    }

    fn handle_control(&self, payload: &Json) {
        let action = payload.get_str("action").unwrap_or("");
        let t0 = Instant::now();
        match action {
            "set_mode" => {
                if let Some(m) = payload.get_str("value") {
                    if m == "guide" {
                        self.execute_fast_action(FastAction::SetMode("guide"), "set_mode:guide", "control", t0);
                    } else if m == "act" {
                        self.execute_fast_action(FastAction::SetMode("act"), "set_mode:act", "control", t0);
                    }
                }
            }
            "set_action_speed" => {
                if let Some(s) = payload.get_str("value") {
                    let sp = match s {
                        "deliberate" => "deliberate",
                        "fast" => "fast",
                        _ => "balanced",
                    };
                    self.execute_fast_action(FastAction::SetSpeed(sp), "set_speed", "control", t0);
                }
            }
            "set_voice_mode" => {
                if let Some(v) = payload.get_str("value").filter(|s| matches!(*s, "ptt" | "vad")) {
                    self.state.lock().unwrap().voice_mode = v.into();
                    if let Some(ref asr) = self.asr {
                        let _ = asr.send("set_mode", json::obj(vec![("mode", Json::Str(v.into()))]));
                    }
                }
            }
            "start_ptt" => self.execute_fast_action(FastAction::StartPtt, "start_ptt", "control", t0),
            "stop_ptt" => self.execute_fast_action(FastAction::StopPtt, "stop_ptt", "control", t0),
            "mute" => self.execute_fast_action(FastAction::Mute, "mute", "control", t0),
            "unmute" => self.execute_fast_action(FastAction::Unmute, "unmute", "control", t0),
            "pause" => self.execute_fast_action(FastAction::Pause, "pause", "control", t0),
            "resume" => self.execute_fast_action(FastAction::Resume, "resume", "control", t0),
            "stop" => self.execute_fast_action(FastAction::Stop, "stop", "control", t0),
            "clear_annotations" => self.execute_fast_action(FastAction::ClearAnnotations, "clear", "control", t0),
            "tts_stop" => self.execute_fast_action(FastAction::TtsStop, "tts_stop", "control", t0),
            "tts_mute" => {
                let mut st = self.state.lock().unwrap();
                st.tts_muted = true;
                st.tts_speaking = false;
                if let Some(ref tts) = self.tts {
                    let _ = tts.send("mute", json::obj(vec![]));
                }
                self.barge_in_tts("mute");
            }
            "tts_unmute" => {
                self.state.lock().unwrap().tts_muted = false;
                if let Some(ref tts) = self.tts {
                    let _ = tts.send("unmute", json::obj(vec![]));
                }
            }
            "set_tts_voice" => {
                if let Some(v) = payload.get_str("value").filter(|s| !s.is_empty()) {
                    self.state.lock().unwrap().tts_voice = v.into();
                    if let Some(ref tts) = self.tts {
                        let _ = tts.send("set_voice", json::obj(vec![("voice", Json::Str(v.into()))]));
                    }
                }
            }
            "set_tts_rate" => {
                if let Some(r) = payload.get_f64("value") {
                    let clamped = r.clamp(0.75, 1.75);
                    self.state.lock().unwrap().tts_rate = clamped;
                    if let Some(ref tts) = self.tts {
                        let _ = tts.send("set_rate", json::obj(vec![("rate", Json::Num(clamped))]));
                    }
                }
            }
            "set_asr_bias" => {
                if let Some(ref asr) = self.asr {
                    if let Some(val) = payload.get("value") {
                        let body = if matches!(val, Json::Arr(_)) {
                            json::obj(vec![("terms", val.clone())])
                        } else {
                            val.clone()
                        };
                        let _ = asr.send("set_bias", body);
                    }
                }
            }
            "update_permissions" => {
                if let Some(perms) = payload.get("value").and_then(|v| v.as_obj()) {
                    let mut st = self.state.lock().unwrap();
                    for (k, v) in perms {
                        if let (true, Some(b)) = (matches!(k.as_str(), "screen_recording" | "accessibility" | "microphone"), v.as_bool()) {
                            st.permissions.insert(k.clone(), b);
                        }
                    }
                }
            }
            _ => {}
        }
        self.emit_status();
    }

    pub fn serve_forever(self: &Arc<Self>, shutdown: Arc<AtomicBool>) -> Result<(), String> {
        prepare_unix_sock(&self.cfg.ndjson_socket)?;
        prepare_unix_sock(&self.cfg.bin_socket)?;

        let nd_listener = UnixListener::bind(&self.cfg.ndjson_socket)
            .map_err(|e| format!("bind ndjson sock: {e}"))?;
        let _ = fs::set_permissions(&self.cfg.ndjson_socket, fs::Permissions::from_mode(0o600));
        let _ = nd_listener.set_nonblocking(true);

        let bin_listener = UnixListener::bind(&self.cfg.bin_socket)
            .map_err(|e| format!("bind bin sock: {e}"))?;
        let _ = fs::set_permissions(&self.cfg.bin_socket, fs::Permissions::from_mode(0o600));
        let _ = bin_listener.set_nonblocking(true);

        let http_listener = TcpListener::bind(("127.0.0.1", self.cfg.http_port))
            .map_err(|e| format!("bind http 127.0.0.1:{}: {e}", self.cfg.http_port))?;
        let bound_port = http_listener.local_addr().map(|a| a.port()).unwrap_or(self.cfg.http_port);
        let _ = http_listener.set_nonblocking(true);

        eprintln!(
            "noca-dive-core listening bin={} ndjson={} http=http://127.0.0.1:{bound_port} frame_shm={} tts_shm={}",
            self.cfg.bin_socket.display(),
            self.cfg.ndjson_socket.display(),
            self.cfg.frame_shm.name,
            self.cfg.tts_shm.name
        );

        let me_nd = Arc::clone(self);
        let sd_nd = Arc::clone(&shutdown);
        let t_nd = thread::spawn(move || {
            while !sd_nd.load(Ordering::Acquire) {
                match nd_listener.accept() {
                    Ok((stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let me = Arc::clone(&me_nd);
                        thread::spawn(move || me.handle_ndjson_conn(stream));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => thread::sleep(Duration::from_millis(5)),
                    Err(_) => break,
                }
            }
        });

        let me_bin = Arc::clone(self);
        let sd_bin = Arc::clone(&shutdown);
        let t_bin = thread::spawn(move || {
            while !sd_bin.load(Ordering::Acquire) {
                match bin_listener.accept() {
                    Ok((stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let me = Arc::clone(&me_bin);
                        thread::spawn(move || me.handle_binary_conn(stream));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => thread::sleep(Duration::from_millis(2)),
                    Err(_) => break,
                }
            }
        });

        while !shutdown.load(Ordering::Acquire) {
            match http_listener.accept() {
                Ok((mut stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                    self.handle_http(&mut stream);
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => thread::sleep(Duration::from_millis(5)),
                Err(_) => break,
            }
        }

        let _ = t_nd.join();
        let _ = t_bin.join();
        let _ = fs::remove_file(&self.cfg.ndjson_socket);
        let _ = fs::remove_file(&self.cfg.bin_socket);
        Ok(())
    }

    fn handle_http(&self, stream: &mut TcpStream) {
        let mut buf = [0u8; 4096];
        let n = stream.read(&mut buf).unwrap_or(0);
        if n == 0 {
            return;
        }
        let req = String::from_utf8_lossy(&buf[..n]);
        let first = req.lines().next().unwrap_or("");
        let mut parts = first.split_whitespace();
        let method = parts.next().unwrap_or("");
        let path = parts.next().unwrap_or("/").split('?').next().unwrap_or("/");
        let (code, reason, body) = if method != "GET" {
            (405, "Method Not Allowed", json::obj(vec![("error", Json::Str("method_not_allowed".into()))]))
        } else if path == "/health" {
            (200, "OK", self.health_snapshot())
        } else if path == "/status" {
            (200, "OK", self.status_snapshot())
        } else {
            (404, "Not Found", json::obj(vec![("error", Json::Str("not_found".into()))]))
        };
        let payload = body.to_json_string();
        let resp = format!(
            "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n{payload}",
            payload.len()
        );
        let _ = stream.write_all(resp.as_bytes());
        let _ = stream.flush();
    }

    fn handle_ndjson_conn(self: &Arc<Self>, stream: UnixStream) {
        let Ok(wclone) = stream.try_clone() else { return };
        let m = Arc::new(Mutex::new((wclone, 0i64)));
        let is_sess = Arc::new(AtomicBool::new(false));
        let tx = ClientTx::Ndjson(Arc::clone(&m), Arc::clone(&is_sess));
        self.clients.lock().unwrap().push(ClientTx::Ndjson(m, Arc::clone(&is_sess)));
        let mut reader = BufReader::with_capacity(64 * 1024, stream);
        let mut line = String::new();
        loop {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    if line.len() > MAX_LINE_BYTES {
                        break;
                    }
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    if let Ok((ev_type, payload)) = decode_envelope(trimmed) {
                        self.handle_json_event(&tx, &ev_type, payload);
                    }
                }
            }
        }
        self.on_possible_last_disconnect(tx.is_session());
    }

    fn handle_binary_conn(self: &Arc<Self>, mut stream: UnixStream) {
        let Ok(wclone) = stream.try_clone() else { return };
        let arc_w = Arc::new(Mutex::new((wclone, 0u32)));
        let tx = ClientTx::Binary(Arc::clone(&arc_w));
        self.clients.lock().unwrap().push(ClientTx::Binary(arc_w));

        let mut hbuf = [0u8; 16];
        loop {
            if stream.read_exact(&mut hbuf).is_err() {
                break;
            }
            let Some(hdr) = read_struct::<NdFrameHeader>(&hbuf) else { break };
            if hdr.magic != NDB2_MAGIC || hdr.payload_len as usize > MAX_LINE_BYTES {
                break;
            }
            let mut payload = vec![0u8; hdr.payload_len as usize];
            if !payload.is_empty() && stream.read_exact(&mut payload).is_err() {
                break;
            }
            match hdr.kind {
                KIND_JSON_EVENT => {
                    if let Ok(s) = std::str::from_utf8(&payload) {
                        if let Ok((ev_type, val)) = decode_envelope(s.trim()) {
                            self.handle_json_event(&tx, &ev_type, val);
                        }
                    }
                }
                KIND_FRAME_READY => {
                    if let Some(meta) = read_struct::<NdFrameMeta>(&payload) {
                        self.handle_frame_ready(meta);
                    }
                }
                KIND_INSPECT_READY => {
                    if let Some(im) = read_struct::<NdInspectMeta>(&payload) {
                        let key = format!("ins_{}", im.inspect_id);
                        if let Some(itx) = self.state.lock().unwrap().pending_inspects.remove(&key) {
                            let _ = itx.send(Some(json::obj(vec![
                                ("inspect_id", Json::Str(key)),
                                ("ok", Json::Bool(im.ok != 0)),
                                ("coordinate_scale", Json::Str("pixels".into())),
                                ("crop_origin_x_px", Json::Num(im.crop_origin_x_px as f64)),
                                ("crop_origin_y_px", Json::Num(im.crop_origin_y_px as f64)),
                            ])));
                        }
                    }
                }
                KIND_FAST_CMD => {
                    let t0 = Instant::now();
                    if let Some(fc) = read_struct::<NdFastCmd>(&payload) {
                        if let Some(act) = match_fast_opcode(&fc) {
                            self.execute_fast_action(act, act.name(), "binary", t0);
                        }
                    }
                }
                KIND_TAKEOVER_ABORT => {
                    if let Some(ta) = read_struct::<NdTakeoverAbort>(&payload) {
                        let reason = match ta.reason {
                            1 => "mouse_move",
                            2 => "keypress",
                            3 => "double_esc",
                            4 => "hotkey_stop",
                            _ => "hud_stop",
                        };
                        self.handle_takeover_abort(reason, ta.delta_px);
                    }
                }
                KIND_ASR_EVENT_BIN => {
                    if let Some(ae) = read_struct::<NdAsrEventBin>(&payload) {
                        let text_off = std::mem::size_of::<NdAsrEventBin>();
                        let end = (text_off + ae.text_len as usize).min(payload.len());
                        let txt = std::str::from_utf8(&payload[text_off..end]).unwrap_or("").to_string();
                        let ev_name = match ae.kind {
                            1 => "asr.partial",
                            2 => "asr.final",
                            3 => "asr.vad",
                            4 => "asr.vad",
                            5 => "asr.error",
                            _ => continue,
                        };
                        let ev_payload = match ae.kind {
                            3 => json::obj(vec![("event", Json::Str("speech_start".into()))]),
                            4 => json::obj(vec![("event", Json::Str("speech_end".into()))]),
                            5 => json::obj(vec![("code", Json::Str("mic_silent".into())), ("message", Json::Str(txt))]),
                            _ => json::obj(vec![
                                ("utterance_id", Json::Str(format!("u_{}", ae.utterance_id))),
                                ("text", Json::Str(txt)),
                                ("latency_ms", Json::Num(ae.latency_us as f64 / 1000.0)),
                            ]),
                        };
                        self.handle_asr_event(ev_name, ev_payload);
                    }
                }
                _ => {}
            }
        }
        self.on_possible_last_disconnect(true);
    }

    fn on_possible_last_disconnect(&self, was_session_client: bool) {
        let remaining_sessions = {
            let mut clients = self.clients.lock().unwrap();
            clients.retain(|c| match c {
                ClientTx::Ndjson(m, _) => m.lock().unwrap().0.peer_addr().is_ok(),
                ClientTx::Binary(m) => m.lock().unwrap().0.peer_addr().is_ok(),
            });
            clients.iter().filter(|c| c.is_session()).count()
        };
        if was_session_client && remaining_sessions == 0 {
            let (confirms, sid) = {
                let mut st = self.state.lock().unwrap();
                st.task_cancel.store(true, Ordering::Release);
                (
                    st.pending_confirms.drain().map(|(_, tx)| tx).collect::<Vec<_>>(),
                    st.session_id.clone(),
                )
            };
            for tx in confirms {
                let _ = tx.send(("reject".into(), "disconnect".into()));
            }
            if !sid.is_empty() {
                self.ledger.end_session(&sid, "client_disconnect");
            }
        }
    }
}

fn prepare_unix_sock(path: &Path) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir sock parent: {e}"))?;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }
    if path.exists() {
        let _ = fs::remove_file(path);
    }
    Ok(())
}
