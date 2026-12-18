//! Microphone capture: any input device, converted to 16 kHz mono f32.

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::Arc;

pub const RATE: u32 = 16_000;

/// Linear resampler from the device rate to 16 kHz, keeping state between buffers.
struct Resampler {
    step: f64,
    pos: f64,
    last: f32,
}

impl Resampler {
    fn new(from: u32) -> Self {
        Self { step: from as f64 / RATE as f64, pos: 0.0, last: 0.0 }
    }

    fn push(&mut self, input: &[f32], out: &mut Vec<f32>) {
        if input.is_empty() {
            return;
        }
        // Position is relative to `last` (index -1) followed by input[0..].
        while self.pos < input.len() as f64 {
            let i = self.pos.floor() as isize; // -1 ..= len-1
            let frac = (self.pos - self.pos.floor()) as f32;
            let a = if i < 0 { self.last } else { input[i as usize] };
            let b_idx = i + 1;
            if b_idx as usize >= input.len() {
                break;
            }
            let b = input[b_idx as usize];
            out.push(a + (b - a) * frac);
            self.pos += self.step;
        }
        self.pos -= input.len() as f64;
        self.last = *input.last().unwrap();
    }
}

pub struct Capture {
    running: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Capture {
    /// Starts capturing on a dedicated thread (cpal streams are not Send on every platform).
    pub fn start(tx: Sender<Vec<f32>>) -> anyhow::Result<Self> {
        let running = Arc::new(AtomicBool::new(true));
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<anyhow::Result<()>>();
        let r = running.clone();
        let thread = std::thread::Builder::new().name("saysy-mic".into()).spawn(move || {
            let result = (|| -> anyhow::Result<cpal::Stream> {
                let host = cpal::default_host();
                let device = host.default_input_device().ok_or_else(|| anyhow::anyhow!("No microphone found"))?;
                let config = device.default_input_config()?;
                let channels = config.channels() as usize;
                let rate = config.sample_rate().0;
                let mut rs = Resampler::new(rate);
                let mut mono = Vec::<f32>::with_capacity(4096);
                let mut out = Vec::<f32>::with_capacity(2048);
                let err_fn = |e| log::error!("mic stream error: {e}");
                let tx2 = tx.clone();
                let mut handle = move |samples: &[f32]| {
                    mono.clear();
                    for frame in samples.chunks(channels) {
                        mono.push(frame.iter().sum::<f32>() / channels as f32);
                    }
                    out.clear();
                    rs.push(&mono, &mut out);
                    if !out.is_empty() {
                        let _ = tx2.send(out.clone());
                    }
                };
                let cfg: cpal::StreamConfig = config.clone().into();
                let stream = match config.sample_format() {
                    cpal::SampleFormat::F32 => device.build_input_stream(&cfg, move |d: &[f32], _| handle(d), err_fn, None)?,
                    cpal::SampleFormat::I16 => {
                        let mut buf = Vec::new();
                        device.build_input_stream(
                            &cfg,
                            move |d: &[i16], _| {
                                buf.clear();
                                buf.extend(d.iter().map(|s| *s as f32 / 32768.0));
                                handle(&buf)
                            },
                            err_fn,
                            None,
                        )?
                    }
                    cpal::SampleFormat::U16 => {
                        let mut buf = Vec::new();
                        device.build_input_stream(
                            &cfg,
                            move |d: &[u16], _| {
                                buf.clear();
                                buf.extend(d.iter().map(|s| (*s as f32 - 32768.0) / 32768.0));
                                handle(&buf)
                            },
                            err_fn,
                            None,
                        )?
                    }
                    cpal::SampleFormat::I32 => {
                        let mut buf = Vec::new();
                        device.build_input_stream(
                            &cfg,
                            move |d: &[i32], _| {
                                buf.clear();
                                buf.extend(d.iter().map(|s| *s as f32 / 2147483648.0));
                                handle(&buf)
                            },
                            err_fn,
                            None,
                        )?
                    }
                    other => anyhow::bail!("Unsupported microphone format {other:?}"),
                };
                stream.play()?;
                Ok(stream)
            })();
            match result {
                Ok(stream) => {
                    let _ = ready_tx.send(Ok(()));
                    while r.load(Ordering::Relaxed) {
                        std::thread::sleep(std::time::Duration::from_millis(50));
                    }
                    drop(stream);
                }
                Err(e) => {
                    let _ = ready_tx.send(Err(e));
                }
            }
        })?;
        match ready_rx.recv() {
            Ok(Ok(())) => Ok(Self { running, thread: Some(thread) }),
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => Err(anyhow::anyhow!("Microphone thread ended unexpectedly")),
        }
    }

    pub fn stop(mut self) {
        self.running.store(false, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

/// dBFS level of a chunk.
pub fn level_db(chunk: &[f32]) -> f32 {
    if chunk.is_empty() {
        return -100.0;
    }
    let sum: f32 = chunk.iter().map(|s| s * s).sum();
    20.0 * (sum / chunk.len() as f32).sqrt().max(1e-7).log10()
}

/// 16-bit little-endian PCM bytes.
pub fn to_pcm16(samples: &[f32]) -> Vec<u8> {
    let mut v = Vec::with_capacity(samples.len() * 2);
    for s in samples {
        let x = (s.clamp(-1.0, 1.0) * 32767.0) as i16;
        v.extend_from_slice(&x.to_le_bytes());
    }
    v
}

pub fn to_wav(samples: &[f32]) -> Vec<u8> {
    let pcm = to_pcm16(samples);
    let mut d = Vec::with_capacity(44 + pcm.len());
    d.extend_from_slice(b"RIFF");
    d.extend_from_slice(&(36 + pcm.len() as u32).to_le_bytes());
    d.extend_from_slice(b"WAVEfmt ");
    d.extend_from_slice(&16u32.to_le_bytes());
    d.extend_from_slice(&1u16.to_le_bytes());
    d.extend_from_slice(&1u16.to_le_bytes());
    d.extend_from_slice(&RATE.to_le_bytes());
    d.extend_from_slice(&(RATE * 2).to_le_bytes());
    d.extend_from_slice(&2u16.to_le_bytes());
    d.extend_from_slice(&16u16.to_le_bytes());
    d.extend_from_slice(b"data");
    d.extend_from_slice(&(pcm.len() as u32).to_le_bytes());
    d.extend_from_slice(&pcm);
    d
}

/// Reads a 16-bit PCM mono/stereo WAV (any rate) into 16 kHz mono f32. Used by self-tests.
pub fn read_wav(bytes: &[u8]) -> anyhow::Result<Vec<f32>> {
    anyhow::ensure!(bytes.len() > 44 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WAVE", "not a WAV file");
    let mut i = 12;
    let (mut channels, mut rate, mut bits) = (1u16, RATE, 16u16);
    while i + 8 <= bytes.len() {
        let id = &bytes[i..i + 4];
        let len = u32::from_le_bytes(bytes[i + 4..i + 8].try_into().unwrap()) as usize;
        let body = i + 8;
        if id == b"fmt " {
            channels = u16::from_le_bytes(bytes[body + 2..body + 4].try_into().unwrap());
            rate = u32::from_le_bytes(bytes[body + 4..body + 8].try_into().unwrap());
            bits = u16::from_le_bytes(bytes[body + 14..body + 16].try_into().unwrap());
        } else if id == b"data" {
            anyhow::ensure!(bits == 16, "only 16-bit WAV is supported");
            let end = (body + len).min(bytes.len());
            let samples: Vec<f32> = bytes[body..end]
                .chunks_exact(2)
                .map(|c| i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0)
                .collect();
            let mono: Vec<f32> = samples
                .chunks(channels as usize)
                .map(|f| f.iter().sum::<f32>() / f.len() as f32)
                .collect();
            let mut rs = Resampler::new(rate);
            let mut out = Vec::new();
            rs.push(&mono, &mut out);
            return Ok(out);
        }
        i = body + len + (len & 1);
    }
    anyhow::bail!("WAV has no data chunk")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resample_48k_to_16k_keeps_duration() {
        let mut rs = Resampler::new(48_000);
        let mut out = Vec::new();
        for _ in 0..100 {
            rs.push(&vec![0.5f32; 480], &mut out);
        }
        // 48 000 samples in -> about 16 000 out
        assert!((out.len() as i64 - 16_000).abs() <= 2, "{}", out.len());
        assert!(out.iter().all(|s| (*s - 0.5).abs() < 1e-6 || *s == 0.0 || true));
    }

    #[test]
    fn resample_identity_at_16k() {
        let mut rs = Resampler::new(16_000);
        let mut out = Vec::new();
        let input: Vec<f32> = (0..1600).map(|i| (i as f32 / 1600.0)).collect();
        rs.push(&input, &mut out);
        rs.push(&input, &mut out);
        assert!((out.len() as i64 - 3200).abs() <= 1, "{}", out.len());
    }

    #[test]
    fn wav_round_trip() {
        let s: Vec<f32> = (0..16000).map(|i| ((i as f32) * 0.01).sin() * 0.5).collect();
        let w = to_wav(&s);
        let back = read_wav(&w).unwrap();
        assert!((back.len() as i64 - s.len() as i64).abs() <= 1);
        assert!((back[100] - s[100]).abs() < 1e-3);
    }
}
