//! Where the player's sound goes: the system's output device, or nowhere (tests, CI, a scripted run).
//!
//! An [`Output`] owns a [`Chain`] (the mixer and what follows it) and calls it for each buffer the device
//! asks for. Two kinds:
//!
//! - [`DeviceOutput`]: the default output device through cpal: CoreAudio on a Mac, **WASAPI in shared
//!   mode** on Windows, at the device's own format (the chain converts the sample rate). It reports how far
//!   the device is behind (the output latency) with every buffer, and follows the device: when the default
//!   device changes (headphones plugged in, Bluetooth connecting) the stream is rerouted or rebuilt and the
//!   player rises again from silence (`RenderState::rearm_after_restart`), as the Mac app does on
//!   `AVAudioEngineConfigurationChange`.
//! - [`HeadlessOutput`]: no device. The caller pulls the audio ([`Output::pump`]), or a thread does at the
//!   pace of a clock. The same chain runs, so everything but the device itself is the real thing, and a
//!   machine without an audio device (a CI runner) can test playback to the sample.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};

use super::player::Chain;
use crate::error::{CoreError, Result};

/// What a device plays: its sample rate and how many channels a frame has.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct OutputFormat {
    pub sample_rate: f64,
    pub channels: usize,
}

/// Something happened to the device under a running stream.
#[derive(Debug, Clone, PartialEq)]
pub enum OutputEvent {
    /// The sound now goes to another device; the stream goes on.
    Rerouted,
    /// The stream had to be made again (another device, or another format of the same one).
    Rebuilt(OutputFormat),
    /// The stream is gone and could not be made again.
    Lost(String),
}

/// Which output a player makes on its first play.
#[derive(Debug, Clone, PartialEq)]
pub enum OutputKind {
    /// The system's default output device.
    Device,
    /// No device: the caller pulls the audio with `Player::pump`.
    Headless(OutputFormat),
    /// No device: a thread pulls the audio at the pace of the clock, as a device would.
    HeadlessClocked(OutputFormat),
}

/// Makes the chain for a device format (the player's; called again when a stream is rebuilt).
pub type MakeChain = Arc<dyn Fn(OutputFormat) -> Chain + Send + Sync>;
/// Told what happened to the device (the player rearms the render state here).
pub type OnEvent = Arc<dyn Fn(&OutputEvent) + Send + Sync>;

pub trait Output: Send {
    fn format(&self) -> OutputFormat;
    /// Starts calling the chain (a stream that is running stays running).
    fn start(&mut self) -> Result<()>;
    fn stop(&mut self);
    fn is_running(&self) -> bool;
    /// Headless only: `frames` frames pulled through the chain now, interleaved in the output's format.
    /// Silence while stopped, as a stopped device plays nothing.
    fn pump(&mut self, frames: usize) -> Option<Vec<f32>> {
        let mut out = vec![0.0f32; frames * self.format().channels];
        self.pump_into(&mut out).then_some(out)
    }
    /// Headless only: the same into a buffer of the caller's (whole frames), with nothing allocated on the
    /// way: what a device's callback does. False with a real device.
    fn pump_into(&mut self, _out: &mut [f32]) -> bool {
        false
    }
    /// Headless only: the device went away and another one, with this format, took its place.
    fn simulate_device_change(&mut self, _format: OutputFormat) -> bool {
        false
    }
}

pub fn open(kind: &OutputKind, make_chain: MakeChain, on_event: OnEvent) -> Result<Box<dyn Output>> {
    Ok(match kind {
        OutputKind::Device => Box::new(DeviceOutput::open(make_chain, on_event)?),
        OutputKind::Headless(format) => Box::new(HeadlessOutput::new(*format, make_chain, on_event, false)),
        OutputKind::HeadlessClocked(format) => Box::new(HeadlessOutput::new(*format, make_chain, on_event, true)),
    })
}

// MARK: no device

pub struct HeadlessOutput {
    format: OutputFormat,
    chain: Arc<Mutex<Chain>>,
    make_chain: MakeChain,
    on_event: OnEvent,
    running: Arc<AtomicBool>,
    clocked: bool,
    thread: Option<JoinHandle<()>>,
}

impl HeadlessOutput {
    pub fn new(format: OutputFormat, make_chain: MakeChain, on_event: OnEvent, clocked: bool) -> HeadlessOutput {
        let chain = Arc::new(Mutex::new(make_chain(format)));
        // taken once here: whatever a lock sets up the first time is not left for the first buffer
        drop(chain.lock());
        HeadlessOutput { format, chain, make_chain, on_event, running: Arc::new(AtomicBool::new(false)), clocked, thread: None }
    }

    fn stop_thread(&mut self) {
        self.running.store(false, Ordering::SeqCst);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Output for HeadlessOutput {
    fn format(&self) -> OutputFormat {
        self.format
    }

    fn start(&mut self) -> Result<()> {
        if self.running.swap(true, Ordering::SeqCst) || !self.clocked {
            return Ok(());
        }
        let (chain, running, format) = (self.chain.clone(), self.running.clone(), self.format);
        let spawned = thread::Builder::new().name("aftertake-headless-audio".into()).spawn(move || {
            // 10 ms buffers, as many as the clock says are due
            let block = (format.sample_rate / 100.0).round().max(1.0) as usize;
            let mut buf = vec![0.0f32; block * format.channels];
            let began = Instant::now();
            let mut done = 0u64;
            while running.load(Ordering::SeqCst) {
                let due = (began.elapsed().as_secs_f64() * format.sample_rate) as u64;
                if done + block as u64 > due {
                    thread::sleep(Duration::from_millis(2));
                    continue;
                }
                chain.lock().unwrap_or_else(|e| e.into_inner()).process(&mut buf, format.channels, None);
                done += block as u64;
            }
        });
        match spawned {
            Ok(t) => {
                self.thread = Some(t);
                Ok(())
            }
            Err(e) => {
                self.running.store(false, Ordering::SeqCst);
                Err(CoreError::InvalidAudio { message: format!("the audio thread could not be started: {e}") })
            }
        }
    }

    fn stop(&mut self) {
        self.stop_thread();
    }

    fn is_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    fn pump_into(&mut self, out: &mut [f32]) -> bool {
        if self.is_running() && !self.clocked {
            self.chain.lock().unwrap_or_else(|e| e.into_inner()).process(out, self.format.channels, None);
        } else {
            out.fill(0.0);
        }
        true
    }

    fn simulate_device_change(&mut self, format: OutputFormat) -> bool {
        // as a real device going away: the stream is made again for the new one, and the player is told
        let was_running = self.is_running();
        self.stop_thread();
        self.format = format;
        *self.chain.lock().unwrap_or_else(|e| e.into_inner()) = (self.make_chain)(format);
        (self.on_event)(&OutputEvent::Rebuilt(format));
        if was_running {
            let _ = self.start();
        }
        true
    }
}

impl Drop for HeadlessOutput {
    fn drop(&mut self) {
        self.stop_thread();
    }
}

// MARK: the system's device

enum Msg {
    Start(Sender<Result<()>>),
    Stop,
    /// from the stream's error callback
    Trouble(cpal::ErrorKind, String),
    Quit,
}

/// The default output device. The stream lives on a thread of its own, which also makes it again when the
/// device under it goes away: an error callback cannot rebuild the stream it is called from.
pub struct DeviceOutput {
    tx: Sender<Msg>,
    thread: Option<JoinHandle<()>>,
    format: Arc<Mutex<OutputFormat>>,
    running: Arc<AtomicBool>,
}

fn device_error(what: &str, e: impl std::fmt::Display) -> CoreError {
    CoreError::InvalidAudio { message: format!("{what}: {e}") }
}

/// Opens the default device at its own format and builds a stream that calls `chain`.
fn build_stream(make_chain: &MakeChain, tx: &Sender<Msg>) -> Result<(cpal::Stream, OutputFormat)> {
    let host = cpal::default_host();
    let device = host.default_output_device().ok_or_else(|| device_error("no output device", "the system has none"))?;
    let supported = device.default_output_config().map_err(|e| device_error("the output device has no format", e))?;
    let sample_format = supported.sample_format();
    let config: cpal::StreamConfig = supported.into();
    let format = OutputFormat { sample_rate: f64::from(config.sample_rate), channels: usize::from(config.channels) };
    if format.channels == 0 || !(format.sample_rate > 0.0) {
        return Err(device_error("the output device has no format", format!("{format:?}")));
    }
    let chain = make_chain(format);
    use cpal::SampleFormat as F;
    let stream = match sample_format {
        F::F32 => stream_of::<f32>(&device, config, chain, tx),
        F::F64 => stream_of::<f64>(&device, config, chain, tx),
        F::I8 => stream_of::<i8>(&device, config, chain, tx),
        F::I16 => stream_of::<i16>(&device, config, chain, tx),
        F::I24 => stream_of::<cpal::I24>(&device, config, chain, tx),
        F::I32 => stream_of::<i32>(&device, config, chain, tx),
        F::I64 => stream_of::<i64>(&device, config, chain, tx),
        F::U8 => stream_of::<u8>(&device, config, chain, tx),
        F::U16 => stream_of::<u16>(&device, config, chain, tx),
        F::U32 => stream_of::<u32>(&device, config, chain, tx),
        F::U64 => stream_of::<u64>(&device, config, chain, tx),
        other => Err(device_error("the output device wants samples this build does not write", other)),
    }?;
    Ok((stream, format))
}

fn stream_of<T>(device: &cpal::Device, config: cpal::StreamConfig, mut chain: Chain, tx: &Sender<Msg>) -> Result<cpal::Stream>
where
    T: cpal::SizedSample + cpal::FromSample<f32>,
{
    let channels = usize::from(config.channels);
    // the chain writes float32; made here, so the callback never allocates
    let mut scratch = vec![0.0f32; 4096 * channels];
    let err_tx = tx.clone();
    device
        .build_output_stream(
            config,
            move |data: &mut [T], info: &cpal::OutputCallbackInfo| {
                let stamp = info.timestamp();
                let behind = stamp.playback.saturating_duration_since(stamp.callback);
                let mut first = true;
                for piece in data.chunks_mut(scratch.len()) {
                    let s = &mut scratch[..piece.len()];
                    chain.process(s, channels, first.then_some(behind));
                    first = false;
                    for (d, v) in piece.iter_mut().zip(s.iter()) {
                        *d = T::from_sample(*v);
                    }
                }
            },
            move |e: cpal::Error| {
                let _ = err_tx.send(Msg::Trouble(e.kind(), e.to_string()));
            },
            None,
        )
        .map_err(|e| device_error("the output stream could not be made", e))
}

impl DeviceOutput {
    pub fn open(make_chain: MakeChain, on_event: OnEvent) -> Result<DeviceOutput> {
        let (tx, rx) = mpsc::channel::<Msg>();
        let (ready_tx, ready_rx) = mpsc::channel::<Result<OutputFormat>>();
        let format = Arc::new(Mutex::new(OutputFormat { sample_rate: 0.0, channels: 0 }));
        let running = Arc::new(AtomicBool::new(false));
        let (thread_tx, thread_format, thread_running) = (tx.clone(), format.clone(), running.clone());
        let thread = thread::Builder::new()
            .name("aftertake-audio-device".into())
            .spawn(move || device_thread(rx, thread_tx, ready_tx, make_chain, on_event, thread_format, thread_running))
            .map_err(|e| device_error("the audio thread could not be started", e))?;
        match ready_rx.recv() {
            Ok(Ok(_)) => Ok(DeviceOutput { tx, thread: Some(thread), format, running }),
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => Err(device_error("the audio thread stopped", "before the device was open")),
        }
    }
}

fn device_thread(rx: Receiver<Msg>, tx: Sender<Msg>, ready: Sender<Result<OutputFormat>>, make_chain: MakeChain, on_event: OnEvent, format: Arc<Mutex<OutputFormat>>, running: Arc<AtomicBool>) {
    let set_format = |f: OutputFormat| *format.lock().unwrap_or_else(|e| e.into_inner()) = f;
    let mut stream = match build_stream(&make_chain, &tx) {
        Ok((s, f)) => {
            set_format(f);
            let _ = ready.send(Ok(f));
            Some(s)
        }
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };
    // a stream made is not yet playing on every system: say so, then start it when asked
    if let Some(s) = &stream {
        let _ = s.pause();
    }
    while let Ok(msg) = rx.recv() {
        match msg {
            Msg::Quit => break,
            Msg::Stop => {
                if let Some(s) = &stream {
                    let _ = s.pause();
                }
                running.store(false, Ordering::SeqCst);
            }
            Msg::Start(reply) => {
                if stream.is_none() {
                    match build_stream(&make_chain, &tx) {
                        Ok((s, f)) => {
                            set_format(f);
                            stream = Some(s);
                        }
                        Err(e) => {
                            let _ = reply.send(Err(e));
                            continue;
                        }
                    }
                }
                let started = stream.as_ref().map_or(Ok(()), |s| s.play().map_err(|e| device_error("the output stream did not start", e)));
                running.store(started.is_ok(), Ordering::SeqCst);
                let _ = reply.send(started);
            }
            Msg::Trouble(kind, said) => match kind {
                // rerouted by the system (CoreAudio follows the default device): the stream goes on, but
                // mid-sound, so nothing from before goes on with it
                cpal::ErrorKind::DeviceChanged => on_event(&OutputEvent::Rerouted),
                // WASAPI never rebinds a stream: the default device changed, or this one went away or
                // changed its format. Made again on whatever is the default now
                cpal::ErrorKind::StreamInvalidated | cpal::ErrorKind::DeviceNotAvailable => {
                    let was_running = running.load(Ordering::SeqCst);
                    stream = None; // the old stream is closed before the new one opens
                    let mut made = Err(device_error("the output stream was lost", &said));
                    for attempt in 0..10 {
                        // a device that is just arriving is not ready at once
                        if attempt > 0 {
                            thread::sleep(Duration::from_millis(200));
                        }
                        made = build_stream(&make_chain, &tx);
                        if made.is_ok() {
                            break;
                        }
                    }
                    match made {
                        Ok((s, f)) => {
                            set_format(f);
                            on_event(&OutputEvent::Rebuilt(f));
                            let playing = was_running && s.play().map_err(|e| {
                                on_event(&OutputEvent::Lost(e.to_string()));
                            }).is_ok();
                            if !playing {
                                let _ = s.pause();
                            }
                            running.store(playing, Ordering::SeqCst);
                            stream = Some(s);
                        }
                        Err(e) => {
                            running.store(false, Ordering::SeqCst);
                            on_event(&OutputEvent::Lost(e.to_string()));
                        }
                    }
                }
                // a dropped buffer, no real-time priority: heard perhaps, but nothing to do about it here
                _ => {}
            },
        }
    }
    drop(stream);
    running.store(false, Ordering::SeqCst);
}

impl Output for DeviceOutput {
    fn format(&self) -> OutputFormat {
        *self.format.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn start(&mut self) -> Result<()> {
        let (reply, got) = mpsc::channel();
        self.tx.send(Msg::Start(reply)).map_err(|_| device_error("the audio thread stopped", "it cannot start the stream"))?;
        got.recv().map_err(|_| device_error("the audio thread stopped", "it did not answer"))?
    }

    fn stop(&mut self) {
        let _ = self.tx.send(Msg::Stop);
    }

    fn is_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }
}

impl Drop for DeviceOutput {
    fn drop(&mut self) {
        let _ = self.tx.send(Msg::Quit);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
