//! IPC clients for standalone TinyASR (GPL-3.0) and NeuTTS (NeuTTS Open License v1.1) subprocesses.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread;

use crate::json::{self, Json};
use crate::protocol::{decode_envelope, encode_envelope};

pub const DEFAULT_BIAS_TERMS: &[&str] = &[
    "export",
    "PDF",
    "spreadsheet",
    "header row",
    "bold",
    "annotations",
    "Guide",
    "Act",
    "Safari",
    "Finder",
];

pub struct SubprocessIpcClient {
    name: &'static str,
    event_prefix: &'static str,
    socket_path: PathBuf,
    writer: Mutex<Option<UnixStream>>,
    seq: Mutex<i64>,
    session_id: Mutex<String>,
}

impl SubprocessIpcClient {
    pub fn new(name: &'static str, event_prefix: &'static str, socket_path: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            name,
            event_prefix,
            socket_path,
            writer: Mutex::new(None),
            seq: Mutex::new(0),
            session_id: Mutex::new(String::new()),
        })
    }

    pub fn connect_and_listen(
        self: &Arc<Self>,
        on_event: impl Fn(&str, Json) + Send + Sync + 'static,
    ) -> Result<(), String> {
        if !self.socket_path.exists() {
            return Err(format!("{} socket not found at {}", self.name, self.socket_path.display()));
        }
        let stream = UnixStream::connect(&self.socket_path)
            .map_err(|e| format!("cannot connect to {} at {}: {e}", self.name, self.socket_path.display()))?;
        let reader_stream = stream.try_clone().map_err(|e| format!("clone stream: {e}"))?;
        *self.writer.lock().unwrap() = Some(stream);

        let me = Arc::clone(self);
        let prefix = self.event_prefix;
        thread::Builder::new()
            .name(format!("noca-{}-rx", self.name))
            .spawn(move || {
                let mut reader = BufReader::new(reader_stream);
                let mut line = String::new();
                loop {
                    line.clear();
                    match reader.read_line(&mut line) {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {
                            let trimmed = line.trim();
                            if trimmed.is_empty() {
                                continue;
                            }
                            if let Ok((ev_type, payload)) = decode_envelope(trimmed) {
                                if ev_type.ends_with(".ready") {
                                    if let Ok(raw) = json::parse(trimmed) {
                                        if let Some(sid) = raw.get_str("session_id") {
                                            *me.session_id.lock().unwrap() = sid.to_string();
                                        }
                                    }
                                }
                                if ev_type.starts_with(prefix) {
                                    on_event(&ev_type, payload);
                                }
                            }
                        }
                    }
                }
                *me.writer.lock().unwrap() = None;
                let err_ev = format!("{prefix}error");
                on_event(
                    &err_ev,
                    json::obj(vec![
                        ("code", Json::Str("daemon_exited".into())),
                        ("message", Json::Str(format!("{} disconnected", me.name))),
                    ]),
                );
            })
            .map_err(|e| format!("spawn {} rx: {e}", self.name))?;
        Ok(())
    }

    pub fn send(&self, cmd: &str, payload: Json) -> bool {
        let mut guard = self.writer.lock().unwrap();
        let Some(ref mut stream) = *guard else {
            return false;
        };
        let mut seq = self.seq.lock().unwrap();
        *seq += 1;
        let sid = self.session_id.lock().unwrap().clone();
        let Ok(line) = encode_envelope(cmd, payload, *seq, &sid) else {
            return false;
        };
        if stream.write_all(line.as_bytes()).is_err() || stream.write_all(b"\n").is_err() {
            *guard = None;
            return false;
        }
        let _ = stream.flush();
        true
    }

    pub fn is_connected(&self) -> bool {
        self.writer.lock().unwrap().is_some()
    }

    pub fn quit(&self) {
        let _ = self.send("quit", json::obj(vec![]));
        *self.writer.lock().unwrap() = None;
    }
}
