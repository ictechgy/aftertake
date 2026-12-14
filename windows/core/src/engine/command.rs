//! How the engine is started on this machine.
//!
//! Two ways, tried in this order:
//!
//! 1. **bundled**: a Python that ships with the app and has the engine installed in it:
//!    `python.exe -m aftertake_engine.cli <args>`. This is what a user's install runs.
//! 2. **development**: the repo's `engine/` through uv, as the Mac app does:
//!    `uv run --project <engine> aftertake-engine <args>`.
//!
//! `AFTERTAKE_PYTHON` names a Python outright; `AFTERTAKE_ENGINE_DIR` and `AFTERTAKE_UV` (the Mac app's
//! variable) name the engine folder and uv.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use crate::error::{CoreError, Result};
use crate::files::{Host, Platform};

/// The module `python -m` runs (it has a `__main__` guard) and the script uv runs (`[project.scripts]`).
pub const ENGINE_MODULE: &str = "aftertake_engine.cli";
pub const ENGINE_SCRIPT: &str = "aftertake-engine";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EngineCommand {
    /// A Python with the engine installed.
    Bundled { python: PathBuf },
    /// The repo's engine, through uv.
    Dev { uv: PathBuf, engine_dir: PathBuf },
    /// Any program with leading arguments (tests; a wrapper script).
    Other { program: PathBuf, args: Vec<String> },
}

impl EngineCommand {
    pub fn program(&self) -> &Path {
        match self {
            EngineCommand::Bundled { python } => python,
            EngineCommand::Dev { uv, .. } => uv,
            EngineCommand::Other { program, .. } => program,
        }
    }

    /// The arguments after the program, for an engine command line `args`.
    pub fn argv(&self, args: &[String]) -> Vec<OsString> {
        let mut out: Vec<OsString> = match self {
            EngineCommand::Bundled { .. } => vec!["-m".into(), ENGINE_MODULE.into()],
            EngineCommand::Dev { engine_dir, .. } => {
                vec!["run".into(), "--project".into(), engine_dir.clone().into_os_string(), ENGINE_SCRIPT.into()]
            }
            EngineCommand::Other { args, .. } => args.iter().map(OsString::from).collect(),
        };
        out.extend(args.iter().map(OsString::from));
        out
    }

    /// Finds the engine for an app that lives in `app_dir` (the folder of its executable).
    pub fn locate(app_dir: &Path, host: &Host) -> Result<EngineCommand> {
        Self::locate_with(app_dir, host, &is_file, &is_executable)
    }

    /// `locate`, with the two file checks given (so the Windows rules are tested on a Mac).
    pub fn locate_with(app_dir: &Path, host: &Host, is_file: &dyn Fn(&Path) -> bool, is_executable: &dyn Fn(&Path) -> bool) -> Result<EngineCommand> {
        let mut looked_in = Vec::new();
        let var = |k: &str| host.env.get(k).filter(|v| !v.is_empty());

        if let Some(custom) = var("AFTERTAKE_PYTHON") {
            let python = host.expand_user(custom);
            if is_executable(&python) {
                return Ok(EngineCommand::Bundled { python });
            }
            looked_in.push(python);
        }
        for candidate in bundled_pythons(app_dir, host.platform) {
            if is_executable(&candidate) {
                return Ok(EngineCommand::Bundled { python: candidate });
            }
            looked_in.push(candidate);
        }

        let engine_dir = match var("AFTERTAKE_ENGINE_DIR") {
            Some(dir) => Some(host.expand_user(dir)).filter(|d| is_file(&d.join("pyproject.toml"))),
            None => app_dir.ancestors().take(9).map(|d| d.join("engine")).find(|d| is_file(&d.join("pyproject.toml"))),
        };
        match (engine_dir, find_uv(host, is_executable)) {
            (Some(engine_dir), Some(uv)) => Ok(EngineCommand::Dev { uv, engine_dir }),
            (engine_dir, uv) => {
                if engine_dir.is_none() {
                    looked_in.push(app_dir.join("engine").join("pyproject.toml"));
                }
                if uv.is_none() {
                    looked_in.push(PathBuf::from(uv_name(host.platform)));
                }
                Err(CoreError::EngineNotFound { looked_in })
            }
        }
    }
}

/// Where a bundled Python may sit under the app's folder. (The installer is not built yet; these are the two
/// layouts it may use: python.org's embeddable package on Windows, a relocatable build elsewhere.)
pub fn bundled_pythons(app_dir: &Path, platform: Platform) -> Vec<PathBuf> {
    let tails: &[&[&str]] = match platform {
        Platform::Windows => &[&["engine", "python", "python.exe"], &["python", "python.exe"]],
        _ => &[&["engine", "python", "bin", "python3"], &["python", "bin", "python3"]],
    };
    tails.iter().map(|tail| tail.iter().fold(app_dir.to_path_buf(), |p, part| p.join(part))).collect()
}

fn uv_name(platform: Platform) -> &'static str {
    if platform == Platform::Windows { "uv.exe" } else { "uv" }
}

/// uv, as the Mac app looks for it: `AFTERTAKE_UV`, then `PATH`, then where its installers put it.
pub fn find_uv(host: &Host, is_executable: &dyn Fn(&Path) -> bool) -> Option<PathBuf> {
    let windows = host.platform == Platform::Windows;
    let sep = if windows { '\\' } else { '/' };
    if let Some(custom) = host.env.get("AFTERTAKE_UV").filter(|v| !v.is_empty()) {
        let path = host.expand_user(custom);
        if is_executable(&path) {
            return Some(path);
        }
    }
    let mut dirs: Vec<String> = Vec::new();
    // Windows names the variable Path; its environment is case-blind
    let path_var = host.env.iter().find(|(k, _)| if windows { k.eq_ignore_ascii_case("PATH") } else { *k == "PATH" });
    if let Some((_, path)) = path_var {
        dirs.extend(path.split(if windows { ';' } else { ':' }).map(|d| d.trim_matches('"').to_string()));
    }
    let home = host.home.trim_end_matches(['/', '\\']);
    if windows {
        dirs.extend([format!("{home}\\.local\\bin"), format!("{home}\\.cargo\\bin")]);
    } else {
        dirs.extend([format!("{home}/.local/bin"), "/opt/homebrew/bin".into(), "/usr/local/bin".into(), format!("{home}/.cargo/bin")]);
    }
    let name = uv_name(host.platform);
    dirs.iter().filter(|d| !d.is_empty()).map(|d| PathBuf::from(format!("{}{sep}{name}", d.trim_end_matches(['/', '\\'])))).find(|p| is_executable(p))
}

fn is_file(path: &Path) -> bool {
    path.is_file()
}

/// A file that can be run: on Windows any file, elsewhere one with an execute bit.
pub fn is_executable(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else { return false };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    fn args(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }

    fn strings(v: Vec<OsString>) -> Vec<String> {
        v.into_iter().map(|s| s.into_string().unwrap()).collect()
    }

    /// A made-up disk: the paths that exist.
    fn disk(paths: &[&str]) -> impl Fn(&Path) -> bool {
        let set: BTreeSet<PathBuf> = paths.iter().map(PathBuf::from).collect();
        move |p: &Path| set.contains(p)
    }

    #[test]
    fn the_command_line_is_the_mac_apps_or_python_dash_m() {
        let dev = EngineCommand::Dev { uv: "/opt/homebrew/bin/uv".into(), engine_dir: "/repo/engine".into() };
        assert_eq!(dev.program(), Path::new("/opt/homebrew/bin/uv"));
        assert_eq!(strings(dev.argv(&args(&["checkup", "가상의-노래", "--json"]))),
                   ["run", "--project", "/repo/engine", "aftertake-engine", "checkup", "가상의-노래", "--json"]);
        let bundled = EngineCommand::Bundled { python: r"C:\App\engine\python\python.exe".into() };
        assert_eq!(strings(bundled.argv(&args(&["list"]))), ["-m", "aftertake_engine.cli", "list"]);
        let other = EngineCommand::Other { program: "python3".into(), args: args(&["fake.py"]) };
        assert_eq!(strings(other.argv(&args(&["x"]))), ["fake.py", "x"]);
    }

    #[test]
    fn the_names_are_the_engines_own() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../engine");
        let pyproject = std::fs::read_to_string(root.join("pyproject.toml")).unwrap();
        assert!(pyproject.contains(&format!("{ENGINE_SCRIPT} = \"{ENGINE_MODULE}:main\"")));
        let cli = std::fs::read_to_string(root.join("src/aftertake_engine/cli.py")).unwrap();
        assert!(cli.contains("if __name__ == \"__main__\":"));     // so `python -m aftertake_engine.cli` runs it
    }

    #[test]
    fn a_bundled_python_comes_before_the_repo() {
        let pc = Host::new(Platform::Windows, r"C:\Users\a", &[("Path", r"C:\Windows;C:\Tools")]);
        // joined with this machine's separator, as the code joins them
        let app = Path::new(r"C:\App");
        let python = app.join("engine").join("python").join("python.exe");
        let found = EngineCommand::locate_with(app, &pc, &|_| true, &|p| p == python).unwrap();
        assert_eq!(found, EngineCommand::Bundled { python: python.clone() });
        let second = app.join("python").join("python.exe");
        let found = EngineCommand::locate_with(app, &pc, &|_| true, &|p| p == second).unwrap();
        assert_eq!(found, EngineCommand::Bundled { python: second });
        assert_eq!(bundled_pythons(Path::new("/A"), Platform::Mac), [PathBuf::from("/A/engine/python/bin/python3"), PathBuf::from("/A/python/bin/python3")]);
    }

    #[test]
    fn a_development_build_finds_the_repo_above_it_and_uv_on_the_path() {
        let mac = Host::new(Platform::Mac, "/Users/a", &[("PATH", "/usr/bin::/opt/tools")]);
        let app = Path::new("/repo/windows/target/debug");
        let files = disk(&["/repo/engine/pyproject.toml"]);
        let exes = disk(&["/Users/a/.local/bin/uv", "/Users/a/.cargo/bin/uv"]);
        assert_eq!(EngineCommand::locate_with(app, &mac, &files, &exes).unwrap(),
                   EngineCommand::Dev { uv: "/Users/a/.local/bin/uv".into(), engine_dir: "/repo/engine".into() });
        // PATH wins over the installer's folders
        let exes = disk(&["/opt/tools/uv", "/Users/a/.local/bin/uv"]);
        assert_eq!(find_uv(&mac, &exes), Some("/opt/tools/uv".into()));
        // nothing: the error says where it looked
        match EngineCommand::locate_with(app, &mac, &disk(&[]), &disk(&[])).unwrap_err() {
            CoreError::EngineNotFound { looked_in } => {
                assert!(looked_in.contains(&PathBuf::from("/repo/windows/target/debug/engine/python/bin/python3")), "{looked_in:?}");
                assert!(looked_in.contains(&PathBuf::from("uv")));
            }
            e => panic!("{e}"),
        }
        // the engine without uv is not enough
        assert!(EngineCommand::locate_with(app, &mac, &files, &disk(&[])).is_err());
    }

    #[test]
    fn the_environment_names_python_the_engine_folder_and_uv() {
        let mac = Host::new(Platform::Mac, "/Users/a", &[("AFTERTAKE_PYTHON", "~/py/bin/python3")]);
        assert_eq!(EngineCommand::locate_with(Path::new("/x"), &mac, &disk(&[]), &disk(&["/Users/a/py/bin/python3"])).unwrap(),
                   EngineCommand::Bundled { python: "/Users/a/py/bin/python3".into() });
        let mac = Host::new(Platform::Mac, "/Users/a", &[("AFTERTAKE_ENGINE_DIR", "/src/engine"), ("AFTERTAKE_UV", "~/bin/uv"), ("PATH", "/usr/bin")]);
        assert_eq!(EngineCommand::locate_with(Path::new("/x"), &mac, &disk(&["/src/engine/pyproject.toml"]), &disk(&["/Users/a/bin/uv", "/usr/bin/uv"])).unwrap(),
                   EngineCommand::Dev { uv: "/Users/a/bin/uv".into(), engine_dir: "/src/engine".into() });
        // a named uv that is not there falls back to the search
        assert_eq!(find_uv(&mac, &disk(&["/usr/bin/uv"])), Some("/usr/bin/uv".into()));
    }

    #[test]
    fn on_windows_uv_is_uv_exe_and_the_path_is_split_at_semicolons() {
        let pc = Host::new(Platform::Windows, r"C:\Users\가람", &[("Path", r#"C:\Windows;"C:\Program Files\uv";D:\bin\"#)]);
        assert_eq!(find_uv(&pc, &disk(&[r"C:\Program Files\uv\uv.exe"])), Some(r"C:\Program Files\uv\uv.exe".into()));
        assert_eq!(find_uv(&pc, &disk(&[r"D:\bin\uv.exe"])), Some(r"D:\bin\uv.exe".into()));
        assert_eq!(find_uv(&pc, &disk(&[r"C:\Users\가람\.local\bin\uv.exe"])), Some(r"C:\Users\가람\.local\bin\uv.exe".into()));
        assert_eq!(find_uv(&pc, &disk(&[r"C:\Windows\uv"])), None);            // not without .exe
    }

    #[test]
    fn this_machines_own_python_can_be_run() {
        // the test binary itself is a file that can be run
        let me = std::env::current_exe().unwrap();
        assert!(is_executable(&me));
        assert!(!is_executable(me.parent().unwrap()));
        assert!(!is_executable(Path::new("/nowhere/at/all")));
    }
}
