use crate::audio::{MicCapture, PcmFormat, read_stdin_chunk};
use crate::engine::{AsrPipeline, EmittedEvent, EngineConfig, LoadedModels};
use crate::protocol::{ControlCommand, Sequencer, error_payload, parse_command_line};
use serde_json::json;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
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
    ClientConnected { client_id: u64, stream: UnixStream },
    ClientDisconnected { client_id: u64 },
}

struct Client {
    id: u64,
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
    socket_path: &Path,
    use_stdin_pcm: bool,
    pcm_format: PcmFormat,
    no_mic: bool,
) -> Result<(), String> {
    let listener = bind_private_socket(socket_path)?;
    listener
        .set_nonblocking(true)
        .map_err(|e| format!("failed to set socket nonblocking: {e}"))?;

    let started_at = Instant::now();
    let session_id = format!("asr_{}", crate::sys::now_epoch_ms());
    let seq = Arc::new(Sequencer::new(session_id));
    let (tx, rx) = mpsc::channel::<DaemonMsg>();
    let (audio_tx, audio_rx) = mpsc::sync_channel::<Vec<f32>>(128);

    // Bridge bounded audio queue into main event loop so callbacks never block on mutexes or I/O.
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
    let mut mic_device = if use_stdin_pcm {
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
    } else if !no_mic {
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
    let mic_ready = use_stdin_pcm || mic.is_some();
    if let Some(m) = mic.as_mut() {
        if let Err(e) = m.set_active(pipeline.needs_audio_capture()) {
            mic_error = Some(e);
        }
    }

    let mut ready_payload = pipeline.ready_payload(mic_ready, &mic_device, Some(&socket_path.display().to_string()));
    if let Some(sr) = mic_sample_rate {
        ready_payload["mic_input_sample_rate"] = json!(sr);
    }
    if let Some(ch) = mic_channels {
        ready_payload["mic_input_channels"] = json!(ch);
    }
    // Print initial asr.ready line on stdout as well so parent process launching via subprocess sees readiness immediately.
    let ready_line = seq.line("asr.ready", ready_payload);
    println!("{ready_line}");
    let _ = io::stdout().flush();
    if let Some(ref err) = mic_error {
        let line = seq.line("asr.error", error_payload("mic_error", err.clone()));
        println!("{line}");
        let _ = io::stdout().flush();
    }

    let clients: Arc<Mutex<Vec<Client>>> = Arc::new(Mutex::new(Vec::new()));
    let next_client_id = Arc::new(std::sync::atomic::AtomicU64::new(1));

    // Accept loop thread.
    let tx_accept = tx.clone();
    let stop_accept = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let stop_accept_flag = Arc::clone(&stop_accept);
    let accept_handle = thread::spawn(move || {
        while !stop_accept_flag.load(std::sync::atomic::Ordering::Relaxed) {
            match listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let Ok(reader_stream) = stream.try_clone() else {
                        continue;
                    };
                    let client_id = next_client_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    if tx_accept
                        .send(DaemonMsg::ClientConnected { client_id, stream })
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
                                            if tx_cmd
                                                .send(DaemonMsg::CommandError { client_id, msg })
                                                .is_err()
                                            {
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
                    thread::sleep(Duration::from_millis(15));
                }
                Err(_) => break,
            }
        }
    });

    let mut quitting = false;
    while !quitting && !crate::sys::shutdown_requested() {
        match rx.recv_timeout(Duration::from_millis(50)) {
            Ok(DaemonMsg::ClientConnected { client_id, mut stream }) => {
                let ready = seq.line(
                    "asr.ready",
                    pipeline.ready_payload(
                        use_stdin_pcm || mic.is_some(),
                        &mic_device,
                        Some(&socket_path.display().to_string()),
                    ),
                );
                if writeln!(stream, "{ready}").is_ok() && stream.flush().is_ok() {
                    if let Some(ref err) = mic_error {
                        let eline = seq.line("asr.error", error_payload("mic_error", err.clone()));
                        let _ = writeln!(stream, "{eline}");
                        let _ = stream.flush();
                    }
                    clients.lock().unwrap().push(Client { id: client_id, writer: stream });
                }
            }
            Ok(DaemonMsg::ClientDisconnected { client_id }) => {
                clients.lock().unwrap().retain(|c| c.id != client_id);
            }
            Ok(DaemonMsg::Audio(samples)) => {
                let evs = pipeline.push_audio(&samples);
                broadcast_events(&clients, &seq, &evs);
            }
            Ok(DaemonMsg::AudioEof) => {
                let evs = pipeline.flush();
                broadcast_events(&clients, &seq, &evs);
                sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq);
            }
            Ok(DaemonMsg::AudioError(msg)) => {
                let line = seq.line("asr.error", error_payload("mic_error", msg));
                broadcast_raw(&clients, &line);
            }
            Ok(DaemonMsg::CommandError { client_id, msg }) => {
                let line = seq.line("asr.error", error_payload("bad_command", msg));
                send_to_client(&clients, client_id, &line);
            }
            Ok(DaemonMsg::Command { client_id, cmd }) => match cmd {
                ControlCommand::StartPtt => {
                    if !use_stdin_pcm && mic.is_none() {
                        let msg = mic_error
                            .clone()
                            .unwrap_or_else(|| "microphone is not available".to_owned());
                        let line = seq.line("asr.error", error_payload("mic_error", msg));
                        send_to_client(&clients, client_id, &line);
                        continue;
                    }
                    match pipeline.start_ptt() {
                        Ok(evs) => {
                            sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq);
                            broadcast_events(&clients, &seq, &evs);
                        }
                        Err(msg) => {
                            let code = if pipeline.muted { "muted" } else { "bad_mode" };
                            let line = seq.line("asr.error", error_payload(code, msg));
                            send_to_client(&clients, client_id, &line);
                        }
                    }
                }
                ControlCommand::StopPtt => {
                    let evs = pipeline.stop_ptt();
                    sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq);
                    broadcast_events(&clients, &seq, &evs);
                }
                ControlCommand::Mute => {
                    let evs = pipeline.set_muted(true);
                    sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq);
                    broadcast_events(&clients, &seq, &evs);
                }
                ControlCommand::Unmute => {
                    let evs = pipeline.set_muted(false);
                    sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq);
                    broadcast_events(&clients, &seq, &evs);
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
                        sync_mic(&mut mic, pipeline.needs_audio_capture(), &clients, &seq);
                        broadcast_events(&clients, &seq, &evs);
                    }
                    Err(msg) => {
                        let line = seq.line("asr.error", error_payload("bad_command", msg));
                        send_to_client(&clients, client_id, &line);
                    }
                },
                ControlCommand::SetBias(bias) => {
                    let evs = pipeline.set_bias(bias);
                    broadcast_events(&clients, &seq, &evs);
                }
                ControlCommand::Ping => {
                    let line = seq.line(
                        "asr.pong",
                        json!({
                            "ok": true,
                            "mode": pipeline.mode.as_str(),
                            "muted": pipeline.muted,
                            "ptt_active": pipeline.ptt_active,
                            "mic_ready": use_stdin_pcm || mic.is_some(),
                            "language": pipeline.language,
                            "rss_mb": (crate::sys::current_rss_mb() * 100.0).round() / 100.0,
                            "uptime_ms": started_at.elapsed().as_millis() as u64,
                        }),
                    );
                    send_to_client(&clients, client_id, &line);
                }
                ControlCommand::Quit => {
                    let evs = pipeline.flush();
                    broadcast_events(&clients, &seq, &evs);
                    let stop_line = seq.line(
                        "asr.state",
                        json!({
                            "mode": pipeline.mode.as_str(),
                            "muted": pipeline.muted,
                            "ptt_active": false,
                            "stopping": true,
                        }),
                    );
                    broadcast_raw(&clients, &stop_line);
                    quitting = true;
                }
            },
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }

    stop_accept.store(true, std::sync::atomic::Ordering::Relaxed);
    let _ = accept_handle.join();
    if let Some(m) = mic.as_mut() {
        let _ = m.set_active(false);
    }
    let _ = std::fs::remove_file(socket_path);
    Ok(())
}

fn sync_mic(
    mic: &mut Option<MicCapture>,
    active: bool,
    clients: &Arc<Mutex<Vec<Client>>>,
    seq: &Sequencer,
) {
    if let Some(m) = mic.as_mut() {
        if let Err(e) = m.set_active(active) {
            let line = seq.line("asr.error", error_payload("mic_error", e));
            broadcast_raw(clients, &line);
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

fn broadcast_events(clients: &Arc<Mutex<Vec<Client>>>, seq: &Sequencer, evs: &[EmittedEvent]) {
    for ev in evs {
        let line = seq.line(ev.event_type, ev.payload.clone());
        broadcast_raw(clients, &line);
    }
}

fn broadcast_raw(clients: &Arc<Mutex<Vec<Client>>>, line: &str) {
    let mut guard = clients.lock().unwrap();
    guard.retain_mut(|c| writeln!(c.writer, "{line}").is_ok() && c.writer.flush().is_ok());
}

fn send_to_client(clients: &Arc<Mutex<Vec<Client>>>, client_id: u64, line: &str) {
    let mut guard = clients.lock().unwrap();
    if let Some(c) = guard.iter_mut().find(|c| c.id == client_id) {
        if writeln!(c.writer, "{line}").is_err() || c.writer.flush().is_err() {
            guard.retain(|x| x.id != client_id);
        }
    }
}
