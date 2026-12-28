//! Fixed-size, allocation-free voices used by the BeatMixer render callback.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum VoiceKind {
    Kick,
    Snare,
    Clap,
    Rim,
    Tom,
    Hat,
    OpenHat,
    Crash,
    Shaker,
    Perc,
    Piano,
    ElectricPiano,
    Rhodes,
    Pad,
    Guitar,
    Bass,
    Pluck,
    Bell,
    Lead,
    Organ,
    Strings,
    Flute,
    Brass,
    Marimba,
}

impl VoiceKind {
    pub fn from_sound(sound: &str) -> VoiceKind {
        match sound {
            "kick" | "808-kick" => Self::Kick,
            "snare" => Self::Snare,
            "clap" => Self::Clap,
            "rim" => Self::Rim,
            "tom-hi" | "tom-lo" => Self::Tom,
            "hat" => Self::Hat,
            "openhat" => Self::OpenHat,
            "crash" => Self::Crash,
            "shaker" => Self::Shaker,
            "perc" => Self::Perc,
            "piano" => Self::Piano,
            "ep" => Self::ElectricPiano,
            "rhodes" => Self::Rhodes,
            "pad" | "pad-synth" | "synth-pad" => Self::Pad,
            "acoustic-guitar" | "electric-guitar" => Self::Guitar,
            "808" | "sub-bass" | "finger-bass" | "synth-bass" | "upright-bass" => Self::Bass,
            "pluck" => Self::Pluck,
            "bell" => Self::Bell,
            "organ" => Self::Organ,
            "strings" => Self::Strings,
            "flute" => Self::Flute,
            "brass" => Self::Brass,
            "marimba" => Self::Marimba,
            _ => Self::Lead,
        }
    }

    pub fn is_drum(self) -> bool {
        matches!(self, Self::Kick | Self::Snare | Self::Clap | Self::Rim | Self::Tom | Self::Hat
            | Self::OpenHat | Self::Crash | Self::Shaker | Self::Perc)
    }
}
const VOICE_COUNT: usize = 128;

#[derive(Debug, Clone, Copy)]
pub struct Voice {
    pub active: bool,
    pub audition: bool,
    pub row_idx: usize,
    pub kind: VoiceKind,
    pub phase: f32,
    pub freq: f32,
    pub velocity: f32,
    pub age: u64,
    pub duration: u64,
    pub noise: u32,
}

impl Default for Voice {
    fn default() -> Voice {
        Voice { active: false, audition: false, row_idx: 0, kind: VoiceKind::Lead, phase: 0.0, freq: 440.0, velocity: 0.0,
            age: 0, duration: 1, noise: 0x1234_5678 }
    }
}

#[derive(Debug, Clone)]
pub struct VoicePool {
    voices: [Voice; VOICE_COUNT],
    cursor: usize,
}

impl Default for VoicePool {
    fn default() -> VoicePool { Self::new() }
}

impl VoicePool {
    pub fn new() -> VoicePool { VoicePool { voices: [Voice::default(); VOICE_COUNT], cursor: 0 } }

    pub fn trigger(&mut self, row_idx: usize, kind: VoiceKind, freq: f32, velocity: f32, duration: u64, seed: u32) {
        self.trigger_with(row_idx, kind, freq, velocity, duration, seed, false);
    }

    pub fn trigger_audition(&mut self, row_idx: usize, kind: VoiceKind, freq: f32, velocity: f32, duration: u64, seed: u32) {
        self.trigger_with(row_idx, kind, freq, velocity, duration, seed, true);
    }

    #[allow(clippy::too_many_arguments)]
    fn trigger_with(&mut self, row_idx: usize, kind: VoiceKind, freq: f32, velocity: f32, duration: u64, seed: u32, audition: bool) {
        let slot = self.voices.iter().position(|v| !v.active).unwrap_or_else(|| {
            let current = self.cursor % VOICE_COUNT;
            self.cursor = self.cursor.wrapping_add(1);
            current
        });
        self.voices[slot] = Voice { active: true, audition, row_idx, kind, phase: 0.0, freq: freq.clamp(8.0, 18_000.0),
            velocity: velocity.clamp(0.0, 1.0), age: 0, duration: duration.max(1), noise: seed | 1 };
    }

    pub fn any_audition_active(&self) -> bool { self.voices.iter().any(|v| v.active && v.audition) }
    pub fn voices_mut(&mut self) -> &mut [Voice; VOICE_COUNT] { &mut self.voices }
    pub fn active(&self) -> impl Iterator<Item = &Voice> { self.voices.iter().filter(|v| v.active) }
}

impl Voice {
    /// One mono sample at the mixer rate. It only mutates this preallocated voice.
    #[inline]
    pub fn next(&mut self, sample_rate: f32) -> f32 {
        if !self.active { return 0.0; }
        let t = self.age as f32 / sample_rate;
        let life = self.age as f32 / self.duration as f32;
        if life >= 1.0 { self.active = false; return 0.0; }
        let phase = self.phase;
        self.phase = (self.phase + self.freq / sample_rate).fract();
        self.age += 1;
        let sine = (phase * std::f32::consts::TAU).sin();
        let saw = phase * 2.0 - 1.0;
        let tri = 1.0 - 4.0 * (phase - 0.5).abs();
        let noise = self.noise_sample();
        let decay = (-life * match self.kind {
            VoiceKind::Kick => 8.0,
            VoiceKind::Hat | VoiceKind::Shaker | VoiceKind::Perc | VoiceKind::Rim => 16.0,
            VoiceKind::Snare | VoiceKind::Clap | VoiceKind::Crash => 7.0,
            VoiceKind::Pad | VoiceKind::Strings | VoiceKind::Flute => 1.8,
            _ => 3.2,
        }).exp();
        let attack = (t * 800.0).min(1.0);
        let tone = match self.kind {
            VoiceKind::Kick => {
                let sweep = (1.0 - life).max(0.0) * 32.0;
                (phase * std::f32::consts::TAU).sin() * (1.0 + sweep * 0.05)
            }
            VoiceKind::Snare => sine * 0.32 + noise * 0.68,
            VoiceKind::Clap => noise * if life < 0.15 || (0.3..0.42).contains(&life) || (0.55..0.62).contains(&life) { 0.82 } else { 0.22 },
            VoiceKind::Hat | VoiceKind::OpenHat | VoiceKind::Crash | VoiceKind::Shaker => noise * 0.92 + saw * 0.08,
            VoiceKind::Rim | VoiceKind::Tom => sine * 0.8 + noise * 0.2,
            VoiceKind::Perc => (sine * 0.6 + noise * 0.4) * (1.0 - life * 0.4),
            VoiceKind::Bass => tri * 0.42 + sine * 0.58,
            VoiceKind::Pad | VoiceKind::Strings => sine * 0.68 + saw * 0.14 + (self.harmonic(2.0) * 0.18),
            VoiceKind::Piano | VoiceKind::ElectricPiano | VoiceKind::Rhodes => sine * 0.68 + self.harmonic(2.0) * 0.22 + self.harmonic(3.01) * 0.10,
            VoiceKind::Guitar | VoiceKind::Pluck | VoiceKind::Marimba => sine * 0.55 + self.harmonic(2.0) * 0.30 + noise * 0.15,
            VoiceKind::Bell => sine * 0.55 + self.harmonic(2.72) * 0.3 + self.harmonic(4.03) * 0.15,
            VoiceKind::Organ => sine * 0.55 + self.harmonic(2.0) * 0.3 + self.harmonic(3.0) * 0.15,
            VoiceKind::Flute => sine * 0.9 + self.harmonic(2.0) * 0.1,
            VoiceKind::Brass => saw * 0.5 + sine * 0.5,
            VoiceKind::Lead => saw * 0.38 + sine * 0.62,
        };
        (tone * decay * attack * self.velocity * 0.62).clamp(-1.0, 1.0)
    }

    #[inline]
    fn harmonic(&self, multiple: f32) -> f32 {
        (self.phase * multiple * std::f32::consts::TAU).sin()
    }

    #[inline]
    fn noise_sample(&mut self) -> f32 {
        let mut x = self.noise;
        x ^= x << 13; x ^= x >> 17; x ^= x << 5;
        self.noise = x;
        (x as i32 as f32) / i32::MAX as f32
    }
}
