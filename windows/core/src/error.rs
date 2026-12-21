//! One error type for the whole core. Each kind has a stable code (for the C ABI and for logs) and a message
//! for a developer; what the user reads is the UI's to say, from the code.

use std::fmt;
use std::io;
use std::path::PathBuf;

#[derive(Debug)]
pub enum CoreError {
    MissingFixes(Vec<usize>),
    StaleFixes(Vec<usize>),
    MacBeatAudio,
    /// A file or folder could not be read, written, moved or removed.
    Io { path: PathBuf, source: io::Error },
    /// A file is there but is not what the contract says (or not JSON at all).
    Decode { file: String, message: String },
    /// A value could not be written as JSON.
    Encode { file: String, message: String },
    /// The file on disk was written by a newer contract: this build must not write over it.
    UnsupportedSchemaVersion { file: String, found: i64, supported: i64 },
    /// A name that cannot be a project file on every system (see `files::names`).
    InvalidName { name: String, why: &'static str },
    /// The engine could not be found on this machine.
    EngineNotFound { looked_in: Vec<PathBuf> },
    /// The engine could not be started.
    EngineSpawn { program: PathBuf, source: io::Error },
    /// The engine ran and said no: its exit code and what it wrote (the last lines).
    EngineFailed { code: Option<i32>, output: String },
    /// The engine was stopped because the caller asked.
    EngineCancelled,
    /// The engine was stopped because it ran past its time.
    EngineTimedOut { seconds: f64 },
    /// Audio that cannot be analysed as given (no channels, a length that is not whole frames).
    InvalidAudio { message: String },
    /// A caller of the C ABI asked for something that cannot be (a command that is not JSON, a slot that does
    /// not exist, a path outside the project).
    InvalidArgument { message: String },
    /// A command that needs an open project, with none open.
    NoProject,
    /// A fault in the core itself (a panic caught at the C boundary). The handle stays usable.
    Internal { message: String },
}

impl CoreError {
    /// A short name that never changes, for callers that cannot match on the enum.
    pub fn code(&self) -> &'static str {
        match self {
            CoreError::MissingFixes(_) => "missing_fixes",
            CoreError::StaleFixes(_) => "stale_fixes",
            CoreError::MacBeatAudio => "mac_beat_audio",
            CoreError::Io { .. } => "io",
            CoreError::Decode { .. } => "decode",
            CoreError::Encode { .. } => "encode",
            CoreError::UnsupportedSchemaVersion { .. } => "unsupported_schema_version",
            CoreError::InvalidName { .. } => "invalid_name",
            CoreError::EngineNotFound { .. } => "engine_not_found",
            CoreError::EngineSpawn { .. } => "engine_spawn",
            CoreError::EngineFailed { .. } => "engine_failed",
            CoreError::EngineCancelled => "engine_cancelled",
            CoreError::EngineTimedOut { .. } => "engine_timed_out",
            CoreError::InvalidAudio { .. } => "invalid_audio",
            CoreError::InvalidArgument { .. } => "invalid_argument",
            CoreError::NoProject => "no_project",
            CoreError::Internal { .. } => "internal",
        }
    }

    pub(crate) fn io(path: impl Into<PathBuf>, source: io::Error) -> CoreError {
        CoreError::Io { path: path.into(), source }
    }
}

impl fmt::Display for CoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CoreError::MissingFixes(numbers) => write!(f, "Missing chosen fixes on marks {numbers:?}"),
            CoreError::StaleFixes(numbers) => write!(f, "Stale chosen fixes on marks {numbers:?}"),
            CoreError::MacBeatAudio => f.write_str("Bounce on a Mac to include audio clips and Audio Units"),
            CoreError::Io { path, source } => write!(f, "{}: {source}", path.display()),
            CoreError::Decode { file, message } => write!(f, "cannot read {file}: {message}"),
            CoreError::Encode { file, message } => write!(f, "cannot write {file}: {message}"),
            CoreError::UnsupportedSchemaVersion { file, found, supported } => write!(
                f,
                "{file} was written by a newer AfterTake (schema_version {found}; this build knows {supported}): not written over"
            ),
            CoreError::InvalidName { name, why } => write!(f, "{name:?} cannot be a project file name: {why}"),
            CoreError::EngineNotFound { looked_in } => {
                let places: Vec<String> = looked_in.iter().map(|p| p.display().to_string()).collect();
                write!(f, "the engine was not found (looked in: {})", places.join(", "))
            }
            CoreError::EngineSpawn { program, source } => write!(f, "cannot start {}: {source}", program.display()),
            CoreError::EngineFailed { code, output } => match code {
                Some(code) => write!(f, "the engine failed (exit {code}): {output}"),
                None => write!(f, "the engine was killed: {output}"),
            },
            CoreError::EngineCancelled => f.write_str("the engine was stopped"),
            CoreError::EngineTimedOut { seconds } => write!(f, "the engine did not finish in {seconds} s"),
            CoreError::InvalidAudio { message } => write!(f, "cannot analyse this audio: {message}"),
            CoreError::InvalidArgument { message } => write!(f, "cannot do that: {message}"),
            CoreError::NoProject => f.write_str("no project is open"),
            CoreError::Internal { message } => write!(f, "a fault in the core: {message}"),
        }
    }
}

impl std::error::Error for CoreError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            CoreError::Io { source, .. } | CoreError::EngineSpawn { source, .. } => Some(source),
            _ => None,
        }
    }
}

pub type Result<T> = std::result::Result<T, CoreError>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_error_has_a_code_and_says_what_happened() {
        let all = [
            CoreError::io("a/b.json", io::Error::new(io::ErrorKind::NotFound, "gone")),
            CoreError::Decode { file: "marks.json".into(), message: "missing field `marks`".into() },
            CoreError::Encode { file: "marks.json".into(), message: "x".into() },
            CoreError::UnsupportedSchemaVersion { file: "marks.json".into(), found: 2, supported: 1 },
            CoreError::InvalidName { name: "nul.wav".into(), why: "a device name on Windows" },
            CoreError::EngineNotFound { looked_in: vec!["C:/x".into()] },
            CoreError::EngineSpawn { program: "uv".into(), source: io::Error::new(io::ErrorKind::NotFound, "gone") },
            CoreError::EngineFailed { code: Some(2), output: "✗ 곡을 찾지 못했어요".into() },
            CoreError::EngineCancelled,
            CoreError::EngineTimedOut { seconds: 30.0 },
            CoreError::InvalidAudio { message: "0 channels".into() },
            CoreError::InvalidArgument { message: "slot 99".into() },
            CoreError::NoProject,
            CoreError::Internal { message: "panic".into() },
        ];
        // the eleven codes Part 1 gave out stay as they are: a UI already matches on them
        let first: Vec<&str> = all[..11].iter().map(CoreError::code).collect();
        assert_eq!(
            first,
            ["io", "decode", "encode", "unsupported_schema_version", "invalid_name", "engine_not_found", "engine_spawn", "engine_failed", "engine_cancelled", "engine_timed_out", "invalid_audio"]
        );
        let codes: std::collections::BTreeSet<&str> = all.iter().map(CoreError::code).collect();
        assert_eq!(codes.len(), all.len());
        for e in &all {
            assert!(e.code().bytes().all(|b| b.is_ascii_lowercase() || b == b'_'), "{}", e.code());
            assert!(!e.to_string().is_empty());
        }
        assert!(all[3].to_string().contains("schema_version 2"));
        assert!(all[7].to_string().contains("곡을 찾지 못했어요"));
    }
}
