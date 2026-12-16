//! Log-frequency magnitude spectrogram: one column per hop, 256 rows from 40 Hz to 20 kHz, kept as 8-bit
//! levels (0 quiet … 255 the loudest thing in this sound).
//!
//! The Mac app draws it as one image. Direct3D (and so Win2D) refuses a texture wider than 16,384 pixels,
//! and a song is longer than that (a four-minute song at 48 kHz is 45,000 columns), so here it is handed
//! out in tiles of at most [`Spectrogram::TILE_COLUMNS`] columns, to be drawn side by side.

use std::sync::Arc;

use super::fft::Fft;
use super::frames_of;
use super::ramp::{colorize, PixelOrder};
use crate::error::{CoreError, Result};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SpectrogramOptions {
    /// a power of two
    pub fft_size: usize,
    pub hop: usize,
    pub rows: usize,
    pub f_min: f64,
    pub f_max: f64,
    /// how far below the loudest level the scale ends, in dB (negative)
    pub floor_db: f32,
}

impl Default for SpectrogramOptions {
    /// The Mac app's: FFT 2048, hop 256, 256 rows, 40 Hz – 20 kHz, 75 dB.
    fn default() -> Self {
        SpectrogramOptions { fft_size: 2048, hop: 256, rows: 256, f_min: 40.0, f_max: 20_000.0, floor_db: -75.0 }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Spectrogram {
    /// `rows` × `width` levels, row by row from the top (the highest frequency): `levels[row * width + column]`
    pub levels: Vec<u8>,
    /// columns
    pub width: usize,
    pub hop: usize,
    pub sample_rate: f64,
    pub rows: usize,
    pub f_min: f64,
    /// the top of the scale: the asked `f_max`, or half the sample rate when that is lower
    pub f_max: f64,
    /// Time (s) of the left edge of column 0: columns are centred on their FFT window.
    pub time_offset: f64,
}

/// A piece of the spectrogram no wider than a texture may be.
#[derive(Debug, Clone, PartialEq)]
pub struct SpectrogramTile {
    pub index: usize,
    /// the tile's first column in the whole spectrogram
    pub column: usize,
    pub width: usize,
    pub rows: usize,
    /// `rows` × `width` levels, row by row from the top
    pub levels: Vec<u8>,
}

impl SpectrogramTile {
    /// The tile as opaque pixels (4 bytes each, row by row from the top), in the light or the dark ramp.
    pub fn pixels(&self, dark: bool, order: PixelOrder) -> Vec<u8> {
        colorize(&self.levels, dark, order)
    }
}

/// Pins one analysis result across both the size check and the entire FFI copy.
/// The levels remain in the original strided image, including for a size-only query.
pub struct TileView {
    image: Arc<Spectrogram>,
    column: usize,
    pub width: usize,
    pub rows: usize,
}

impl TileView {
    pub fn pixels(&self, dark: bool, order: PixelOrder) -> impl Iterator<Item = [u8; 4]> + '_ {
        let table = super::ramp(dark);
        self.image.levels.chunks_exact(self.image.width)
            .flat_map(|row| &row[self.column..self.column + self.width])
            .map(move |level| {
                let [r, g, b] = table[*level as usize];
                match order {
                    PixelOrder::Rgba => [r, g, b, 255],
                    PixelOrder::Bgra => [b, g, r, 255],
                }
            })
    }
}

impl Spectrogram {
    pub fn view(self: Arc<Self>, index: usize) -> Option<TileView> {
        let column = index.checked_mul(Self::TILE_COLUMNS).filter(|&c| c < self.width)?;
        let width = Self::TILE_COLUMNS.min(self.width - column);
        Some(TileView { column, width, rows: self.rows, image: self })
    }

    /// The widest a tile may be: the largest texture Direct3D feature level 11 promises (and Win2D's
    /// `CanvasDevice.MaximumBitmapSizeInPixels` on such a device).
    pub const TILE_COLUMNS: usize = 16_384;

    /// `samples` are interleaved, `channels` per frame; the mono mix is analysed.
    pub fn compute(samples: &[f32], channels: usize, sample_rate: f64, options: &SpectrogramOptions) -> Result<Spectrogram> {
        let frames = frames_of(samples, channels)?;
        let SpectrogramOptions { fft_size, hop, rows, f_min, f_max, floor_db } = *options;
        let bad = |message: String| Err(CoreError::InvalidAudio { message });
        if !(4..=1 << 20).contains(&fft_size) || !fft_size.is_power_of_two() {
            return bad(format!("unsupported FFT size {fft_size}"));
        }
        if !(1..=fft_size).contains(&hop) || !(1..=Self::TILE_COLUMNS).contains(&rows) {
            return bad(format!("unsupported hop {hop} or row count {rows}"));
        }
        let f_max_c = f_max.min(sample_rate / 2.0);
        if !sample_rate.is_finite() || !f_max.is_finite() || !floor_db.is_finite()
            || !(f_min > 0.0 && f_max_c > f_min && floor_db < 0.0) || !(f_max_c / f_min).is_finite() {
            return bad(format!("sample rate {sample_rate}, {f_min}–{f_max} Hz, floor {floor_db} dB"));
        }
        let half = fft_size / 2;
        // A short input is padded to one window. Bound the simultaneous f32 dB and u8 level
        // buffers to 512 MiB, in addition to the independently capped FFT scratch and row table.
        let cols = frames.checked_sub(fft_size).map_or(1, |rest| rest / hop + 1);
        let Some(cells) = cols.checked_mul(rows).filter(|&n| n <= (512 << 20) / 5) else {
            return bad("spectrogram exceeds the analysis memory budget".into());
        };

        // vDSP's normalised Hann window: sqrt(2/3)·(1 − cos(2πi/N))
        let norm = (2.0f64 / 3.0).sqrt();
        let window: Vec<f32> = (0..fft_size)
            .map(|i| (norm * (1.0 - (2.0 * std::f64::consts::PI * i as f64 / fft_size as f64).cos())) as f32)
            .collect();

        // row -> bin range (log spaced); a row shows the loudest bin it covers
        let bin_hz = sample_rate / fft_size as f64;
        let ranges: Vec<(usize, usize)> = (0..rows)
            .map(|r| {
                let t0 = (rows - 1 - r) as f64 / rows as f64;
                let t1 = (rows - r) as f64 / rows as f64;
                let f0 = f_min * (f_max_c / f_min).powf(t0);
                let f1 = f_min * (f_max_c / f_min).powf(t1);
                let b0 = ((f0 / bin_hz) as usize).clamp(1, half - 1);
                let b1 = ((f1 / bin_hz).ceil() as usize).max(b0 + 1);
                (b0.min(half - 1), b1.min(half))
            })
            .collect();

        let fft = Fft::new(fft_size);
        let mut dbs = vec![-200.0f32; cells];
        let (mut re, mut im) = (vec![0.0f32; fft_size], vec![0.0f32; fft_size]);
        let mut mag = vec![0.0f32; half];
        let ch = channels as f32;
        let scale = 1.0 / fft_size as f32;

        for col in 0..cols {
            let start = col * hop;
            for i in 0..fft_size {
                let f = start + i;
                let mut m = 0.0f32;
                if f < frames {
                    for s in &samples[f * channels..(f + 1) * channels] {
                        m += s;
                    }
                }
                re[i] = m / ch * window[i];
                im[i] = 0.0;
            }
            fft.forward(&mut re, &mut im);
            // Accelerate's packed real FFT gives twice the mathematical transform; its squared size is 4|X|²
            for b in 0..half {
                mag[b] = 4.0 * (re[b] * re[b] + im[b] * im[b]);
            }
            for (r, (lo, hi)) in ranges.iter().enumerate() {
                let mut acc = 0.0f32;
                for m in &mag[*lo..*hi] {
                    acc = acc.max(*m);
                }
                dbs[r * cols + col] = 10.0 * (acc * scale * scale + 1e-20).log10();
            }
        }

        // map [loudest - range, loudest] to 0...255 (range = -floor), so every song gets full contrast
        let top = dbs.iter().copied().fold(f32::MIN, f32::max);
        let range = -floor_db;
        let levels = dbs.iter().map(|db| ((db - (top - range)) / range * 255.0).clamp(0.0, 255.0) as u8).collect();

        Ok(Spectrogram {
            levels,
            width: cols,
            hop,
            sample_rate,
            rows,
            f_min,
            f_max: f_max_c,
            time_offset: (fft_size - hop) as f64 / (2.0 * sample_rate),
        })
    }

    pub fn level(&self, row: usize, column: usize) -> u8 {
        self.levels[row * self.width + column]
    }

    /// Row (0 = top) for a frequency, for drawing a frequency scale.
    pub fn row_for(&self, hz: f64) -> f64 {
        let t = (hz / self.f_min).ln() / (self.f_max / self.f_min).ln();
        self.rows as f64 * (1.0 - t)
    }

    /// Time (s) of a column's left edge.
    pub fn time_of(&self, column: f64) -> f64 {
        self.time_offset + column * self.hop as f64 / self.sample_rate
    }

    /// The column (fractional) a time falls in.
    pub fn column_at(&self, seconds: f64) -> f64 {
        (seconds - self.time_offset) * self.sample_rate / self.hop as f64
    }

    pub fn tile_count(&self) -> usize {
        self.tile_count_of(Self::TILE_COLUMNS)
    }

    pub fn tile(&self, index: usize) -> Option<SpectrogramTile> {
        self.tile_of(index, Self::TILE_COLUMNS)
    }

    /// Tiles of another width (a device that promises less, or more).
    pub fn tile_count_of(&self, tile_columns: usize) -> usize {
        self.width.div_ceil(tile_columns.max(1))
    }

    pub fn tile_of(&self, index: usize, tile_columns: usize) -> Option<SpectrogramTile> {
        let tile_columns = tile_columns.max(1);
        let column = index.checked_mul(tile_columns).filter(|c| *c < self.width)?;
        let width = tile_columns.min(self.width - column);
        let mut levels = Vec::with_capacity(width * self.rows);
        for r in 0..self.rows {
            let at = r * self.width + column;
            levels.extend_from_slice(&self.levels[at..at + width]);
        }
        Some(SpectrogramTile { index, column, width, rows: self.rows, levels })
    }
}

#[cfg(test)]
mod tests {
    use super::super::{golden, golden_signal, unhex};
    use super::*;

    fn sine(hz: f64, sample_rate: f64, frames: usize, channels: usize) -> Vec<f32> {
        (0..frames)
            .flat_map(|i| {
                let v = (2.0 * std::f64::consts::PI * hz * i as f64 / sample_rate).sin() as f32 * 0.5;
                vec![v; channels]
            })
            .collect()
    }

    fn default_of(samples: &[f32], channels: usize, sample_rate: f64) -> Spectrogram {
        Spectrogram::compute(samples, channels, sample_rate, &SpectrogramOptions::default()).unwrap()
    }

    #[test]
    fn the_size_follows_the_length() {
        for (frames, want) in [(0usize, 1usize), (1000, 1), (2047, 1), (2048, 1), (2303, 1), (2304, 2), (48_000, 180), (48_127, 180), (48_128, 181)] {
            let s = default_of(&vec![0.0; frames], 1, 48_000.0);
            assert_eq!((s.width, s.rows, s.levels.len()), (want, 256, want * 256), "{frames} frames");
        }
        let s = default_of(&vec![0.0; 9000], 2, 44_100.0);
        assert_eq!((s.width, s.hop, s.sample_rate, s.f_min, s.f_max), (10, 256, 44_100.0, 40.0, 20_000.0));
        assert_eq!(s.time_offset, (1024.0 - 128.0) / 44_100.0);
        // a low sample rate cuts the top of the scale at half of it
        assert_eq!(default_of(&vec![0.0; 4096], 1, 16_000.0).f_max, 8000.0);
    }

    #[test]
    fn a_tone_is_one_bright_line_at_its_frequency() {
        let sr = 48_000.0;
        for hz in [100.0, 440.0, 1000.0, 5000.0, 15_000.0] {
            let s = default_of(&sine(hz, sr, 24_000, 2), 2, sr);
            let want = s.row_for(hz);
            for col in [0, s.width / 2, s.width - 1] {
                let brightest = (0..s.rows).max_by_key(|r| s.level(*r, col)).unwrap();
                assert!(s.level(brightest, col) >= 250, "{hz} Hz column {col}: {}", s.level(brightest, col));
                assert!((brightest as f64 + 0.5 - want).abs() <= 6.0, "{hz} Hz: row {brightest}, wanted {want:.1}");
                // far from the tone it is dark (the window's skirt is gone 60 rows away)
                let far = if brightest > 128 { brightest - 100 } else { brightest + 100 };
                assert!(s.level(far, col) < 40, "{hz} Hz row {far}: {}", s.level(far, col));
            }
        }
    }

    #[test]
    fn an_impulse_is_a_bright_column_for_as_long_as_a_window_covers_it() {
        let sr = 48_000.0;
        let mut samples = vec![0.0f32; 20_000];
        samples[10_000] = 1.0;
        let s = default_of(&samples, 1, sr);
        // columns whose window [col·256, col·256 + 2048) holds frame 10,000: 32 … 39
        let lit: Vec<usize> = (0..s.width).filter(|c| s.level(128, *c) > 0).collect();
        assert_eq!((lit.first(), lit.last()), (Some(&32), Some(&39)));
        // brightest where the click sits in the middle of the window, in every row (a click has every frequency)
        let best = (0..s.width).max_by_key(|c| s.level(128, *c)).unwrap();
        assert!((35..=36).contains(&best), "{best}");
        assert!((0..s.rows).all(|r| s.level(r, best) > 200));
        assert!((s.time_of(best as f64 + 0.5) - 10_000.0 / sr).abs() < 256.0 / sr);
        assert!((s.column_at(s.time_of(17.25)) - 17.25).abs() < 1e-9);
    }

    #[test]
    fn rows_are_spaced_by_ratio() {
        let s = default_of(&vec![0.0; 4096], 1, 48_000.0);
        assert!((s.row_for(20_000.0) - 0.0).abs() < 1e-9);
        assert!((s.row_for(40.0) - 256.0).abs() < 1e-9);
        let mid = (40.0f64 * 20_000.0).sqrt();                    // the geometric middle: 894 Hz
        assert!((s.row_for(mid) - 128.0).abs() < 1e-9);
        assert!((s.row_for(880.0) - s.row_for(440.0) - (s.row_for(1760.0) - s.row_for(880.0))).abs() < 1e-9);
    }

    #[test]
    fn silence_is_drawn_as_the_mac_draws_it() {
        // nothing is louder than anything else, so everything is "the loudest": full level (a quirk kept)
        let s = default_of(&vec![0.0; 4096], 2, 48_000.0);
        assert!(s.levels.iter().all(|l| *l == 255));
    }

    #[test]
    fn tiles_cover_every_column_once() {
        let s = Spectrogram { levels: (0..3 * 10).map(|i| i as u8).collect(), width: 10, hop: 256, sample_rate: 48_000.0, rows: 3,
                              f_min: 40.0, f_max: 20_000.0, time_offset: 0.0 };
        assert_eq!((s.tile_count(), s.tile_count_of(4), s.tile_count_of(5), s.tile_count_of(10), s.tile_count_of(11)), (1, 3, 2, 1, 1));
        let whole = s.tile(0).unwrap();
        assert_eq!((whole.column, whole.width, whole.rows, &whole.levels), (0, 10, 3, &s.levels));
        assert!(s.tile(1).is_none());

        let tiles: Vec<SpectrogramTile> = (0..3).map(|i| s.tile_of(i, 4).unwrap()).collect();
        assert_eq!(tiles.iter().map(|t| (t.index, t.column, t.width)).collect::<Vec<_>>(), [(0, 0, 4), (1, 4, 4), (2, 8, 2)]);
        assert_eq!(tiles[1].levels, [4, 5, 6, 7, 14, 15, 16, 17, 24, 25, 26, 27]);
        assert_eq!(tiles[2].levels, [8, 9, 18, 19, 28, 29]);       // the last tile is as wide as what is left
        assert!(s.tile_of(3, 4).is_none());
        assert!(s.tile_of(usize::MAX, 4).is_none());
        // put back side by side, the tiles are the spectrogram
        let mut back = vec![0u8; 30];
        for t in &tiles {
            for r in 0..t.rows {
                back[r * 10 + t.column..r * 10 + t.column + t.width].copy_from_slice(&t.levels[r * t.width..(r + 1) * t.width]);
            }
        }
        assert_eq!(back, s.levels);
        assert_eq!(tiles[2].pixels(true, PixelOrder::Bgra).len(), 2 * 3 * 4);
    }

    #[test]
    fn a_long_song_is_cut_at_the_texture_limit() {
        // 16,384 columns + 1: the second tile holds the one column left
        let frames = 2048 + 256 * Spectrogram::TILE_COLUMNS;
        let mut samples = vec![0.0f32; frames];
        samples[frames - 1024] = 1.0;                              // a click in the last column's window
        let s = default_of(&samples, 1, 48_000.0);
        assert_eq!((s.width, s.tile_count()), (Spectrogram::TILE_COLUMNS + 1, 2));
        let (first, last) = (s.tile(0).unwrap(), s.tile(1).unwrap());
        assert_eq!((first.column, first.width, first.levels.len()), (0, 16_384, 16_384 * 256));
        assert_eq!((last.column, last.width, last.levels.len()), (16_384, 1, 256));
        assert_eq!(last.levels[128], s.level(128, 16_384));
        assert!(last.levels.iter().all(|l| *l > 200) && first.levels[..16_000].iter().all(|l| *l == 0));
        assert!(s.tile(2).is_none());
    }

    #[test]
    fn options_that_cannot_work_are_refused() {
        let bad = [
            SpectrogramOptions { fft_size: 1000, ..Default::default() },
            SpectrogramOptions { fft_size: 2, ..Default::default() },
            SpectrogramOptions { hop: 0, ..Default::default() },
            SpectrogramOptions { rows: 0, ..Default::default() },
            SpectrogramOptions { f_min: 0.0, ..Default::default() },
            SpectrogramOptions { f_max: 30.0, ..Default::default() },
            SpectrogramOptions { floor_db: 0.0, ..Default::default() },
        ];
        for o in bad {
            assert_eq!(Spectrogram::compute(&[0.0; 64], 1, 48_000.0, &o).unwrap_err().code(), "invalid_audio", "{o:?}");
        }
        let ok = SpectrogramOptions::default();
        assert_eq!(Spectrogram::compute(&[0.0; 3], 2, 48_000.0, &ok).unwrap_err().code(), "invalid_audio");
        assert_eq!(Spectrogram::compute(&[0.0; 4], 2, 0.0, &ok).unwrap_err().code(), "invalid_audio");
        assert_eq!(Spectrogram::compute(&[0.0; 4], 2, f64::NAN, &ok).unwrap_err().code(), "invalid_audio");
    }

    #[test]
    fn rejects_overflow_and_excessive_analysis_memory_before_allocating() {
        for (fft_size, hop, rows) in [(1usize << (usize::BITS - 1), 1, 1), (4, usize::MAX, 1),
            (8, 9, 1), (8, 1, usize::MAX), (4, 1, 16384)] {
            let opts = SpectrogramOptions { fft_size, hop, rows, ..Default::default() };
            assert!(Spectrogram::compute(&[0.0; 8192], 1, 48_000.0, &opts).is_err());
        }
    }

    #[test]
    fn tile_view_preserves_one_strided_image_across_replacement() {
        let opts = SpectrogramOptions { fft_size: 4, hop: 1, rows: 3, ..Default::default() };
        let mut current = Arc::new(Spectrogram::compute(&sine(440.0, 48000.0, 16400, 1), 1, 48000.0, &opts).unwrap());
        let view = current.clone().view(1).unwrap();
        let expected = current.tile(1).unwrap();
        current = Arc::new(default_of(&[0.0; 4], 1, 48000.0));
        assert!(current.clone().view(1).is_none());
        assert_eq!((view.width, view.rows), (expected.width, expected.rows));
        assert_eq!(view.pixels(true, PixelOrder::Bgra).flatten().collect::<Vec<_>>(), expected.pixels(true, PixelOrder::Bgra));
    }

    #[test]
    fn the_mac_app_gets_the_same_picture() {
        let g = &golden()["spectrogram"];
        let frames = g["frames"].as_u64().unwrap() as usize;
        let s = default_of(&golden_signal(frames), 2, g["sample_rate"].as_f64().unwrap());
        assert_eq!(s.width as u64, g["width"].as_u64().unwrap());
        assert_eq!(s.rows as u64, g["rows"].as_u64().unwrap());
        assert_eq!(s.f_max, g["f_max"].as_f64().unwrap());
        assert_eq!(s.time_offset, g["time_offset"].as_f64().unwrap());
        let want = unhex(g["levels"].as_str().unwrap());
        assert_eq!(s.levels.len(), want.len());
        // Accelerate and this FFT round differently in the last bits; a level is a 0.29 dB step, so a value
        // sitting on a step's edge may land one step over
        let off: Vec<usize> = (0..want.len()).filter(|i| s.levels[*i] != want[*i]).collect();
        let worst = off.iter().map(|i| s.levels[*i].abs_diff(want[*i])).max().unwrap_or(0);
        println!("{} of {} levels differ from the Mac app's, by at most {worst}", off.len(), want.len());
        assert!(worst <= 1, "a level is off by {worst}");
        assert!(off.len() * 50 <= want.len(), "{} of {} levels differ", off.len(), want.len());
        // and the picture is a real one: all levels are used, not a flat field
        assert!(want.contains(&255) && want.iter().any(|l| *l < 64));
    }
}
