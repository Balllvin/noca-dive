use crate::audio::{MicCapture, PcmFormat, decode_pcm_bytes, read_stdin_chunk};
use crate::binproto::{
    self, FastCmd, FrameHeader, KIND_ASR_PCM_CHUNK, KIND_FAST_CMD, KIND_JSON_EVENT,
    PCM_FMT_F32LE, PCM_FMT_S16LE, PcmHeader,
};
use crate::engine::{AsrPipeline, EmittedEvent, EngineConfig, LoadedModels};
use crate::protocol::{ControlCommand, Sequencer, error_payload, parse_command_line};
use crate::shm_ring::ShmPcmConsumer;
use serde_json::json;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

enum DaemonMsg {
    Audio(Vec<f32>),
    AudioEof,
    AudioError(String),
    Command { client_id: u64, cmd: ControlCommand },
    CommandError { client_id: u64, msg: String },
    ClientConnected { client_id: u64, stream: UnixStream, binary: bool },
    ClientDisconnected { client_id: u64 },
}

struct Client {
    id: u64,
    binary: bool,
    writer: UnixStream,
}

pub fn default_socket_path() -> PathBuf {
    if let Ok(p) = std::env::var("NOCA_DIVE_ASR_SOCKET") {
        if !p.trim().is_empty() {
            return PathBuf::from(p);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_owned());
    PathBuf::from(home).join(".local/state/noca-dive/run/tinyasr.sock")
}

pub fn run_daemon(
    loaded: &LoadedModels,
    cfg: &EngineConfig,
    ndjson_socket: Option<&Path>,
    binary_socket: Option<&Path>,
    shm_ring_name: Option<&str>,
    use_stdin_pcm: bool,
    pcm_format: PcmFormat,
    no_mic: bool,
) -> Result<(), String> {
    let ndjson_listener = match ndjson_socket {
        Some(p) => {
            let l = bind_private_socket(p)?;
            l.set_nonblocking(true)
                .map_err(|e| format!("failed to set NDJSON socket nonblocking: {e}"))?;
            Some(l)
        }
        None => None,
    };
    let bin_listener = match binary_socket {
        Some(p) => {
            let l = bind_private_socket(p)?;
            l.set_nonblocking(true)
                .map_err(|e| format!("failed to set binary socket nonblocking: {e}"))?;
            Some(l)
        }
        None => None,
    };

    let shm_fmt = match pcm_format {
        PcmFormat::F32le => PCM_FMT_F32LE,
        PcmFormat::S16le => PCM_FMT_S16LE,
    };
    let mut shm_consumer = match shm_ring_name {
        Some(name) => Some(ShmPcmConsumer::open_or_create(name, tinyasr::SAMPLE_RATE, shm_fmt)?),
        None => None,
    };

    let started_at = Instant::now();
    let session_id = format!("asr_{}", crate::sys::now_epoch_ms());
    let seq = Arc::new(Sequencer::new(session_id));
    let bin_seq = AtomicU32::new(1);
    let mut bin_buf = Vec::with_capacity(4096);
    let mut shm_samples = Vec::with_capacity(4096);

    let (tx, rx) = mpsc::channel::<DaemonMsg>();
    let (audio_tx, audio_rx) = mpsc::sync_channel::<Vec<f32>>(128);

    let tx_audio = tx.clone();
    thread::spawn(move || {
        while let Ok(samples) = audio_rx.recv() {
            if tx_audio.send(DaemonMsg::Audio(samples)).is_err() {
                break;
            }
        }
    });

    let mut mic: Option<MicCapture> = None;
    let mut mic_error: Option<String> = None;
    let mut mic_device = if shm_consumer.is_some() {
        format!("shm:{}", shm_ring_name.unwrap_or(""))
    } else if use_stdin_pcm {
        "stdin".to_owned()
    } else if no_mic {
        "disabled".to_owned()
    } else {
        String::new()
    };
    let mut mic_sample_rate: Option<u32> = None;
    let mut mic_channels: Option<u16> = None;

    if use_stdin_pcm {
        let tx_stdin = tx.clone();
        thread::spawn(move || {
            let stdin = io::stdin();
            let mut handle = stdin.lock();
            let mut buf = vec![0u8; 4096];
            let mut carry = Vec::new();
            loop {
                match read_stdin_chunk(&mut handle, &mut buf, &mut carry, pcm_format) {
                    Ok(Some(samples)) => {
                        if !samples.is_empty() && tx_stdin.send(DaemonMsg::Audio(samples)).is_err() {
                            break;
                        }
                    }
                    Ok(None) => {
                        let _ = tx_stdin.send(DaemonMsg::AudioEof);
                        break;
                    }
                    Err(e) => {
                        let _ = tx_stdin.send(DaemonMsg::AudioError(format!("stdin pcm read error: {e}")));
                        break;
                    }
                }
            }
        });
    } else if !no_mic && shm_consumer.is_none() {
        match MicCapture::open(audio_tx) {
            Ok(cap) => {
                mic_device = cap.device_name.clone();
                mic_sample_rate = Some(cap.input_sample_rate);
                mic_channels = Some(cap.input_channels);
                mic = Some(cap);
            }
            Err(e) => {
                mic_error = Some(e);
            }
        }
    }

    let mut pipeline = AsrPipeline::new(loaded, cfg);
    let mic_ready = use_stdin_pcm || shm_consumer.is_some() || mic.is_some() || binary_socket.is_some();
    if let Some(m) = mic.as_mut() {
        if let Err(e) = m.set_active(pipeline.needs_audio_capture()) {
            mic_error = Some(e);
        }
    }

    let ready_sock_label = ndjson_socket.or(binary_socket).map(|p| p.display().to_string());
    let mut ready_payload = pipeline.ready_payload(mic_ready, &mic_device, ready_sock_label.as_deref());
    if let Some(p) = binary_socket {
        ready_payload["binary_socket"] = json!(p.display().to_string());
    }
    if let Some(name) = shm_ring_name {
        ready_payload["shm_ring"] = json!(name);
    }
    if let Some(sr) = mic_sample_rate {
        ready_payload["mic_input_sample_rate"] = json!(sr);
    }
    if let Some(ch) = mic_channels {
        ready_payload["mic_input_channels"] = json!(ch);
    }
    let ready_line = seq.line("asr.ready", ready_payload.clone());
    println!("{ready_line}");
    let _ = io::stdout().flush();
    if let Some(ref err) = mic_error {
        let line = seq.line("asr.error", error_payload("mic_error", err.clone()));
        println!("{line}");
        let _ = io::stdout().flush();
    }

    let clients: Arc<Mutex<Vec<Client>>> = Arc::new(Mutex::new(Vec::new()));
    let next_client_id = Arc::new(AtomicU64::new(1));
    let stop_accept = Arc::new(AtomicBool::new(false));
    let mut accept_handles = Vec::new();

    if let Some(listener) = ndjson_listener {
        accept_handles.push(spawn_ndjson_accept(
            listener,
            tx.clone(),
            Arc::clone(&next_client_id),
            Arc::clone(&stop_accept),
        ));
    }
    if let Some(listener) = bin_listener {
        accept_handles.push(spawn_binary_accept(
            listener,
            tx.clone(),
            Arc::clone(&next_client_id),
            Arc::clone(&stop_accept),
        ));
    }

    let poll_timeout = if shm_consumer.is_some() {
        Duration::from_micros(250)
    } else {
        Duration::from_millis(50)
    };
    let mut quitting = false;
    while !quitting && !crate::sys::shutdown_requested() {
        if let Some(shm) = shm_consumer.as_mut() {
            while shm.drain_into(&mut shm_samples) > 0 {
                let evs = pipeline.push_audio(&shm_samples);
                broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
            }
        }
        match rx.recv_timeout(poll_timeout) {
            Ok(DaemonMsg::ClientConnected { client_id, mut stream, binary }) => {
                let mut p = ready_payload.clone();
                p["rss_mb"] = json!((crate::sys::current_rss_mb() * 100.0).round() / 100.0);
                p["mode"] = json!(pipeline.mode.as_str());
                p["muted"] = json!(pipeline.muted);
                p["ptt_active"] = json!(pipeline.ptt_active);
                let line = seq.line("asr.ready", p);
                let ok = if binary {
                    binproto::encode_json_frame(&mut bin_buf, bin_seq.fetch_add(1, Ordering::Relaxed), line.as_bytes());
                    binproto::write_all_frame(&mut stream, &bin_buf).is_ok()
                } else {
                    writeln!(stream, "{line}").is_ok() && stream.flush().is_ok()
                };
                if ok {
                    if let Some(ref err) = mic_error {
                        let eline = seq.line("asr.error", error_payload("mic_error", err.clone()));
                        if binary {
                            binproto::encode_json_frame(&mut bin_buf, bin_seq.fetch_add(1, Ordering::Relaxed), eline.as_bytes());
                            let _ = binproto::write_all_frame(&mut stream, &bin_buf);
                        } else {
                            let _ = writeln!(stream, "{eline}");
                            let _ = stream.flush();
                        }
                    }
                    clients.lock().unwrap().push(Client { id: client_id, binary, writer: stream });
                }
            }
            Ok(DaemonMsg::ClientDisconnected { client_id }) => {
                clients.lock().unwrap().retain(|c| c.id != client_id);
            }
            Ok(DaemonMsg::Audio(samples)) => {
                let evs = pipeline.push_audio(&samples);
                broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
            }
            Ok(DaemonMsg::AudioEof) => {
                let evs = pipeline.flush();
                broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq, &bin_seq, &mut bin_buf);
            }
            Ok(DaemonMsg::AudioError(msg)) => {
                let line = seq.line("asr.error", error_payload("mic_error", msg));
                broadcast_json(&clients, &bin_seq, &mut bin_buf, &line);
            }
            Ok(DaemonMsg::CommandError { client_id, msg }) => {
                let line = seq.line("asr.error", error_payload("bad_command", msg));
                send_json_to_client(&clients, client_id, &bin_seq, &mut bin_buf, &line);
            }
            Ok(DaemonMsg::Command { client_id, cmd }) => match cmd {
                ControlCommand::StartPtt => {
                    if !use_stdin_pcm && shm_consumer.is_none() && binary_socket.is_none() && mic.is_none() {
                        let msg = mic_error
                            .clone()
                            .unwrap_or_else(|| "microphone is not available".to_owned());
                        let line = seq.line("asr.error", error_payload("mic_error", msg));
                        send_json_to_client(&clients, client_id, &bin_seq, &mut bin_buf, &line);
                        continue;
                    }
                    match pipeline.start_ptt() {
                        Ok(evs) => {
                            sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq, &bin_seq, &mut bin_buf);
                            broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                        }
                        Err(msg) => {
                            let code = if pipeline.muted { "muted" } else { "bad_mode" };
                            let line = seq.line("asr.error", error_payload(code, msg));
                            send_json_to_client(&clients, client_id, &bin_seq, &mut bin_buf, &line);
                        }
                    }
                }
                ControlCommand::StopPtt => {
                    let evs = pipeline.stop_ptt();
                    sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq, &bin_seq, &mut bin_buf);
                    broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                }
                ControlCommand::Mute => {
                    let evs = pipeline.set_muted(true);
                    sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq, &bin_seq, &mut bin_buf);
                    broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                }
                ControlCommand::Unmute => {
                    let evs = pipeline.set_muted(false);
                    sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq, &bin_seq, &mut bin_buf);
                    broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                }
                ControlCommand::SetMode {
                    mode,
                    vad_threshold,
                    vad_off_threshold,
                    silence_hangover_ms,
                    language,
                } => match pipeline.set_mode(
                    mode,
                    vad_threshold,
                    vad_off_threshold,
                    silence_hangover_ms,
                    language,
                ) {
                    Ok(evs) => {
                        sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq, &bin_seq, &mut bin_buf);
                        broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                    }
                    Err(msg) => {
                        let line = seq.line("asr.error", error_payload("bad_command", msg));
                        send_json_to_client(&clients, client_id, &bin_seq, &mut bin_buf, &line);
                    }
                },
                ControlCommand::SetBias(bias) => {
                    let evs = pipeline.set_bias(bias);
                    broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                }
                ControlCommand::Ping => {
                    let line = seq.line(
                        "asr.pong",
                        json!({
                            "ok": true,
                            "mode": pipeline.mode.as_str(),
                            "muted": pipeline.muted,
                            "ptt_active": pipeline.ptt_active,
                            "mic_ready": mic_ready,
                            "language": pipeline.language,
                            "rss_mb": (crate::sys::current_rss_mb() * 100.0).round() / 100.0,
                            "uptime_ms": started_at.elapsed().as_millis() as u64,
                        }),
                    );
                    send_json_to_client(&clients, client_id, &bin_seq, &mut bin_buf, &line);
                }
                ControlCommand::Quit => {
                    let evs = pipeline.flush();
                    broadcast_events(&clients, &seq, &bin_seq, &mut bin_buf, &evs);
                    let stop_line = seq.line(
                        "asr.state",
                        json!({
                            "mode": pipeline.mode.as_str(),
                            "muted": pipeline.muted,
                            "ptt_active": false,
                            "stopping": true,
                        }),
                    );
                    broadcast_json(&clients, &bin_seq, &mut bin_buf, &stop_line);
                    quitting = true;
                }
            },
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }

    stop_accept.store(true, Ordering::Relaxed);
    for h in accept_handles {
        let _ = h.join();
    }
    if let Some(m) = mic.as_mut() {
        let _ = m.set_active(false);
    }
    if let Some(p) = ndjson_socket {
        let _ = std::fs::remove_file(p);
    }
    if let Some(p) = binary_socket {
        let _ = std::fs::remove_file(p);
    }
    Ok(())
}

fn spawn_ndjson_accept(
    listener: UnixListener,
    tx_accept: mpsc::Sender<DaemonMsg>,
    next_client_id: Arc<AtomicU64>,
    stop_flag: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        while !stop_flag.load(Ordering::Relaxed) {
            match listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let Ok(reader_stream) = stream.try_clone() else {
                        continue;
                    };
                    let client_id = next_client_id.fetch_add(1, Ordering::Relaxed);
                    if tx_accept
                        .send(DaemonMsg::ClientConnected {
                            client_id,
                            stream,
                            binary: false,
                        })
                        .is_err()
                    {
                        break;
                    }
                    let tx_cmd = tx_accept.clone();
                    thread::spawn(move || {
                        let reader = BufReader::new(reader_stream);
                        for line_res in reader.lines() {
                            match line_res {
                                Ok(line) => {
                                    let trimmed = line.trim();
                                    if trimmed.is_empty() {
                                        continue;
                                    }
                                    match parse_command_line(trimmed) {
                                        Ok(cmd) => {
                                            if tx_cmd.send(DaemonMsg::Command { client_id, cmd }).is_err() {
                                                break;
                                            }
                                        }
                                        Err(msg) => {
                                            if tx_cmd.send(DaemonMsg::CommandError { client_id, msg }).is_err() {
                                                break;
                                            }
                                        }
                                    }
                                }
                                Err(_) => break,
                            }
                        }
                        let _ = tx_cmd.send(DaemonMsg::ClientDisconnected { client_id });
                    });
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(_) => break,
            }
        }
    })
}

fn spawn_binary_accept(
    listener: UnixListener,
    tx_accept: mpsc::Sender<DaemonMsg>,
    next_client_id: Arc<AtomicU64>,
    stop_flag: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        while !stop_flag.load(Ordering::Relaxed) {
            match listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let Ok(mut reader_stream) = stream.try_clone() else {
                        continue;
                    };
                    let client_id = next_client_id.fetch_add(1, Ordering::Relaxed);
                    if tx_accept
                        .send(DaemonMsg::ClientConnected {
                            client_id,
                            stream,
                            binary: true,
                        })
                        .is_err()
                    {
                        break;
                    }
                    let tx_cmd = tx_accept.clone();
                    thread::spawn(move || {
                        let mut payload = Vec::with_capacity(4096);
                        loop {
                            let hdr: FrameHeader = match binproto::read_frame(&mut reader_stream, &mut payload) {
                                Ok(Some(h)) => h,
                                Ok(None) => break,
                                Err(e) => {
                                    let _ = tx_cmd.send(DaemonMsg::CommandError {
                                        client_id,
                                        msg: format!("binary frame error: {e}"),
                                    });
                                    break;
                                }
                            };
                            match hdr.kind {
                                KIND_ASR_PCM_CHUNK => {
                                    let Ok(ph) = PcmHeader::decode(&payload) else {
                                        let _ = tx_cmd.send(DaemonMsg::CommandError {
                                            client_id,
                                            msg: "malformed NdPcmHeader".to_owned(),
                                        });
                                        continue;
                                    };
                                    let pcm_bytes = &payload[PcmHeader::LEN..];
                                    if pcm_bytes.len() < ph.byte_len as usize {
                                        let _ = tx_cmd.send(DaemonMsg::CommandError {
                                            client_id,
                                            msg: "truncated ASR_PCM_CHUNK bytes".to_owned(),
                                        });
                                        continue;
                                    }
                                    let fmt = match ph.format {
                                        PCM_FMT_S16LE => PcmFormat::S16le,
                                        PCM_FMT_F32LE => PcmFormat::F32le,
                                        other => {
                                            let _ = tx_cmd.send(DaemonMsg::CommandError {
                                                client_id,
                                                msg: format!("unsupported PCM format {other}"),
                                            });
                                            continue;
                                        }
                                    };
                                    match decode_pcm_bytes(&pcm_bytes[..ph.byte_len as usize], fmt) {
                                        Ok(samples) => {
                                            if !samples.is_empty() && tx_cmd.send(DaemonMsg::Audio(samples)).is_err() {
                                                break;
                                            }
                                        }
                                        Err(msg) => {
                                            let _ = tx_cmd.send(DaemonMsg::CommandError { client_id, msg });
                                        }
                                    }
                                }
                                KIND_FAST_CMD => match FastCmd::decode(&payload) {
                                    Ok(fc) => {
                                        let cmd = match fc.opcode {
                                            1 => Some(ControlCommand::Quit),
                                            4 => Some(ControlCommand::Mute),
                                            5 => Some(ControlCommand::Unmute),
                                            11 => Some(ControlCommand::StartPtt),
                                            12 => Some(ControlCommand::StopPtt),
                                            14 => Some(ControlCommand::Ping),
                                            other => {
                                                let _ = tx_cmd.send(DaemonMsg::CommandError {
                                                    client_id,
                                                    msg: format!("unsupported FAST_CMD opcode {other}"),
                                                });
                                                None
                                            }
                                        };
                                        if let Some(cmd) = cmd {
                                            if tx_cmd.send(DaemonMsg::Command { client_id, cmd }).is_err() {
                                                break;
                                            }
                                        }
                                    }
                                    Err(msg) => {
                                        let _ = tx_cmd.send(DaemonMsg::CommandError { client_id, msg });
                                    }
                                },
                                KIND_JSON_EVENT => match std::str::from_utf8(&payload) {
                                    Ok(s) => match parse_command_line(s.trim()) {
                                        Ok(cmd) => {
                                            if tx_cmd.send(DaemonMsg::Command { client_id, cmd }).is_err() {
                                                break;
                                            }
                                        }
                                        Err(msg) => {
                                            let _ = tx_cmd.send(DaemonMsg::CommandError { client_id, msg });
                                        }
                                    },
                                    Err(_) => {
                                        let _ = tx_cmd.send(DaemonMsg::CommandError {
                                            client_id,
                                            msg: "non-UTF8 JSON_EVENT command".to_owned(),
                                        });
                                    }
                                },
                                other => {
                                    let _ = tx_cmd.send(DaemonMsg::CommandError {
                                        client_id,
                                        msg: format!("unsupported NDB2 kind 0x{other:04x}"),
                                    });
                                }
                            }
                        }
                        let _ = tx_cmd.send(DaemonMsg::ClientDisconnected { client_id });
                    });
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(_) => break,
            }
        }
    })
}

fn sync_mic(
    mic: &mut Option<MicCapture>,
    active: bool,
    clients: &Arc<Mutex<Vec<Client>>>,
    seq: &Sequencer,
    bin_seq: &AtomicU32,
    bin_buf: &mut Vec<u8>,
) {
    if let Some(m) = mic.as_mut() {
        if let Err(e) = m.set_active(active) {
            let line = seq.line("asr.error", error_payload("mic_error", e));
            broadcast_json(clients, bin_seq, bin_buf, &line);
        }
    }
}

fn bind_private_socket(path: &Path) -> Result<UnixListener, String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create socket dir {}: {e}", parent.display()))?;
        std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| format!("failed to chmod 0700 {}: {e}", parent.display()))?;
    }
    if path.exists() {
        if UnixStream::connect(path).is_ok() {
            return Err(format!("another noca-tinyasr daemon is already listening on {}", path.display()));
        }
        std::fs::remove_file(path)
            .map_err(|e| format!("failed to remove stale socket {}: {e}", path.display()))?;
    }
    let listener = UnixListener::bind(path)
        .map_err(|e| format!("failed to bind Unix socket {}: {e}", path.display()))?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("failed to chmod 0600 {}: {e}", path.display()))?;
    Ok(listener)
}

fn broadcast_events(
    clients: &Arc<Mutex<Vec<Client>>>,
    seq: &Sequencer,
    bin_seq: &AtomicU32,
    bin_buf: &mut Vec<u8>,
    evs: &[EmittedEvent],
) {
    for ev in evs {
        let mut guard = clients.lock().unwrap();
        if guard.is_empty() {
            continue;
        }
        let has_ndjson = guard.iter().any(|c| !c.binary);
        let has_bin = guard.iter().any(|c| c.binary);
        let json_line = if has_ndjson || ev.bin.is_none() {
            Some(seq.line(ev.event_type, ev.payload.clone()))
        } else {
            None
        };
        if has_bin {
            if let Some(ref b) = ev.bin {
                binproto::encode_asr_event_bin(
                    bin_buf,
                    bin_seq.fetch_add(1, Ordering::Relaxed),
                    b.urgent,
                    b.utterance_id,
                    b.latency_us,
                    b.bin_kind,
                    b.stability_q16,
                    b.stable_bytes,
                    &b.text,
                    b.words.as_deref(),
                );
            } else if let Some(ref line) = json_line {
                binproto::encode_json_frame(bin_buf, bin_seq.fetch_add(1, Ordering::Relaxed), line.as_bytes());
            }
        }
        guard.retain_mut(|c| {
            if c.binary {
                binproto::write_all_frame(&mut c.writer, bin_buf).is_ok()
            } else if let Some(ref line) = json_line {
                writeln!(c.writer, "{line}").is_ok() && c.writer.flush().is_ok()
            } else {
                true
            }
        });
    }
}

fn broadcast_json(
    clients: &Arc<Mutex<Vec<Client>>>,
    bin_seq: &AtomicU32,
    bin_buf: &mut Vec<u8>,
    line: &str,
) {
    let mut guard = clients.lock().unwrap();
    if guard.iter().any(|c| c.binary) {
        binproto::encode_json_frame(bin_buf, bin_seq.fetch_add(1, Ordering::Relaxed), line.as_bytes());
    }
    guard.retain_mut(|c| {
        if c.binary {
            binproto::write_all_frame(&mut c.writer, bin_buf).is_ok()
        } else {
            writeln!(c.writer, "{line}").is_ok() && c.writer.flush().is_ok()
        }
    });
}

fn send_json_to_client(
    clients: &Arc<Mutex<Vec<Client>>>,
    client_id: u64,
    bin_seq: &AtomicU32,
    bin_buf: &mut Vec<u8>,
    line: &str,
) {
    let mut guard = clients.lock().unwrap();
    if let Some(c) = guard.iter_mut().find(|c| c.id == client_id) {
        let ok = if c.binary {
            binproto::encode_json_frame(bin_buf, bin_seq.fetch_add(1, Ordering::Relaxed), line.as_bytes());
            binproto::write_all_frame(&mut c.writer, bin_buf).is_ok()
        } else {
            writeln!(c.writer, "{line}").is_ok() && c.writer.flush().is_ok()
        };
        if !ok {
            guard.retain(|x| x.id != client_id);
        }
    }
}
