//! Microphone capture (`cpal`: CoreAudio on macOS, WASAPI in shared mode on Windows) for Vocal Retake.

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};

use crate::error::{CoreError, Result};

const MAX_CAPTURE_SAMPLES: usize = 48_000 * 600;

fn audio_err(what: &str, why: impl std::fmt::Display) -> CoreError {
    CoreError::InvalidAudio { message: format!("{what}: {why}") }
}

/// Live microphone capture running on a dedicated OS thread (`cpal::Stream` is `!Send` on Windows).
pub struct AudioInput {
    sample_rate: f64,
    peak: Arc<AtomicU32>,
    samples: Arc<Mutex<Vec<f32>>>,
    stop: Arc<AtomicBool>,
    stop_tx: Option<mpsc::Sender<()>>,
    thread: Option<JoinHandle<()>>,
}

impl std::fmt::Debug for AudioInput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "AudioInput({} Hz)", self.sample_rate)
    }
}

impl AudioInput {
    /// Opens the system default input device at its default format and starts capturing mono `f32` audio.
    pub fn start() -> Result<AudioInput> {
        let peak = Arc::new(AtomicU32::new(0));
        let samples = Arc::new(Mutex::new(Vec::<f32>::with_capacity(48_000 * 10)));
        let stop = Arc::new(AtomicBool::new(false));
        let (ready_tx, ready_rx) = mpsc::channel::<Result<f64>>();
        let (stop_tx, stop_rx) = mpsc::channel::<()>();

        let peak_t = peak.clone();
        let samples_t = samples.clone();
        let stop_t = stop.clone();

        let thread = thread::Builder::new()
            .name("aftertake-audio-input".into())
            .spawn(move || run_input_thread(ready_tx, stop_rx, peak_t, samples_t, stop_t))
            .map_err(|e| audio_err("the input thread could not be started", e))?;

        match ready_rx.recv() {
            Ok(Ok(sample_rate)) => Ok(AudioInput {
                sample_rate,
                peak,
                samples,
                stop,
                stop_tx: Some(stop_tx),
                thread: Some(thread),
            }),
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => {
                let _ = thread.join();
                Err(audio_err("no input device", "the input thread ended before opening the device"))
            }
        }
    }

    pub fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    /// Reads and resets the live input peak `[0, 1+]` for the meter.
    pub fn peak(&self) -> f32 {
        f32::from_bits(self.peak.swap(0, Ordering::Relaxed))
    }

    /// Stops capture cleanly and returns `(mono_samples, device_sample_rate)`.
    pub fn stop(mut self) -> (Vec<f32>, f64) {
        self.shutdown();
        let rate = self.sample_rate;
        let mut buf = self.samples.lock().unwrap_or_else(|e| e.into_inner());
        (std::mem::take(&mut *buf), rate)
    }

    fn shutdown(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(tx) = self.stop_tx.take() {
            let _ = tx.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Drop for AudioInput {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn run_input_thread(
    ready_tx: mpsc::Sender<Result<f64>>,
    stop_rx: mpsc::Receiver<()>,
    peak: Arc<AtomicU32>,
    samples: Arc<Mutex<Vec<f32>>>,
    stop: Arc<AtomicBool>,
) {
    let opened = open_input_stream(peak, samples, stop.clone());
    match opened {
        Ok((stream, sample_rate)) => {
            if let Err(e) = stream.play() {
                let _ = ready_tx.send(Err(audio_err("the input stream could not start", e)));
                return;
            }
            let _ = ready_tx.send(Ok(sample_rate));
            while !stop.load(Ordering::Acquire) {
                match stop_rx.recv_timeout(Duration::from_millis(25)) {
                    Ok(()) | Err(RecvTimeoutError::Disconnected) => break,
                    Err(RecvTimeoutError::Timeout) => {}
                }
            }
            drop(stream);
        }
        Err(e) => {
            let _ = ready_tx.send(Err(e));
        }
    }
}

fn open_input_stream(
    peak: Arc<AtomicU32>,
    samples: Arc<Mutex<Vec<f32>>>,
    stop: Arc<AtomicBool>,
) -> Result<(cpal::Stream, f64)> {
    let host = cpal::default_host();
    let device = host
        .default_input_device()
        .ok_or_else(|| audio_err("no input device", "the system has no microphone"))?;
    let supported = device
        .default_input_config()
        .map_err(|e| audio_err("the input device has no format", e))?;
    let sample_format = supported.sample_format();
    let config: cpal::StreamConfig = supported.into();
    let sample_rate = f64::from(config.sample_rate);
    let channels = usize::from(config.channels);
    if channels == 0 || !(sample_rate > 0.0) {
        return Err(audio_err("the input device has no format", format!("{channels}ch {sample_rate}Hz")));
    }

    use cpal::SampleFormat as F;
    let stream = match sample_format {
        F::F32 => build_in::<f32>(&device, config, channels, peak, samples, stop),
        F::F64 => build_in::<f64>(&device, config, channels, peak, samples, stop),
        F::I8 => build_in::<i8>(&device, config, channels, peak, samples, stop),
        F::I16 => build_in::<i16>(&device, config, channels, peak, samples, stop),
        F::I24 => build_in::<cpal::I24>(&device, config, channels, peak, samples, stop),
        F::I32 => build_in::<i32>(&device, config, channels, peak, samples, stop),
        F::I64 => build_in::<i64>(&device, config, channels, peak, samples, stop),
        F::U8 => build_in::<u8>(&device, config, channels, peak, samples, stop),
        F::U16 => build_in::<u16>(&device, config, channels, peak, samples, stop),
        F::U32 => build_in::<u32>(&device, config, channels, peak, samples, stop),
        F::U64 => build_in::<u64>(&device, config, channels, peak, samples, stop),
        other => Err(audio_err("the input device uses an unsupported sample format", other)),
    }?;
    Ok((stream, sample_rate))
}

fn build_in<T>(
    device: &cpal::Device,
    config: cpal::StreamConfig,
    channels: usize,
    peak: Arc<AtomicU32>,
    samples: Arc<Mutex<Vec<f32>>>,
    stop: Arc<AtomicBool>,
) -> Result<cpal::Stream>
where
    T: cpal::SizedSample,
    f32: cpal::FromSample<T>,
{
    device
        .build_input_stream(
            config,
            move |data: &[T], _: &cpal::InputCallbackInfo| {
                if stop.load(Ordering::Acquire) {
                    return;
                }
                let mut local_peak = 0.0f32;
                let mut out = samples.lock().unwrap_or_else(|e| e.into_inner());
                let room = MAX_CAPTURE_SAMPLES.saturating_sub(out.len());
                if room == 0 {
                    return;
                }
                for frame in data.chunks_exact(channels).take(room) {
                    let s = <f32 as cpal::FromSample<T>>::from_sample_(frame[0]);
                    local_peak = local_peak.max(s.abs());
                    out.push(s);
                }
                let prev = f32::from_bits(peak.load(Ordering::Relaxed));
                if local_peak > prev {
                    peak.store(local_peak.to_bits(), Ordering::Relaxed);
                }
            },
            move |_e: cpal::Error| {},
            None,
        )
        .map_err(|e| audio_err("the input stream could not be made", e))
}

/// Linear-interpolation resampler for mono capture / imported WAV stems.
pub fn resample_mono(samples: &[f32], from_rate: f64, to_rate: f64) -> Vec<f32> {
    if samples.is_empty() || !(from_rate > 0.0) || !(to_rate > 0.0) || (from_rate - to_rate).abs() < 0.5 {
        return samples.to_vec();
    }
    let ratio = to_rate / from_rate;
    let out_len = ((samples.len() as f64) * ratio).round().max(1.0) as usize;
    let mut out = Vec::with_capacity(out_len);
    let last = samples.len() - 1;
    for i in 0..out_len {
        let pos = (i as f64) / ratio;
        let idx = (pos.floor() as usize).min(last);
        let frac = (pos - idx as f64) as f32;
        let a = samples[idx];
        let b = samples[(idx + 1).min(last)];
        out.push(a + (b - a) * frac);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::resample_mono;

    #[test]
    fn resample_mono_handles_identity_and_rate_conversion() {
        let input: Vec<f32> = (0..441).map(|i| (i as f32) / 441.0).collect();
        assert_eq!(resample_mono(&input, 48_000.0, 48_000.0), input);
        let up = resample_mono(&input, 44_100.0, 48_000.0);
        assert_eq!(up.len(), 480);
        assert!((up[0] - input[0]).abs() < 1e-6);
        assert!((up[up.len() - 1] - input[input.len() - 1]).abs() < 0.01);
        assert!(resample_mono(&[], 44_100.0, 48_000.0).is_empty());
    }
}
