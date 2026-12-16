//! The player: what is heard, sample-locked across every version of a song.
//!
//! | module | what it is | ported from |
//! |---|---|---|
//! | [`pcm`] | a sound in memory (mapped float32), decoding, the level meter | `PCM.swift`, `AppModel.levels(at:)` |
//! | [`render`] | the state the audio thread renders from: slots, taps, tails, loops, stems | `Player.swift` (`RenderState`) |
//! | [`dsp`] | time stretch, band filter, sample-rate converter | `AVAudioUnitTimePitch`, `AVAudioUnitEQ`, the system converter |
//! | [`output`] | the output device (cpal: CoreAudio, WASAPI) or none | `AVAudioEngine` |
//! | [`player`] | the control calls, and the chain from the mixer to the device | `Player.swift` (`Player`) |
//! | [`transport`] | the cursor, the loop, loudness match, what is heard, the meter | `AppModel.swift` (transport) |

pub mod dsp;
pub mod input;
pub mod output;
pub mod pcm;
pub mod player;
pub mod render;
pub mod transport;

#[cfg(test)]
mod player_tests;
#[cfg(test)]
mod render_tests;

pub use output::{OutputEvent, OutputFormat, OutputKind};
pub use pcm::{levels_at, Pcm};
pub use player::Player;
pub use transport::Transport;
pub use render::{is_codec, reference_of, removed, uses, LoopRange, RenderState, CODEC_SLOTS, MASTER_SLOT, SLOT_COUNT, SPARE_SLOT, STEM_COUNT, TAIL_COUNT};
