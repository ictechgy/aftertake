//! Microphone capture (`cpal`: CoreAudio on macOS, WASAPI in shared mode on Windows) for Vocal Retake.

use std::sync::atomic::{AtomicU32, AtomicU8, AtomicUsize, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};

use crate::error::{CoreError, Result};

const MAX_CAPTURE_SAMPLES: usize = 48_000 * 600;

fn audio_err(what: &str, why: impl std::fmt::Display) -> CoreError {
    CoreError::InvalidAudio { message: format!("{what}: {why}") }
}

const RING_SIZE: usize = 1 << 16;
const STREAM_ERROR: u8 = 1;
const OVERFLOW: u8 = 2;
const LIMIT: u8 = 4;

#[derive(Clone, Copy, Debug, Default)]
pub struct CaptureStatus(u8);

impl CaptureStatus {
    pub fn limit_reached(self) -> bool { self.0 & LIMIT != 0 }
    pub fn error(self) -> Option<&'static str> {
        if self.0 & STREAM_ERROR != 0 { Some("input stream failed") }
        else if self.0 & OVERFLOW != 0 { Some("input buffer overflow") }
        else { None }
    }
}

/// Whether the stream is over. A discontinuity or a refused thread priority is only a report: cpal still delivers
/// that packet and the ones after it. Some USB headsets report 25 or more discontinuities a second in WASAPI shared mode.
fn is_fatal_capture_error(kind: cpal::ErrorKind) -> bool {
    !matches!(kind, cpal::ErrorKind::Xrun | cpal::ErrorKind::RealtimeDenied)
}

/// One cpal producer and one thread-owned consumer. Monotonic indices cannot wrap
/// during a capture (the write index is capped at MAX_CAPTURE_SAMPLES).
struct CaptureRing {
    slots: Box<[AtomicU32]>,
    read: AtomicUsize,
    written: AtomicUsize,
    peak: AtomicU32,
    flags: AtomicU8,
    xruns: AtomicUsize,
}

impl CaptureRing {
    fn new(capacity: usize) -> Self {
        Self {
            slots: (0..capacity).map(|_| AtomicU32::new(0)).collect(),
            read: AtomicUsize::new(0), written: AtomicUsize::new(0),
            peak: AtomicU32::new(0), flags: AtomicU8::new(0), xruns: AtomicUsize::new(0),
        }
    }

    fn status(&self) -> CaptureStatus { CaptureStatus(self.flags.load(Ordering::Acquire)) }

    /// Called on cpal's audio thread: no allocation, no lock.
    fn record_error(&self, kind: cpal::ErrorKind) {
        if is_fatal_capture_error(kind) {
            self.flags.fetch_or(STREAM_ERROR, Ordering::Release);
        } else if kind == cpal::ErrorKind::Xrun {
            self.xruns.fetch_add(1, Ordering::Relaxed);
        }
    }

    fn push<T: cpal::SizedSample>(&self, data: &[T], channels: usize)
    where f32: cpal::FromSample<T> {
        if self.flags.load(Ordering::Relaxed) != 0 { return; }
        let mut write = self.written.load(Ordering::Relaxed);
        let free = self.slots.len() - (write - self.read.load(Ordering::Acquire));
        let count = free.min(MAX_CAPTURE_SAMPLES - write);
        let mut peak = 0.0f32;
        for frame in data.chunks_exact(channels).take(count) {
            let mono = frame.iter().map(|&s| <f32 as cpal::FromSample<T>>::from_sample_(s)).sum::<f32>() / channels as f32;
            peak = peak.max(mono.abs());
            self.slots[write % self.slots.len()].store(mono.to_bits(), Ordering::Relaxed);
            write += 1;
        }
        self.peak.fetch_max(peak.to_bits(), Ordering::Relaxed);
        self.written.store(write, Ordering::Release);
        if write == MAX_CAPTURE_SAMPLES {
            self.flags.fetch_or(LIMIT, Ordering::Release);
        } else if data.len() / channels > free {
            // A gap would shift the rest of this take out of sync. Stop accepting frames.
            self.flags.fetch_or(OVERFLOW, Ordering::Release);
        }
    }

    fn drain(&self, samples: &mut Vec<f32>) {
        let read = self.read.load(Ordering::Relaxed);
        let end = self.written.load(Ordering::Acquire);
        samples.extend((read..end).map(|i| f32::from_bits(self.slots[i % self.slots.len()].load(Ordering::Relaxed))));
        self.read.store(end, Ordering::Release);
    }
}

/// The device thread owns both the non-Send stream and the growing take buffer.
pub struct AudioInput {
    sample_rate: f64,
    ring: Arc<CaptureRing>,
    stop_tx: Option<mpsc::Sender<()>>,
    thread: Option<JoinHandle<Vec<f32>>>,
}

impl std::fmt::Debug for AudioInput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "AudioInput({} Hz)", self.sample_rate)
    }
}

impl AudioInput {
    /// Opens the system default input device at its default format and starts capturing mono `f32` audio.
    pub fn start() -> Result<AudioInput> {
        let ring = Arc::new(CaptureRing::new(RING_SIZE));
        let (ready_tx, ready_rx) = mpsc::channel::<Result<f64>>();
        let (stop_tx, stop_rx) = mpsc::channel::<()>();
        let consumer = ring.clone();
        let thread = thread::Builder::new()
            .name("aftertake-audio-input".into())
            .spawn(move || run_input_thread(ready_tx, stop_rx, consumer))
            .map_err(|e| audio_err("the input thread could not be started", e))?;

        match ready_rx.recv() {
            Ok(Ok(sample_rate)) => Ok(AudioInput {
                sample_rate,
                ring,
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
        f32::from_bits(self.ring.peak.swap(0, Ordering::Relaxed))
    }

    pub fn status(&self) -> CaptureStatus { self.ring.status() }

    pub fn stop(mut self) -> (Vec<f32>, f64, CaptureStatus) {
        let captured = self.shutdown();
        (captured, self.sample_rate, self.status())
    }

    fn shutdown(&mut self) -> Vec<f32> {
        if let Some(tx) = self.stop_tx.take() { let _ = tx.send(()); }
        self.thread.take().map_or_else(Vec::new, |t| t.join().unwrap_or_else(|_| {
            self.ring.flags.fetch_or(STREAM_ERROR, Ordering::Release);
            Vec::new()
        }))
    }
}

impl Drop for AudioInput {
    fn drop(&mut self) { self.shutdown(); }
}

fn run_input_thread(ready: mpsc::Sender<Result<f64>>, stop: mpsc::Receiver<()>, ring: Arc<CaptureRing>) -> Vec<f32> {
    let mut samples = Vec::with_capacity(48_000 * 10);
    let opened = open_input_stream(ring.clone()).and_then(|(stream, rate)| {
        stream.play().map_err(|e| audio_err("the input stream could not start", e))?;
        Ok((stream, rate))
    });
    match opened {
        Ok((stream, rate)) => {
            let _ = ready.send(Ok(rate));
            while ring.flags.load(Ordering::Acquire) == 0 {
                ring.drain(&mut samples);
                if !matches!(stop.recv_timeout(Duration::from_millis(4)), Err(RecvTimeoutError::Timeout)) { break; }
            }
            drop(stream);
            ring.drain(&mut samples);
        }
        Err(e) => { let _ = ready.send(Err(e)); }
    }
    samples
}

fn open_input_stream(ring: Arc<CaptureRing>) -> Result<(cpal::Stream, f64)> {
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
        F::F32 => build_in::<f32>(&device, config, channels, ring),
        F::F64 => build_in::<f64>(&device, config, channels, ring),
        F::I8 => build_in::<i8>(&device, config, channels, ring),
        F::I16 => build_in::<i16>(&device, config, channels, ring),
        F::I24 => build_in::<cpal::I24>(&device, config, channels, ring),
        F::I32 => build_in::<i32>(&device, config, channels, ring),
        F::I64 => build_in::<i64>(&device, config, channels, ring),
        F::U8 => build_in::<u8>(&device, config, channels, ring),
        F::U16 => build_in::<u16>(&device, config, channels, ring),
        F::U32 => build_in::<u32>(&device, config, channels, ring),
        F::U64 => build_in::<u64>(&device, config, channels, ring),
        other => Err(audio_err("the input device uses an unsupported sample format", other)),
    }?;
    Ok((stream, sample_rate))
}

fn build_in<T>(
    device: &cpal::Device,
    config: cpal::StreamConfig,
    channels: usize,
    ring: Arc<CaptureRing>,
) -> Result<cpal::Stream>
where
    T: cpal::SizedSample,
    f32: cpal::FromSample<T>,
{
    let errors = ring.clone();
    device
        .build_input_stream(
            config,
            move |data: &[T], _: &cpal::InputCallbackInfo| ring.push(data, channels),
            move |err: cpal::Error| errors.record_error(err.kind()),
            None,
        )
        .map_err(|e| audio_err("the input stream could not be made", e))
}

/// Polyphase Blackman-windowed sinc. Scale the low-pass cutoff and kernel width
/// for downsampling and normalize each fractional phase for unity DC gain.
pub fn resample_mono(samples: &[f32], from_rate: f64, to_rate: f64) -> Vec<f32> {
    if samples.is_empty() || !(from_rate > 0.0 && to_rate > 0.0) || !from_rate.is_finite()
        || !to_rate.is_finite() || (from_rate - to_rate).abs() < 0.5 {
        return samples.to_vec();
    }
    const PHASES: usize = 1024;
    let ratio = to_rate / from_rate;
    let cutoff = if ratio < 1.0 { ratio * 0.94 } else { 1.0 };
    let radius = (32.0 / ratio.min(1.0)).ceil().min(256.0) as isize;
    let taps = (2 * radius) as usize;
    let mut table = vec![0.0f32; taps * PHASES];
    for (phase, weights) in table.chunks_exact_mut(taps).enumerate() {
        let mut sum = 0.0;
        for (j, w) in weights.iter_mut().enumerate() {
            let x = (j as isize + 1 - radius) as f64 - phase as f64 / PHASES as f64;
            let angle = std::f64::consts::PI * x;
            let window = angle / radius as f64;
            let sinc = if x == 0.0 { cutoff } else { (angle * cutoff).sin() / angle };
            *w = (sinc * (0.42 + 0.5 * window.cos() + 0.08 * (2.0 * window).cos())) as f32;
            sum += *w;
        }
        for w in weights { *w /= sum; }
    }
    let len = (samples.len() as f64 * ratio).round().clamp(1.0, MAX_CAPTURE_SAMPLES as f64) as usize;
    let mut out = Vec::with_capacity(len);
    for i in 0..len {
        let pos = i as f64 / ratio;
        let phase = (pos.fract() * PHASES as f64).round() as usize;
        let first = pos.floor() as isize + isize::from(phase == PHASES) + 1 - radius;
        let start = phase % PHASES * taps;
        let weights = &table[start..start + taps];
        let value = if first >= 0 && first as usize + taps <= samples.len() {
            samples[first as usize..].iter().zip(weights).map(|(s, w)| s * w).sum()
        } else {
            weights.iter().enumerate().map(|(j, w)| {
                samples[(first + j as isize).clamp(0, samples.len() as isize - 1) as usize] * w
            }).sum()
        };
        out.push(value);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ring_wraps_downmixes_all_channels_and_flags_overflow() {
        let ring = CaptureRing::new(3);
        let mut out = Vec::new();
        ring.push(&[0.0f32, 1.0, 0.0, -1.0], 2);
        ring.drain(&mut out);
        ring.push(&[0.0f32, 0.0, 0.75], 3);
        ring.push(&[0.125f32, 0.25, 0.5], 1);
        ring.drain(&mut out);
        assert_eq!(out, [0.5, -0.5, 0.25, 0.125, 0.25]);
        assert_eq!(ring.status().error(), Some("input buffer overflow"));
        assert_eq!(f32::from_bits(ring.peak.load(Ordering::Relaxed)), 0.5);
    }

    #[test]
    fn ring_transfers_ordered_frames_between_threads_and_reports_terminal_status() {
        let ring = Arc::new(CaptureRing::new(128));
        let producer = ring.clone();
        let writer = thread::spawn(move || {
            for i in 0..4096 {
                while i - producer.read.load(Ordering::Acquire) >= 128 { thread::yield_now(); }
                producer.push(&[i as f32], 1);
            }
        });
        let mut out = vec![];
        while !writer.is_finished() { ring.drain(&mut out); }
        writer.join().unwrap();
        ring.drain(&mut out);
        assert!(out.iter().copied().eq((0..4096).map(|i| i as f32)));
        ring.written.store(MAX_CAPTURE_SAMPLES - 1, Ordering::Relaxed);
        ring.read.store(MAX_CAPTURE_SAMPLES - 1, Ordering::Relaxed);
        ring.push(&[0.25f32, 0.5], 1);
        assert!(ring.status().limit_reached());
        ring.drain(&mut out);
        assert_eq!(out.len(), 4097);
        ring.flags.fetch_or(STREAM_ERROR, Ordering::Release);
        assert_eq!(ring.status().error(), Some("input stream failed"));
    }

    #[test]
    fn xruns_and_a_refused_priority_do_not_end_a_capture() {
        let ring = CaptureRing::new(64);
        let mut out = Vec::new();
        // cpal reports the discontinuity first and then delivers the packet it was seen on
        for i in 0..200 {
            ring.record_error(cpal::ErrorKind::Xrun);
            if i % 50 == 0 { ring.record_error(cpal::ErrorKind::RealtimeDenied); }
            assert_eq!(ring.status().error(), None);
            ring.push(&[i as f32, i as f32], 2);
            ring.drain(&mut out);
        }
        assert!(out.iter().copied().eq((0..200).map(|i| i as f32)), "every frame after an xrun is kept, in order");
        assert_eq!(ring.xruns.load(Ordering::Relaxed), 200, "RealtimeDenied is not an xrun");
        assert_eq!(ring.flags.load(Ordering::Relaxed), 0);
        assert!(!ring.status().limit_reached());
    }

    #[test]
    fn a_fatal_error_ends_a_capture_and_keeps_what_came_before() {
        use cpal::ErrorKind as E;
        for kind in [
            E::StreamInvalidated, E::DeviceNotAvailable, E::PermissionDenied, E::DeviceChanged, E::BackendError, E::Other,
            E::DeviceBusy, E::HostUnavailable, E::InvalidInput, E::ResourceExhausted, E::UnsupportedConfig, E::UnsupportedOperation,
        ] {
            assert!(is_fatal_capture_error(kind), "{kind:?}");
            let ring = CaptureRing::new(64);
            let mut out = Vec::new();
            ring.push(&[0.25f32, 0.5], 1);
            ring.record_error(E::Xrun);
            ring.record_error(kind);
            assert_eq!(ring.status().error(), Some("input stream failed"), "{kind:?}");
            ring.push(&[0.75f32], 1);
            ring.record_error(E::Xrun); // a later report does not clear it
            assert_eq!(ring.status().error(), Some("input stream failed"), "{kind:?}");
            ring.drain(&mut out);
            assert_eq!(out, [0.25, 0.5], "{kind:?}");
            assert_eq!(ring.xruns.load(Ordering::Relaxed), 2);
        }
        assert!(!is_fatal_capture_error(E::Xrun) && !is_fatal_capture_error(E::RealtimeDenied));
    }

    #[test]
    fn windowed_sinc_preserves_passband_and_rejects_aliases() {
        let tone = |rate: usize, hz: f32| (0..rate / 10)
            .map(|i| (std::f32::consts::TAU * hz * i as f32 / rate as f32).sin()).collect::<Vec<_>>();
        for rate in [44100, 96000] {
            let out = resample_mono(&tone(rate, 8000.0), rate as f64, 48000.0);
            let expected = tone(48000, 8000.0);
            assert!(out[128..4672].iter().zip(&expected[128..]).all(|(x, y)| (x - y).abs() < 0.003));
        }
        let rejected = resample_mono(&tone(96000, 32000.0), 96000.0, 48000.0);
        assert!(rejected[128..4672].iter().all(|x| x.abs() < 0.002));
    }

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
