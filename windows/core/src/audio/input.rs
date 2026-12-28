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
const GAP: u8 = 8;

#[derive(Clone, Copy, Debug, Default)]
pub struct CaptureStatus(u8);

impl CaptureStatus {
    pub fn limit_reached(self) -> bool { self.0 & LIMIT != 0 }
    pub fn error(self) -> Option<&'static str> {
        if self.0 & STREAM_ERROR != 0 { Some("input stream failed") }
        else if self.0 & OVERFLOW != 0 { Some("input buffer overflow") }
        else if self.0 & GAP != 0 { Some("input samples were lost") }
        else { None }
    }
}

/// Whether the stream is over. A discontinuity or a refused thread priority is only a report: cpal still delivers
/// that packet and the ones after it. Some USB headsets report 25 or more discontinuities a second in WASAPI shared mode.
/// Whether samples were lost is for [`CaptureClock`] to say, with or without a report.
fn is_fatal_capture_error(kind: cpal::ErrorKind) -> bool {
    !matches!(kind, cpal::ErrorKind::Xrun | cpal::ErrorKind::RealtimeDenied)
}

/// Lost samples move the rest of a take ahead of the backing. Up to this much is let pass, for timestamps that wander: a few
/// of WASAPI's 10 ms packets, and still short of a voice that is plainly early.
const GAP_NS: i128 = 35_000_000;
/// A device's crystal may run slower than the clock by one part in this many (0.2 %).
const SKEW: i128 = 500;

/// Holds the device's capture times against the frames that came. It belongs to cpal's audio thread alone: a few
/// numbers, no lock, no allocation.
///
/// Lost time is measured from the least there has been, so one long gap and many short ones count alike, and neither a
/// late first packet nor a fast crystal hides any. cpal does not pass on WASAPI's "this timestamp is uncertain", so one
/// odd timestamp proves nothing, early or late: two in a row have to agree. Lost samples stay lost, so they do.
/// The first timestamp has none before it to agree with, so it is settled apart, in [`First`].
struct CaptureClock {
    rate: i128,
    /// Frames delivered so far, those of packets without a timestamp too.
    frames: i128,
    /// How late the last timestamp was for the frames before it, in ns from an arbitrary zero.
    previous: Option<i128>,
    /// The least any two timestamps in a row agreed on.
    least: i128,
    first: Option<First>,
}

/// The first timestamp, for as long as those after it are later than it by more than the tolerance. Samples were lost
/// right behind it, or it alone was early: capture times cannot say which. The times of the callbacks can, as WASAPI reads
/// them apart from the capture times. It is settled once both are on time for one packet, or either is twice in a row:
/// a single one may be the odd one.
struct First {
    capture: i128,
    callback: i128,
    /// Frames delivered up to the end of its packet.
    end: i128,
    /// Packets for which both were later by more than the tolerance.
    agreed: u32,
    /// The last capture time was on time.
    capture_ok_once: bool,
    /// The last callback that had a time was on time.
    callback_ok_once: bool,
}

impl CaptureClock {
    fn new(rate: cpal::SampleRate) -> Self {
        Self { rate: i128::from(rate.max(1)), frames: 0, previous: None, least: i128::MAX, first: None }
    }

    /// Takes the next packet's times and size: whether samples before it were lost.
    fn lost_samples(&mut self, time: cpal::InputStreamTimestamp, frames: usize) -> bool {
        if frames == 0 { return false; }
        let expected = self.frames * 1_000_000_000 * (SKEW + 1) / (self.rate * SKEW);
        self.frames += frames as i128;
        // ZERO: the host had no time for this packet
        let late = |at: cpal::StreamInstant| (at != cpal::StreamInstant::ZERO).then(|| at.as_nanos() as i128 - expected);
        let Some(capture) = late(time.capture) else { return false };
        let callback = late(time.callback);
        let Some(previous) = self.previous.replace(capture) else {
            self.first = callback.map(|callback| First {
                capture, callback, end: self.frames, agreed: 0, capture_ok_once: false, callback_ok_once: false,
            });
            return false;
        };
        self.least = self.least.min(previous.max(capture));
        previous.min(capture) - self.least > GAP_NS || self.lost_behind_the_first(capture, callback)
    }

    fn lost_behind_the_first(&mut self, capture: i128, callback: Option<i128>) -> bool {
        let Some(first) = &mut self.first else { return false };
        let capture_ok = capture - first.capture <= GAP_NS;
        let callback_ok = callback.map(|callback| callback - first.callback <= GAP_NS);
        let settled = if callback_ok == Some(true) { capture_ok || first.callback_ok_once } else { capture_ok && first.capture_ok_once };
        if settled {
            self.first = None;
            return false;
        }
        first.capture_ok_once = capture_ok;
        first.callback_ok_once = callback_ok.unwrap_or(first.callback_ok_once);
        if capture_ok || callback_ok != Some(false) { return false; }
        first.agreed += 1;
        // A callback that was only held up has caught up within 200 ms. Lost samples never do.
        first.agreed >= 2 && self.frames - first.end >= self.rate / 5
    }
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

    /// One packet of the device, on cpal's audio thread.
    fn receive<T: cpal::SizedSample>(&self, clock: &mut CaptureClock, data: &[T], channels: usize, info: &cpal::InputCallbackInfo)
    where f32: cpal::FromSample<T> {
        if self.flags.load(Ordering::Relaxed) != 0 { return; }
        if clock.lost_samples(info.timestamp(), data.len() / channels) {
            // The same as an overflow: the rest of this take would be out of sync. Stop accepting frames.
            self.flags.fetch_or(GAP, Ordering::Release);
            return;
        }
        self.push(data, channels);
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

    pub fn recorded_samples(&self) -> usize {
        self.ring.written.load(Ordering::Acquire)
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
    let mut clock = CaptureClock::new(config.sample_rate);
    device
        .build_input_stream(
            config,
            move |data: &[T], info: &cpal::InputCallbackInfo| ring.receive(&mut clock, data, channels, info),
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

/// A microphone for tests: packets go through the callbacks a real stream uses.
#[cfg(test)]
pub(crate) mod scripted {
    use super::*;

    /// 10 ms of mono at 48 kHz, what WASAPI's shared mode delivers.
    pub(crate) const PACKET: usize = 480;

    #[derive(Clone)]
    pub(crate) struct Packet {
        /// cpal reports an xrun right before it delivers this packet.
        pub(crate) xrun: bool,
        /// When its first sample was captured, in ns. 0: the host does not know.
        pub(crate) at: u64,
        /// When cpal calls back with it. 0: the host does not know.
        pub(crate) called: u64,
        pub(crate) data: Vec<f32>,
    }

    /// `signal` as a flawless device captures it, an hour after its clock began, each packet handed over when it is full.
    pub(crate) fn packets(signal: &[f32]) -> Vec<Packet> {
        signal.chunks(PACKET).enumerate().map(|(i, data)| {
            let at = 3_600_000_000_000 + i as u64 * 10_000_000;
            Packet { xrun: false, at, called: at + 10_000_000, data: data.to_vec() }
        }).collect()
    }

    pub(crate) fn info(at: u64, called: u64) -> cpal::InputCallbackInfo {
        let time = cpal::StreamInstant::from_nanos;
        cpal::InputCallbackInfo::new(cpal::InputStreamTimestamp { capture: time(at), callback: time(called) })
    }

    /// The device loses the packets `lost` picks by number: its clock goes on without them.
    pub(crate) fn lose(mut device: Vec<Packet>, lost: impl Fn(usize) -> bool) -> Vec<Packet> {
        let mut number = 0;
        device.retain(|p| {
            if p.data.is_empty() { return true; }
            number += 1;
            !lost(number - 1)
        });
        device
    }

    /// Up to `most` ns, repeatable and without a pattern.
    pub(crate) fn jitter(i: usize, most: u64) -> u64 { (i as u64 + 1).wrapping_mul(0x9E37_79B9_7F4A_7C15) % (most + 1) }

    impl AudioInput {
        /// Delivers these packets as they come: all at once from a list, one by one from a channel. Stopping waits for the last.
        pub(crate) fn scripted(packets: impl IntoIterator<Item = Packet> + Send + 'static) -> AudioInput {
            Self::scripted_at(48_000, packets)
        }

        pub(crate) fn scripted_at(rate: u32, packets: impl IntoIterator<Item = Packet> + Send + 'static) -> AudioInput {
            let ring = Arc::new(CaptureRing::new(RING_SIZE));
            let device = ring.clone();
            let thread = thread::spawn(move || {
                let mut clock = CaptureClock::new(rate);
                let mut samples = Vec::new();
                for Packet { xrun, at, called, data } in packets {
                    if xrun { device.record_error(cpal::ErrorKind::Xrun); }
                    device.receive(&mut clock, &data, 1, &info(at, called));
                    device.drain(&mut samples);
                }
                samples
            });
            AudioInput { sample_rate: f64::from(rate), ring, stop_tx: None, thread: Some(thread) }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::scripted::{info, jitter, lose, packets, Packet, PACKET};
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

    const LOST: Option<&str> = Some("input samples were lost");

    fn ramp(packets: usize) -> Vec<f32> { (0..packets * PACKET).map(|i| i as f32).collect() }

    /// What a take of these packets holds, and why it is refused if it is.
    fn capture(packets: Vec<Packet>) -> (Vec<f32>, Option<&'static str>) {
        let (samples, _, status) = AudioInput::scripted(packets).stop();
        (samples, status.error())
    }

    #[test]
    fn repeated_xruns_with_jitter_and_skew_lose_nothing() {
        let mut device = packets(&ramp(300));
        for (i, packet) in device.iter_mut().enumerate() {
            packet.xrun = true;
            packet.at += jitter(i, 9_000_000);
        }
        assert_eq!(capture(device), (ramp(300), None));

        // ten minutes, the longest take there is, on crystals up to 0.2 % off
        for skew_ppm in [-2_000i64, -100, 0, 100, 2_000] {
            let mut clock = CaptureClock::new(48_000);
            for i in 0..60_000usize {
                let at = (i as i64 * (10_000_000 + 10 * skew_ppm)) as u64 + 1_000_000_000;
                let time = info(at + jitter(i, 9_000_000), at + 10_000_000 + jitter(i + 1, 9_000_000)).timestamp();
                assert!(!clock.lost_samples(time, PACKET), "{skew_ppm} ppm, packet {i}");
            }
        }
    }

    #[test]
    fn a_long_gap_ends_a_capture_with_or_without_an_xrun() {
        for (xrun, wander) in [(true, 0), (false, 0), (true, 9_000_000), (false, 9_000_000)] {
            let mut device = packets(&ramp(300));
            for (i, packet) in device.iter_mut().enumerate() { packet.at += jitter(i, wander); }
            let mut device = lose(device, |i| (50..60).contains(&i)); // 100 ms at 0.5 s
            device[50].xrun = xrun;
            let (samples, error) = capture(device);
            assert_eq!(error, LOST, "xrun {xrun}, jitter {wander}");
            // one packet past the gap waits for the next to agree, and nothing after that is taken
            assert_eq!(samples, [&ramp(50)[..], &ramp(61)[60 * PACKET..]].concat());
        }
        // where the tolerance is
        assert_eq!(capture(lose(packets(&ramp(300)), |i| (100..103).contains(&i))).1, None, "30 ms");
        assert_eq!(capture(lose(packets(&ramp(300)), |i| (100..104).contains(&i))).1, LOST, "40 ms");
    }

    #[test]
    fn short_gaps_add_up_and_a_fast_crystal_does_not_hide_them() {
        // ten packets of 10 ms over three seconds, none of them reported
        let (samples, error) = capture(lose(packets(&ramp(300)), |i| i % 30 == 20));
        assert_eq!(error, LOST);
        assert!(samples.len() < 150 * PACKET, "found at the fourth, not at the end: {}", samples.len() / PACKET);

        // 0.2 % fast: after four minutes the frames are half a second ahead of the clock
        let mut device = packets(&ramp(24_300));
        let start = device[0].at;
        for (i, packet) in device.iter_mut().enumerate() {
            let at = packet.at - (packet.at - start) / 500;
            (packet.at, packet.called) = (at + jitter(i, 5_000_000), at + 10_000_000);
        }
        assert_eq!(capture(device.clone()).1, None);
        assert_eq!(capture(lose(device, |i| i >= 24_000 && i % 30 == 20)).1, LOST);
    }

    /// Three seconds of a flawless device, its times changed like this.
    fn with(change: impl Fn(usize, &mut Packet)) -> Vec<Packet> {
        let mut device = packets(&ramp(300));
        for (i, packet) in device.iter_mut().enumerate() { change(i, packet); }
        device
    }

    #[test]
    fn a_gap_right_behind_the_first_packet_ends_a_capture() {
        for (packets_lost, wander) in [(10, 0), (10, 9_000_000), (70, 0), (70, 9_000_000)] {
            for xrun in [true, false] {
                let device = with(|i, p| {
                    p.xrun = xrun && i == packets_lost + 1;
                    p.at += jitter(i, wander);
                    p.called += jitter(i + 7, wander);
                });
                let (samples, error) = capture(lose(device, |i| (1..=packets_lost).contains(&i)));
                assert_eq!(error, LOST, "{packets_lost} packets, xrun {xrun}, jitter {wander}");
                // it takes 200 ms to be sure, and the packet that makes it sure is not taken
                assert_eq!(samples, [&ramp(1)[..], &ramp(packets_lost + 20)[(packets_lost + 1) * PACKET..]].concat());
            }
        }
        // hidden by packets without a time, it is behind the first timestamp just the same
        assert_eq!(capture(lose(with(|i, p| if (1..80).contains(&i) { p.at = 0 }), |i| (50..60).contains(&i))).1, LOST);
        // and with only every third callback telling its time
        assert_eq!(capture(lose(with(|i, p| if i % 3 > 0 { p.called = 0 }), |i| (1..11).contains(&i))).1, LOST);
        // where the tolerance is
        assert_eq!(capture(lose(packets(&ramp(300)), |i| (1..4).contains(&i))).1, None, "30 ms");
        assert_eq!(capture(lose(packets(&ramp(300)), |i| (1..5).contains(&i))).1, LOST, "40 ms");
    }

    #[test]
    fn a_stray_timestamp_does_not_hide_a_gap_right_behind_the_first_packet() {
        type Stray = fn(&mut Packet);
        type FoundAt = fn(usize) -> usize;
        // The 20th packet makes it sure, or the next one if the 20th is the odd one. An odd capture time right behind the gap
        // agrees with the first one instead, and the gap is then found like any other, once two behind it agree.
        let (found, found_early) = (|nth| if nth == 20 { 21 } else { 20 }, |nth| match nth { 1 => 3, 20 => 21, _ => 20 });
        let cases: [(&str, usize, Stray, FoundAt); 5] = [
            ("100 ms, a capture time 80 ms early", 10, |p| p.at -= 80_000_000, found_early),
            ("100 ms, a callback 80 ms early", 10, |p| p.called -= 80_000_000, found),
            ("60 ms, a capture time 26 ms early", 6, |p| p.at -= 26_000_000, found),
            ("700 ms, a capture time from before the start", 70, |p| p.at = 1, found_early),
            ("700 ms, a callback from before the start", 70, |p| p.called = 1, found),
        ];
        for (what, packets_lost, stray, found) in cases {
            for (nth, xrun) in (1..=25).flat_map(|nth| [(nth, true), (nth, false)]) {
                let device = with(|i, p| {
                    p.xrun = xrun && i == packets_lost + 1;
                    if i == packets_lost + nth { stray(p); }
                });
                let (samples, error) = capture(lose(device.clone(), |i| (1..=packets_lost).contains(&i)));
                assert_eq!((error, samples.len() / PACKET), (LOST, found(nth)), "{what}, at packet {nth} behind the gap, xrun {xrun}");
                assert_eq!(capture(device), (ramp(300), None), "{what}, at packet {nth}, and nothing lost, xrun {xrun}");
            }
        }
        // nor do more of them, as long as no two in a row agree
        for (what, device) in [
            ("every other capture time", with(|i, p| if i % 2 == 1 { p.at -= 80_000_000 })),
            ("every other callback", with(|i, p| if i % 2 == 1 { p.called -= 80_000_000 })),
            ("a capture time, and the callback of the next packet", with(|i, p| match i { 17 => p.at -= 80_000_000, 18 => p.called -= 80_000_000, _ => () })),
        ] {
            assert_eq!(capture(lose(device, |i| (1..11).contains(&i))).1, LOST, "{what}");
        }
    }

    #[test]
    fn the_first_timestamp_is_settled_by_the_first_packets_that_can() {
        const EARLY: u64 = 100_000_000;
        let first_early = |i: usize, p: &mut Packet| if i == 0 { p.at -= EARLY };
        for (what, device, by) in [
            ("nothing odd", with(|_, _| ()), 1),
            ("the first one early", with(first_early), 2),
            ("four callbacks late", with(|i, p| if (1..5).contains(&i) { p.called += EARLY }), 2),
            ("every callback but the first late", with(|i, p| if i > 0 { p.called += EARLY }), 2),
            ("no callback times but the first", with(|i, p| if i > 0 { p.called = 0 }), 2),
            ("the first one early, 190 ms of callbacks late", with(|i, p| { first_early(i, p); if (1..20).contains(&i) { p.called += EARLY } }), 21),
            ("the first one early, every other callback without a time", with(|i, p| { first_early(i, p); if i % 2 == 1 { p.called = 0 } }), 4),
        ] {
            let mut clock = CaptureClock::new(48_000);
            let settled = device.iter().position(|p| {
                assert!(!clock.lost_samples(info(p.at, p.called).timestamp(), p.data.len()), "{what}");
                clock.first.is_none()
            });
            assert_eq!(settled, Some(by), "{what}");
        }
    }

    #[test]
    fn an_early_first_timestamp_or_late_callbacks_are_no_gap() {
        const EARLY: u64 = 100_000_000;
        let first_early = |i: usize, p: &mut Packet| if i == 0 { p.at -= EARLY };
        // the device's thread is held up, and then handed all there is at once
        let stalled = |i: usize, p: &mut Packet, until: usize| if i > 0 { p.called = p.called.max(3_600_000_000_000 + until as u64 * 10_000_000) };
        for (what, device) in [
            ("the first one early", with(first_early)),
            ("the first one early, by an hour", with(|i, p| if i == 0 { p.at = 1 })),
            ("the first callback late", with(|i, p| if i == 0 { p.called += EARLY })),
            ("four callbacks late", with(|i, p| if (1..5).contains(&i) { p.called += EARLY })),
            ("every callback but the first late", with(|i, p| if i > 0 { p.called += EARLY })),
            ("four callbacks late, the first one early", with(|i, p| { first_early(i, p); if (1..5).contains(&i) { p.called += EARLY } })),
            ("callbacks late once and again at 1 s, the first one early",
                with(|i, p| { first_early(i, p); if (1..5).contains(&i) || (100..105).contains(&i) { p.called += EARLY } })),
            ("190 ms of callbacks late, the first one early", with(|i, p| { first_early(i, p); if (1..20).contains(&i) { p.called += EARLY } })),
            ("190 ms of callbacks late but for one, the first one early",
                with(|i, p| { first_early(i, p); if (1..20).contains(&i) && i != 10 { p.called += EARLY } })),
            ("a stall of 180 ms, the first one early", with(|i, p| { first_early(i, p); stalled(i, p, 20) })),
            ("no callback times, the first one early", with(|i, p| { first_early(i, p); p.called = 0 })),
            ("no callback time at first, the first one early", with(|i, p| { first_early(i, p); if i == 0 { p.called = 0 } })),
            ("one late callback and no more, the first one early", with(|i, p| { first_early(i, p); if i == 1 { p.called += EARLY } else if i > 1 { p.called = 0 } })),
            ("one late callback after a second without times, the first one early",
                with(|i, p| { first_early(i, p); if (1..100).contains(&i) { p.at = 0 } else if i == 100 { p.called += EARLY } })),
        ] {
            assert_eq!(capture(device.clone()), (ramp(300), None), "{what}");
            assert_eq!(capture(lose(device, |i| (200..210).contains(&i))).1, LOST, "{what}, and 100 ms lost at 2 s");
        }
    }

    #[test]
    fn the_longest_take_and_the_farthest_times_fit_the_clock() {
        let (zero, last) = (cpal::StreamInstant::ZERO, cpal::StreamInstant::new(u64::MAX, 999_999_999));
        let times = [zero, cpal::StreamInstant::from_nanos(1), last];
        for frames in [0, MAX_CAPTURE_SAMPLES as i128] {
            for order in 0..3usize.pow(6) {
                let mut clock = CaptureClock { frames, ..CaptureClock::new(1) };
                for packet in 0..3 {
                    let pick = |n: u32| times[order / 3usize.pow(2 * packet + n) % 3];
                    clock.lost_samples(cpal::InputStreamTimestamp { capture: pick(0), callback: pick(1) }, MAX_CAPTURE_SAMPLES);
                }
            }
        }
    }

    #[test]
    fn odd_timestamps_are_no_gap_and_do_not_hide_one() {
        let empty = |at| Packet { xrun: true, at, called: at, data: Vec::new() };
        for (what, device, found) in [
            ("none at all", with(|_, p| p.at = 0), None),
            ("none at first", with(|i, p| if i < 40 { p.at = 0 }), LOST),
            ("none now and then", with(|i, p| if i % 7 < 3 { p.at = 0 }), LOST),
            ("a first one far off", with(|i, p| if i == 0 { p.at -= 500_000_000 }), LOST),
            ("a first one far ahead", with(|i, p| if i == 0 { p.at = u64::MAX }), LOST),
            ("one a little back", with(|i, p| if i == 100 { p.at -= 80_000_000 }), LOST),
            ("one from before the start", with(|i, p| if i == 100 { p.at = 1 }), LOST),
            ("one far ahead", with(|i, p| if i == 100 { p.at = u64::MAX }), LOST),
            ("every one twice", with(|i, p| p.at -= (i % 2) as u64 * 10_000_000), LOST),
            ("a clock that starts over", with(|i, p| if i >= 100 { p.at = i as u64 * 10_000_000 }), LOST),
            ("empty packets", with(|_, _| ()).into_iter().flat_map(|p| [empty(0), empty(u64::MAX), p]).collect(), LOST),
        ] {
            assert_eq!(capture(device.clone()), (ramp(300), None), "{what}");
            assert_eq!(capture(lose(device, |i| (200..210).contains(&i))).1, found, "{what}, and 100 ms lost at 2 s");
        }
    }

    #[test]
    fn a_gap_is_measured_in_frames_of_every_format_and_rate() {
        // three channels of i16, about 10 ms a packet, and one in ten lost: samples taken for frames would hide that.
        // Or ten of them right behind the first.
        let ways: [fn(usize) -> bool; 3] = [|_| false, |i| i % 10 == 9, |i| (1..11).contains(&i)];
        for (rate, size) in [(44_100u32, 448usize), (16_000, 160), (96_000, 1024), (192_000, 1920)] {
            let packets = rate as usize * 2 / size;
            for (way, lost) in ways.into_iter().enumerate() {
                let ring = CaptureRing::new(RING_SIZE);
                let mut clock = CaptureClock::new(rate);
                let mut out = Vec::new();
                for i in (0..packets).filter(|&i| !lost(i)) {
                    let at = |i: usize| 5_000_000_000 + (i * size) as u64 * 1_000_000_000 / u64::from(rate);
                    ring.receive(&mut clock, &vec![0i16; size * 3], 3, &info(at(i), at(i + 1)));
                    ring.drain(&mut out);
                }
                assert_eq!(ring.status().error(), LOST.filter(|_| way > 0), "{rate} Hz, way {way}");
                assert_eq!(out.len() == packets * size, way == 0);
                if way == 2 { assert_eq!(out.len(), (rate as usize / 5).div_ceil(size) * size, "200 ms of it"); }
            }
        }
    }

    #[test]
    fn a_capture_that_already_ended_is_not_ended_again() {
        let ring = CaptureRing::new(PACKET);
        let mut clock = CaptureClock::new(48_000);
        ring.flags.fetch_or(LIMIT, Ordering::Release);
        for (i, packet) in packets(&ramp(300)).into_iter().enumerate().filter(|(i, _)| !(50..60).contains(i)) {
            ring.receive(&mut clock, &packet.data, 1, &info(packet.at, packet.called));
            assert!(ring.status().limit_reached() && ring.status().error().is_none(), "a full take is kept, whatever comes after it: {i}");
        }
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
