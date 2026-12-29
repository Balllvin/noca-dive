//! HTTP/1.1 SSE client (non-chunked Content-Length) + optional NDB2 unix-sock client for gemma4-mac-infer.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::json::{self, Json};
use crate::noca_adapter::{detect_repetition_loop, parse_gemma4_output, ParsedModelOutput};
use crate::protocol::{as_bytes, read_struct, NdFrameHeader, NdFrameMeta, FLAG_RAW_BINARY, KIND_FRAME_READY, KIND_JSON_EVENT, NDB2_MAGIC};

#[derive(Clone, Debug)]
pub struct Gemma4Config {
    pub host: String,
    pub port: u16,
    pub unix_sock: Option<String>,
    pub model_name: String,
    pub spec_mode: String,
    pub prefix_key: String,
    pub timeout_s: u64,
}

impl Default for Gemma4Config {
    fn default() -> Self {
        Self {
            host: "127.0.0.1".into(),
            port: 18210,
            unix_sock: None,
            model_name: "NOCA-1.2-E2B".into(),
            spec_mode: "assistant".into(),
            prefix_key: "noca-dive-v2".into(),
            timeout_s: 120,
        }
    }
}

#[derive(Debug)]
pub struct ChatResult {
    pub output: ParsedModelOutput,
    #[allow(dead_code)]
    pub raw_text: String,
    pub finish_reason: String,
    pub loop_aborted: bool,
    pub loop_kind: &'static str,
    pub latency_ms: f64,
}

pub struct Gemma4Client {
    pub cfg: Gemma4Config,
}

impl Gemma4Client {
    pub fn new(cfg: Gemma4Config) -> Self {
        Self { cfg }
    }

    pub fn is_ready(&self) -> bool {
        let addr = format!("{}:{}", self.cfg.host, self.cfg.port);
        let Ok(sock_addr) = addr.parse() else { return false };
        let Ok(mut stream) = TcpStream::connect_timeout(&sock_addr, Duration::from_millis(800)) else {
            return false;
        };
        let _ = stream.set_read_timeout(Some(Duration::from_millis(800)));
        let req = format!(
            "GET /health HTTP/1.1\r\nHost: {}\r\nAccept: application/json\r\nConnection: close\r\n\r\n",
            self.cfg.host
        );
        if stream.write_all(req.as_bytes()).is_err() {
            return false;
        }
        let mut resp = String::new();
        if stream.read_to_string(&mut resp).is_err() {
            return false;
        }
        resp.starts_with("HTTP/1.1 200") || resp.starts_with("HTTP/1.0 200")
    }

    /// Fire a speculative prefix/vision warm-up request (low priority, no tool execution).
    pub fn warm_prefix_and_frame(&self, meta: &NdFrameMeta, pixels: &[u8]) -> bool {
        let Some(ref sock_path) = self.cfg.unix_sock else {
            return false;
        };
        let Ok(mut sock) = UnixStream::connect(sock_path) else {
            return false;
        };
        let _ = sock.set_write_timeout(Some(Duration::from_millis(200)));
        let hdr = NdFrameHeader {
            magic: NDB2_MAGIC,
            kind: KIND_FRAME_READY,
            flags: FLAG_RAW_BINARY,
            payload_len: (std::mem::size_of::<NdFrameMeta>() + pixels.len()) as u32,
            seq: meta.frame_seq as u32,
        };
        sock.write_all(as_bytes(&hdr)).is_ok()
            && sock.write_all(as_bytes(meta)).is_ok()
            && sock.write_all(pixels).is_ok()
    }

    /// Stream chat completion over gemma4-mac-infer's NDB2 unix socket (zero HTTP, zero base64 via raw://latest).
    pub fn chat_unix_ndb2(
        &self,
        messages: &[Json],
        tools: Option<&Json>,
        cancel: &Arc<AtomicBool>,
    ) -> Result<ChatResult, String> {
        let sock_path = self
            .cfg
            .unix_sock
            .as_ref()
            .ok_or_else(|| "engine unix socket not configured".to_string())?;
        let t0 = Instant::now();
        let mut pairs = vec![
            ("model", Json::Str(self.cfg.model_name.clone())),
            ("messages", Json::Arr(messages.to_vec())),
            ("stream", Json::Bool(true)),
            ("temperature", Json::Num(0.0)),
            ("enable_thinking", Json::Bool(true)),
            ("think_budget", Json::Num(-1.0)),
            ("repeat_penalty", Json::Num(1.0)),
        ];
        if let Some(t) = tools {
            pairs.push(("tools", t.clone()));
        }
        let body = json::obj(pairs).to_json_string();
        let mut sock = UnixStream::connect(sock_path)
            .map_err(|e| format!("gemma4 unix connect failed: {e}"))?;
        let _ = sock.set_read_timeout(Some(Duration::from_secs(self.cfg.timeout_s)));
        let _ = sock.set_write_timeout(Some(Duration::from_secs(10)));
        let hdr = NdFrameHeader {
            magic: NDB2_MAGIC,
            kind: KIND_JSON_EVENT,
            flags: 0,
            payload_len: body.len() as u32,
            seq: 1,
        };
        sock.write_all(as_bytes(&hdr))
            .and_then(|_| sock.write_all(body.as_bytes()))
            .map_err(|e| format!("gemma4 unix write failed: {e}"))?;

        let mut raw = String::with_capacity(1024);
        let mut finish_reason = String::from("stop");
        let mut loop_aborted = false;
        let mut loop_kind = "";
        let mut hbuf = [0u8; 16];
        loop {
            if cancel.load(Ordering::Acquire) {
                finish_reason = "cancelled".into();
                break;
            }
            if sock.read_exact(&mut hbuf).is_err() {
                break;
            }
            let Some(rh) = read_struct::<NdFrameHeader>(&hbuf) else { break };
            if rh.magic != NDB2_MAGIC || rh.payload_len > 4 * 1024 * 1024 {
                break;
            }
            let mut pbuf = vec![0u8; rh.payload_len as usize];
            if !pbuf.is_empty() && sock.read_exact(&mut pbuf).is_err() {
                break;
            }
            let Ok(text) = std::str::from_utf8(&pbuf) else { continue };
            let trimmed = text.trim();
            if trimmed == "[DONE]" {
                break;
            }
            let Ok(ev) = json::parse(trimmed) else { continue };
            if let Some(choices) = ev.get("choices").and_then(|c| c.as_arr()) {
                if let Some(ch0) = choices.first() {
                    if let Some(piece) = ch0.get("delta").and_then(|d| d.get_str("content")) {
                        if !piece.is_empty() {
                            raw.push_str(piece);
                            if raw.len() >= 160 {
                                if let Some(kind) = detect_repetition_loop(&raw) {
                                    loop_aborted = true;
                                    loop_kind = kind;
                                    finish_reason = "loop_detected".into();
                                    break;
                                }
                            }
                        }
                    }
                    if let Some(fr) = ch0.get_str("finish_reason") {
                        finish_reason = fr.to_string();
                        if !finish_reason.is_empty() && finish_reason != "null" {
                            break;
                        }
                    }
                }
            }
        }
        Ok(ChatResult {
            output: parse_gemma4_output(&raw),
            raw_text: raw,
            finish_reason,
            loop_aborted,
            loop_kind,
            latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
        })
    }

    /// Stream chat completion over HTTP/1.1 (non-chunked Content-Length, physics-only unlimited output).
    pub fn chat_sse(
        &self,
        messages: &[Json],
        tools: Option<&Json>,
        vision_tier: u32,
        priority: u8,
        cancel: &Arc<AtomicBool>,
    ) -> Result<ChatResult, String> {
        let t0 = Instant::now();
        let mut pairs = vec![
            ("model", Json::Str(self.cfg.model_name.clone())),
            ("messages", Json::Arr(messages.to_vec())),
            ("stream", Json::Bool(true)),
            ("temperature", Json::Num(0.0)),
            ("enable_thinking", Json::Bool(true)),
            ("think_budget", Json::Num(-1.0)),
            ("repeat_penalty", Json::Num(1.0)),
        ];
        if let Some(t) = tools {
            pairs.push(("tools", t.clone()));
        }
        // Intentionally omit max_tokens: physics-only unlimited output.
        let body = json::obj(pairs).to_json_string();
        let addr = format!("{}:{}", self.cfg.host, self.cfg.port);
        let sock_addr = addr.parse().map_err(|e| format!("bad engine addr {addr}: {e}"))?;
        let mut stream = TcpStream::connect_timeout(&sock_addr, Duration::from_secs(3))
            .map_err(|e| format!("gemma4 connect failed: {e}"))?;
        let _ = stream.set_read_timeout(Some(Duration::from_secs(self.cfg.timeout_s)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

        let tier = if vision_tier >= 1120 { "1120" } else { "560" };
        let req_hdr = format!(
            "POST /v1/chat/completions HTTP/1.1\r\n\
             Host: {}\r\n\
             Content-Type: application/json\r\n\
             Content-Length: {}\r\n\
             Accept: text/event-stream\r\n\
             X-Sun-Priority: {}\r\n\
             X-Sun-Prefix-Key: {}\r\n\
             X-Vision-Tier: {}\r\n\
             Connection: close\r\n\r\n",
            self.cfg.host,
            body.len(),
            priority.min(3),
            self.cfg.prefix_key,
            tier,
        );
        stream
            .write_all(req_hdr.as_bytes())
            .and_then(|_| stream.write_all(body.as_bytes()))
            .map_err(|e| format!("gemma4 write failed: {e}"))?;

        let mut reader = BufReader::with_capacity(16 * 1024, stream);
        let mut status_line = String::new();
        reader
            .read_line(&mut status_line)
            .map_err(|e| format!("gemma4 read status: {e}"))?;
        if !status_line.contains(" 200 ") && !status_line.contains(" 200\r") {
            return Err(format!("gemma4 HTTP error: {}", status_line.trim()));
        }
        // Drain headers.
        loop {
            let mut h = String::new();
            let n = reader.read_line(&mut h).map_err(|e| format!("gemma4 read header: {e}"))?;
            if n == 0 || h == "\r\n" || h == "\n" {
                break;
            }
        }

        let mut raw = String::with_capacity(1024);
        let mut finish_reason = String::from("stop");
        let mut loop_aborted = false;
        let mut loop_kind = "";
        let mut line = String::new();
        loop {
            if cancel.load(Ordering::Acquire) {
                finish_reason = "cancelled".into();
                break;
            }
            line.clear();
            let n = reader.read_line(&mut line).map_err(|e| format!("gemma4 sse read: {e}"))?;
            if n == 0 {
                break;
            }
            let trimmed = line.trim();
            let Some(data) = trimmed.strip_prefix("data:") else { continue };
            let data = data.trim();
            if data == "[DONE]" {
                break;
            }
            let Ok(ev) = json::parse(data) else { continue };
            if let Some(choices) = ev.get("choices").and_then(|c| c.as_arr()) {
                if let Some(ch0) = choices.first() {
                    if let Some(piece) = ch0.get("delta").and_then(|d| d.get_str("content")) {
                        if !piece.is_empty() {
                            raw.push_str(piece);
                            if raw.len() >= 160 {
                                if let Some(kind) = detect_repetition_loop(&raw) {
                                    loop_aborted = true;
                                    loop_kind = kind;
                                    finish_reason = "loop_detected".into();
                                    break;
                                }
                            }
                        }
                    }
                    if let Some(fr) = ch0.get_str("finish_reason") {
                        finish_reason = fr.to_string();
                    }
                }
            }
        }

        Ok(ChatResult {
            output: parse_gemma4_output(&raw),
            raw_text: raw,
            finish_reason,
            loop_aborted,
            loop_kind,
            latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
        })
    }

    /// Optional fast JSON event send over engine `--unix-sock` (used when @engine-perf enables NDB2).
    #[allow(dead_code)]
    pub fn try_unix_json_ping(&self) -> Option<String> {
        let sock_path = self.cfg.unix_sock.as_ref()?;
        let mut sock = UnixStream::connect(sock_path).ok()?;
        let _ = sock.set_read_timeout(Some(Duration::from_millis(500)));
        let payload = br#"{"op":"ping"}"#;
        let hdr = NdFrameHeader {
            magic: NDB2_MAGIC,
            kind: KIND_JSON_EVENT,
            flags: 0,
            payload_len: payload.len() as u32,
            seq: 1,
        };
        sock.write_all(as_bytes(&hdr)).ok()?;
        sock.write_all(payload).ok()?;
        let mut rbuf = [0u8; 16];
        sock.read_exact(&mut rbuf).ok()?;
        let rh: NdFrameHeader = read_struct(&rbuf)?;
        if rh.magic != NDB2_MAGIC || rh.payload_len > 64 * 1024 {
            return None;
        }
        let mut body = vec![0u8; rh.payload_len as usize];
        sock.read_exact(&mut body).ok()?;
        String::from_utf8(body).ok()
    }
}
