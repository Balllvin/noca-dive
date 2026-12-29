use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};

pub const PROTOCOL_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VoiceMode {
    Ptt,
    Vad,
}

impl VoiceMode {
    pub fn as_str(self) -> &'static str {
        match self {
            VoiceMode::Ptt => "ptt",
            VoiceMode::Vad => "vad",
        }
    }

    pub fn parse(s: &str) -> Result<Self, String> {
        match s.trim().to_ascii_lowercase().as_str() {
            "ptt" | "push_to_talk" => Ok(VoiceMode::Ptt),
            "vad" | "continuous" => Ok(VoiceMode::Vad),
            other => Err(format!("invalid mode '{other}': expected 'ptt' or 'vad'")),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Envelope {
    pub v: u32,
    #[serde(rename = "type")]
    pub event_type: String,
    pub seq: u64,
    pub session_id: String,
    pub ts_ms: u64,
    pub payload: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WordTimestamp {
    pub word: String,
    pub start_ms: u64,
    pub end_ms: u64,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub join: bool,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct BiasConfig {
    pub terms: Vec<String>,
    pub title: String,
    pub description: String,
    pub caption: String,
    pub score: f32,
}

impl BiasConfig {
    pub fn is_empty(&self) -> bool {
        self.terms.is_empty()
            && self.title.is_empty()
            && self.description.is_empty()
            && self.caption.is_empty()
    }
}

#[derive(Debug, Clone)]
pub enum ControlCommand {
    StartPtt,
    StopPtt,
    SetMode {
        mode: Option<VoiceMode>,
        vad_threshold: Option<f32>,
        vad_off_threshold: Option<f32>,
        silence_hangover_ms: Option<u64>,
        language: Option<String>,
    },
    SetBias(BiasConfig),
    Mute,
    Unmute,
    Ping,
    Quit,
}

pub struct Sequencer {
    next: AtomicU64,
    session_id: String,
}

impl Sequencer {
    pub fn new(session_id: String) -> Self {
        Self {
            next: AtomicU64::new(1),
            session_id,
        }
    }

    pub fn envelope(&self, event_type: &str, payload: Value) -> Envelope {
        Envelope {
            v: PROTOCOL_VERSION,
            event_type: event_type.to_owned(),
            seq: self.next.fetch_add(1, Ordering::Relaxed),
            session_id: self.session_id.clone(),
            ts_ms: crate::sys::now_epoch_ms(),
            payload,
        }
    }

    pub fn line(&self, event_type: &str, payload: Value) -> String {
        serde_json::to_string(&self.envelope(event_type, payload))
            .expect("Envelope serialization cannot fail")
    }
}

pub fn parse_command_line(line: &str) -> Result<ControlCommand, String> {
    let val: Value = serde_json::from_str(line).map_err(|e| format!("invalid JSON: {e}"))?;
    let obj = val
        .as_object()
        .ok_or_else(|| "command must be a JSON object".to_owned())?;
    if let Some(v) = obj.get("v") {
        if v.as_u64() != Some(PROTOCOL_VERSION as u64) {
            return Err(format!("unsupported protocol version {v}: expected {PROTOCOL_VERSION}"));
        }
    }
    let cmd_type = obj
        .get("type")
        .and_then(Value::as_str)
        .ok_or_else(|| "missing string field 'type'".to_owned())?;
    let payload = obj
        .get("payload")
        .and_then(Value::as_object);
    if obj.contains_key("payload") && payload.is_none() {
        return Err("field 'payload' must be a JSON object".to_owned());
    }

    match cmd_type {
        "start_ptt" => Ok(ControlCommand::StartPtt),
        "stop_ptt" => Ok(ControlCommand::StopPtt),
        "mute" => Ok(ControlCommand::Mute),
        "unmute" => Ok(ControlCommand::Unmute),
        "ping" => Ok(ControlCommand::Ping),
        "quit" => Ok(ControlCommand::Quit),
        "set_mode" => {
            let p = payload.ok_or_else(|| "set_mode requires object 'payload'".to_owned())?;
            let mode = match p.get("mode") {
                Some(Value::String(s)) => Some(VoiceMode::parse(s)?),
                Some(_) => return Err("set_mode payload.mode must be a string".to_owned()),
                None => None,
            };
            let vad_threshold = match p.get("vad_threshold") {
                Some(v) => {
                    let f = v
                        .as_f64()
                        .ok_or_else(|| "payload.vad_threshold must be a number".to_owned())?
                        as f32;
                    if !f.is_finite() || f <= 0.0 || f >= 1.0 {
                        return Err("payload.vad_threshold must be in (0.0, 1.0)".to_owned());
                    }
                    Some(f)
                }
                None => None,
            };
            let vad_off_threshold = match p.get("vad_off_threshold") {
                Some(v) => {
                    let f = v
                        .as_f64()
                        .ok_or_else(|| "payload.vad_off_threshold must be a number".to_owned())?
                        as f32;
                    if !f.is_finite() || f <= 0.0 || f >= 1.0 {
                        return Err("payload.vad_off_threshold must be in (0.0, 1.0)".to_owned());
                    }
                    Some(f)
                }
                None => None,
            };
            if let (Some(on), Some(off)) = (vad_threshold, vad_off_threshold) {
                if off >= on {
                    return Err("payload.vad_off_threshold must be < payload.vad_threshold".to_owned());
                }
            }
            let silence_hangover_ms = match p.get("silence_hangover_ms") {
                Some(v) => {
                    let ms = v
                        .as_u64()
                        .ok_or_else(|| "payload.silence_hangover_ms must be an integer".to_owned())?;
                    if !(100..=10_000).contains(&ms) {
                        return Err("payload.silence_hangover_ms must be in 100..=10000".to_owned());
                    }
                    Some(ms)
                }
                None => None,
            };
            let language = match p.get("language") {
                Some(Value::String(s)) => {
                    let t = s.trim();
                    if t.is_empty() {
                        return Err("payload.language cannot be empty".to_owned());
                    }
                    Some(t.to_owned())
                }
                Some(_) => return Err("payload.language must be a string".to_owned()),
                None => None,
            };
            if mode.is_none()
                && vad_threshold.is_none()
                && vad_off_threshold.is_none()
                && silence_hangover_ms.is_none()
                && language.is_none()
            {
                return Err(
                    "set_mode payload must specify at least one of mode, vad_threshold, vad_off_threshold, silence_hangover_ms, language"
                        .to_owned(),
                );
            }
            Ok(ControlCommand::SetMode {
                mode,
                vad_threshold,
                vad_off_threshold,
                silence_hangover_ms,
                language,
            })
        }
        "set_bias" => {
            let p = payload.ok_or_else(|| "set_bias requires object 'payload'".to_owned())?;
            let mut cfg = BiasConfig::default();
            if let Some(v) = p.get("terms") {
                let arr = v
                    .as_array()
                    .ok_or_else(|| "set_bias payload.terms must be an array of strings".to_owned())?;
                for item in arr {
                    let s = item
                        .as_str()
                        .ok_or_else(|| "set_bias payload.terms entries must be strings".to_owned())?;
                    let t = s.trim();
                    if !t.is_empty() {
                        cfg.terms.push(t.to_owned());
                    }
                }
            }
            for (field, target) in [
                ("title", &mut cfg.title),
                ("description", &mut cfg.description),
                ("caption", &mut cfg.caption),
            ] {
                if let Some(v) = p.get(field) {
                    let s = v
                        .as_str()
                        .ok_or_else(|| format!("set_bias payload.{field} must be a string"))?;
                    *target = s.trim().to_owned();
                }
            }
            if let Some(v) = p.get("score") {
                let f = v
                    .as_f64()
                    .ok_or_else(|| "set_bias payload.score must be a number".to_owned())?
                    as f32;
                if !f.is_finite() || f < 0.0 || f > 10.0 {
                    return Err("set_bias payload.score must be finite and in 0.0..=10.0".to_owned());
                }
                cfg.score = f;
            }
            Ok(ControlCommand::SetBias(cfg))
        }
        other => Err(format!("unknown command type '{other}'")),
    }
}

pub fn error_payload(code: &str, message: impl Into<String>) -> Value {
    json!({
        "code": code,
        "message": message.into(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_all_control_commands() {
        assert!(matches!(
            parse_command_line(r#"{"v":1,"type":"start_ptt","seq":1,"session_id":"s","ts_ms":0,"payload":{}}"#),
            Ok(ControlCommand::StartPtt)
        ));
        assert!(matches!(
            parse_command_line(r#"{"v":1,"type":"stop_ptt","payload":{}}"#),
            Ok(ControlCommand::StopPtt)
        ));
        assert!(matches!(
            parse_command_line(r#"{"v":1,"type":"mute","payload":{}}"#),
            Ok(ControlCommand::Mute)
        ));
        assert!(matches!(
            parse_command_line(r#"{"v":1,"type":"unmute","payload":{}}"#),
            Ok(ControlCommand::Unmute)
        ));
        assert!(matches!(
            parse_command_line(r#"{"v":1,"type":"ping","payload":{}}"#),
            Ok(ControlCommand::Ping)
        ));
        assert!(matches!(
            parse_command_line(r#"{"v":1,"type":"quit","payload":{}}"#),
            Ok(ControlCommand::Quit)
        ));
        match parse_command_line(
            r#"{"v":1,"type":"set_mode","payload":{"mode":"vad","vad_threshold":0.6,"vad_off_threshold":0.35,"silence_hangover_ms":800,"language":"en"}}"#,
        ) {
            Ok(ControlCommand::SetMode {
                mode: Some(VoiceMode::Vad),
                vad_threshold: Some(t),
                vad_off_threshold: Some(off),
                silence_hangover_ms: Some(800),
                language: Some(lang),
            }) => {
                assert!((t - 0.6).abs() < 1e-6);
                assert!((off - 0.35).abs() < 1e-6);
                assert_eq!(lang, "en");
            }
            other => panic!("unexpected result: {other:?}"),
        }
    }

    #[test]
    fn rejects_invalid_commands_and_bounds() {
        assert!(parse_command_line(r#"{"v":2,"type":"ping","payload":{}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"bogus","payload":{}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_mode","payload":{}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_mode","payload":{"mode":"whisper"}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_mode","payload":{"vad_threshold":1.0}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_mode","payload":{"vad_threshold":0.4,"vad_off_threshold":0.5}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_mode","payload":{"silence_hangover_ms":10}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"ping","payload":null}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_bias","payload":{"terms":[123]}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_bias","payload":{"score":-0.1}}"#).is_err());
        assert!(parse_command_line(r#"{"v":1,"type":"set_bias","payload":{"score":99.0}}"#).is_err());
    }

    #[test]
    fn parses_set_bias_terms_context_and_clear() {
        match parse_command_line(
            r#"{"v":1,"type":"set_bias","payload":{"terms":["spreadsheet","header row"," "],"title":"Quarterly Report","score":1.5}}"#,
        ) {
            Ok(ControlCommand::SetBias(cfg)) => {
                assert_eq!(cfg.terms, vec!["spreadsheet", "header row"]);
                assert_eq!(cfg.title, "Quarterly Report");
                assert!((cfg.score - 1.5).abs() < 1e-6);
                assert!(!cfg.is_empty());
            }
            other => panic!("unexpected result: {other:?}"),
        }
        match parse_command_line(r#"{"v":1,"type":"set_bias","payload":{}}"#) {
            Ok(ControlCommand::SetBias(cfg)) => assert!(cfg.is_empty()),
            other => panic!("unexpected result: {other:?}"),
        }
    }

    #[test]
    fn sequencer_increments_monotonically() {
        let seq = Sequencer::new("asr_test".to_owned());
        let a = seq.envelope("asr.ready", json!({"ok": true}));
        let b = seq.envelope("asr.pong", json!({"ok": true}));
        assert_eq!(a.v, 1);
        assert_eq!(a.seq, 1);
        assert_eq!(b.seq, 2);
        assert_eq!(a.session_id, "asr_test");
    }
}
