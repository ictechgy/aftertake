//! What stands between the mixer and the output device: the time stretch (재생 속도), the band filter (이
//! 대역만 듣기) and the sample-rate converter.
//!
//! On the Mac these are `AVAudioUnitTimePitch`, `AVAudioUnitEQ` and the system's own converter, wired after
//! the source node (`Player.swift`). Here they are, in the same order:
//!
//! - [`Stretch`]: Signalsmith Stretch, slower at the same pitch. Not used at 1× (the mixer's samples go on
//!   untouched, bit for bit).
//! - [`BandEq`]: two high-passes at the band's bottom and two low-passes at its top, 24 dB/octave each side.
//!   Off, it does not touch the samples.
//! - [`Resampler`]: from the song's rate to the device's (WASAPI shared mode plays at the device's mix
//!   format, often 48 kHz, whatever the song is). It sits after the mixer, so every slot and stem is still
//!   read at the same frame of the song and an A/B switch stays sample-locked; with equal rates there is none.
//!
//! All three work in place on buffers made beforehand: nothing here allocates once it is built.

use std::ffi::c_void;
use std::ptr::NonNull;

use crate::error::{CoreError, Result};

extern "C" {
    fn at_player_stretch_new(channels: i32, sample_rate: f32) -> *mut c_void;
    fn at_player_stretch_free(handle: *mut c_void);
    fn at_player_stretch_reset(handle: *mut c_void);
    fn at_player_stretch_input_latency(handle: *mut c_void) -> i32;
    fn at_player_stretch_output_latency(handle: *mut c_void) -> i32;
    fn at_player_stretch_process(handle: *mut c_void, input: *const *const f32, in_frames: i32, output: *const *mut f32, out_frames: i32) -> i32;
}

/// Plays slower without lowering the pitch (native/player_stretch.cpp).
pub struct Stretch {
    raw: NonNull<c_void>,
    channels: usize,
    input_latency: usize,
    output_latency: usize,
}

// The stretcher is plain memory behind a pointer, used by one thread at a time (`&mut self`).
unsafe impl Send for Stretch {}

impl Stretch {
    pub fn new(channels: usize, sample_rate: f64) -> Result<Stretch> {
        if !(1..=2).contains(&channels) || !(sample_rate > 0.0) {
            return Err(CoreError::InvalidAudio { message: format!("no time stretch for {channels} channels at {sample_rate} Hz") });
        }
        // SAFETY: plain values in; a null comes back when it could not be made
        let raw = unsafe { at_player_stretch_new(channels as i32, sample_rate as f32) };
        let raw = NonNull::new(raw).ok_or_else(|| CoreError::InvalidAudio { message: "the time stretch could not be set up".into() })?;
        // SAFETY: `raw` is a live stretcher
        let (i, o) = unsafe { (at_player_stretch_input_latency(raw.as_ptr()), at_player_stretch_output_latency(raw.as_ptr())) };
        Ok(Stretch { raw, channels, input_latency: i.max(0) as usize, output_latency: o.max(0) as usize })
    }

    /// Frames of input it holds before they count.
    pub fn input_latency(&self) -> usize {
        self.input_latency
    }

    /// Frames of output behind the input.
    pub fn output_latency(&self) -> usize {
        self.output_latency
    }

    /// Forgets what it has heard (the speed went back to 1× and comes on again later).
    pub fn reset(&mut self) {
        // SAFETY: `raw` is a live stretcher
        unsafe { at_player_stretch_reset(self.raw.as_ptr()) }
    }

    /// `input[c][..n_in]` played over `output[c][..n_out]`: the ratio of the two is the speed. With one
    /// channel only the first of each pair is used.
    pub fn process(&mut self, input: [&[f32]; 2], n_in: usize, output: [&mut [f32]; 2], n_out: usize) {
        let [o0, o1] = output;
        assert!(input[0].len() >= n_in && o0.len() >= n_out && (self.channels == 1 || (input[1].len() >= n_in && o1.len() >= n_out)));
        let ins = [input[0].as_ptr(), input[1].as_ptr()];
        let outs = [o0.as_mut_ptr(), o1.as_mut_ptr()];
        // SAFETY: each pointer is good for the count checked above, and `channels` of them are read
        unsafe {
            at_player_stretch_process(self.raw.as_ptr(), ins.as_ptr(), n_in as i32, outs.as_ptr(), n_out as i32);
        }
    }
}

impl Drop for Stretch {
    fn drop(&mut self) {
        // SAFETY: made by `at_player_stretch_new`, freed once
        unsafe { at_player_stretch_free(self.raw.as_ptr()) }
    }
}

/// The band's edges as the filters get them: a sixth of an octave outside the band, so the band itself is
/// not turned down (each section is −3 dB at its frequency, two together −6 dB), kept inside what a filter
/// can do at this rate. Returns (high-pass Hz, low-pass Hz).
pub fn band_edges(lo: f64, hi: f64, sample_rate: f64) -> (f32, f32) {
    let nyquist = (sample_rate / 2.0 * 0.95) as f32;
    let edge = 2.0f64.powf(1.0 / 6.0);
    let clamp = |hz: f64| nyquist.min((hz as f32).max(20.0));
    (clamp(lo / edge), clamp(hi * edge))
}

#[derive(Clone, Copy, Default)]
struct Biquad {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
}

impl Biquad {
    /// A second-order Butterworth section (RBJ's cookbook, Q = 1/√2).
    fn butterworth(high_pass: bool, hz: f64, sample_rate: f64) -> Biquad {
        let w = 2.0 * std::f64::consts::PI * hz / sample_rate;
        let (sin, cos) = w.sin_cos();
        let alpha = sin / (2.0 * std::f64::consts::FRAC_1_SQRT_2);
        let a0 = 1.0 + alpha;
        let (b0, b1, b2) = if high_pass { ((1.0 + cos) / 2.0, -(1.0 + cos), (1.0 + cos) / 2.0) } else { ((1.0 - cos) / 2.0, 1.0 - cos, (1.0 - cos) / 2.0) };
        Biquad { b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: -2.0 * cos / a0, a2: (1.0 - alpha) / a0 }
    }
}

/// 이 대역만 듣기: bands 0 and 1 are high-passes at the band's bottom, 2 and 3 low-passes at its top.
pub struct BandEq {
    sample_rate: f64,
    on: bool,
    /// (high-pass Hz, low-pass Hz) of the band on now
    edges: (f32, f32),
    sections: [Biquad; 4],
    /// per channel, per section: the two delays of a transposed direct form II
    z: [[[f64; 2]; 4]; 2],
}

impl BandEq {
    pub fn new(sample_rate: f64) -> BandEq {
        BandEq { sample_rate, on: false, edges: (0.0, 0.0), sections: [Biquad::default(); 4], z: [[[0.0; 2]; 4]; 2] }
    }

    /// Hear only `band` (Hz), or everything with `None`.
    pub fn set_band(&mut self, band: Option<(f64, f64)>) {
        match band {
            None => self.on = false,
            Some((lo, hi)) => {
                let edges = band_edges(lo, hi, self.sample_rate);
                if !self.on {
                    self.z = [[[0.0; 2]; 4]; 2]; // nothing rings on from the last time it was on
                }
                if !self.on || edges != self.edges {
                    for (i, s) in self.sections.iter_mut().enumerate() {
                        *s = Biquad::butterworth(i < 2, f64::from(if i < 2 { edges.0 } else { edges.1 }), self.sample_rate);
                    }
                }
                self.edges = edges;
                self.on = true;
            }
        }
    }

    pub fn is_on(&self) -> bool {
        self.on
    }

    /// The band soloed, as it was asked for (the edges moved back in by the sixth of an octave).
    pub fn soloed_band(&self) -> Option<(f64, f64)> {
        let edge = 2.0f64.powf(1.0 / 6.0);
        self.on.then(|| (f64::from(self.edges.0) * edge, f64::from(self.edges.1) / edge))
    }

    /// In place. Off, the samples are not touched.
    pub fn process(&mut self, left: &mut [f32], right: &mut [f32]) {
        if !self.on {
            return;
        }
        for (c, buf) in [left, right].into_iter().enumerate() {
            for (s, z) in self.sections.iter().zip(self.z[c].iter_mut()) {
                let (mut z1, mut z2) = (z[0], z[1]);
                for v in buf.iter_mut() {
                    let x = f64::from(*v);
                    let y = s.b0 * x + z1;
                    z1 = s.b1 * x - s.a1 * y + z2;
                    z2 = s.b2 * x - s.a2 * y;
                    *v = y as f32;
                }
                // a filter left alone in silence must not crawl through denormals
                z[0] = if z1.abs() < 1e-30 { 0.0 } else { z1 };
                z[1] = if z2.abs() < 1e-30 { 0.0 } else { z2 };
            }
        }
    }
}

/// From one sample rate to another: a windowed-sinc filter read at a moving phase (256 phases, linear
/// between them; a Kaiser window, β = 9). Going down, the filter's cut moves to the new Nyquist and it
/// gets as much longer.
///
/// It pulls what it needs: [`Resampler::process`] fills an output block and asks `pull` for input frames
/// as it goes, so the caller never has to know how many go in for how many come out.
pub struct Resampler {
    /// input frames per output frame
    step: f64,
    taps: usize,
    /// `(PHASES + 1) * taps` weights: row `p` is the filter `p / PHASES` of a frame late
    table: Vec<f32>,
    buf: [Vec<f32>; 2],
    /// frames in `buf`
    have: usize,
    /// where the next output frame's filter starts in `buf` (frames)
    at: f64,
}

const PHASES: usize = 256;
const BASE_TAPS: usize = 32;
/// The most output frames worked out in one go (what `buf` is sized for).
const RESAMPLE_CHUNK: usize = 256;

fn bessel_i0(x: f64) -> f64 {
    let (mut sum, mut term, mut k) = (1.0, 1.0, 1.0);
    while term > 1e-12 * sum {
        term *= (x / (2.0 * k)) * (x / (2.0 * k));
        sum += term;
        k += 1.0;
    }
    sum
}

impl Resampler {
    pub fn new(rate_in: f64, rate_out: f64) -> Result<Resampler> {
        if !(rate_in > 0.0) || !(rate_out > 0.0) || rate_in / rate_out > 8.0 || rate_out / rate_in > 8.0 {
            return Err(CoreError::InvalidAudio { message: format!("cannot convert {rate_in} Hz to {rate_out} Hz") });
        }
        let cut = (rate_out / rate_in).min(1.0);
        let taps = ((BASE_TAPS as f64 / cut).ceil() as usize + 1) & !1;
        let half = (taps / 2) as f64;
        let beta = 9.0;
        let mut table = vec![0.0f32; (PHASES + 1) * taps];
        for p in 0..=PHASES {
            let frac = p as f64 / PHASES as f64;
            let row = &mut table[p * taps..(p + 1) * taps];
            let mut sum = 0.0f64;
            let mut w = vec![0.0f64; taps];
            for (j, v) in w.iter_mut().enumerate() {
                let x = j as f64 - (half - 1.0) - frac;
                let t = x / half;
                let window = if t.abs() >= 1.0 { 0.0 } else { bessel_i0(beta * (1.0 - t * t).sqrt()) / bessel_i0(beta) };
                let a = std::f64::consts::PI * cut * x;
                let sinc = if a.abs() < 1e-9 { 1.0 } else { a.sin() / a };
                *v = cut * sinc * window;
                sum += *v;
            }
            // each phase passes a steady level unchanged
            for (r, v) in row.iter_mut().zip(&w) {
                *r = (v / sum) as f32;
            }
        }
        let step = rate_in / rate_out;
        let room = taps + (RESAMPLE_CHUNK as f64 * step).ceil() as usize + 4;
        // silence ahead of the first frame, as long as the filter's first half: the first frame out is then the
        // first frame in, not the one half a filter later
        Ok(Resampler { step, taps, table, buf: [vec![0.0; room], vec![0.0; room]], have: taps / 2 - 1, at: 0.0 })
    }

    /// How far what comes out is behind what has been pulled in, in input frames: the half of the filter
    /// that reads ahead.
    pub fn delay_frames(&self) -> f64 {
        (self.taps / 2 + 1) as f64
    }

    /// Fills `left` and `right` (the same length). `pull` is asked for input frames, a block at a time: it
    /// must fill both of its buffers whole.
    pub fn process(&mut self, left: &mut [f32], right: &mut [f32], pull: &mut dyn FnMut(&mut [f32], &mut [f32])) {
        debug_assert_eq!(left.len(), right.len());
        let mut done = 0;
        while done < left.len() {
            let m = (left.len() - done).min(RESAMPLE_CHUNK);
            // the last frame the block's last filter reads
            let last = (self.at + (m - 1) as f64 * self.step).floor() as usize + self.taps;
            if last > self.have {
                let [b0, b1] = &mut self.buf;
                pull(&mut b0[self.have..last], &mut b1[self.have..last]);
                self.have = last;
            }
            for i in 0..m {
                let t = self.at + i as f64 * self.step;
                let i0 = t.floor() as usize;
                let phase = (t - i0 as f64) * PHASES as f64;
                let p = (phase.floor() as usize).min(PHASES - 1);
                let a = (phase - p as f64) as f32;
                let (r0, r1) = (&self.table[p * self.taps..(p + 1) * self.taps], &self.table[(p + 1) * self.taps..(p + 2) * self.taps]);
                for (c, out) in [&mut *left, &mut *right].into_iter().enumerate() {
                    let x = &self.buf[c][i0..i0 + self.taps];
                    let (mut y0, mut y1) = (0.0f32, 0.0f32);
                    for j in 0..self.taps {
                        y0 += x[j] * r0[j];
                        y1 += x[j] * r1[j];
                    }
                    out[done + i] = y0 + (y1 - y0) * a;
                }
            }
            // what the next block no longer reads goes; the rest moves to the front
            self.at += m as f64 * self.step;
            let used = (self.at.floor() as usize).min(self.have);
            for b in self.buf.iter_mut() {
                b.copy_within(used..self.have, 0);
            }
            self.have -= used;
            self.at -= used as f64;
            done += m;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sine(hz: f64, rate: f64, n: usize, offset: f64) -> Vec<f32> {
        (0..n).map(|i| (2.0 * std::f64::consts::PI * hz * (i as f64 + offset) / rate).sin() as f32 * 0.5).collect()
    }

    fn rms(v: &[f32]) -> f64 {
        (v.iter().map(|x| f64::from(*x) * f64::from(*x)).sum::<f64>() / v.len() as f64).sqrt()
    }

    #[test]
    fn the_band_filter_off_does_not_touch_a_sample() {
        let mut eq = BandEq::new(48000.0);
        let mut l = sine(440.0, 48000.0, 1000, 0.0);
        let mut r = l.clone();
        let was = l.clone();
        eq.process(&mut l, &mut r);
        assert_eq!(l, was);
        assert_eq!(r, was);
        assert_eq!(eq.soloed_band(), None);
    }

    #[test]
    fn the_band_filter_keeps_the_band_and_drops_the_rest() {
        let rate = 48000.0;
        let level = |hz: f64, band: (f64, f64)| -> f64 {
            let mut eq = BandEq::new(rate);
            eq.set_band(Some(band));
            let mut l = sine(hz, rate, 48000, 0.0);
            let mut r = l.clone();
            eq.process(&mut l, &mut r);
            assert_eq!(l, r);
            20.0 * (rms(&l[24000..]) / rms(&sine(hz, rate, 24000, 0.0))).log10()
        };
        let band = (1000.0, 4000.0);
        assert!(level(2000.0, band).abs() < 1.0, "the middle of the band is left nearly as it is: {}", level(2000.0, band));
        assert!(level(1000.0, band) > -5.0 && level(4000.0, band) > -5.0, "its edges are turned down a little, not cut");
        // an octave outside the filters' corners (themselves a sixth of an octave out): about 24 dB down each side
        assert!(level(250.0, band) < -36.0, "{}", level(250.0, band));
        assert!(level(16000.0, band) < -36.0, "{}", level(16000.0, band));
        // the corners: -6 dB where the two sections meet
        let (hp, lp) = band_edges(1000.0, 4000.0, rate);
        assert!((level(f64::from(hp), band) + 6.0).abs() < 0.5 && (level(f64::from(lp), band) + 6.0).abs() < 0.5);
    }

    #[test]
    fn the_band_asked_for_comes_back_and_is_kept_inside_what_the_rate_allows() {
        let mut eq = BandEq::new(48000.0);
        eq.set_band(Some((300.0, 3000.0)));
        let (lo, hi) = eq.soloed_band().unwrap();
        assert!((lo - 300.0).abs() < 0.01 && (hi - 3000.0).abs() < 0.1);
        assert_eq!(band_edges(1.0, 40000.0, 48000.0), (20.0, 22800.0));
        eq.set_band(None);
        assert!(!eq.is_on());
    }

    #[test]
    fn a_tone_comes_through_the_converter_at_its_own_pitch_and_level() {
        for (rate_in, rate_out) in [(44100.0, 48000.0), (48000.0, 44100.0), (96000.0, 48000.0), (22050.0, 48000.0)] {
            let mut rs = Resampler::new(rate_in, rate_out).unwrap();
            let n = 20000;
            let mut fed = 0usize;
            let mut pull = |l: &mut [f32], r: &mut [f32]| {
                let block = sine(1000.0, rate_in, l.len(), fed as f64);
                l.copy_from_slice(&block);
                r.copy_from_slice(&block);
                fed += l.len();
            };
            let (mut l, mut r) = (vec![0.0f32; n], vec![0.0f32; n]);
            // in uneven pieces, as a device asks
            let mut at = 0;
            for size in [1usize, 7, 64, 480, 441, 512, 1024].iter().cycle() {
                let m = (*size).min(n - at);
                let (ls, rs_) = (&mut l[at..at + m], &mut r[at..at + m]);
                rs.process(ls, rs_, &mut pull);
                at += m;
                if at == n {
                    break;
                }
            }
            assert_eq!(l, r);
            // the same tone at the new rate, frame for frame from the first one
            let want = sine(1000.0, rate_out, n, 0.0);
            assert!(rs.delay_frames() >= 17.0);
            let worst = l[2000..].iter().zip(&want[2000..]).map(|(a, b)| (a - b).abs()).fold(0.0f32, f32::max);
            assert!(worst < 2e-3, "{rate_in} -> {rate_out}: off by {worst}");
        }
    }

    #[test]
    fn going_down_nothing_above_the_new_nyquist_comes_back_as_another_tone() {
        // 30 kHz in a 96 kHz stream cannot exist at 48 kHz: it must be gone, not folded down to 18 kHz
        let mut rs = Resampler::new(96000.0, 48000.0).unwrap();
        let mut fed = 0usize;
        let mut pull = |l: &mut [f32], r: &mut [f32]| {
            let block = sine(30000.0, 96000.0, l.len(), fed as f64);
            l.copy_from_slice(&block);
            r.copy_from_slice(&block);
            fed += l.len();
        };
        let (mut l, mut r) = (vec![0.0f32; 8000], vec![0.0f32; 8000]);
        rs.process(&mut l, &mut r, &mut pull);
        assert!(rms(&l[2000..]) < 0.5 * 10f64.powf(-70.0 / 20.0), "{}", rms(&l[2000..]));
    }

    #[test]
    fn rates_too_far_apart_are_refused() {
        assert!(Resampler::new(8000.0, 192000.0).is_err());
        assert!(Resampler::new(0.0, 48000.0).is_err());
        assert!(Stretch::new(3, 48000.0).is_err());
        assert!(Stretch::new(2, 0.0).is_err());
    }

    #[test]
    fn the_stretch_plays_a_tone_twice_as_long_at_the_same_pitch() {
        let rate = 48000.0;
        let mut st = Stretch::new(2, rate).unwrap();
        assert!(st.input_latency() > 0 && st.output_latency() > 0);
        let total_out = 48000usize;
        let (mut out_l, mut out_r) = (vec![0.0f32; total_out], vec![0.0f32; total_out]);
        let mut fed = 0usize;
        let mut at = 0;
        while at < total_out {
            let n_out = 480.min(total_out - at);
            let n_in = n_out / 2;
            let block = sine(440.0, rate, n_in, fed as f64);
            fed += n_in;
            st.process([&block, &block], n_in, [&mut out_l[at..at + n_out], &mut out_r[at..at + n_out]], n_out);
            at += n_out;
        }
        // the second half second: the tone at its level, and still 440 Hz (counted by its zero crossings)
        let part = &out_l[24000..48000];
        assert!((rms(part) / (0.5 / 2f64.sqrt()) - 1.0).abs() < 0.1, "level {}", rms(part));
        let crossings = part.windows(2).filter(|w| w[0] <= 0.0 && w[1] > 0.0).count();
        assert!((crossings as i64 - 220).abs() <= 2, "{crossings} cycles in half a second");
        let apart = out_l.iter().zip(&out_r).map(|(a, b)| (a - b).abs()).fold(0.0f32, f32::max);
        assert!(apart < 2e-3, "the same on both sides, but for the stretch's own dither of quiet bins: {apart}");
        // after a reset it starts from silence again
        st.reset();
        let quiet = vec![0.0f32; 240];
        let (mut l, mut r) = (vec![1.0f32; 480], vec![1.0f32; 480]);
        st.process([&quiet, &quiet], 240, [&mut l, &mut r], 480);
        assert!(l.iter().all(|v| v.abs() < 1e-6));
    }
}
