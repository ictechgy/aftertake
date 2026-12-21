//! Running the Python engine (`AppModel.launchEngineJob` on the Mac).
//!
//! The app never links the engine: it starts it as a program, once per command, and reads what it prints.
//! This module finds it ([`EngineCommand`]), starts it with the environment it expects, follows its lines as
//! progress, and stops it and everything it started when asked or when it runs past its time.
//!
//! ```text
//! uv run --project <engine> aftertake-engine <args>      (development)
//! python.exe -m aftertake_engine.cli <args>               (bundled)
//! ```
//!
//! What the engine is told through its environment:
//!
//! | variable | value | why |
//! |---|---|---|
//! | `PYTHONUTF8` | `1` | Windows Python otherwise reads and writes files and pipes in the system code page (cp949) |
//! | `PYTHONIOENCODING` | `utf-8` | the same for stdin, stdout and stderr, also on a Python that ignores the first |
//! | `PYTHONUNBUFFERED` | `1` | a progress line arrives when it is printed, not when the buffer fills |
//! | `AFTERTAKE_LANG` | `ko`, `en`, `ja`, `zh-Hans` | the engine words its messages in the app's language |
//! | `AFTERTAKE_PROJECTS` | a folder | where the projects are, when the app knows better than the engine's default |
//!
//! [`Engine::run`] blocks until the command ends; the caller runs it on a thread of its own and keeps a
//! [`CancelHandle`]. Progress is handed to a callback on that same thread.

mod command;
mod lines;
mod tree;

pub use command::{bundled_pythons, find_uv, is_executable, EngineCommand, ENGINE_MODULE, ENGINE_SCRIPT};
pub use lines::{output_is_result, progress_line, LineSplitter, Utf8Stream};
pub use tree::{creation_flags, CREATE_NO_WINDOW, CREATE_SUSPENDED};

use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde::de::DeserializeOwned;

use crate::error::{CoreError, Result};

/// How long a stopped engine gets to end by itself before it is killed (the Mac app's 2 s).
pub const STOP_GRACE: Duration = Duration::from_secs(2);
/// How much of a failed command's output is kept in the error.
const ERROR_TAIL_CHARS: usize = 4000;
const TICK: Duration = Duration::from_millis(10);

/// The engine on this machine, and what every command is told.
#[derive(Debug, Clone)]
pub struct Engine {
    pub command: EngineCommand,
    /// `AFTERTAKE_LANG`: the app's language.
    pub lang: String,
    /// `AFTERTAKE_PROJECTS`, when the app says where the projects are.
    pub projects: Option<PathBuf>,
}

/// One engine command.
#[derive(Debug, Clone, Default)]
pub struct EngineJob {
    /// the engine's own arguments (`["checkup", "가상의-노래", "--json"]`)
    pub args: Vec<String>,
    /// more environment, for this command only
    pub env: Vec<(String, String)>,
    /// what to write to the engine's standard input (UTF-8 text, JSON), then close it
    pub stdin: Option<Vec<u8>>,
    /// stop it after this long
    pub timeout: Option<Duration>,
}

impl EngineJob {
    pub fn new<S: Into<String>>(args: impl IntoIterator<Item = S>) -> EngineJob {
        EngineJob { args: args.into_iter().map(Into::into).collect(), ..Default::default() }
    }

    pub fn stdin(mut self, text: &str) -> EngineJob {
        self.stdin = Some(text.as_bytes().to_vec());
        self
    }

    pub fn timeout(mut self, timeout: Duration) -> EngineJob {
        self.timeout = Some(timeout);
        self
    }

    pub fn env(mut self, key: &str, value: &str) -> EngineJob {
        self.env.push((key.to_string(), value.to_string()));
        self
    }
}

/// What a finished command printed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EngineOutput {
    /// standard output: the result of a `--json` command
    pub stdout: String,
    /// standard error: warnings, and the `✗ …` line of a failure
    pub stderr: String,
    /// both, in the order they arrived (what the Mac app calls the job's text); each stream's characters
    /// stay whole, wherever the other's chunks fell (see [`Utf8Stream`])
    pub text: String,
}

impl EngineOutput {
    /// The standard output as JSON.
    pub fn json<T: DeserializeOwned>(&self) -> Result<T> {
        serde_json::from_str(self.stdout.trim())
            .map_err(|e| CoreError::Decode { file: "engine output".into(), message: e.to_string() })
    }
}

/// Stops a running command from another thread. Cheap to clone; stopping twice, or after the end, is fine.
#[derive(Debug, Clone, Default)]
pub struct CancelHandle(Arc<AtomicBool>);

impl CancelHandle {
    pub fn new() -> CancelHandle {
        CancelHandle::default()
    }

    pub fn cancel(&self) {
        self.0.store(true, Ordering::SeqCst);
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

enum Piped {
    Chunk { stderr: bool, bytes: Vec<u8> },
    Eof,
}

fn pump(mut from: impl Read + Send + 'static, stderr: bool, to: mpsc::Sender<Piped>) {
    std::thread::spawn(move || {
        let mut buf = [0u8; 8192];
        loop {
            match from.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if to.send(Piped::Chunk { stderr, bytes: buf[..n].to_vec() }).is_err() {
                        break;
                    }
                }
            }
        }
        let _ = to.send(Piped::Eof);
    });
}

fn tail(text: &str) -> String {
    let text = text.trim();
    let count = text.chars().count();
    if count <= ERROR_TAIL_CHARS {
        return text.to_string();
    }
    text.chars().skip(count - ERROR_TAIL_CHARS).collect()
}

impl Engine {
    pub fn new(command: EngineCommand, lang: &str) -> Engine {
        Engine { command, lang: lang.to_string(), projects: None }
    }

    /// The environment added to this process's own for an engine command.
    pub fn environment(&self, job: &EngineJob) -> Vec<(String, String)> {
        let mut env = vec![
            ("AFTERTAKE_LANG".to_string(), self.lang.clone()),
            ("PYTHONUNBUFFERED".to_string(), "1".to_string()),
            ("PYTHONUTF8".to_string(), "1".to_string()),
            ("PYTHONIOENCODING".to_string(), "utf-8".to_string()),
        ];
        if let Some(projects) = &self.projects {
            env.push(("AFTERTAKE_PROJECTS".to_string(), projects.to_string_lossy().into_owned()));
        }
        env.extend(job.env.iter().cloned());
        env
    }

    /// Runs a command to its end.
    ///
    /// `on_progress` gets each line worth showing as it is printed (see [`progress_line`]); a `--json` or
    /// `--preview` command has none, its output being its result.
    ///
    /// Errors: [`CoreError::EngineSpawn`] when it cannot be started, [`CoreError::EngineCancelled`] when
    /// `cancel` was used (whatever the command had got to), [`CoreError::EngineTimedOut`] past the job's
    /// timeout, [`CoreError::EngineFailed`] when it ended with a non-zero code (with what it said).
    pub fn run(&self, job: &EngineJob, cancel: &CancelHandle, on_progress: &mut dyn FnMut(&str)) -> Result<EngineOutput> {
        if cancel.is_cancelled() {
            return Err(CoreError::EngineCancelled);
        }
        let program = self.command.program().to_path_buf();
        let mut command = Command::new(&program);
        command
            .args(self.command.argv(&job.args))
            .envs(self.environment(job))
            .stdin(if job.stdin.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if matches!(self.command, EngineCommand::Bundled { .. }) {
            command.env("PYTHONNOUSERSITE", "1");
            for key in ["PYTHONHOME", "PYTHONPATH", "PYTHONSTARTUP", "PYTHONUSERBASE", "VIRTUAL_ENV"] {
                command.env_remove(key);
            }
        }
        tree::prepare(&mut command);
        let mut child = command.spawn().map_err(|source| CoreError::EngineSpawn { program: program.clone(), source })?;
        let tree = tree::Tree::attach(&child).map_err(|source| CoreError::EngineSpawn { program, source })?;

        if let (Some(mut pipe), Some(bytes)) = (child.stdin.take(), job.stdin.clone()) {
            // on a thread of its own: a command that prints before it reads would otherwise fill its pipe
            // while we are still writing ours
            std::thread::spawn(move || {
                let _ = pipe.write_all(&bytes);
            });
        }
        let (tx, rx) = mpsc::channel();
        if let Some(out) = child.stdout.take() {
            pump(out, false, tx.clone());
        }
        if let Some(err) = child.stderr.take() {
            pump(err, true, tx.clone());
        }
        drop(tx);

        let quiet = output_is_result(&job.args);
        let started = Instant::now();
        // stdout and stderr are kept byte for byte; `text` joins them as they arrive, each decoded on its own
        // up to its last whole character, so a chunk of one never lands inside a character of the other
        let (mut stdout, mut stderr, mut text) = (Vec::new(), Vec::new(), String::new());
        let (mut out_text, mut err_text) = (Utf8Stream::new(), Utf8Stream::new());
        let (mut out_lines, mut err_lines) = (LineSplitter::new(), LineSplitter::new());
        let mut open_pipes = 2;
        let mut status: Option<ExitStatus> = None;
        let (mut cancelled, mut timed_out) = (false, false);
        let mut asked_to_stop: Option<Instant> = None;
        let mut exited_at: Option<Instant> = None;

        loop {
            match rx.recv_timeout(TICK) {
                Ok(Piped::Chunk { stderr: from_stderr, bytes }) => {
                    let lines = if from_stderr {
                        stderr.extend_from_slice(&bytes);
                        text.push_str(&err_text.feed(&bytes));
                        err_lines.feed(&bytes)
                    } else {
                        stdout.extend_from_slice(&bytes);
                        text.push_str(&out_text.feed(&bytes));
                        out_lines.feed(&bytes)
                    };
                    if !quiet {
                        lines.iter().filter_map(|l| progress_line(l)).for_each(|l| on_progress(&l));
                    }
                }
                Ok(Piped::Eof) => open_pipes -= 1,
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => open_pipes = 0,
            }

            if status.is_none() {
                if !cancelled && !timed_out {
                    if cancel.is_cancelled() {
                        cancelled = true;
                    } else if job.timeout.is_some_and(|limit| started.elapsed() >= limit) {
                        timed_out = true;
                    }
                    if cancelled || timed_out {
                        tree.terminate();
                        asked_to_stop = Some(Instant::now());
                    }
                }
                if asked_to_stop.is_some_and(|at| at.elapsed() >= STOP_GRACE) {
                    tree.kill();
                    let _ = child.kill();
                    asked_to_stop = None;
                }
                match child.try_wait() {
                    Ok(Some(s)) => {
                        status = Some(s);
                        exited_at = Some(Instant::now());
                        // whatever it left running goes with it (an ffmpeg after a stop; nothing, normally),
                        // which also closes the pipes we are still reading
                        tree.kill();
                    }
                    Ok(None) => {}
                    Err(source) => {
                        tree.kill();
                        return Err(CoreError::EngineSpawn { program: self.command.program().to_path_buf(), source });
                    }
                }
            }
            if status.is_some() && (open_pipes == 0 || exited_at.is_some_and(|at| at.elapsed() >= STOP_GRACE)) {
                break; // read to the end, or a pipe is held by something we could not stop: not waited for
            }
        }
        if !quiet {
            for last in [out_lines.finish(), err_lines.finish()].into_iter().flatten() {
                if let Some(line) = progress_line(&last) {
                    on_progress(&line);
                }
            }
        }

        // a character a stream never finished (it was killed mid-write) is shown as U+FFFD, once, at its end
        text.push_str(&out_text.finish());
        text.push_str(&err_text.finish());
        let output = EngineOutput {
            stdout: String::from_utf8_lossy(&stdout).into_owned(),
            stderr: String::from_utf8_lossy(&stderr).into_owned(),
            text,
        };
        if cancelled || cancel.is_cancelled() {
            return Err(CoreError::EngineCancelled);
        }
        if timed_out {
            return Err(CoreError::EngineTimedOut { seconds: job.timeout.unwrap_or_default().as_secs_f64() });
        }
        match status {
            Some(s) if s.success() => Ok(output),
            other => {
                let said = if output.stderr.trim().is_empty() { &output.text } else { &output.stderr };
                Err(CoreError::EngineFailed { code: other.and_then(|s| s.code()), output: tail(said) })
            }
        }
    }

    /// Runs a `--json` command and decodes what it printed.
    pub fn run_json<T: DeserializeOwned>(&self, job: &EngineJob, cancel: &CancelHandle) -> Result<T> {
        self.run(job, cancel, &mut |_| {})?.json()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_engine_is_told_utf8_its_language_and_where_the_projects_are() {
        let mut engine = Engine::new(EngineCommand::Other { program: "python3".into(), args: vec![] }, "ja");
        let env = engine.environment(&EngineJob::new(["list"]));
        let get = |env: &[(String, String)], k: &str| env.iter().rev().find(|(key, _)| key == k).map(|(_, v)| v.clone());
        assert_eq!(get(&env, "AFTERTAKE_LANG").as_deref(), Some("ja"));
        assert_eq!(get(&env, "PYTHONUTF8").as_deref(), Some("1"));
        assert_eq!(get(&env, "PYTHONIOENCODING").as_deref(), Some("utf-8"));
        assert_eq!(get(&env, "PYTHONUNBUFFERED").as_deref(), Some("1"));
        assert_eq!(get(&env, "AFTERTAKE_PROJECTS"), None);
        engine.projects = Some(PathBuf::from("/p/곡들"));
        let job = EngineJob::new(["list"]).env("AFTERTAKE_MODEL_CACHE", "/m").env("AFTERTAKE_LANG", "en");
        let env = engine.environment(&job);
        assert_eq!(get(&env, "AFTERTAKE_PROJECTS").as_deref(), Some("/p/곡들"));
        assert_eq!(get(&env, "AFTERTAKE_MODEL_CACHE").as_deref(), Some("/m"));
        assert_eq!(get(&env, "AFTERTAKE_LANG").as_deref(), Some("en"));           // a job's own value comes last, so it wins
    }

    #[test]
    fn a_program_that_is_not_there_is_a_spawn_error() {
        let engine = Engine::new(EngineCommand::Other { program: "/nowhere/aftertake-python".into(), args: vec![] }, "ko");
        let e = engine.run(&EngineJob::new(["list"]), &CancelHandle::new(), &mut |_| {}).unwrap_err();
        assert_eq!(e.code(), "engine_spawn");
        assert!(e.to_string().contains("aftertake-python"));
    }

    #[test]
    fn a_command_stopped_before_it_starts_never_runs() {
        let engine = Engine::new(EngineCommand::Other { program: "/nowhere/aftertake-python".into(), args: vec![] }, "ko");
        let cancel = CancelHandle::new();
        cancel.cancel();
        cancel.clone().cancel();
        assert_eq!(engine.run(&EngineJob::new(["list"]), &cancel, &mut |_| {}).unwrap_err().code(), "engine_cancelled");
    }

    #[test]
    fn a_long_failure_keeps_its_end() {
        let long = format!("{}끝", "가".repeat(5000));
        let kept = tail(&long);
        assert_eq!(kept.chars().count(), ERROR_TAIL_CHARS);
        assert!(kept.ends_with("끝"));
        assert_eq!(tail("  ✗ 짧은 말\n"), "✗ 짧은 말");
    }
}
