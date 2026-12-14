//! What the app draws a sound with (`Analysis.swift`): the waveform's peaks and the spectrogram.
//!
//! Both take interleaved float32 samples, as the PCM cache holds them, and neither knows about a screen:
//! the spectrogram is 8-bit levels plus a colour ramp, cut into tiles no wider than a Direct3D texture may
//! be, and the UI uploads those.
//!
//! The numbers are the Mac app's. `contract/golden/analysis.json` holds what the Mac app's own code
//! (Accelerate) gives for a fixed test signal; the tests here compare against it.

mod fft;
pub mod peaks;
pub mod ramp;
pub mod spectrogram;

pub use peaks::Peaks;
pub use ramp::{ramp, PixelOrder, STOPS_DARK, STOPS_LIGHT};
pub use spectrogram::{Spectrogram, SpectrogramOptions, SpectrogramTile};

use crate::error::{CoreError, Result};

/// The frame count of interleaved samples, or why they cannot be analysed.
pub(crate) fn frames_of(samples: &[f32], channels: usize) -> Result<usize> {
    if channels == 0 {
        return Err(CoreError::InvalidAudio { message: "0 channels".into() });
    }
    if samples.len() % channels != 0 {
        return Err(CoreError::InvalidAudio { message: format!("{} samples is not whole {channels}-channel frames", samples.len()) });
    }
    Ok(samples.len() / channels)
}

/// The test signal the golden file was made from, sample for sample the same in Swift and in Rust: it uses
/// only integer steps and exact float32 values (no `sin`, whose last bit differs between maths libraries).
/// Left: noise at 1/32 plus a 1 kHz square wave at 0.25; right: other noise at 1/32; one click on both.
#[cfg(test)]
pub(crate) fn golden_signal(frames: usize) -> Vec<f32> {
    let mut state: u32 = 20_261_214;
    let mut next = || {
        state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        ((state as i32) >> 8) as f32 / 8_388_608.0
    };
    let mut out = Vec::with_capacity(frames * 2);
    for f in 0..frames {
        let (a, b) = (next(), next());
        let square = if (f / 24) % 2 == 0 { 0.25 } else { -0.25 };
        let click = if f == 5000 { 0.5 } else { 0.0 };
        out.push(a / 32.0 + square + click);
        out.push(b / 32.0 + click);
    }
    out
}

#[cfg(test)]
pub(crate) fn golden() -> serde_json::Value {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contract/golden/analysis.json");
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))).unwrap()
}

#[cfg(test)]
pub(crate) fn unhex(s: &str) -> Vec<u8> {
    (0..s.len() / 2).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).unwrap()).collect()
}
