use crate::audio::TARGET_SAMPLE_RATE;
use crate::binproto::{
    ASR_BIN_FINAL, ASR_BIN_MIC_SILENT, ASR_BIN_PARTIAL, ASR_BIN_SPEECH_END, ASR_BIN_SPEECH_START,
    stability_q16_from_prefix, stability_q16_from_prob,
};
use crate::protocol::{BiasConfig, VoiceMode, WordTimestamp};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::Instant;
use tinyasr::lid::Model as LidModel;
use tinyasr::{Event, Models, Options, Session, Transcription, Vad, VadState, Word};

pub const VAD_CHUNK_SAMPLES: usize = 512; // 32 ms at 16 kHz
const PRE_ROLL_SAMPLES: usize = 10 * VAD_CHUNK_SAMPLES; // 320 ms
// Matches Crystal stt.ts RAW_FALLBACK_SAMPLES = 2 * 16_000 and maxPeak < 0.001.
pub const DEAD_MIC_SAMPLES: u64 = 2 * TARGET_SAMPLE_RATE as u64;
pub const DEAD_MIC_PEAK_THRESHOLD: f32 = 0.001;
pub const DEFAULT_PARTIAL_MIN_INTERVAL_MS: u64 = 40;

#[derive(Debug, Clone)]
pub struct BinMeta {
    pub bin_kind: u16,
    pub urgent: bool,
    pub utterance_id: u64,
    pub latency_us: u32,
    pub stability_q16: u16,
    pub stable_bytes: u16,
    pub text: String,
    pub words: Option<Vec<WordTimestamp>>,
}

struct PreRollRing {
    buf: [f32; PRE_ROLL_SAMPLES],
    head: usize,
    len: usize,
}

impl Default for PreRollRing {
    fn default() -> Self {
        Self {
            buf: [0.0; PRE_ROLL_SAMPLES],
            head: 0,
            len: 0,
        }
    }
}

impl PreRollRing {
    fn clear(&mut self) {
        self.head = 0;
        self.len = 0;
    }

    fn push_slice(&mut self, samples: &[f32]) {
        for &s in samples {
            if self.len < PRE_ROLL_SAMPLES {
                let idx = (self.head + self.len) % PRE_ROLL_SAMPLES;
                self.buf[idx] = s;
                self.len += 1;
            } else {
                self.buf[self.head] = s;
                self.head = (self.head + 1) % PRE_ROLL_SAMPLES;
            }
        }
    }

    fn drain_into(&mut self, out: &mut Vec<f32>) {
        out.clear();
        if self.len == 0 {
            return;
        }
        let first = self.len.min(PRE_ROLL_SAMPLES - self.head);
        out.extend_from_slice(&self.buf[self.head..self.head + first]);
        if first < self.len {
            out.extend_from_slice(&self.buf[..self.len - first]);
        }
        self.clear();
    }
}

#[derive(Debug, Default)]
struct DeadMicMonitor {
    samples: u64,
    peak: f32,
    warned: bool,
}

impl DeadMicMonitor {
    fn reset(&mut self) {
        self.samples = 0;
        self.peak = 0.0;
        self.warned = false;
    }

    fn observe(&mut self, buf: &[f32]) -> Option<(f32, u64)> {
        let block_peak = buf.iter().fold(0.0f32, |m, s| m.max(s.abs()));
        if block_peak >= DEAD_MIC_PEAK_THRESHOLD {
            self.reset();
            return None;
        }
        self.samples += buf.len() as u64;
        self.peak = self.peak.max(block_peak);
        if !self.warned && self.samples >= DEAD_MIC_SAMPLES {
            self.warned = true;
            let duration_ms = self.samples * 1000 / TARGET_SAMPLE_RATE as u64;
            return Some((self.peak, duration_ms));
        }
        None
    }
}

#[derive(Debug, Clone)]
pub struct EngineConfig {
    pub model_dir: PathBuf,
    pub model_file: Option<PathBuf>,
    pub vad_file: Option<PathBuf>,
    pub para_file: Option<PathBuf>,
    pub lid_file: Option<PathBuf>,
    pub language: String,
    pub mode: VoiceMode,
    pub beam: usize,
    pub threads: usize,
    pub vad_threshold: f32,
    pub vad_off_threshold: f32,
    pub silence_hangover_ms: u64,
    pub partial_min_interval_ms: u64,
    pub bias: BiasConfig,
}

#[derive(Debug, Clone)]
pub struct EmittedEvent {
    pub event_type: &'static str,
    pub payload: Value,
    pub bin: Option<BinMeta>,
}

pub struct LoadedModels {
    pub models: Models,
    pub vad: Vad,
    pub lid: Option<LidModel>,
    pub para_loaded: bool,
    pub model_path: PathBuf,
    pub languages: Vec<String>,
    pub load_ms: f64,
    pub threads: usize,
}

impl LoadedModels {
    pub fn load(cfg: &EngineConfig) -> Result<Self, String> {
        let t0 = Instant::now();
        let model_path = match &cfg.model_file {
            Some(p) => p.clone(),
            None => resolve_default_tzf(&cfg.model_dir)?,
        };
        let vad_path = cfg
            .vad_file
            .clone()
            .unwrap_or_else(|| cfg.model_dir.join("silero_vad.onnx"));
        if !model_path.is_file() {
            return Err(format!("missing TinyASR model file: {}", model_path.display()));
        }
        if !vad_path.is_file() {
            return Err(format!("missing Silero VAD file: {}", vad_path.display()));
        }

        let mut models = Models::load_file(&model_path, &vad_path)
            .map_err(|e| format!("tinyasr load failed: {e}"))?;
        let threads = if cfg.threads == 0 {
            crate::sys::default_threads()
        } else {
            cfg.threads
        };
        models.set_threads(threads);

        let para_path = cfg
            .para_file
            .clone()
            .unwrap_or_else(|| cfg.model_dir.join("tinypar.tpar"));
        let para_loaded = if para_path.is_file() {
            models
                .set_para_file(Some(&para_path))
                .map_err(|e| format!("tinypar load failed ({}): {e}", para_path.display()))?;
            true
        } else {
            false
        };

        let vad_bytes = std::fs::read(&vad_path)
            .map_err(|e| format!("failed to read {}: {e}", vad_path.display()))?;
        let vad = Vad::from_onnx(&vad_bytes).map_err(|e| format!("silero vad load failed: {e}"))?;

        let lid_path = cfg
            .lid_file
            .clone()
            .unwrap_or_else(|| cfg.model_dir.join("tinylid.bin"));
        let lid = if lid_path.is_file() {
            let bytes = std::fs::read(&lid_path)
                .map_err(|e| format!("failed to read {}: {e}", lid_path.display()))?;
            let mut m = LidModel::from_bytes(&bytes)
                .map_err(|e| format!("tinylid load failed ({}): {e}", lid_path.display()))?;
            m.set_vad(&vad_bytes)
                .map_err(|e| format!("tinylid VAD bind failed: {e}"))?;
            m.set_threads(threads);
            Some(m)
        } else {
            None
        };

        let languages: Vec<String> = models.langs().into_iter().map(str::to_owned).collect();
        validate_language(&cfg.language, &languages, lid.is_some())?;

        Ok(Self {
            models,
            vad,
            lid,
            para_loaded,
            model_path,
            languages,
            load_ms: t0.elapsed().as_secs_f64() * 1000.0,
            threads,
        })
    }

    pub fn transcribe_wav_full(
        &self,
        pcm: &[f32],
        language: &str,
        beam: usize,
        bias: &BiasConfig,
    ) -> Result<(String, String, Vec<WordTimestamp>, f64, f64, Vec<EmittedEvent>), String> {
        let resolved_lang = self.resolve_language(language, pcm)?;
        let vad_events = self.scan_vad_events(pcm, 0.50, 0.35, 700);
        let t0 = Instant::now();
        let mut tr = Transcription::new(&self.models, &resolved_lang, beam)?;
        apply_bias_to_transcription(&mut tr, bias);
        // Feed in 1-second chunks like a real streaming/chunked file pass.
        for chunk in pcm.chunks(TARGET_SAMPLE_RATE as usize) {
            tr.push(chunk);
        }
        tr.finish();
        let mut words = Vec::new();
        while let Some(piece) = tr.next() {
            words.extend(piece);
        }
        let decode_ms = t0.elapsed().as_secs_f64() * 1000.0;
        let audio_ms = pcm.len() as f64 / TARGET_SAMPLE_RATE as f64 * 1000.0;
        let rtf = if audio_ms > 0.0 {
            decode_ms / audio_ms
        } else {
            0.0
        };
        let text = format_words(&words);
        let ts = words_to_timestamps(&words);
        Ok((text, resolved_lang, ts, decode_ms, rtf, vad_events))
    }

    pub fn resolve_language(&self, requested: &str, sample: &[f32]) -> Result<String, String> {
        let trimmed = requested.trim();
        if trimmed.eq_ignore_ascii_case("auto") {
            let lid = self
                .lid
                .as_ref()
                .ok_or_else(|| "language 'auto' requested but tinylid.bin is not loaded".to_owned())?;
            let refs: Vec<&str> = self.languages.iter().map(String::as_str).collect();
            if let Some((lang, _p)) = lid.detect(sample, &refs) {
                return Ok(lang);
            }
            if self.languages.iter().any(|l| l.eq_ignore_ascii_case("en")) {
                return Ok("en".to_owned());
            }
            return self
                .languages
                .first()
                .cloned()
                .ok_or_else(|| "model exposes no languages".to_owned());
        }
        validate_language(trimmed, &self.languages, self.lid.is_some())?;
        Ok(trimmed.to_owned())
    }

    pub fn scan_vad_events(
        &self,
        pcm: &[f32],
        threshold: f32,
        off_threshold: f32,
        hangover_ms: u64,
    ) -> Vec<EmittedEvent> {
        let mut st = VadState::new();
        let mut in_speech = false;
        let mut silence_samples = 0usize;
        let hangover_samples = (hangover_ms as usize * TARGET_SAMPLE_RATE as usize) / 1000;
        let mut events = Vec::new();
        let mut offset = 0usize;
        while offset + VAD_CHUNK_SAMPLES <= pcm.len() {
            let chunk = &pcm[offset..offset + VAD_CHUNK_SAMPLES];
            let prob = self.vad.chunk(&mut st, chunk);
            let ts_ms = (offset + VAD_CHUNK_SAMPLES) as u64 * 1000 / TARGET_SAMPLE_RATE as u64;
            if !in_speech {
                if prob >= threshold {
                    in_speech = true;
                    silence_samples = 0;
                    events.push(EmittedEvent {
                        event_type: "asr.vad",
                        payload: json!({
                            "event": "speech_start",
                            "prob": round3(prob),
                            "timestamp_ms": ts_ms,
                        }),
                        bin: None,
                    });
                }
            } else if prob <= off_threshold {
                silence_samples += VAD_CHUNK_SAMPLES;
                if silence_samples >= hangover_samples {
                    in_speech = false;
                    silence_samples = 0;
                    events.push(EmittedEvent {
                        event_type: "asr.vad",
                        payload: json!({
                            "event": "speech_end",
                            "prob": round3(prob),
                            "timestamp_ms": ts_ms,
                        }),
                        bin: None,
                    });
                }
            } else {
                silence_samples = 0;
            }
            offset += VAD_CHUNK_SAMPLES;
        }
        if in_speech {
            let ts_ms = pcm.len() as u64 * 1000 / TARGET_SAMPLE_RATE as u64;
            events.push(EmittedEvent {
                event_type: "asr.vad",
                payload: json!({
                    "event": "speech_end",
                    "prob": 0.0,
                    "timestamp_ms": ts_ms,
                }),
                bin: None,
            });
        }
        events
    }
}

struct LiveUtterance<'m> {
    id_num: u64,
    id: String,
    lang: String,
    session: Option<Session<'m>>,
    pending_lid_audio: Vec<f32>,
    committed: Vec<Word>,
    prev_words: Vec<String>,
    last_partial_text: String,
    last_stable_bytes: usize,
    last_partial_at: Option<Instant>,
    partial_seq: u64,
    started_at: Instant,
    audio_samples: u64,
    decode_secs: f64,
}

pub struct AsrPipeline<'m> {
    loaded: &'m LoadedModels,
    pub mode: VoiceMode,
    pub muted: bool,
    pub language: String,
    pub beam: usize,
    pub vad_threshold: f32,
    pub vad_off_threshold: f32,
    pub silence_hangover_ms: u64,
    pub partial_min_interval_ms: u64,
    pub bias: BiasConfig,
    pub ptt_active: bool,

    vad_state: VadState,
    vad_buf: [f32; VAD_CHUNK_SAMPLES],
    vad_buf_len: usize,
    vad_in_speech: bool,
    vad_silence_samples: usize,
    pre_roll: PreRollRing,
    roll_scratch: Vec<f32>,
    stream_samples_seen: u64,
    dead_mic: DeadMicMonitor,
    utterance_seq: u64,
    live: Option<LiveUtterance<'m>>,
}

impl<'m> AsrPipeline<'m> {
    pub fn new(loaded: &'m LoadedModels, cfg: &EngineConfig) -> Self {
        Self {
            loaded,
            mode: cfg.mode,
            muted: false,
            language: cfg.language.clone(),
            beam: cfg.beam,
            vad_threshold: cfg.vad_threshold,
            vad_off_threshold: cfg.vad_off_threshold,
            silence_hangover_ms: cfg.silence_hangover_ms,
            partial_min_interval_ms: cfg.partial_min_interval_ms,
            bias: cfg.bias.clone(),
            ptt_active: false,
            vad_state: VadState::new(),
            vad_buf: [0.0; VAD_CHUNK_SAMPLES],
            vad_buf_len: 0,
            vad_in_speech: false,
            vad_silence_samples: 0,
            pre_roll: PreRollRing::default(),
            roll_scratch: Vec::with_capacity(PRE_ROLL_SAMPLES),
            stream_samples_seen: 0,
            dead_mic: DeadMicMonitor::default(),
            utterance_seq: 0,
            live: None,
        }
    }

    pub fn ready_payload(&self, mic_ready: bool, mic_device: &str, socket_path: Option<&str>) -> Value {
        let mut p = json!({
            "engine": "tinyasr",
            "version": tinyasr::version(),
            "model": self.loaded.model_path.display().to_string(),
            "mode": self.mode.as_str(),
            "muted": self.muted,
            "ptt_active": self.ptt_active,
            "language": self.language,
            "languages": self.loaded.languages,
            "sample_rate": TARGET_SAMPLE_RATE,
            "threads": self.loaded.threads,
            "beam": self.beam,
            "vad_threshold": round3(self.vad_threshold),
            "vad_off_threshold": round3(self.vad_off_threshold),
            "silence_hangover_ms": self.silence_hangover_ms,
            "partial_min_interval_ms": self.partial_min_interval_ms,
            "bias_terms_count": self.bias.terms.len(),
            "bias_score": round2(effective_bias_score(self.bias.score) as f64),
            "tinylid_loaded": self.loaded.lid.is_some(),
            "tinypar_loaded": self.loaded.para_loaded,
            "mic_ready": mic_ready,
            "mic_device": mic_device,
            "load_ms": round2(self.loaded.load_ms),
            "rss_mb": round2(crate::sys::current_rss_mb()),
            "pid": std::process::id(),
        });
        if let Some(sock) = socket_path {
            p["socket"] = Value::String(sock.to_owned());
        }
        p
    }

    pub fn state_payload(&self) -> Value {
        json!({
            "mode": self.mode.as_str(),
            "muted": self.muted,
            "ptt_active": self.ptt_active,
            "language": self.language,
            "vad_threshold": round3(self.vad_threshold),
            "vad_off_threshold": round3(self.vad_off_threshold),
            "silence_hangover_ms": self.silence_hangover_ms,
            "partial_min_interval_ms": self.partial_min_interval_ms,
            "bias_terms_count": self.bias.terms.len(),
            "bias_score": round2(effective_bias_score(self.bias.score) as f64),
            "in_speech": self.vad_in_speech,
            "rss_mb": round2(crate::sys::current_rss_mb()),
        })
    }

    pub fn set_bias(&mut self, bias: BiasConfig) -> Vec<EmittedEvent> {
        self.bias = bias;
        if let Some(live) = self.live.as_mut() {
            if let Some(session) = live.session.as_mut() {
                apply_bias_to_session(session, &self.bias);
            }
        }
        vec![EmittedEvent {
            event_type: "asr.state",
            payload: self.state_payload(),
            bin: None,
        }]
    }

    pub fn needs_audio_capture(&self) -> bool {
        !self.muted && (self.mode == VoiceMode::Vad || self.ptt_active)
    }

    pub fn start_ptt(&mut self) -> Result<Vec<EmittedEvent>, String> {
        if self.muted {
            return Err("cannot start_ptt while muted".to_owned());
        }
        if self.mode != VoiceMode::Ptt {
            return Err("start_ptt requires mode 'ptt'".to_owned());
        }
        if self.ptt_active {
            return Ok(vec![EmittedEvent {
                event_type: "asr.state",
                payload: self.state_payload(),
                bin: None,
            }]);
        }
        self.reset_vad_state();
        self.ptt_active = true;
        self.start_utterance()?;
        Ok(vec![EmittedEvent {
            event_type: "asr.state",
            payload: self.state_payload(),
            bin: None,
        }])
    }

    pub fn stop_ptt(&mut self) -> Vec<EmittedEvent> {
        let mut out = Vec::new();
        if !self.ptt_active {
            out.push(EmittedEvent {
                event_type: "asr.state",
                payload: self.state_payload(),
                bin: None,
            });
            return out;
        }
        self.ptt_active = false;
        if self.vad_in_speech {
            self.vad_in_speech = false;
            out.push(vad_event(false, 0.0, self.stream_ms(), self.current_utt_id()));
        }
        if let Some(ev) = self.finish_utterance(true) {
            out.push(ev);
        }
        self.reset_vad_state();
        out.push(EmittedEvent {
            event_type: "asr.state",
            payload: self.state_payload(),
            bin: None,
        });
        out
    }

    pub fn set_muted(&mut self, muted: bool) -> Vec<EmittedEvent> {
        let mut out = Vec::new();
        if self.muted == muted {
            out.push(EmittedEvent {
                event_type: "asr.state",
                payload: self.state_payload(),
                bin: None,
            });
            return out;
        }
        self.muted = muted;
        if muted {
            let emit_empty = self.ptt_active;
            self.ptt_active = false;
            if self.vad_in_speech {
                self.vad_in_speech = false;
                out.push(vad_event(false, 0.0, self.stream_ms(), self.current_utt_id()));
            }
            if let Some(ev) = self.finish_utterance(emit_empty) {
                out.push(ev);
            }
            self.reset_vad_state();
        }
        out.push(EmittedEvent {
            event_type: "asr.state",
            payload: self.state_payload(),
            bin: None,
        });
        out
    }

    pub fn set_mode(
        &mut self,
        mode: Option<VoiceMode>,
        vad_threshold: Option<f32>,
        vad_off_threshold: Option<f32>,
        silence_hangover_ms: Option<u64>,
        language: Option<String>,
    ) -> Result<Vec<EmittedEvent>, String> {
        if let Some(ref lang) = language {
            validate_language(lang, &self.loaded.languages, self.loaded.lid.is_some())?;
        }
        let next_on = vad_threshold.unwrap_or(self.vad_threshold);
        let next_off = vad_off_threshold.unwrap_or_else(|| {
            if vad_threshold.is_some() {
                (next_on - 0.15).max(0.10)
            } else {
                self.vad_off_threshold
            }
        });
        if next_off >= next_on {
            return Err("vad_off_threshold must be < vad_threshold".to_owned());
        }

        let mut out = Vec::new();
        let mode_changed = mode.is_some_and(|m| m != self.mode);
        let lang_changed = language.as_ref().is_some_and(|l| l != &self.language);
        if mode_changed || lang_changed {
            let emit_empty = self.ptt_active;
            self.ptt_active = false;
            if self.vad_in_speech {
                self.vad_in_speech = false;
                out.push(vad_event(false, 0.0, self.stream_ms(), self.current_utt_id()));
            }
            if let Some(ev) = self.finish_utterance(emit_empty) {
                out.push(ev);
            }
            self.reset_vad_state();
        }
        if let Some(m) = mode {
            self.mode = m;
        }
        if let Some(lang) = language {
            self.language = lang;
        }
        self.vad_threshold = next_on;
        self.vad_off_threshold = next_off;
        if let Some(ms) = silence_hangover_ms {
            self.silence_hangover_ms = ms;
        }
        out.push(EmittedEvent {
            event_type: "asr.state",
            payload: self.state_payload(),
            bin: None,
        });
        Ok(out)
    }

    pub fn push_audio(&mut self, samples: &[f32]) -> Vec<EmittedEvent> {
        if samples.is_empty() || !self.needs_audio_capture() {
            return Vec::new();
        }
        let mut out = match self.mode {
            VoiceMode::Ptt => self.push_ptt_audio(samples),
            VoiceMode::Vad => self.push_vad_audio(samples),
        };
        if let Some((peak, duration_ms)) = self.dead_mic.observe(samples) {
            let msg = "Microphone captured 2.0 s of near-zero audio (peak < 0.001). Check macOS Microphone permission, input device selection, or hardware mute.";
            out.push(EmittedEvent {
                event_type: "asr.error",
                payload: json!({
                    "code": "mic_silent",
                    "message": msg,
                    "peak": round4(peak as f64),
                    "duration_ms": duration_ms,
                }),
                bin: Some(BinMeta {
                    bin_kind: ASR_BIN_MIC_SILENT,
                    urgent: true,
                    utterance_id: self.current_utt_id(),
                    latency_us: (duration_ms.min(u32::MAX as u64 / 1000) * 1000) as u32,
                    stability_q16: stability_q16_from_prob(peak),
                    stable_bytes: 0,
                    text: msg.to_owned(),
                    words: None,
                }),
            });
        }
        out
    }

    pub fn flush(&mut self) -> Vec<EmittedEvent> {
        let mut out = Vec::new();
        let emit_empty = self.ptt_active;
        if self.vad_in_speech {
            self.vad_in_speech = false;
            out.push(vad_event(false, 0.0, self.stream_ms(), self.current_utt_id()));
        }
        if let Some(ev) = self.finish_utterance(emit_empty) {
            out.push(ev);
        }
        self.ptt_active = false;
        self.reset_vad_state();
        out
    }

    fn current_utt_id(&self) -> u64 {
        self.live.as_ref().map_or(self.utterance_seq, |l| l.id_num)
    }

    /// Zero-alloc fixed staging buffer feeds exact 512-sample chunks to Silero VAD.
    fn push_ptt_audio(&mut self, samples: &[f32]) -> Vec<EmittedEvent> {
        let mut out = Vec::new();
        let hangover = self.hangover_samples();
        let mut pos = 0;
        while pos < samples.len() {
            let need = VAD_CHUNK_SAMPLES - self.vad_buf_len;
            let take = need.min(samples.len() - pos);
            self.vad_buf[self.vad_buf_len..self.vad_buf_len + take]
                .copy_from_slice(&samples[pos..pos + take]);
            self.vad_buf_len += take;
            pos += take;
            if self.vad_buf_len == VAD_CHUNK_SAMPLES {
                self.vad_buf_len = 0;
                self.stream_samples_seen += VAD_CHUNK_SAMPLES as u64;
                let prob = self.loaded.vad.chunk(&mut self.vad_state, &self.vad_buf);
                if !self.vad_in_speech && prob >= self.vad_threshold {
                    self.vad_in_speech = true;
                    self.vad_silence_samples = 0;
                    out.push(vad_event(true, prob, self.stream_ms(), self.current_utt_id()));
                } else if self.vad_in_speech && prob <= self.vad_off_threshold {
                    self.vad_silence_samples += VAD_CHUNK_SAMPLES;
                    if self.vad_silence_samples >= hangover {
                        self.vad_in_speech = false;
                        self.vad_silence_samples = 0;
                        out.push(vad_event(false, prob, self.stream_ms(), self.current_utt_id()));
                    }
                } else if self.vad_in_speech {
                    self.vad_silence_samples = 0;
                }
            }
        }
        self.feed_live_samples(samples, &mut out);
        out
    }

    fn push_vad_audio(&mut self, samples: &[f32]) -> Vec<EmittedEvent> {
        let mut out = Vec::new();
        let hangover = self.hangover_samples();
        let mut pos = 0;
        while pos < samples.len() {
            let need = VAD_CHUNK_SAMPLES - self.vad_buf_len;
            let take = need.min(samples.len() - pos);
            self.vad_buf[self.vad_buf_len..self.vad_buf_len + take]
                .copy_from_slice(&samples[pos..pos + take]);
            self.vad_buf_len += take;
            pos += take;
            if self.vad_buf_len < VAD_CHUNK_SAMPLES {
                continue;
            }
            self.vad_buf_len = 0;
            self.stream_samples_seen += VAD_CHUNK_SAMPLES as u64;
            let prob = self.loaded.vad.chunk(&mut self.vad_state, &self.vad_buf);
            if !self.vad_in_speech {
                self.pre_roll.push_slice(&self.vad_buf);
                if prob >= self.vad_threshold {
                    self.vad_in_speech = true;
                    self.vad_silence_samples = 0;
                    if let Err(e) = self.start_utterance() {
                        out.push(EmittedEvent {
                            event_type: "asr.error",
                            payload: crate::protocol::error_payload("decode_error", e),
                            bin: None,
                        });
                        self.vad_in_speech = false;
                        continue;
                    }
                    out.push(vad_event(true, prob, self.stream_ms(), self.current_utt_id()));
                    let mut roll = std::mem::take(&mut self.roll_scratch);
                    self.pre_roll.drain_into(&mut roll);
                    self.feed_live_samples(&roll, &mut out);
                    self.roll_scratch = roll;
                }
            } else {
                let chunk = self.vad_buf;
                self.feed_live_samples(&chunk, &mut out);
                if prob <= self.vad_off_threshold {
                    self.vad_silence_samples += VAD_CHUNK_SAMPLES;
                    if self.vad_silence_samples >= hangover {
                        self.vad_in_speech = false;
                        self.vad_silence_samples = 0;
                        out.push(vad_event(false, prob, self.stream_ms(), self.current_utt_id()));
                        if let Some(ev) = self.finish_utterance(false) {
                            out.push(ev);
                        }
                    }
                } else {
                    self.vad_silence_samples = 0;
                }
            }
        }
        out
    }

    fn start_utterance(&mut self) -> Result<(), String> {
        self.utterance_seq += 1;
        let id_num = self.utterance_seq;
        let id = format!("utt_{id_num}");
        let auto = self.language.eq_ignore_ascii_case("auto");
        let (session, lang) = if auto {
            (None, "auto".to_owned())
        } else {
            let mut s = Session::new(&self.loaded.models, &self.language, self.session_options())?;
            apply_bias_to_session(&mut s, &self.bias);
            let resolved = s.lang().to_owned();
            (Some(s), resolved)
        };
        self.live = Some(LiveUtterance {
            id_num,
            id,
            lang,
            session,
            pending_lid_audio: Vec::new(),
            committed: Vec::new(),
            prev_words: Vec::new(),
            last_partial_text: String::new(),
            last_stable_bytes: 0,
            last_partial_at: None,
            partial_seq: 0,
            started_at: Instant::now(),
            audio_samples: 0,
            decode_secs: 0.0,
        });
        Ok(())
    }

    fn feed_live_samples(&mut self, samples: &[f32], out: &mut Vec<EmittedEvent>) {
        let min_interval = self.partial_min_interval_ms;
        let Some(live) = self.live.as_mut() else {
            return;
        };
        live.audio_samples += samples.len() as u64;
        if live.session.is_none() {
            live.pending_lid_audio.extend_from_slice(samples);
            // Wait for 0.6s of audio before running tinylid once.
            if live.pending_lid_audio.len() < (TARGET_SAMPLE_RATE as usize * 6) / 10 {
                return;
            }
            let buf = std::mem::take(&mut live.pending_lid_audio);
            let resolved = match self.loaded.resolve_language("auto", &buf) {
                Ok(l) => l,
                Err(e) => {
                    out.push(EmittedEvent {
                        event_type: "asr.error",
                        payload: crate::protocol::error_payload("decode_error", e),
                        bin: None,
                    });
                    return;
                }
            };
            let opts = Options {
                clock: None,
                decode_rtf: 0.05,
                beam: self.beam,
                low_cpu: false,
            };
            match Session::new(&self.loaded.models, &resolved, opts) {
                Ok(mut s) => {
                    apply_bias_to_session(&mut s, &self.bias);
                    live.lang = s.lang().to_owned();
                    let t0 = Instant::now();
                    let events = s.push(&buf);
                    live.decode_secs += t0.elapsed().as_secs_f64();
                    live.session = Some(s);
                    emit_session_events(live, events, min_interval, out);
                }
                Err(e) => {
                    out.push(EmittedEvent {
                        event_type: "asr.error",
                        payload: crate::protocol::error_payload("decode_error", e),
                        bin: None,
                    });
                }
            }
            return;
        }
        let Some(session) = live.session.as_mut() else {
            return;
        };
        let t0 = Instant::now();
        let events = session.push(samples);
        live.decode_secs += t0.elapsed().as_secs_f64();
        emit_session_events(live, events, min_interval, out);
    }

    fn finish_utterance(&mut self, emit_empty: bool) -> Option<EmittedEvent> {
        let mut live = self.live.take()?;
        if live.session.is_none() && !live.pending_lid_audio.is_empty() {
            let buf = std::mem::take(&mut live.pending_lid_audio);
            if let Ok(resolved) = self.loaded.resolve_language("auto", &buf) {
                if let Ok(mut s) = Session::new(&self.loaded.models, &resolved, self.session_options()) {
                    apply_bias_to_session(&mut s, &self.bias);
                    live.lang = s.lang().to_owned();
                    let t0 = Instant::now();
                    let evs = s.push(&buf);
                    live.decode_secs += t0.elapsed().as_secs_f64();
                    let mut dummy = Vec::new();
                    emit_session_events(&mut live, evs, 0, &mut dummy);
                    live.session = Some(s);
                }
            }
        }
        let finish_t0 = Instant::now();
        if let Some(mut session) = live.session.take() {
            let t0 = Instant::now();
            let evs = session.finish();
            live.decode_secs += t0.elapsed().as_secs_f64();
            apply_commit_events(&mut live.committed, evs);
        }
        let finish_elapsed = finish_t0.elapsed();
        let finish_ms = finish_elapsed.as_secs_f64() * 1000.0;
        let finish_us = finish_elapsed.as_micros().min(u32::MAX as u128) as u32;
        let text = format_words(&live.committed);
        if text.is_empty() && !emit_empty {
            return None;
        }
        let audio_ms = live.audio_samples as f64 / TARGET_SAMPLE_RATE as f64 * 1000.0;
        let decode_ms = live.decode_secs * 1000.0;
        let rtf = if audio_ms > 0.0 {
            decode_ms / audio_ms
        } else {
            0.0
        };
        let words = words_to_timestamps(&live.committed);
        let text_len = text.len().min(u16::MAX as usize) as u16;
        Some(EmittedEvent {
            event_type: "asr.final",
            payload: json!({
                "utterance_id": live.id,
                "text": text,
                "language": live.lang,
                "words": words,
                "audio_ms": round2(audio_ms),
                "decode_ms": round2(decode_ms),
                "rtf": round4(rtf),
                "latency_ms": round2(finish_ms),
            }),
            bin: Some(BinMeta {
                bin_kind: ASR_BIN_FINAL,
                urgent: false,
                utterance_id: live.id_num,
                latency_us: finish_us,
                stability_q16: if text.is_empty() { 0 } else { u16::MAX },
                stable_bytes: text_len,
                text,
                words: Some(words),
            }),
        })
    }

    fn session_options(&self) -> Options {
        Options {
            clock: None,
            decode_rtf: 0.05,
            beam: self.beam,
            low_cpu: false,
        }
    }

    fn hangover_samples(&self) -> usize {
        (self.silence_hangover_ms as usize * TARGET_SAMPLE_RATE as usize) / 1000
    }

    fn stream_ms(&self) -> u64 {
        self.stream_samples_seen * 1000 / TARGET_SAMPLE_RATE as u64
    }

    fn reset_vad_state(&mut self) {
        self.vad_state = VadState::new();
        self.vad_buf_len = 0;
        self.vad_in_speech = false;
        self.vad_silence_samples = 0;
        self.pre_roll.clear();
        self.dead_mic.reset();
    }
}

fn vad_event(is_start: bool, prob: f32, timestamp_ms: u64, utterance_id: u64) -> EmittedEvent {
    let event = if is_start { "speech_start" } else { "speech_end" };
    EmittedEvent {
        event_type: "asr.vad",
        payload: json!({
            "event": event,
            "prob": round3(prob),
            "timestamp_ms": timestamp_ms,
        }),
        bin: Some(BinMeta {
            bin_kind: if is_start { ASR_BIN_SPEECH_START } else { ASR_BIN_SPEECH_END },
            urgent: is_start,
            utterance_id,
            latency_us: (timestamp_ms.min(u32::MAX as u64 / 1000) * 1000) as u32,
            stability_q16: stability_q16_from_prob(prob),
            stable_bytes: 0,
            text: String::new(),
            words: None,
        }),
    }
}

fn effective_bias_score(score: f32) -> f32 {
    if score > 0.0 && score.is_finite() {
        score
    } else {
        tinyasr::DEFAULT_CONTEXT_SCORE
    }
}

fn apply_bias_to_session(session: &mut Session<'_>, bias: &BiasConfig) {
    if bias.is_empty() {
        session.set_context_phrases(&[], 0.0);
    } else if !bias.terms.is_empty() {
        let refs: Vec<&str> = bias.terms.iter().map(String::as_str).collect();
        session.set_context_phrases(&refs, bias.score);
    } else {
        let sources: Vec<(&str, f32)> = [
            (bias.title.as_str(), 2.0f32),
            (bias.caption.as_str(), 1.3f32),
            (bias.description.as_str(), 1.0f32),
        ]
        .into_iter()
        .filter(|(s, _)| !s.is_empty())
        .collect();
        session.set_context(&sources, bias.score);
    }
}

fn apply_bias_to_transcription(tr: &mut Transcription<'_>, bias: &BiasConfig) {
    if bias.is_empty() {
        tr.set_context_phrases(&[], 0.0);
    } else if !bias.terms.is_empty() {
        let refs: Vec<&str> = bias.terms.iter().map(String::as_str).collect();
        tr.set_context_phrases(&refs, bias.score);
    } else {
        let sources: Vec<(&str, f32)> = [
            (bias.title.as_str(), 2.0f32),
            (bias.caption.as_str(), 1.3f32),
            (bias.description.as_str(), 1.0f32),
        ]
        .into_iter()
        .filter(|(s, _)| !s.is_empty())
        .collect();
        tr.set_context(&sources, bias.score);
    }
}

/// Compute word-aligned stable prefix length (UTF-8 bytes into `text`) from:
/// - `committed_count`: permanently frozen words from `Event::Commit`
/// - `open_count`: full-context second-pass words (`committed + open`)
/// - `prev_words`: words emitted in the previous partial
/// Returns `(stable_prefix, unstable_tail, stable_bytes, is_stable)`.
pub fn compute_stable_prefix(
    words: &[Word],
    committed_count: usize,
    open_count: usize,
    prev_words: &[String],
) -> (String, String, usize, bool) {
    let lcp = words
        .iter()
        .zip(prev_words.iter())
        .take_while(|(w, p)| w.text == p.as_str())
        .count();
    let stable_count = committed_count.max(lcp).min(open_count.max(committed_count)).min(words.len());
    let stable_prefix = format_words(&words[..stable_count]);
    let full = format_words(words);
    let stable_bytes = if full.starts_with(&stable_prefix) {
        stable_prefix.len()
    } else {
        0
    };
    let unstable_tail = full[stable_bytes..].trim_start().to_owned();
    let is_stable = !full.is_empty() && unstable_tail.is_empty() && lcp >= words.len().min(prev_words.len()) && words.len() == prev_words.len();
    (stable_prefix, unstable_tail, stable_bytes, is_stable)
}

fn emit_session_events(
    live: &mut LiveUtterance<'_>,
    events: Vec<Event>,
    min_interval_ms: u64,
    out: &mut Vec<EmittedEvent>,
) {
    let mut partial_data: Option<(Vec<Word>, usize, usize)> = None;
    for ev in events {
        match ev {
            Event::Commit(ws) => {
                live.committed.extend(ws);
            }
            Event::Replace(ws) => {
                live.committed = ws;
            }
            Event::Partial { open, tail } => {
                let committed_count = live.committed.len();
                let open_count = committed_count + open.len();
                let mut combined = live.committed.clone();
                combined.extend(open);
                combined.extend(tail);
                partial_data = Some((combined, committed_count, open_count));
            }
            Event::Eou { .. } => {}
        }
    }
    if let Some((ws, committed_count, open_count)) = partial_data {
        let text = format_words(&ws);
        if text.is_empty() {
            return;
        }
        let (stable_prefix, unstable_tail, stable_bytes, is_stable) =
            compute_stable_prefix(&ws, committed_count, open_count, &live.prev_words);
        let text_changed = text != live.last_partial_text;
        let stability_improved = stable_bytes > live.last_stable_bytes;
        if !text_changed && !stability_improved {
            return;
        }
        let now = Instant::now();
        let interval_ok = min_interval_ms == 0
            || live.last_partial_at.is_none_or(|t| now.duration_since(t).as_millis() as u64 >= min_interval_ms);
        if !interval_ok && !is_stable {
            return;
        }
        live.prev_words = ws.iter().map(|w| w.text.clone()).collect();
        live.last_partial_text = text.clone();
        live.last_stable_bytes = stable_bytes;
        live.last_partial_at = Some(now);
        live.partial_seq += 1;

        let elapsed = live.started_at.elapsed();
        let elapsed_ms = elapsed.as_secs_f64() * 1000.0;
        let latency_us = elapsed.as_micros().min(u32::MAX as u128) as u32;
        let q16 = stability_q16_from_prefix(stable_bytes, text.len(), is_stable);
        let sb_u16 = stable_bytes.min(u16::MAX as usize) as u16;
        out.push(EmittedEvent {
            event_type: "asr.partial",
            payload: json!({
                "utterance_id": live.id,
                "text": text,
                "stable_prefix": stable_prefix,
                "unstable_tail": unstable_tail,
                "stable_bytes": stable_bytes,
                "stability_q16": q16,
                "is_stable": is_stable,
                "partial_seq": live.partial_seq,
                "language": live.lang,
                "latency_ms": round2(elapsed_ms),
                "elapsed_ms": elapsed.as_millis() as u64,
            }),
            bin: Some(BinMeta {
                bin_kind: ASR_BIN_PARTIAL,
                urgent: is_stable,
                utterance_id: live.id_num,
                latency_us,
                stability_q16: q16,
                stable_bytes: sb_u16,
                text,
                words: None,
            }),
        });
    }
}

fn apply_commit_events(committed: &mut Vec<Word>, events: Vec<Event>) {
    for ev in events {
        match ev {
            Event::Commit(ws) => committed.extend(ws),
            Event::Replace(ws) => *committed = ws,
            Event::Partial { .. } | Event::Eou { .. } => {}
        }
    }
}

pub fn format_words(words: &[Word]) -> String {
    let mut out = String::new();
    for w in words {
        if !out.is_empty()
            && !w.join
            && !out.ends_with('\n')
            && !w.text.starts_with('\n')
        {
            out.push(' ');
        }
        out.push_str(&w.text);
    }
    out.trim().to_owned()
}

pub fn words_to_timestamps(words: &[Word]) -> Vec<WordTimestamp> {
    words
        .iter()
        .filter(|w| !w.text.trim().is_empty())
        .map(|w| WordTimestamp {
            word: w.text.clone(),
            start_ms: (w.start.max(0.0) * 1000.0).round() as u64,
            end_ms: (w.end.max(w.start.max(0.0)) * 1000.0).round() as u64,
            join: w.join,
        })
        .collect()
}

fn resolve_default_tzf(dir: &Path) -> Result<PathBuf, String> {
    let preferred = dir.join("en-ru-uk.tzf");
    if preferred.is_file() {
        return Ok(preferred);
    }
    let alt = dir.join("en-es-it-pt.tzf");
    if alt.is_file() {
        return Ok(alt);
    }
    let entries = std::fs::read_dir(dir)
        .map_err(|e| format!("missing model dir {}: {e}", dir.display()))?;
    let mut tzfs: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("tzf"))
        .collect();
    tzfs.sort();
    tzfs.into_iter()
        .next()
        .ok_or_else(|| format!("missing .tzf model in {}", dir.display()))
}

fn validate_language(lang: &str, available: &[String], has_lid: bool) -> Result<(), String> {
    let trimmed = lang.trim();
    if trimmed.eq_ignore_ascii_case("auto") {
        if has_lid {
            return Ok(());
        }
        return Err("language 'auto' requires tinylid.bin in model directory".to_owned());
    }
    let norm = |s: &str| s.to_ascii_lowercase().replace('_', "-");
    let target = norm(trimmed);
    if available.iter().any(|c| {
        let nc = norm(c);
        nc == target || nc.split('-').next() == Some(target.as_str())
    }) {
        return Ok(());
    }
    Err(format!(
        "language '{trimmed}' not supported by loaded model (available: {})",
        available.join(", ")
    ))
}

fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

fn round3(v: f32) -> f64 {
    ((v as f64) * 1000.0).round() / 1000.0
}

fn round4(v: f64) -> f64 {
    (v * 10_000.0).round() / 10_000.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_words_respects_join_and_newlines() {
        let words = vec![
            Word { text: "Open".into(), start: 0.0, end: 0.2, join: false },
            Word { text: "my".into(), start: 0.2, end: 0.3, join: false },
            Word { text: "file.".into(), start: 0.3, end: 0.6, join: false },
            Word { text: "\n\n".into(), start: 0.6, end: 0.6, join: true },
            Word { text: "Bold".into(), start: 0.7, end: 0.9, join: false },
            Word { text: "it".into(), start: 0.9, end: 1.0, join: false },
        ];
        assert_eq!(format_words(&words), "Open my file.\n\nBold it");
        let ts = words_to_timestamps(&words);
        assert_eq!(ts.len(), 5);
        assert_eq!(ts[0].word, "Open");
        assert_eq!(ts[0].end_ms, 200);
    }

    #[test]
    fn validate_language_checks_available_and_auto() {
        let avail = vec!["en".to_owned(), "ru".to_owned(), "uk".to_owned()];
        assert!(validate_language("en", &avail, false).is_ok());
        assert!(validate_language("EN", &avail, false).is_ok());
        assert!(validate_language("de", &avail, true).is_err());
        assert!(validate_language("auto", &avail, false).is_err());
        assert!(validate_language("auto", &avail, true).is_ok());
    }

    #[test]
    fn dead_mic_monitor_triggers_at_2s_and_resets_on_signal() {
        let mut mon = DeadMicMonitor::default();
        let quiet = vec![0.0002f32; 16_000];
        assert!(mon.observe(&quiet).is_none()); // 1.0s
        let (peak, ms) = mon.observe(&quiet).expect("should warn at 2.0s");
        assert!((peak - 0.0002).abs() < 1e-6);
        assert_eq!(ms, 2000);
        assert!(mon.observe(&quiet).is_none()); // no duplicate spam
        assert!(mon.observe(&[0.05f32; 640]).is_none()); // real speech resets
        assert!(mon.observe(&quiet).is_none()); // 1.0s after speech
        assert!(mon.observe(&quiet).is_some()); // 2.0s silent again -> triggers again
    }

    #[test]
    fn compute_stable_prefix_uses_word_lcp_and_open_boundary() {
        let w = |s: &str| Word { text: s.into(), start: 0.0, end: 0.1, join: false };
        let cur = vec![w("Open"), w("my"), w("spreadsheet"), w("and"), w("bold")];
        let prev = vec!["Open".into(), "my".into(), "spreadsheet".into(), "at".into()];
        let (stable, tail, bytes, is_stable) = compute_stable_prefix(&cur, 0, 4, &prev);
        assert_eq!(stable, "Open my spreadsheet");
        assert_eq!(tail, "and bold");
        assert_eq!(bytes, "Open my spreadsheet".len());
        assert!(!is_stable);

        let same_prev: Vec<String> = cur.iter().map(|x| x.text.clone()).collect();
        let (s2, t2, b2, ok2) = compute_stable_prefix(&cur, 0, 5, &same_prev);
        assert_eq!(s2, "Open my spreadsheet and bold");
        assert_eq!(t2, "");
        assert_eq!(b2, s2.len());
        assert!(ok2);
    }

    #[test]
    fn pre_roll_ring_wraps_and_preserves_order() {
        let mut ring = PreRollRing::default();
        let chunk_a = vec![1.0f32; PRE_ROLL_SAMPLES - 2];
        let chunk_b = vec![2.0f32, 3.0, 4.0, 5.0];
        ring.push_slice(&chunk_a);
        ring.push_slice(&chunk_b);
        let mut out = Vec::new();
        ring.drain_into(&mut out);
        assert_eq!(out.len(), PRE_ROLL_SAMPLES);
        assert_eq!(out[0], 1.0);
        assert_eq!(&out[PRE_ROLL_SAMPLES - 4..], &[2.0, 3.0, 4.0, 5.0]);
        ring.drain_into(&mut out);
        assert!(out.is_empty());
    }
}
