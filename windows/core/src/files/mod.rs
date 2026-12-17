//! Where things live and how they are written.
//!
//! - [`paths`]: this user's folders, by platform (the same rules as the engine's `_os.py`, so the app and
//!   the engine find each other's files);
//! - [`names`]: file names both macOS and Windows accept, compared composed (NFC);
//! - [`atomic`]: temp file + rename, with the Windows retries;
//! - [`project`]: one project folder (`ProjectFiles.swift`): read, write, "did it change";
//! - [`cache`]: copies of engine-owned audio in the project's `.cache/`, so the app never holds a file the
//!   engine must be able to replace.

pub mod atomic;
pub mod cache;
pub mod names;
pub mod paths;
pub mod project;
pub mod runners;

pub use atomic::{replace, unlink, write_atomic, write_json_atomic};
pub use cache::CacheKey;
pub use names::{nfc, portable_name, reserved_name, same_name};
pub use paths::{Host, Platform};
pub use project::{list_projects, FileStamp, Poller, ProjectFiles};
pub use runners::StemRunner;
