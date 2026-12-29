mod audio;
mod binproto;
mod daemon;
mod engine;
mod protocol;
mod shm_ring;
mod sys;

use audio::{PcmFormat, TARGET_SAMPLE_RATE, read_stdin_chunk, read_wav_16k_mono};
use engine::{AsrPipeline, DEFAULT_PARTIAL_MIN_INTERVAL_MS, EngineConfig, LoadedModels};
use protocol::{BiasConfig, Sequencer, VoiceMode, error_payload};
use serde_json::json;
use std::io::{self, Write};
use std::path::PathBuf;
use std::time::Instant;

const DEFAULT_MODEL_DIR: &str = "/Users/alvin/models/tinyasr";

#[derive(Debug)]
enum RunMode {
    Wav { path: PathBuf, stream: bool },
    StdinPcm { format: PcmFormat },
    Daemon {
        ndjson_socket: Option<PathBuf>,
        binary_socket: Option<PathBuf>,
        shm_ring: Option<String>,
        stdin_pcm: bool,
        format: PcmFormat,
        no_mic: bool,
    },
}

struct Cli {
    run_mode: RunMode,
    cfg: EngineConfig,
}

fn print_usage() {
    eprintln!(
        "noca-tinyasr — Telegram TinyASR local voice service (GPL-3.0-or-later)\n\
         \n\
         USAGE:\n\
         \tnoca-tinyasr --wav <path.wav> [--stream] [OPTIONS]\n\
         \tnoca-tinyasr --stdin-pcm [--pcm-format f32le|s16le] [OPTIONS]\n\
         \tnoca-tinyasr --daemon [--socket <path>] [--binary-sock <path>] [--shm-ring <name>] [--stdin-pcm | --no-mic] [OPTIONS]\n\
         \n\
         OPTIONS:\n\
         \t--model-dir <dir>            Model directory (default: /Users/alvin/models/tinyasr)\n\
         \t--model <path.tzf>           Explicit .tzf recognizer path\n\
         \t--vad <path.onnx>            Explicit silero_vad.onnx path\n\
         \t--para <path.tpar>           Explicit tinypar.tpar path\n\
         \t--lid <path.bin>             Explicit tinylid.bin path\n\
         \t--lang <code>                Language code or 'auto' (default: en)\n\
         \t--mode ptt|vad               Voice mode (default: ptt)\n\
         \t--beam <n>                   Full-context beam width (default: 4; 1=greedy)\n\
         \t--threads <n>                Worker threads (default: 0 = min(P-cores, 4))\n\
         \t--vad-threshold <0..1>       Silero VAD speech-start threshold (default: 0.50)\n\
         \t--vad-off-threshold <0..1>   Silero VAD speech-end threshold (default: threshold - 0.15)\n\
         \t--silence-hangover-ms <ms>   Silence before speech_end in VAD mode (default: 700)\n\
         \t--partial-min-interval-ms <ms> Min interval between partial events (default: 40)\n\
         \t--bias-terms <csv>           Comma-separated context-biasing phrases (hotwords)\n\
         \t--bias-score <f32>           Per-BPE-token bias bonus (default: 0 = upstream 1.3)\n\
         \t--binary-sock <path>         NDB2 binary zero-copy Unix domain socket\n\
         \t--shm-ring <name>            NDPC POSIX SHM PCM ring (<31B on macOS, e.g. /nda_asr01)\n\
         \t--pcm-format f32le|s16le     Raw stdin/SHM PCM sample format (default: f32le)\n\
         \t-h, --help                   Show this help"
    );
}

fn next_arg(args: &mut impl Iterator<Item = String>, flag: &str) -> Result<String, String> {
    args.next()
        .ok_or_else(|| format!("missing value for {flag}"))
}

fn parse_cli() -> Result<Cli, String> {
    let mut args = std::env::args().skip(1);
    let mut wav_path: Option<PathBuf> = None;
    let mut stream = false;
    let mut stdin_pcm = false;
    let mut daemon = false;
    let mut no_mic = false;
    let mut socket: Option<PathBuf> = None;
    let mut binary_socket: Option<PathBuf> = None;
    let mut shm_ring: Option<String> = None;
    let mut pcm_format = PcmFormat::F32le;

    let mut model_dir = PathBuf::from(DEFAULT_MODEL_DIR);
    let mut model_file: Option<PathBuf> = None;
    let mut vad_file: Option<PathBuf> = None;
    let mut para_file: Option<PathBuf> = None;
    let mut lid_file: Option<PathBuf> = None;
    let mut language = "en".to_owned();
    let mut mode = VoiceMode::Ptt;
    let mut beam: usize = tinyasr::DEFAULT_BEAM;
    let mut threads: usize = 0;
    let mut vad_threshold: f32 = 0.50;
    let mut vad_off_threshold: Option<f32> = None;
    let mut silence_hangover_ms: u64 = 700;
    let mut partial_min_interval_ms: u64 = DEFAULT_PARTIAL_MIN_INTERVAL_MS;
    let mut bias = BiasConfig::default();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                print_usage();
                std::process::exit(0);
            }
            "--wav" => wav_path = Some(PathBuf::from(next_arg(&mut args, "--wav")?)),
            "--stream" => stream = true,
            "--stdin-pcm" => stdin_pcm = true,
            "--daemon" => daemon = true,
            "--no-mic" => no_mic = true,
            "--socket" => socket = Some(PathBuf::from(next_arg(&mut args, "--socket")?)),
            "--binary-sock" => binary_socket = Some(PathBuf::from(next_arg(&mut args, "--binary-sock")?)),
            "--shm-ring" => shm_ring = Some(next_arg(&mut args, "--shm-ring")?),
            "--pcm-format" => pcm_format = PcmFormat::parse(&next_arg(&mut args, "--pcm-format")?)?,
            "--model-dir" => model_dir = PathBuf::from(next_arg(&mut args, "--model-dir")?),
            "--model" => model_file = Some(PathBuf::from(next_arg(&mut args, "--model")?)),
            "--vad" => vad_file = Some(PathBuf::from(next_arg(&mut args, "--vad")?)),
            "--para" => para_file = Some(PathBuf::from(next_arg(&mut args, "--para")?)),
            "--lid" => lid_file = Some(PathBuf::from(next_arg(&mut args, "--lid")?)),
            "--lang" => language = next_arg(&mut args, "--lang")?,
            "--mode" => mode = VoiceMode::parse(&next_arg(&mut args, "--mode")?)?,
            "--beam" => {
                let raw = next_arg(&mut args, "--beam")?;
                beam = raw
                    .parse::<usize>()
                    .map_err(|_| format!("invalid --beam '{raw}'"))?
                    .max(1);
            }
            "--threads" => {
                let raw = next_arg(&mut args, "--threads")?;
                threads = raw
                    .parse::<usize>()
                    .map_err(|_| format!("invalid --threads '{raw}'"))?;
            }
            "--vad-threshold" => {
                let raw = next_arg(&mut args, "--vad-threshold")?;
                vad_threshold = raw
                    .parse::<f32>()
                    .map_err(|_| format!("invalid --vad-threshold '{raw}'"))?;
                if !vad_threshold.is_finite() || vad_threshold <= 0.0 || vad_threshold >= 1.0 {
                    return Err("--vad-threshold must be in (0.0, 1.0)".to_owned());
                }
            }
            "--vad-off-threshold" => {
                let raw = next_arg(&mut args, "--vad-off-threshold")?;
                let v = raw
                    .parse::<f32>()
                    .map_err(|_| format!("invalid --vad-off-threshold '{raw}'"))?;
                if !v.is_finite() || v <= 0.0 || v >= 1.0 {
                    return Err("--vad-off-threshold must be in (0.0, 1.0)".to_owned());
                }
                vad_off_threshold = Some(v);
            }
            "--silence-hangover-ms" => {
                let raw = next_arg(&mut args, "--silence-hangover-ms")?;
                let v = raw
                    .parse::<u64>()
                    .map_err(|_| format!("invalid --silence-hangover-ms '{raw}'"))?;
                if !(100..=10_000).contains(&v) {
                    return Err("--silence-hangover-ms must be in 100..=10000".to_owned());
                }
                silence_hangover_ms = v;
            }
            "--partial-min-interval-ms" => {
                let raw = next_arg(&mut args, "--partial-min-interval-ms")?;
                let v = raw
                    .parse::<u64>()
                    .map_err(|_| format!("invalid --partial-min-interval-ms '{raw}'"))?;
                if v > 2000 {
                    return Err("--partial-min-interval-ms must be in 0..=2000".to_owned());
                }
                partial_min_interval_ms = v;
            }
            "--bias-terms" => {
                let raw = next_arg(&mut args, "--bias-terms")?;
                bias.terms = raw
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect();
            }
            "--bias-score" => {
                let raw = next_arg(&mut args, "--bias-score")?;
                let v = raw
                    .parse::<f32>()
                    .map_err(|_| format!("invalid --bias-score '{raw}'"))?;
                if !v.is_finite() || v < 0.0 || v > 10.0 {
                    return Err("--bias-score must be finite and in 0.0..=10.0".to_owned());
                }
                bias.score = v;
            }
            other => return Err(format!("unknown argument '{other}' (try --help)")),
        }
    }

    let off = vad_off_threshold.unwrap_or_else(|| (vad_threshold - 0.15).max(0.10));
    if off >= vad_threshold {
        return Err("--vad-off-threshold must be < --vad-threshold".to_owned());
    }

    let run_mode = if daemon || binary_socket.is_some() || shm_ring.is_some() {
        if wav_path.is_some() {
            return Err("--daemon/--binary-sock/--shm-ring cannot be combined with --wav".to_owned());
        }
        let ndjson_socket = if socket.is_some() || binary_socket.is_none() {
            Some(socket.unwrap_or_else(daemon::default_socket_path))
        } else {
            None
        };
        RunMode::Daemon {
            ndjson_socket,
            binary_socket,
            shm_ring,
            stdin_pcm,
            format: pcm_format,
            no_mic,
        }
    } else if let Some(path) = wav_path {
        if stdin_pcm {
            return Err("--wav cannot be combined with --stdin-pcm".to_owned());
        }
        RunMode::Wav { path, stream }
    } else if stdin_pcm {
        RunMode::StdinPcm { format: pcm_format }
    } else {
        return Err("specify one of --wav <path>, --stdin-pcm, --daemon, or --binary-sock <path>".to_owned());
    };

    Ok(Cli {
        run_mode,
        cfg: EngineConfig {
            model_dir,
            model_file,
            vad_file,
            para_file,
            lid_file,
            language,
            mode,
            beam,
            threads,
            vad_threshold,
            vad_off_threshold: off,
            silence_hangover_ms,
            partial_min_interval_ms,
            bias,
        },
    })
}

fn emit_line(line: &str) {
    let mut stdout = io::stdout().lock();
    let _ = writeln!(stdout, "{line}");
    let _ = stdout.flush();
}

fn main() {
    sys::install_signal_handlers();
    let cli = match parse_cli() {
        Ok(c) => c,
        Err(e) => {
            let seq = Sequencer::new(String::new());
            emit_line(&seq.line("asr.error", error_payload("bad_command", e)));
            std::process::exit(2);
        }
    };

    let loaded = match LoadedModels::load(&cli.cfg) {
        Ok(m) => m,
        Err(e) => {
            let seq = Sequencer::new(String::new());
            let code = if e.contains("missing") {
                "model_missing"
            } else {
                "load_error"
            };
            emit_line(&seq.line("asr.error", error_payload(code, e)));
            std::process::exit(1);
        }
    };

    let result = match cli.run_mode {
        RunMode::Wav { path, stream } => run_wav(&loaded, &cli.cfg, &path, stream),
        RunMode::StdinPcm { format } => run_stdin_pcm(&loaded, &cli.cfg, format),
        RunMode::Daemon {
            ndjson_socket,
            binary_socket,
            shm_ring,
            stdin_pcm,
            format,
            no_mic,
        } => daemon::run_daemon(
            &loaded,
            &cli.cfg,
            ndjson_socket.as_deref(),
            binary_socket.as_deref(),
            shm_ring.as_deref(),
            stdin_pcm,
            format,
            no_mic,
        ),
    };

    if let Err(e) = result {
        let seq = Sequencer::new(String::new());
        emit_line(&seq.line("asr.error", error_payload("decode_error", e)));
        std::process::exit(1);
    }
}

fn run_wav(
    loaded: &LoadedModels,
    cfg: &EngineConfig,
    path: &PathBuf,
    stream: bool,
) -> Result<(), String> {
    let seq = Sequencer::new(format!("asr_wav_{}", sys::now_epoch_ms()));
    let (pcm, orig_sr, orig_ch) = read_wav_16k_mono(path)?;
    let audio_ms = pcm.len() as f64 / TARGET_SAMPLE_RATE as f64 * 1000.0;

    let mut pipeline = AsrPipeline::new(loaded, cfg);
    let mut ready = pipeline.ready_payload(false, "file", None);
    ready["input_file"] = json!(path.display().to_string());
    ready["input_sample_rate"] = json!(orig_sr);
    ready["input_channels"] = json!(orig_ch);
    ready["audio_ms"] = json!((audio_ms * 100.0).round() / 100.0);
    emit_line(&seq.line("asr.ready", ready));

    if stream {
        let t0 = Instant::now();
        if pipeline.mode == VoiceMode::Ptt {
            pipeline.start_ptt()?;
            for frame in pcm.chunks(640) {
                for ev in pipeline.push_audio(frame) {
                    emit_line(&seq.line(ev.event_type, ev.payload));
                }
            }
            for ev in pipeline.stop_ptt() {
                if ev.event_type != "asr.state" {
                    emit_line(&seq.line(ev.event_type, ev.payload));
                }
            }
        } else {
            for frame in pcm.chunks(640) {
                for ev in pipeline.push_audio(frame) {
                    emit_line(&seq.line(ev.event_type, ev.payload));
                }
            }
            for ev in pipeline.flush() {
                emit_line(&seq.line(ev.event_type, ev.payload));
            }
        }
        let wall_ms = t0.elapsed().as_secs_f64() * 1000.0;
        eprintln!(
            "noca-tinyasr stream summary: load_ms={:.2} audio_ms={:.1} wall_ms={:.2} rtf={:.4} rss_mb={:.2} peak_rss_mb={:.2} threads={}",
            loaded.load_ms,
            audio_ms,
            wall_ms,
            if audio_ms > 0.0 { wall_ms / audio_ms } else { 0.0 },
            sys::current_rss_mb(),
            sys::peak_rss_mb(),
            loaded.threads,
        );
        return Ok(());
    }

    let (text, lang, words, decode_ms, rtf, vad_events) =
        loaded.transcribe_wav_full(&pcm, &cfg.language, cfg.beam, &cfg.bias)?;
    for ev in vad_events {
        emit_line(&seq.line(ev.event_type, ev.payload));
    }
    emit_line(&seq.line(
        "asr.final",
        json!({
            "utterance_id": "utt_1",
            "text": text,
            "language": lang,
            "words": words,
            "audio_ms": (audio_ms * 100.0).round() / 100.0,
            "decode_ms": (decode_ms * 100.0).round() / 100.0,
            "rtf": (rtf * 10_000.0).round() / 10_000.0,
            "latency_ms": (decode_ms * 100.0).round() / 100.0,
            "rss_mb": (sys::current_rss_mb() * 100.0).round() / 100.0,
            "peak_rss_mb": (sys::peak_rss_mb() * 100.0).round() / 100.0,
        }),
    ));
    Ok(())
}

fn run_stdin_pcm(
    loaded: &LoadedModels,
    cfg: &EngineConfig,
    format: PcmFormat,
) -> Result<(), String> {
    let seq = Sequencer::new(format!("asr_stdin_{}", sys::now_epoch_ms()));
    let mut pipeline = AsrPipeline::new(loaded, cfg);
    emit_line(&seq.line("asr.ready", pipeline.ready_payload(true, "stdin", None)));
    if pipeline.mode == VoiceMode::Ptt {
        let _ = pipeline.start_ptt()?;
    }

    let stdin = io::stdin();
    let mut handle = stdin.lock();
    let mut buf = vec![0u8; 4096];
    let mut carry = Vec::new();
    while !sys::shutdown_requested() {
        match read_stdin_chunk(&mut handle, &mut buf, &mut carry, format) {
            Ok(Some(samples)) => {
                if !samples.is_empty() {
                    for ev in pipeline.push_audio(&samples) {
                        emit_line(&seq.line(ev.event_type, ev.payload));
                    }
                }
            }
            Ok(None) => break,
            Err(e) => return Err(format!("stdin pcm read error: {e}")),
        }
    }
    let tail_events = if pipeline.mode == VoiceMode::Ptt {
        pipeline.stop_ptt()
    } else {
        pipeline.flush()
    };
    for ev in tail_events {
        if ev.event_type != "asr.state" {
            emit_line(&seq.line(ev.event_type, ev.payload));
        }
    }
    Ok(())
}
