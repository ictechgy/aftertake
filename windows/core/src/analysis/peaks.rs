//! Min/max of the mono mix per block of frames, for drawing the waveform when zoomed out.

use super::frames_of;
use crate::error::{CoreError, Result};

#[derive(Debug, Clone, PartialEq)]
pub struct Peaks {
    pub frames: usize,
    pub block_size: usize,
    pub mins: Vec<f32>,
    pub maxs: Vec<f32>,
    /// The loudest absolute value anywhere (for drawing a part at its own scale).
    pub top: f32,
}

impl Peaks {
    /// The Mac app's block: 64 frames.
    pub const BLOCK_SIZE: usize = 64;

    /// `samples` are interleaved, `channels` per frame. The last block may be short.
    pub fn compute(samples: &[f32], channels: usize, block_size: usize) -> Result<Peaks> {
        let frames = frames_of(samples, channels)?;
        if block_size == 0 {
            return Err(CoreError::InvalidAudio { message: "a block of 0 frames".into() });
        }
        let n = frames.div_ceil(block_size);
        let (mut mins, mut maxs) = (Vec::with_capacity(n), Vec::with_capacity(n));
        let inv = 1.0 / channels as f32;
        for block in samples.chunks(block_size * channels) {
            let (mut lo, mut hi) = (f32::MAX, f32::MIN);
            for frame in block.chunks_exact(channels) {
                let mut m = 0.0f32;
                for s in frame {
                    m += s;
                }
                m *= inv;
                lo = lo.min(m);
                hi = hi.max(m);
            }
            mins.push(lo);
            maxs.push(hi);
        }
        let top = maxs.iter().copied().fold(None, |a: Option<f32>, v| Some(a.map_or(v, |a| a.max(v)))).unwrap_or(0.0)
            .max(-mins.iter().copied().fold(None, |a: Option<f32>, v| Some(a.map_or(v, |a| a.min(v)))).unwrap_or(0.0));
        Ok(Peaks { frames, block_size, mins, maxs, top })
    }
}

#[cfg(test)]
mod tests {
    use super::super::{golden, golden_signal};
    use super::*;

    #[test]
    fn blocks_hold_the_mono_mixes_range() {
        // 5 stereo frames, blocks of 2: mono = 0.5, -0.25, 0.0, 1.0, -0.75
        let samples = [1.0, 0.0, -0.5, 0.0, 0.25, -0.25, 1.0, 1.0, -1.0, -0.5];
        let p = Peaks::compute(&samples, 2, 2).unwrap();
        assert_eq!((p.frames, p.block_size), (5, 2));
        assert_eq!(p.mins, [-0.25, 0.0, -0.75]);
        assert_eq!(p.maxs, [0.5, 1.0, -0.75]);                      // the short last block has one frame
        assert_eq!(p.top, 1.0);
        let quiet = Peaks::compute(&[-0.5, -0.25], 1, 64).unwrap();
        assert_eq!((quiet.mins.len(), quiet.top), (1, 0.5));        // the top is the largest size, either sign
    }

    #[test]
    fn the_block_count_rounds_up() {
        for (frames, want) in [(0usize, 0usize), (1, 1), (63, 1), (64, 1), (65, 2), (128, 2), (129, 3), (48_000, 750)] {
            let p = Peaks::compute(&vec![0.0; frames], 1, Peaks::BLOCK_SIZE).unwrap();
            assert_eq!((p.mins.len(), p.maxs.len()), (want, want), "{frames}");
        }
        let empty = Peaks::compute(&[], 2, 64).unwrap();
        assert_eq!((empty.frames, empty.top), (0, 0.0));
    }

    #[test]
    fn an_impulse_lands_in_its_block() {
        let mut samples = vec![0.0f32; 1000];
        samples[130] = -0.8;
        let p = Peaks::compute(&samples, 1, 64).unwrap();
        assert_eq!(p.mins.len(), 16);
        for (b, lo) in p.mins.iter().enumerate() {
            assert_eq!(*lo, if b == 2 { -0.8 } else { 0.0 });
        }
        assert!(p.maxs.iter().all(|v| *v == 0.0));
        assert_eq!(p.top, 0.8);
    }

    #[test]
    fn audio_that_is_not_whole_frames_is_refused() {
        assert_eq!(Peaks::compute(&[0.0; 3], 2, 64).unwrap_err().code(), "invalid_audio");
        assert_eq!(Peaks::compute(&[0.0; 4], 0, 64).unwrap_err().code(), "invalid_audio");
        assert_eq!(Peaks::compute(&[0.0; 4], 2, 0).unwrap_err().code(), "invalid_audio");
    }

    #[test]
    fn the_mac_app_gets_the_same_peaks() {
        let g = &golden()["peaks"];
        let frames = g["frames"].as_u64().unwrap() as usize;
        let p = Peaks::compute(&golden_signal(frames), 2, g["block_size"].as_u64().unwrap() as usize).unwrap();
        let list = |k: &str| -> Vec<f32> { g[k].as_array().unwrap().iter().map(|v| v.as_f64().unwrap() as f32).collect() };
        assert_eq!(p.mins, list("mins"));
        assert_eq!(p.maxs, list("maxs"));
        assert_eq!(p.top, g["top"].as_f64().unwrap() as f32);
    }
}
