//! The waveform's peaks and the spectrogram of a slot: computed with the lock let go, kept only while the
//! slot still holds the audio they were made from, and read back by the C ABI's copy functions.

use std::sync::Arc;

use serde_json::{json, Value};

use crate::analysis::{Peaks, Spectrogram, SpectrogramOptions};
use crate::error::Result;
use crate::ffi::core::{invalid, Core};

/// `ComputeSpectrogram`'s options: what the command left out is the default.
pub(super) fn spectrogram_options(fft_size: Option<usize>, hop: Option<usize>, rows: Option<usize>, f_min: Option<f64>, f_max: Option<f64>, floor_db: Option<f32>) -> SpectrogramOptions {
    let d = SpectrogramOptions::default();
    SpectrogramOptions {
        fft_size: fft_size.unwrap_or(d.fft_size),
        hop: hop.unwrap_or(d.hop),
        rows: rows.unwrap_or(d.rows),
        f_min: f_min.unwrap_or(d.f_min),
        f_max: f_max.unwrap_or(d.f_max),
        floor_db: floor_db.unwrap_or(d.floor_db),
    }
}

impl Core {
    pub(super) fn compute_peaks(&self, slot: usize, block_size: usize) -> Result<Value> {
        let (generation, pcm) = self.begin_load(|s| s.slot(slot))?;
        let peaks = Arc::new(Peaks::compute(pcm.samples(), pcm.channels(), block_size)?);
        let reply = json!({"slot": slot, "blocks": peaks.mins.len(), "block_size": peaks.block_size, "frames": peaks.frames, "top": peaks.top,
            // how much of the song the blocks cover: a fix can be shorter or longer than the original
            "seconds": peaks.frames as f64 / pcm.sample_rate()});
        self.with_current(generation, |s| {
            if !s.slot(slot)?.same(&pcm) { return Err(invalid("slot changed during analysis")); }
            s.peaks.insert(slot, (pcm, peaks));
            Ok(reply)
        })
    }

    pub(super) fn compute_spectrogram(&self, slot: usize, options: &SpectrogramOptions) -> Result<Value> {
        let (generation, pcm) = self.begin_load(|s| s.slot(slot))?;
        let sp = Arc::new(Spectrogram::compute(pcm.samples(), pcm.channels(), pcm.sample_rate(), options)?);
        let reply = json!({
            "slot": slot, "columns": sp.width, "rows": sp.rows, "tiles": sp.tile_count(), "tile_columns": Spectrogram::TILE_COLUMNS,
            "hop": sp.hop, "sample_rate": sp.sample_rate, "f_min": sp.f_min, "f_max": sp.f_max, "time_offset": sp.time_offset,
        });
        self.with_current(generation, |s| {
            if !s.slot(slot)?.same(&pcm) { return Err(invalid("slot changed during analysis")); }
            s.spectrograms.insert(slot, (pcm, sp));
            Ok(reply)
        })
    }

    /// The peaks computed for a slot, while the slot still holds the audio they were made from.
    pub fn peaks(&self, slot: usize) -> Result<Arc<Peaks>> {
        self.with_session(|s| {
            let now = s.player().source(slot);
            match s.peaks.get(&slot) {
                Some((of, peaks)) if now.is_some_and(|n| n.same(of)) => Ok(peaks.clone()),
                _ => Err(invalid(format!("no peaks for slot {slot}: ComputePeaks first (again after its audio changed)"))),
            }
        })
    }

    /// A tile of the spectrogram computed for a slot: its width, its rows and its pixels.
    pub fn spectrogram_tile(&self, slot: usize, tile: usize) -> Result<crate::analysis::spectrogram::TileView> {
        let sp = self.with_session(|s| {
            let now = s.player().source(slot);
            match s.spectrograms.get(&slot) {
                Some((of, sp)) if now.is_some_and(|n| n.same(of)) => Ok(sp.clone()),
                _ => Err(invalid(format!("no spectrogram for slot {slot}: ComputeSpectrogram first (again after its audio changed)"))),
            }
        })?;
        sp.view(tile).ok_or_else(|| invalid(format!("no tile {tile} for slot {slot}")))
    }
}
