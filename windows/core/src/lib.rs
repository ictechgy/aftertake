//! `aftertake-core`: what the Windows app shares with the Mac app, without a UI.
//!
//! The Mac app is Swift (`app/`), the engine is Python (`engine/`); they meet only in the files of a project
//! folder (DESIGN.md). This crate is the Windows side of that meeting, written so that any UI can sit on
//! it: it depends on no UI toolkit, and it is built both as a Rust library and as `aftertake_core.dll`.
//!
//! | module | what it is | ported from |
//! |---|---|---|
//! | [`model`] | the file contract: every JSON file of a project, and the Link wire types | `Models.swift`, `LinkProtocol.swift` |
//! | [`files`] | where things live, atomic writes, change detection, cache copies | `ProjectFiles.swift`, `MacPaths.swift`, `engine/_os.py` |
//! | [`analysis`] | waveform peaks and the spectrogram, with its tiles and colours | `Analysis.swift` |
//! | [`engine`] | running the Python engine: find it, start it, follow it, stop it | `AppModel.swift` (`launchEngineJob`) |
//! | [`audio`] | the player: sample-locked slots, difference taps, loops, stems, speed, the output device | `Player.swift`, `PCM.swift`, `AppModel.swift` (transport) |
//! | [`layout`] | where the timeline's lanes are and what stretch of the song is in view | `TimelineView.swift` (`TimelineLayout`, the time axis) |
//! | [`app`] | the song screen without its drawing: markers, slots, folds, 쉽게 다듬기, the release checklist, undo | `AppModel.swift`, `AppModel+Easy.swift`, `ReleaseChecklist.swift` |
//! | [`link`] | AfterTake Link: the HTTP/1.1 + event-stream server the iPhone app talks to over Tailscale | `AfterTakeLinkServer.swift`, `AppModel+Link.swift` |
//! | [`ffi`] | the C ABI of `aftertake_core.dll` (`include/aftertake_core.h`) | (the WinUI 3 app calls it through `windows/WinUI/Core/`) |
//!
//! Nothing in this crate calls back into a UI: the UI asks, reads numbers every frame and drains events
//! ([`ffi`]). Errors carry a stable code ([`CoreError::code`]).

// `!(x > 0.0)` is written on purpose where a NaN must count as "not positive" (a sample rate, an amount);
// `x <= 0.0` would let a NaN through.
#![allow(clippy::neg_cmp_op_on_partial_ord)]
// `a % b != 0` rather than `is_multiple_of`: the latter needs a newer compiler than this crate asks for.
#![allow(clippy::manual_is_multiple_of)]

pub mod analysis;
pub mod app;
pub mod audio;
pub mod beat;
pub mod engine;
pub mod error;
pub mod ffi;
pub mod files;
pub mod layout;
pub mod link;
pub mod model;

#[cfg(test)]
mod transport_tests;

pub use error::CoreError;

/// The crate's version, for the app's About box and the engine's diagnostics.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
