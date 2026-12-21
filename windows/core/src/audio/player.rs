//! The player (`Player.swift`, the class): the control side of [`RenderState`], and the chain that turns
//! what it renders into what the device plays.
//!
//! ```text
//! RenderState ──► Stretch (speed < 1×) ──► BandEq (a band soloed) ──► Resampler (device rate ≠ song rate) ──► device
//!   song rate         song rate                 song rate                    device rate
//! ```
//!
//! Every control call is one short update under the render lock; audio a call takes out of the state (a
//! replaced source, tails that finished) is released after the lock is let go, never on the audio thread.

use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::dsp::{BandEq, Resampler, Stretch};
use super::output::{self, MakeChain, OnEvent, Output, OutputEvent, OutputFormat, OutputKind};
use super::pcm::Pcm;
use super::render::{LoopRange, RenderState, SLOT_COUNT, STEM_COUNT};

/// What the control side and the audio thread share without the render lock: plain numbers.
pub(crate) struct Controls {
    /// playback speed, as f32 bits
    rate: AtomicU32,
    band_on: AtomicBool,
    band_lo: AtomicU64,
    band_hi: AtomicU64,
    /// counts band changes, so the chain sets its filters up only when one happened
    band_gen: AtomicU32,
    /// how far the device is behind the buffer being filled, as the device last said (ns)
    device_latency_ns: AtomicU64,
    /// the stretch's own latency in frames (input side, output side); 0 with no stretch
    stretch_in: AtomicU32,
    stretch_out: AtomicU32,
    /// the converter's delay, in seconds, as f64 bits
    resample_delay: AtomicU64,
    /// 재생 위치 보정: added to the output latency (ms; a Bluetooth headset is later than it says)
    playhead_offset_ms: AtomicI64,
    /// plays, meters and moves the playhead with nothing coming out (a scripted run)
    silent: AtomicBool,
    /// how many times the device changed under the stream
    device_changes: AtomicU64,
    output_failed: AtomicBool,
    /// buffers the chain has filled
    callbacks: AtomicU64,
}

impl Controls {
    fn new() -> Controls {
        Controls {
            rate: AtomicU32::new(1.0f32.to_bits()),
            band_on: AtomicBool::new(false),
            band_lo: AtomicU64::new(0),
            band_hi: AtomicU64::new(0),
            band_gen: AtomicU32::new(0),
            device_latency_ns: AtomicU64::new(0),
            stretch_in: AtomicU32::new(0),
            stretch_out: AtomicU32::new(0),
            resample_delay: AtomicU64::new(0f64.to_bits()),
            playhead_offset_ms: AtomicI64::new(0),
            silent: AtomicBool::new(false),
            device_changes: AtomicU64::new(0),
            output_failed: AtomicBool::new(false),
            callbacks: AtomicU64::new(0),
        }
    }

    fn rate(&self) -> f32 {
        f32::from_bits(self.rate.load(Ordering::Relaxed))
    }

    fn band(&self) -> Option<(f64, f64)> {
        self.band_on.load(Ordering::Acquire).then(|| (f64::from_bits(self.band_lo.load(Ordering::Relaxed)), f64::from_bits(self.band_hi.load(Ordering::Relaxed))))
    }
}

/// The most frames worked on in one piece (what the scratch buffers are sized for).
const BLOCK: usize = 2048;
/// The most device frames handed to the converter in one go.
const OUT_BLOCK: usize = 256;

/// The song-rate half of the chain: the mixer, the stretch and the band filter.
struct Source {
    state: Arc<RenderState>,
    controls: Arc<Controls>,
    channels: usize,
    stretch: Option<Stretch>,
    stretching: bool,
    /// the fraction of an input frame the stretch has been asked for and not yet given
    owed: f64,
    eq: BandEq,
    band_seen: u32,
    in_l: Vec<f32>,
    in_r: Vec<f32>,
}

impl Source {
    fn render(&self, left: &mut [f32], right: &mut [f32]) {
        if self.channels >= 2 {
            self.state.render(left, Some(right));
        } else {
            self.state.render(left, None);
            right.copy_from_slice(left);
        }
    }

    /// Fills `left` and `right` (any length) with what is heard next, at the song's rate.
    fn fill(&mut self, left: &mut [f32], right: &mut [f32]) {
        let mut at = 0;
        while at < left.len() {
            let k = (left.len() - at).min(BLOCK);
            let (l, r) = (&mut left[at..at + k], &mut right[at..at + k]);
            let rate = self.controls.rate();
            match self.stretch.as_mut().filter(|_| rate < 1.0) {
                // 1×: the mixer's samples as they are
                None => {
                    self.stretching = false;
                    self.render(l, r);
                }
                Some(stretch) => {
                    if !self.stretching {
                        stretch.reset(); // nothing of the last time it was slow
                        self.stretching = true;
                        self.owed = 0.0;
                    }
                    self.owed += k as f64 * f64::from(rate);
                    let n_in = (self.owed.floor() as usize).min(k);
                    self.owed -= n_in as f64;
                    let (il, ir) = (&mut self.in_l[..n_in], &mut self.in_r[..n_in]);
                    if self.channels >= 2 {
                        self.state.render(il, Some(ir));
                    } else {
                        self.state.render(il, None);
                        ir.copy_from_slice(il);
                    }
                    stretch.process([il, ir], n_in, [l, r], k);
                }
            }
            let band_gen = self.controls.band_gen.load(Ordering::Acquire);
            if band_gen != self.band_seen {
                self.band_seen = band_gen;
                self.eq.set_band(self.controls.band());
            }
            self.eq.process(l, r);
            at += k;
        }
    }
}

/// The mixer and everything after it, for one device format. The output owns it and calls
/// [`Chain::process`] for each buffer; all its memory is made in [`Chain::new`].
pub struct Chain {
    source: ChainSource,
    controls: Option<Arc<Controls>>,
    resampler: Option<Resampler>,
    l: Vec<f32>,
    r: Vec<f32>,
    beat_lock_misses: AtomicU64,
}

enum ChainSource {
    Song(Box<Source>),
    Beat(crate::beat::SharedBeatMixer),
}

impl ChainSource {
    fn fill(&mut self, left: &mut [f32], right: &mut [f32], misses: &AtomicU64) {
        match self {
            ChainSource::Song(source) => source.fill(left, right),
            ChainSource::Beat(mixer) => {
                if let Ok(mut guard) = mixer.try_lock() {
                    guard.render_stereo(left, right);
                } else {
                    misses.fetch_add(1, Ordering::Relaxed);
                    left.fill(0.0);
                    right.fill(0.0);
                }
            }
        }
    }
}

impl Chain {
    fn new(state: Arc<RenderState>, controls: Arc<Controls>, sample_rate: f64, channels: usize, device: OutputFormat) -> Chain {
        // a stretch that cannot be made leaves the speed at 1×; a converter that cannot be made plays at the
        // device's rate unconverted (wrong pitch, but sound): both are told apart by the caller
        let stretch = Stretch::new(2, sample_rate).ok();
        controls.stretch_in.store(stretch.as_ref().map_or(0, |s| s.input_latency() as u32), Ordering::Relaxed);
        controls.stretch_out.store(stretch.as_ref().map_or(0, |s| s.output_latency() as u32), Ordering::Relaxed);
        let resampler = if device.sample_rate == sample_rate { None } else { Resampler::new(sample_rate, device.sample_rate).ok() };
        let delay = resampler.as_ref().map_or(0.0, |r| r.delay_frames() / sample_rate);
        controls.resample_delay.store(delay.to_bits(), Ordering::Relaxed);
        let mut eq = BandEq::new(sample_rate);
        eq.set_band(controls.band());
        let band_seen = controls.band_gen.load(Ordering::Acquire);
        Chain {
            source: ChainSource::Song(Box::new(Source { state, controls: controls.clone(), channels, stretch, stretching: false, owed: 0.0, eq, band_seen, in_l: vec![0.0; BLOCK], in_r: vec![0.0; BLOCK] })),
            controls: Some(controls),
            resampler,
            l: vec![0.0; OUT_BLOCK],
            r: vec![0.0; OUT_BLOCK],
            beat_lock_misses: AtomicU64::new(0),
        }
    }

    /// The same callback chain for a 48 kHz BeatMixer, with conversion to the device's sample rate.
    pub fn new_beat(mixer: crate::beat::SharedBeatMixer, device: OutputFormat) -> Chain {
        let source_rate = f64::from(crate::beat::schedule::SAMPLE_RATE);
        let resampler = if device.sample_rate == source_rate { None } else { Resampler::new(source_rate, device.sample_rate).ok() };
        Chain { source: ChainSource::Beat(mixer), controls: None, resampler, l: vec![0.0; OUT_BLOCK], r: vec![0.0; OUT_BLOCK], beat_lock_misses: AtomicU64::new(0) }
    }

    pub fn beat_lock_misses(&self) -> u64 {
        self.beat_lock_misses.load(Ordering::Relaxed)
    }

    /// Whether the song's rate is converted to the device's.
    pub fn converts(&self) -> bool {
        self.resampler.is_some()
    }

    /// Fills `out` (interleaved frames of `channels` samples) with what is heard next. `behind`: how far
    /// the device says this buffer is from the speakers. Called on the audio thread: it takes the render
    /// lock and allocates nothing.
    pub fn process(&mut self, out: &mut [f32], channels: usize, behind: Option<Duration>) {
        if let Some(controls) = &self.controls {
            if let Some(d) = behind {
                controls.device_latency_ns.store(d.as_nanos().min(u128::from(u64::MAX)) as u64, Ordering::Relaxed);
            }
            controls.callbacks.fetch_add(1, Ordering::Relaxed);
        }
        let silent = self.controls.as_ref().is_some_and(|c| c.silent.load(Ordering::Relaxed));
        if channels == 0 {
            return;
        }
        // At the native Beat rate the unified mixer can fill the device directly. Bound
        // each render lock to the same block size as the rate-converted path.
        if self.resampler.is_none() {
            if let ChainSource::Beat(mixer) = &self.source {
                for block in out.chunks_mut(OUT_BLOCK.saturating_mul(channels)) {
                    if let Ok(mut guard) = mixer.try_lock() {
                        guard.render_interleaved(block, channels);
                    } else {
                        self.beat_lock_misses.fetch_add(1, Ordering::Relaxed);
                        block.fill(0.0);
                    }
                }
                return;
            }
        }
        let frames = out.len() / channels;
        let mut done = 0;
        while done < frames {
            let m = (frames - done).min(OUT_BLOCK);
            let (l, r) = (&mut self.l[..m], &mut self.r[..m]);
            let source = &mut self.source;
            let misses = &self.beat_lock_misses;
            match self.resampler.as_mut() {
                Some(rs) => rs.process(l, r, &mut |il, ir| source.fill(il, ir, misses)),
                None => source.fill(l, r, misses),
            }
            for i in 0..m {
                let frame = &mut out[(done + i) * channels..(done + i + 1) * channels];
                if silent {
                    frame.fill(0.0);
                } else if channels == 1 {
                    frame[0] = (l[i] + r[i]) * 0.5;
                } else {
                    frame[0] = l[i];
                    frame[1] = r[i];
                    frame[2..].fill(0.0); // a device with more speakers than the song has channels
                }
            }
            done += m;
        }
        out[frames * channels..].fill(0.0);
    }
}

/// The player: sources in slots, one of them (or a difference) heard, at a place, perhaps round a loop.
pub struct Player {
    state: Arc<RenderState>,
    controls: Arc<Controls>,
    sample_rate: f64,
    channels: usize,
    kind: OutputKind,
    /// Made on the first play: until then nothing holds the output device (opening a project, or a test
    /// that makes many players, never binds one).
    output: Mutex<Option<Box<dyn Output>>>,
    /// why the device could not be opened or started, the last time it was tried
    output_error: Arc<Mutex<Option<String>>>,
}

impl Player {
    /// A player for sources at `sample_rate` with `channels` channels (more than two play as two), heard
    /// through the system's default output device.
    pub fn new(sample_rate: f64, channels: usize) -> Player {
        Player::with_output(sample_rate, channels, OutputKind::Device)
    }

    pub fn with_output(sample_rate: f64, channels: usize, kind: OutputKind) -> Player {
        let state = Arc::new(RenderState::new());
        state.with(|s| {
            s.fade_frames = ((sample_rate * 0.005) as i64).max(1);
            s.ramp_frames = ((sample_rate * 0.010) as i64).max(1);
            s.seam_frames = ((sample_rate * 0.010) as i64).max(1);
            s.end_frames = ((sample_rate * 0.010) as i64).max(1);
        });
        Player { state, controls: Arc::new(Controls::new()), sample_rate, channels: channels.clamp(1, 2), kind, output: Mutex::new(None), output_error: Arc::default() }
    }

    pub fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    /// The render state itself (tests, and the transport's snapshot).
    pub fn state(&self) -> &Arc<RenderState> {
        &self.state
    }

    fn output(&self) -> std::sync::MutexGuard<'_, Option<Box<dyn Output>>> {
        self.output.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The chain for a device format, as an output asks for it.
    fn chain_maker(&self) -> MakeChain {
        let (state, controls, sample_rate, channels) = (self.state.clone(), self.controls.clone(), self.sample_rate, self.channels);
        Arc::new(move |device| Chain::new(state.clone(), controls.clone(), sample_rate, channels, device))
    }

    /// What happens when the device changes under the stream: it stopped mid-sound and maybe mid-fade.
    /// Nothing from before goes on (paused too: a fade left over would sound at the next play); playing
    /// rises again from silence, since starting again at full level clicks.
    fn event_handler(&self) -> OnEvent {
        let (state, controls) = (self.state.clone(), self.controls.clone());
        let error = self.output_error.clone();
        Arc::new(move |event| {
            if let OutputEvent::Lost(reason) = event {
                *error.lock().unwrap_or_else(|e| e.into_inner()) = Some(reason.clone());
                state.with(|s| s.pause(0));
                controls.output_failed.store(true, Ordering::Release);
            } else {
                let gone = state.with(|s| s.rearm_after_restart());
                drop(gone); // their audio is released here, after the lock
            }
            controls.device_latency_ns.store(0, Ordering::Relaxed);
            controls.device_changes.fetch_add(1, Ordering::Relaxed);
        })
    }

    /// Opens the output lazily. A new play request retries a failed device.
    fn start_output(&self) {
        let mut out = self.output();
        *self.output_error.lock().unwrap_or_else(|e| e.into_inner()) = None;
        self.controls.output_failed.store(false, Ordering::Release);
        let mut problem = None;
        if out.is_none() {
            match output::open(&self.kind, self.chain_maker(), self.event_handler()) {
                Ok(o) => *out = Some(o),
                Err(e) => problem = Some(e.to_string()),
            }
        }
        if let Some(o) = out.as_mut() {
            if !o.is_running() {
                if let Err(e) = o.start() {
                    problem = Some(e.to_string());
                }
            }
        }
        if problem.is_some() {
            *self.output_error.lock().unwrap_or_else(|e| e.into_inner()) = problem;
            self.controls.output_failed.store(true, Ordering::Release);
        }
    }

    pub(crate) fn take_output_failure(&self) -> bool {
        self.controls.output_failed.swap(false, Ordering::AcqRel)
    }

    /// Why nothing is heard, when the output device could not be opened or started at the last play.
    pub fn output_error(&self) -> Option<String> {
        self.output_error.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// The device's format, once the output is open.
    pub fn output_format(&self) -> Option<OutputFormat> {
        self.output().as_ref().map(|o| o.format())
    }

    /// How many times the device changed under the stream since the player was made.
    pub fn device_changes(&self) -> u64 {
        self.controls.device_changes.load(Ordering::Relaxed)
    }

    /// Buffers filled so far (whether the device is really asking).
    pub fn callbacks(&self) -> u64 {
        self.controls.callbacks.load(Ordering::Relaxed)
    }

    /// Headless: `frames` device frames pulled now, interleaved. `None` with a real device, or before the
    /// first play.
    pub fn pump(&self, frames: usize) -> Option<Vec<f32>> {
        self.output().as_mut().and_then(|o| o.pump(frames))
    }

    /// Headless: the same into the caller's buffer (whole interleaved frames), allocating nothing: what a
    /// device's callback does. False with a real device, or before the first play.
    pub fn pump_into(&self, out: &mut [f32]) -> bool {
        self.output().as_mut().is_some_and(|o| o.pump_into(out))
    }

    /// Headless: the device went away and one with this format took its place.
    pub fn simulate_device_change(&self, format: OutputFormat) -> bool {
        self.output().as_mut().is_some_and(|o| o.simulate_device_change(format))
    }

    /// Plays, meters and moves the playhead with nothing coming out of the speakers.
    pub fn set_silent(&self, silent: bool) {
        self.controls.silent.store(silent, Ordering::Relaxed);
    }

    /// 재생 위치 보정: added to what the device says its latency is (a Bluetooth headset is later than it
    /// reports; negative for a device that is earlier).
    pub fn set_playhead_offset_ms(&self, ms: i64) {
        self.controls.playhead_offset_ms.store(ms.clamp(-2000, 2000), Ordering::Relaxed);
    }

    pub fn playhead_offset_ms(&self) -> i64 {
        self.controls.playhead_offset_ms.load(Ordering::Relaxed)
    }

    /// Seconds between a buffer being filled and its sound: what the device reports, the playhead offset,
    /// and what the chain itself holds back (the converter, and the stretch while it is on).
    pub fn output_latency(&self) -> f64 {
        if self.output().is_none() {
            return 0.0;
        }
        let c = &self.controls;
        let mut out = c.device_latency_ns.load(Ordering::Relaxed) as f64 / 1e9 + c.playhead_offset_ms.load(Ordering::Relaxed) as f64 / 1000.0 + f64::from_bits(c.resample_delay.load(Ordering::Relaxed));
        let rate = f64::from(self.rate());
        if rate < 1.0 {
            out += (f64::from(c.stretch_out.load(Ordering::Relaxed)) + f64::from(c.stretch_in.load(Ordering::Relaxed)) / rate) / self.sample_rate;
        }
        out.max(0.0)
    }

    /// Source frames between the render position and the speakers: the output latency, scaled by the speed
    /// (at half speed the output's latency covers half as much of the song).
    pub fn latency_frames(&self) -> i64 {
        (self.output_latency() * self.sample_rate * f64::from(self.rate())) as i64
    }

    /// Playback speed (0.25 to 1). The pitch stays. At 1 the stretch is out of the way altogether.
    pub fn rate(&self) -> f32 {
        self.controls.rate()
    }

    pub fn set_rate(&self, rate: f32) {
        let r = if rate.is_nan() { 1.0 } else { rate.clamp(0.25, 1.0) };
        self.controls.rate.store(r.to_bits(), Ordering::Relaxed);
    }

    // MARK: control

    pub fn set_source(&self, slot: usize, pcm: Option<Pcm>) {
        assert!(slot < SLOT_COUNT, "slot {slot}");
        let mut old = pcm;
        let done = self.state.with(|s| {
            s.replace_source(slot, &mut old);
            s.take_finished_tails()
        });
        // the replaced mapping, and audio only finished tails held, are released here, outside the lock
        drop((old, done));
    }

    pub fn source(&self, slot: usize) -> Option<Pcm> {
        self.state.with(|s| s.sources.get(slot).cloned().flatten())
    }

    /// Hear only `band` (Hz), or everything with `None`.
    pub fn set_band(&self, band: Option<(f64, f64)>) {
        let c = &self.controls;
        if let Some((lo, hi)) = band {
            c.band_lo.store(lo.to_bits(), Ordering::Relaxed);
            c.band_hi.store(hi.to_bits(), Ordering::Relaxed);
        }
        c.band_on.store(band.is_some(), Ordering::Release);
        c.band_gen.fetch_add(1, Ordering::Release);
    }

    /// The band heard alone, as the filters have it (their edges kept inside what the sample rate allows).
    pub fn soloed_band(&self) -> Option<(f64, f64)> {
        let (lo, hi) = self.controls.band()?;
        let (hp, lp) = super::dsp::band_edges(lo, hi, self.sample_rate);
        let edge = 2.0f64.powf(1.0 / 6.0);
        Some((f64::from(hp) * edge, f64::from(lp) / edge))
    }

    pub fn is_playing(&self) -> bool {
        self.state.with(|s| s.playing)
    }

    pub fn play(&self) {
        self.start_output();
        if self.output_error.lock().unwrap_or_else(|e| e.into_inner()).is_none() {
            self.state.with(|s| s.start());
        }
    }

    /// Stops where the listener is (the render position minus output latency), so play resumes there.
    pub fn pause(&self) {
        let lat = self.latency_frames();
        let done = self.state.with(|s| {
            let d = s.take_finished_tails();
            s.pause(lat);
            d
        });
        drop(done); // released after the lock
    }

    /// A time in seconds as a frame: the nearest, so a frame shown as seconds comes back as itself
    /// (truncating, the end of a song came back one frame short and Play there played one silent frame).
    fn frame(&self, seconds: f64) -> i64 {
        ((seconds * self.sample_rate).round() as i64).max(0)
    }

    fn loop_frames(&self, range: Option<(f64, f64)>) -> Option<LoopRange> {
        range.and_then(|(a, b)| (b - a > 0.02).then(|| LoopRange::new(self.frame(a), self.frame(b))))
    }

    pub fn seek(&self, seconds: f64) {
        let f = self.frame(seconds);
        let done = self.state.with(|s| {
            let d = s.take_finished_tails();
            s.jump(f);
            d
        });
        drop(done);
    }

    /// A switch, a move and its loop in one step (opening a marker while a fix of another plays, listening
    /// at a place from R): what was heard fades out at the old place only. A render between a separate
    /// switch and move played the tap switched to at the old place, or the tap left at the new place with
    /// its old level. With `gains` (loudness match), the levels worked out for the new place go in once the
    /// old place's tail has taken its own. `tap` none: a move with no switch; `range` none: no loop.
    /// Returns whether the switch was made (no audio for that tap: the move is made all the same).
    pub fn seek_with(&self, seconds: f64, range: Option<(f64, f64)>, tap: Option<usize>, gains: Option<&[f32]>) -> bool {
        let f = self.frame(seconds);
        let new = self.loop_frames(range);
        let lat = self.latency_frames();
        let (ok, done) = self.state.with(|s| {
            let d = s.take_finished_tails();
            let mut ok = false;
            if let Some(tap) = tap {
                if s.has(tap) {
                    s.switch_to(tap);
                    ok = true;
                }
            }
            let before = s.position;
            s.move_to(f, new, lat);
            if let Some(g) = gains {
                s.install_gains(g, s.position != before);
            }
            (ok, d)
        });
        drop(done);
        ok
    }

    /// Back at a range (an open marker, from elsewhere) with its loop, and a switch (none: no switch), in
    /// one step: playback outside the range moves to its start, judged where the player renders (the
    /// cursor shown lags it), and what was heard fades out at the old place only. A range too short to loop
    /// still moves there. `gains` as for [`Player::seek_with`].
    pub fn return_to(&self, range: (f64, f64), tap: Option<usize>, gains: Option<&[f32]>) -> bool {
        let (lo, hi) = (self.frame(range.0), self.frame(range.1));
        let new = self.loop_frames(Some(range));
        let lat = self.latency_frames();
        let (ok, done) = self.state.with(|s| {
            let d = s.take_finished_tails();
            let mut ok = false;
            if let Some(tap) = tap {
                if s.has(tap) {
                    s.switch_to(tap);
                    ok = true;
                }
            }
            let before = s.position;
            s.return_to(lo, hi, new, lat);
            if let Some(g) = gains {
                s.install_gains(g, s.position != before);
            }
            (ok, d)
        });
        drop(done);
        ok
    }

    /// Switch what is heard (a slot, or `removed(slot)`). Crossfades over 5 ms; false when there is no audio.
    pub fn set_active(&self, tap: usize) -> bool {
        let (ok, done) = self.state.with(|s| {
            let d = s.take_finished_tails();
            if !s.has(tap) {
                return (false, d);
            }
            s.switch_to(tap);
            (true, d)
        });
        drop(done);
        ok
    }

    pub fn active(&self) -> usize {
        self.state.with(|s| s.active)
    }

    /// Whether a crossfade still reads this slot on its way out.
    pub fn fades_out(&self, slot: usize) -> bool {
        self.state.with(|s| s.fade_left > 0 && super::render::uses(s.previous, slot))
    }

    /// What is heard was copied to another slot (the same audio): hear it from there. No crossfade, as
    /// nothing changes; a fade already running goes on.
    pub fn move_active(&self, tap: usize) -> bool {
        self.state.with(|s| {
            if !s.has(tap) {
                return false;
            }
            s.move_active(tap);
            true
        })
    }

    pub fn set_loop(&self, range: Option<(f64, f64)>) {
        let new = self.loop_frames(range);
        let lat = self.latency_frames();
        let done = self.state.with(|s| {
            let d = s.take_finished_tails();
            s.change_loop(new, lat);
            d
        });
        drop(done);
    }

    /// The loop playback goes round, in seconds.
    pub fn loop_range(&self) -> Option<(f64, f64)> {
        self.state.with(|s| s.loop_).map(|l| (l.lo as f64 / self.sample_rate, l.hi as f64 / self.sample_rate))
    }

    /// A slot's level (loudness match). The slot playing glides to it over a few ms (a step would click);
    /// any other takes it at once.
    pub fn set_gain(&self, slot: usize, gain: f32) {
        assert!(slot < SLOT_COUNT, "slot {slot}");
        self.state.with(|s| {
            if s.gains[slot] == gain {
                return;
            }
            s.gains[slot] = gain;
            if slot == s.active {
                s.level_from = s.gain_now[slot]; // over the switch fade's length, from the level heard now
                s.level_left = s.fade_frames;
            } else {
                s.gain_now[slot] = gain;
            }
        })
    }

    // MARK: stems (악기별 듣기)

    pub fn set_stem(&self, i: usize, pcm: Option<Pcm>) {
        assert!(i < STEM_COUNT, "stem {i}");
        let mut old = pcm;
        self.state.with(|s| std::mem::swap(&mut old, &mut s.stems[i]));
        drop(old);
    }

    pub fn stem(&self, i: usize) -> Option<Pcm> {
        self.state.with(|s| s.stems.get(i).cloned().flatten())
    }

    /// What is heard becomes `base · tap + Σ coef[i] · stem[i]`. Normal: base 1, all 0. Hearing some parts
    /// (만 듣기, or every part but some for 빼기): base 0, those parts 1. Changes glide over 5 ms. A removed
    /// tap (what a fix took out) is never mixed with stems.
    pub fn set_stem_mix(&self, base: f32, coefs: &[f32]) {
        self.state.with(|s| s.set_stem_mix(base, coefs))
    }

    /// Seconds of the audio now leaving the speakers (render position minus output latency).
    pub fn current_time(&self) -> f64 {
        let lat = self.latency_frames();
        let pos = self.state.with(|s| if s.playing { s.heard(lat) } else { s.position });
        pos as f64 / self.sample_rate
    }
}

impl Drop for Player {
    fn drop(&mut self) {
        // the stream first (its thread is joined), then the audio it read
        let out = self.output().take();
        drop(out);
    }
}

/// The player's tests that need the chain or an output (`RenderState`'s own are in `render_tests.rs`).
#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::render::removed;

    const SR: f64 = 48000.0;

    fn headless(rate: f64) -> Player {
        Player::with_output(SR, 2, OutputKind::Headless(OutputFormat { sample_rate: rate, channels: 2 }))
    }

    fn stereo(values: &[f32]) -> Pcm {
        Pcm::from_samples(2, SR, values.iter().flat_map(|v| [*v, *v]).collect()).unwrap()
    }

    fn left(interleaved: &[f32]) -> Vec<f32> {
        interleaved.chunks(2).map(|f| f[0]).collect()
    }

    fn ramp(n: usize) -> Vec<f32> {
        (0..n).map(|i| i as f32 / n as f32).collect()
    }

    #[test]
    fn lost_output_stops_playback_reports_once_and_retries() {
        let p = headless(SR);
        p.set_source(0, Some(stereo(&vec![0.5; 4800])));
        p.play();
        p.event_handler()(&OutputEvent::Lost("unplugged".into()));
        assert!(!p.is_playing());
        assert_eq!(p.output_error().as_deref(), Some("unplugged"));
        assert!(p.take_output_failure());
        assert!(!p.take_output_failure());
        p.play();
        assert!(p.is_playing());
        assert_eq!(p.output_error(), None);
    }

    #[test]
    fn nothing_holds_a_device_until_play_and_a_stopped_one_plays_nothing() {
        let p = headless(SR);
        p.set_source(0, Some(stereo(&vec![0.5; 4800])));
        assert!(p.output_format().is_none() && p.pump(10).is_none());
        assert_eq!((p.latency_frames(), p.callbacks()), (0, 0));
        p.play();
        assert_eq!(p.output_format(), Some(OutputFormat { sample_rate: SR, channels: 2 }));
        assert_eq!(p.output_error(), None);
        let out = p.pump(960).unwrap();
        assert_eq!(out.len(), 1920);
        assert!(p.callbacks() > 0);
        assert_eq!(left(&out)[959], 0.5);
    }

    #[test]
    fn at_the_songs_rate_and_full_speed_the_device_gets_the_mixers_samples_bit_for_bit() {
        // the same audio through the player's chain and straight from a render state set up alike
        let song = ramp(48000);
        let p = headless(SR);
        p.set_source(0, Some(stereo(&song)));
        p.seek(0.25);
        p.play();
        let through = left(&p.pump(2000).unwrap());

        let direct = RenderState::new();
        direct.with(|s| {
            s.fade_frames = 240;
            s.ramp_frames = 480;
            s.seam_frames = 480;
            s.end_frames = 480;
            s.sources[0] = Some(stereo(&song));
            s.recompute_length();
            s.position = 12000;
            s.start();
        });
        let (mut l, mut r) = (vec![0.0; 2000], vec![0.0; 2000]);
        direct.render(&mut l, Some(&mut r));
        assert_eq!(through, l, "no stretch, no filter, no converter in the way");
    }

    #[test]
    fn a_mono_song_is_heard_on_both_sides_and_a_one_speaker_device_gets_the_two_as_one() {
        let mono = Pcm::from_samples(1, SR, vec![0.5; 4800]).unwrap();
        let p = Player::with_output(SR, 1, OutputKind::Headless(OutputFormat { sample_rate: SR, channels: 2 }));
        p.set_source(0, Some(mono.clone()));
        p.play();
        let out = p.pump(1000).unwrap();
        assert_eq!((out[1998], out[1999]), (0.5, 0.5));
        let one = Player::with_output(SR, 2, OutputKind::Headless(OutputFormat { sample_rate: SR, channels: 1 }));
        one.set_source(0, Some(Pcm::from_samples(2, SR, [0.2f32, 0.6].repeat(4800)).unwrap()));
        one.play();
        assert!((one.pump(1000).unwrap()[999] - 0.4).abs() < 1e-6);
        let six = Player::with_output(SR, 2, OutputKind::Headless(OutputFormat { sample_rate: SR, channels: 6 }));
        six.set_source(0, Some(mono));
        six.play();
        let frame = &six.pump(1000).unwrap()[999 * 6..];
        assert_eq!(frame, [0.5, 0.5, 0.0, 0.0, 0.0, 0.0]);
    }

    #[test]
    fn a_44100_song_on_a_48000_device_plays_at_its_own_speed_and_switches_at_the_same_frame() {
        let rate = 44100.0;
        let n = 44100;
        let tone: Vec<f32> = (0..n).map(|i| (2.0 * std::f64::consts::PI * 441.0 * i as f64 / rate).sin() as f32 * 0.5).collect();
        let song = Pcm::from_samples(2, rate, tone.iter().flat_map(|v| [*v, *v]).collect()).unwrap();
        // a fix: the same tone, louder from the same frame on, so a switch is heard as a level change alone
        let fix = Pcm::from_samples(2, rate, tone.iter().flat_map(|v| [*v * 1.5, *v * 1.5]).collect()).unwrap();
        let p = Player::with_output(rate, 2, OutputKind::Headless(OutputFormat { sample_rate: 48000.0, channels: 2 }));
        p.set_source(0, Some(song));
        p.set_source(1, Some(fix));
        p.play();
        let out = left(&p.pump(24000).unwrap());
        // half a second of the device is half a second of the song: 22050 frames read
        let at = p.state().with(|s| s.position);
        assert!((at - 22050).abs() <= 64, "{at}");
        // 441 Hz still: 220 or 221 cycles in half a second
        let cycles = out[2400..].windows(2).filter(|w| w[0] <= 0.0 && w[1] > 0.0).count();
        assert!((198..=199).contains(&cycles), "{cycles} cycles in 0.45 s");
        // a switch: both sources are read at the same frame of the song, so the tone goes on in phase
        assert!(p.set_active(1));
        let after = left(&p.pump(4800).unwrap());
        let joined: Vec<f32> = out[23000..].iter().chain(after.iter()).copied().collect();
        let worst = joined.windows(2).map(|w| (w[1] - w[0]).abs()).fold(0.0f32, f32::max);
        // the steepest step of a 441 Hz tone at 0.75 on a 48 kHz device, and nothing above it
        assert!(worst < 0.75 * 2.0 * std::f32::consts::PI * 441.0 / 48000.0 * 1.05, "a step of {worst}");
        assert!(p.output_latency() > 0.0, "the converter's delay is counted");
    }

    #[test]
    fn half_speed_reads_half_as_much_of_the_song_and_full_speed_again_is_exact() {
        let song = ramp(96000);
        let p = headless(SR);
        p.set_source(0, Some(stereo(&song)));
        p.set_rate(0.5);
        assert_eq!(p.rate(), 0.5);
        p.play();
        let _ = p.pump(4800).unwrap();
        assert_eq!(p.state().with(|s| s.position), 2400, "half the frames at half the speed");
        assert!(p.latency_frames() > 0, "the stretch's own latency is counted while it is on");
        // out of range: kept inside 0.25 to 1
        p.set_rate(0.1);
        assert_eq!(p.rate(), 0.25);
        p.set_rate(3.0);
        assert_eq!(p.rate(), 1.0);
        assert_eq!(p.latency_frames(), 0);
        // back at 1×: the mixer's own samples again, to the bit
        let at = p.state().with(|s| s.position) as usize;
        let out = left(&p.pump(1000).unwrap());
        assert_eq!(out, song[at..at + 1000]);
    }

    #[test]
    fn a_band_heard_alone_is_set_on_the_audio_thread_and_comes_back_as_it_was_asked() {
        let n = 48000;
        let low: Vec<f32> = (0..n).map(|i| (2.0 * std::f64::consts::PI * 100.0 * i as f64 / SR).sin() as f32 * 0.5).collect();
        let p = headless(SR);
        p.set_source(0, Some(stereo(&low)));
        p.play();
        let rms = |v: &[f32]| (v.iter().map(|x| x * x).sum::<f32>() / v.len() as f32).sqrt();
        let before = rms(&left(&p.pump(9600).unwrap())[4800..]);
        p.set_band(Some((2000.0, 4000.0)));
        let (lo, hi) = p.soloed_band().unwrap();
        assert!((lo - 2000.0).abs() < 0.1 && (hi - 4000.0).abs() < 0.1);
        let inside = rms(&left(&p.pump(9600).unwrap())[4800..]);
        assert!(inside < before / 1000.0, "100 Hz is far outside 2 to 4 kHz: {inside} of {before}");
        p.set_band(None);
        assert_eq!(p.soloed_band(), None);
        let after = rms(&left(&p.pump(9600).unwrap())[4800..]);
        assert!((after - before).abs() < 1e-3);
    }

    #[test]
    fn a_device_change_rises_again_from_silence_at_the_new_devices_rate() {
        let p = headless(SR);
        p.set_source(0, Some(stereo(&vec![0.5; 96000])));
        p.play();
        let _ = p.pump(4800).unwrap();
        p.seek(0.5); // a tail fading out when the device goes
        assert!(p.state().with(|s| s.tailing()));
        assert!(p.simulate_device_change(OutputFormat { sample_rate: 44100.0, channels: 2 }));
        assert_eq!(p.device_changes(), 1);
        assert_eq!(p.output_format().unwrap().sample_rate, 44100.0);
        assert!(p.is_playing() && !p.state().with(|s| s.tailing()), "playing goes on, with nothing left over");
        let out = left(&p.pump(2205).unwrap());
        assert!(out[20].abs() < 0.01, "from silence: {}", out[20]);
        assert!((out[2204] - 0.5).abs() < 1e-3, "and up to the level again: {}", out[2204]);
    }

    #[test]
    fn the_playhead_offset_moves_the_time_shown_not_the_sound() {
        let p = headless(SR);
        p.set_source(0, Some(stereo(&vec![0.5; 96000])));
        p.play();
        let _ = p.pump(24000).unwrap();
        assert!((p.current_time() - 0.5).abs() < 1e-9);
        p.set_playhead_offset_ms(150); // a Bluetooth headset: what is heard was rendered 150 ms ago
        assert_eq!(p.latency_frames(), 7200);
        assert!((p.current_time() - 0.35).abs() < 1e-9);
        p.pause();
        assert!((p.current_time() - 0.35).abs() < 1e-9, "paused where the listener is");
        p.set_playhead_offset_ms(99_999);
        assert_eq!(p.playhead_offset_ms(), 2000);
    }

    #[test]
    fn silent_plays_and_moves_with_nothing_coming_out() {
        let p = headless(SR);
        p.set_source(0, Some(stereo(&vec![0.5; 48000])));
        p.set_silent(true);
        p.play();
        assert!(p.pump(4800).unwrap().iter().all(|v| *v == 0.0));
        assert!((p.current_time() - 0.1).abs() < 1e-9);
    }

    /// The real output device (CoreAudio on a Mac, WASAPI on Windows), with nothing coming out of it. Not
    /// run by default: a CI machine may have no device. `cargo test -- --ignored the_real_output_device`.
    #[test]
    #[ignore = "opens the system's output device"]
    fn the_real_output_device_asks_for_audio_and_the_playhead_follows() {
        let p = Player::new(48000.0, 2);
        p.set_silent(true);
        p.set_source(0, Some(stereo(&vec![0.25; 48000 * 5])));
        assert!(p.output_format().is_none(), "no device is held before the first play");
        p.play();
        assert_eq!(p.output_error(), None);
        let format = p.output_format().expect("the device's format");
        std::thread::sleep(std::time::Duration::from_millis(600));
        let (asked, time, latency) = (p.callbacks(), p.current_time(), p.output_latency());
        eprintln!("device {format:?}: {asked} buffers in 0.6 s, playhead {time:.3} s, latency {:.1} ms", latency * 1000.0);
        assert!(asked > 5, "the device asked for {asked} buffers");
        assert!(time > 0.3 && time < 0.7, "the playhead is at {time}");
        assert!((0.0..0.5).contains(&latency), "{latency}");
        p.pause();
        let stopped = p.current_time();
        std::thread::sleep(std::time::Duration::from_millis(150));
        assert_eq!(p.current_time(), stopped, "paused: the playhead stays");
    }

    #[test]
    fn the_control_calls_do_what_the_mac_players_do() {
        let p = headless(SR);
        let quiet = stereo(&vec![0.1; 48000]);
        p.set_source(0, Some(stereo(&vec![0.4; 48000])));
        p.set_source(2, Some(quiet.clone()));
        assert!(p.source(2).unwrap().same(&quiet) && p.source(3).is_none());
        assert!(!p.set_active(5), "no audio in that slot");
        assert!(!p.set_active(removed(0)), "the original has nothing removed");
        assert!(p.set_active(2));
        assert_eq!(p.active(), 2);
        // a loop too short to hear as one is none; a real one comes back in seconds
        p.set_loop(Some((0.5, 0.51)));
        assert_eq!(p.loop_range(), None);
        p.set_loop(Some((0.25, 0.5)));
        assert_eq!(p.loop_range(), Some((0.25, 0.5)));
        assert!((p.current_time() - 0.25).abs() < 1e-9, "stopped outside the loop: moved to its start");
        // a move with a switch and the levels for the new place, in one step
        let mut gains = [1.0f32; SLOT_COUNT];
        gains[2] = 4.0;
        assert!(p.seek_with(0.75, None, Some(0), Some(&gains)));
        assert_eq!((p.active(), p.loop_range()), (0, None));
        assert_eq!(p.state().with(|s| (s.gains[2], s.gain_now[2])), (4.0, 4.0));
        // back at a range from outside it
        assert!(p.return_to((0.1, 0.3), Some(2), None));
        assert!((p.current_time() - 0.1).abs() < 1e-9);
        assert_eq!(p.loop_range(), Some((0.1, 0.3)));
        // a level for the slot heard glides, for another it is at once
        p.set_gain(2, 2.0);
        p.set_gain(0, 0.5);
        assert_eq!(p.state().with(|s| (s.gains[2], s.gain_now[2], s.level_left, s.gain_now[0])), (2.0, 4.0, 240, 0.5));
        // the same audio moved to another slot: heard from there, no crossfade
        p.set_source(SPARE, p.source(2));
        assert!(p.move_active(SPARE) && !p.fades_out(2));
        assert_eq!(p.active(), SPARE);
        // stems
        let stem = stereo(&vec![0.2; 48000]);
        p.set_stem(13, Some(stem.clone()));
        assert!(p.stem(13).unwrap().same(&stem) && p.stem(0).is_none());
        p.set_stem_mix(0.0, &[0.0; 13]);
        assert_eq!(p.state().with(|s| (s.base, s.coef[13])), (0.0, 0.0));
        p.set_stem(13, None);
        assert!(p.stem(13).is_none());
    }

    const SPARE: usize = crate::audio::render::SPARE_SLOT;

    #[test]
    fn beat_chain_does_not_block_on_locked_mixer_and_counts_misses() {
        let doc = crate::model::beat::starter_beat("boombap");
        let mixer = std::sync::Arc::new(Mutex::new(crate::beat::BeatMixer::new(doc)));
        let _guard = mixer.lock().unwrap();
        for sample_rate in [f64::from(crate::beat::schedule::SAMPLE_RATE), 44_100.0] {
            let mut chain = Chain::new_beat(mixer.clone(), OutputFormat { sample_rate, channels: 2 });
            let mut out = vec![0.75f32; 512 * 2];
            chain.process(&mut out, 2, None);
            assert!(out.iter().all(|s| *s == 0.0), "expected silence on locked mixer at {sample_rate}");
            assert!(chain.beat_lock_misses() >= 1, "expected lock miss count at {sample_rate}");
        }
    }
}
