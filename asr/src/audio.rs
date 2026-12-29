use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream, StreamConfig};
use std::io::{self, Read};
use std::path::Path;
use std::sync::mpsc::SyncSender;

pub const TARGET_SAMPLE_RATE: u32 = tinyasr::SAMPLE_RATE;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PcmFormat {
    F32le,
    S16le,
}

impl PcmFormat {
    pub fn parse(s: &str) -> Result<Self, String> {
        match s.trim().to_ascii_lowercase().as_str() {
            "f32" | "f32le" | "float32" => Ok(PcmFormat::F32le),
            "s16" | "s16le" | "i16" | "pcm16" => Ok(PcmFormat::S16le),
            other => Err(format!("invalid pcm format '{other}': expected f32le or s16le")),
        }
    }
}

pub fn decode_pcm_bytes(bytes: &[u8], format: PcmFormat) -> Result<Vec<f32>, String> {
    match format {
        PcmFormat::F32le => {
            if !bytes.len().is_multiple_of(4) {
                return Err(format!("f32le byte count {} is not a multiple of 4", bytes.len()));
            }
            Ok(bytes
                .chunks_exact(4)
                .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]).clamp(-1.0, 1.0))
                .collect())
        }
        PcmFormat::S16le => {
            if !bytes.len().is_multiple_of(2) {
                return Err(format!("s16le byte count {} is not a multiple of 2", bytes.len()));
            }
            Ok(bytes
                .chunks_exact(2)
                .map(|c| i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0)
                .collect())
        }
    }
}

pub fn read_wav_16k_mono(path: &Path) -> Result<(Vec<f32>, u32, u16), String> {
    let data = std::fs::read(path).map_err(|e| format!("failed to read {}: {e}", path.display()))?;
    parse_wav_bytes(&data)
}

pub fn parse_wav_bytes(data: &[u8]) -> Result<(Vec<f32>, u32, u16), String> {
    if data.len() < 44 || &data[0..4] != b"RIFF" || &data[8..12] != b"WAVE" {
        return Err("invalid WAV file: missing RIFF/WAVE header".to_owned());
    }
    let mut pos = 12usize;
    let mut audio_format: Option<u16> = None;
    let mut channels: u16 = 0;
    let mut sample_rate: u32 = 0;
    let mut bits_per_sample: u16 = 0;
    let mut pcm_data: Option<&[u8]> = None;

    while pos + 8 <= data.len() {
        let id = &data[pos..pos + 4];
        let size = u32::from_le_bytes([data[pos + 4], data[pos + 5], data[pos + 6], data[pos + 7]]) as usize;
        pos += 8;
        let end = pos
            .checked_add(size)
            .ok_or_else(|| "invalid WAV chunk size overflow".to_owned())?;
        if end > data.len() {
            return Err("truncated WAV chunk".to_owned());
        }
        let chunk = &data[pos..end];
        if id == b"fmt " {
            if chunk.len() < 16 {
                return Err("WAV fmt chunk too short".to_owned());
            }
            let fmt = u16::from_le_bytes([chunk[0], chunk[1]]);
            let ch = u16::from_le_bytes([chunk[2], chunk[3]]);
            let sr = u32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]);
            let bps = u16::from_le_bytes([chunk[14], chunk[15]]);
            if fmt == 0xFFFE && chunk.len() >= 40 {
                audio_format = Some(u16::from_le_bytes([chunk[24], chunk[25]]));
            } else {
                audio_format = Some(fmt);
            }
            channels = ch;
            sample_rate = sr;
            bits_per_sample = bps;
        } else if id == b"data" {
            pcm_data = Some(chunk);
        }
        pos = end + (size & 1);
    }

    let fmt = audio_format.ok_or_else(|| "WAV missing fmt chunk".to_owned())?;
    let raw = pcm_data.ok_or_else(|| "WAV missing data chunk".to_owned())?;
    if channels == 0 || sample_rate == 0 {
        return Err("WAV has zero channels or zero sample rate".to_owned());
    }
    let ch = channels as usize;
    let interleaved: Vec<f32> = match (fmt, bits_per_sample) {
        (1, 16) => raw
            .chunks_exact(2)
            .map(|c| i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0)
            .collect(),
        (1, 24) => raw
            .chunks_exact(3)
            .map(|c| {
                let s = ((c[2] as i8 as i32) << 16) | ((c[1] as i32) << 8) | (c[0] as i32);
                s as f32 / 8_388_608.0
            })
            .collect(),
        (1, 32) => raw
            .chunks_exact(4)
            .map(|c| i32::from_le_bytes([c[0], c[1], c[2], c[3]]) as f32 / 2_147_483_648.0)
            .collect(),
        (3, 32) => raw
            .chunks_exact(4)
            .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]).clamp(-1.0, 1.0))
            .collect(),
        _ => {
            return Err(format!(
                "unsupported WAV encoding: format={fmt} bits_per_sample={bits_per_sample}"
            ));
        }
    };

    let frames = interleaved.len() / ch;
    let mut mono = Vec::with_capacity(frames);
    for frame in interleaved.chunks_exact(ch) {
        let sum: f32 = frame.iter().copied().sum();
        mono.push((sum / ch as f32).clamp(-1.0, 1.0));
    }

    if sample_rate == TARGET_SAMPLE_RATE {
        return Ok((mono, sample_rate, channels));
    }
    let out = tinyasr::lid::resample(&mono, sample_rate, TARGET_SAMPLE_RATE);
    if out.is_empty() && !mono.is_empty() {
        return Err(format!("failed to resample WAV from {sample_rate} Hz to {TARGET_SAMPLE_RATE} Hz"));
    }
    Ok((out, sample_rate, channels))
}

/// Streaming linear resampler for real-time mic capture blocks with arbitrary hardware rates.
pub struct StreamResampler {
    in_rate: u32,
    out_rate: u32,
    pos: f64,
    prev: Option<f32>,
}

impl StreamResampler {
    pub fn new(in_rate: u32, out_rate: u32) -> Self {
        Self {
            in_rate,
            out_rate,
            pos: 0.0,
            prev: None,
        }
    }

    #[cfg(test)]
    pub fn push(&mut self, input: &[f32]) -> Vec<f32> {
        let mut out = Vec::new();
        self.push_into(input, &mut out);
        out
    }

    /// Zero-alloc resampling into caller-supplied reusable `out` buffer.
    pub fn push_into(&mut self, input: &[f32], out: &mut Vec<f32>) {
        out.clear();
        if input.is_empty() {
            return;
        }
        if self.in_rate == self.out_rate {
            out.extend_from_slice(input);
            return;
        }
        let step = self.in_rate as f64 / self.out_rate as f64;
        let est = ((input.len() as f64) / step).ceil() as usize + 2;
        out.reserve(est);

        if let Some(prev) = self.prev {
            while self.pos < 0.0 {
                let frac = (self.pos + 1.0).clamp(0.0, 1.0) as f32;
                out.push(prev + (input[0] - prev) * frac);
                self.pos += step;
            }
        }
        let n = input.len();
        while self.pos < (n as f64 - 1.0) {
            let idx = self.pos.floor() as usize;
            let frac = (self.pos - idx as f64) as f32;
            let s0 = input[idx];
            let s1 = input[idx + 1];
            out.push(s0 + (s1 - s0) * frac);
            self.pos += step;
        }
        self.prev = input.last().copied();
        self.pos -= n as f64;
    }
}

pub struct MicCapture {
    stream: Stream,
    pub device_name: String,
    pub input_sample_rate: u32,
    pub input_channels: u16,
    paused: bool,
}

impl MicCapture {
    pub fn open(tx: SyncSender<Vec<f32>>) -> Result<Self, String> {
        let host = cpal::default_host();
        let device = host
            .default_input_device()
            .ok_or_else(|| "no default microphone input device found".to_owned())?;
        let device_name = device.name().unwrap_or_else(|_| "default".to_owned());
        let supported = device
            .default_input_config()
            .map_err(|e| format!("failed to query default input config for '{device_name}': {e}"))?;
        let sample_format = supported.sample_format();
        let config: StreamConfig = supported.into();
        let in_rate = config.sample_rate.0;
        let channels = config.channels;
        if channels == 0 || in_rate == 0 {
            return Err(format!("invalid input stream config: {in_rate} Hz, {channels} ch"));
        }

        let err_fn = |err| {
            eprintln!("noca-tinyasr mic stream error: {err}");
        };

        let stream = match sample_format {
            SampleFormat::F32 => {
                let mut rs = StreamResampler::new(in_rate, TARGET_SAMPLE_RATE);
                let mut mono = Vec::with_capacity(2048);
                let ch = channels as usize;
                device.build_input_stream(
                    &config,
                    move |data: &[f32], _| {
                        downmix_f32_into(data, ch, &mut mono);
                        let mut resampled = Vec::new();
                        rs.push_into(&mono, &mut resampled);
                        if !resampled.is_empty() {
                            let _ = tx.try_send(resampled);
                        }
                    },
                    err_fn,
                    None,
                )
            }
            SampleFormat::I16 => {
                let mut rs = StreamResampler::new(in_rate, TARGET_SAMPLE_RATE);
                let mut mono = Vec::with_capacity(2048);
                let ch = channels as usize;
                device.build_input_stream(
                    &config,
                    move |data: &[i16], _| {
                        downmix_i16_into(data, ch, &mut mono);
                        let mut resampled = Vec::new();
                        rs.push_into(&mono, &mut resampled);
                        if !resampled.is_empty() {
                            let _ = tx.try_send(resampled);
                        }
                    },
                    err_fn,
                    None,
                )
            }
            SampleFormat::U16 => {
                let mut rs = StreamResampler::new(in_rate, TARGET_SAMPLE_RATE);
                let mut mono = Vec::with_capacity(2048);
                let ch = channels as usize;
                device.build_input_stream(
                    &config,
                    move |data: &[u16], _| {
                        downmix_u16_into(data, ch, &mut mono);
                        let mut resampled = Vec::new();
                        rs.push_into(&mono, &mut resampled);
                        if !resampled.is_empty() {
                            let _ = tx.try_send(resampled);
                        }
                    },
                    err_fn,
                    None,
                )
            }
            other => {
                return Err(format!("unsupported microphone sample format: {other:?}"));
            }
        }
        .map_err(|e| format!("failed to build CoreAudio input stream: {e}"))?;

        Ok(Self {
            stream,
            device_name,
            input_sample_rate: in_rate,
            input_channels: channels,
            paused: true,
        })
    }

    pub fn set_active(&mut self, active: bool) -> Result<(), String> {
        if active && self.paused {
            self.stream
                .play()
                .map_err(|e| format!("failed to start microphone stream: {e}"))?;
            self.paused = false;
        } else if !active && !self.paused {
            self.stream
                .pause()
                .map_err(|e| format!("failed to pause microphone stream: {e}"))?;
            self.paused = true;
        }
        Ok(())
    }
}

fn downmix_f32_into(data: &[f32], ch: usize, out: &mut Vec<f32>) {
    out.clear();
    if ch == 1 {
        out.reserve(data.len());
        out.extend(data.iter().map(|s| s.clamp(-1.0, 1.0)));
        return;
    }
    let frames = data.len() / ch;
    out.reserve(frames);
    let inv = 1.0 / ch as f32;
    for f in data.chunks_exact(ch) {
        out.push((f.iter().copied().sum::<f32>() * inv).clamp(-1.0, 1.0));
    }
}

fn downmix_i16_into(data: &[i16], ch: usize, out: &mut Vec<f32>) {
    out.clear();
    out.reserve(data.len() / ch);
    let inv = 1.0 / (ch as f32 * 32768.0);
    for f in data.chunks_exact(ch) {
        let sum: f32 = f.iter().map(|&s| s as f32).sum();
        out.push((sum * inv).clamp(-1.0, 1.0));
    }
}

fn downmix_u16_into(data: &[u16], ch: usize, out: &mut Vec<f32>) {
    out.clear();
    out.reserve(data.len() / ch);
    let inv = 1.0 / (ch as f32 * 32768.0);
    for f in data.chunks_exact(ch) {
        let sum: f32 = f.iter().map(|&s| s as f32 - 32768.0).sum();
        out.push((sum * inv).clamp(-1.0, 1.0));
    }
}

pub fn read_stdin_chunk(
    stdin: &mut impl Read,
    buf: &mut [u8],
    carry: &mut Vec<u8>,
    format: PcmFormat,
) -> io::Result<Option<Vec<f32>>> {
    let n = stdin.read(buf)?;
    if n == 0 {
        return Ok(None);
    }
    carry.extend_from_slice(&buf[..n]);
    let frame_bytes = match format {
        PcmFormat::F32le => 4,
        PcmFormat::S16le => 2,
    };
    let usable = (carry.len() / frame_bytes) * frame_bytes;
    if usable == 0 {
        return Ok(Some(Vec::new()));
    }
    let slice: Vec<u8> = carry.drain(..usable).collect();
    let samples = decode_pcm_bytes(&slice, format)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    Ok(Some(samples))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_wav_s16(sample_rate: u32, channels: u16, samples: &[i16]) -> Vec<u8> {
        let data_len = (samples.len() * 2) as u32;
        let byte_rate = sample_rate * channels as u32 * 2;
        let block_align = channels * 2;
        let mut out = Vec::with_capacity(44 + data_len as usize);
        out.extend_from_slice(b"RIFF");
        out.extend_from_slice(&(36 + data_len).to_le_bytes());
        out.extend_from_slice(b"WAVE");
        out.extend_from_slice(b"fmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&sample_rate.to_le_bytes());
        out.extend_from_slice(&byte_rate.to_le_bytes());
        out.extend_from_slice(&block_align.to_le_bytes());
        out.extend_from_slice(&16u16.to_le_bytes());
        out.extend_from_slice(b"data");
        out.extend_from_slice(&data_len.to_le_bytes());
        for s in samples {
            out.extend_from_slice(&s.to_le_bytes());
        }
        out
    }

    #[test]
    fn parses_mono_s16_wav_and_resamples_stereo_48k() {
        let wav = make_wav_s16(16_000, 1, &[0, 16_384, -16_384, 32_767]);
        let (pcm, sr, ch) = parse_wav_bytes(&wav).unwrap();
        assert_eq!((sr, ch), (16_000, 1));
        assert_eq!(pcm.len(), 4);
        assert!((pcm[1] - 0.5).abs() < 1e-4);
        assert!((pcm[2] + 0.5).abs() < 1e-4);

        let stereo_48k: Vec<i16> = (0..480).flat_map(|_| [8192i16, 8192i16]).collect();
        let wav48 = make_wav_s16(48_000, 2, &stereo_48k);
        let (pcm16, sr, ch) = parse_wav_bytes(&wav48).unwrap();
        assert_eq!((sr, ch), (48_000, 2));
        assert_eq!(pcm16.len(), 160);
    }

    #[test]
    fn stream_resampler_48k_to_16k_preserves_length_and_continuity() {
        let mut rs = StreamResampler::new(48_000, 16_000);
        let block1: Vec<f32> = (0..960).map(|i| (i as f32 * 0.01).sin()).collect();
        let block2: Vec<f32> = (960..1920).map(|i| (i as f32 * 0.01).sin()).collect();
        let mut out = rs.push(&block1);
        out.extend(rs.push(&block2));
        assert!((out.len() as isize - 640).abs() <= 2);
        assert!(out[100].is_finite());
    }

    #[test]
    fn decodes_f32le_and_s16le_pcm() {
        let bytes: Vec<u8> = [0.25f32, -0.5f32]
            .iter()
            .flat_map(|s| s.to_le_bytes())
            .collect();
        assert_eq!(decode_pcm_bytes(&bytes, PcmFormat::F32le).unwrap(), vec![0.25, -0.5]);
        assert!(decode_pcm_bytes(&[1, 2, 3], PcmFormat::F32le).is_err());

        let s16: Vec<u8> = [16384i16, -16384i16]
            .iter()
            .flat_map(|s| s.to_le_bytes())
            .collect();
        assert_eq!(decode_pcm_bytes(&s16, PcmFormat::S16le).unwrap(), vec![0.5, -0.5]);
    }
}
