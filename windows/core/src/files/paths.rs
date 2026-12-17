//! This user's AfterTake folders. Every function takes the [`Host`] it answers for, so the Windows rules
//! are tested on a Mac (as `_os.py` does with its `platform` argument).
//!
//! | what | macOS | Windows | elsewhere |
//! |---|---|---|---|
//! | cache (models, `mcp_seen.json`) | `~/Library/Caches/AfterTake` | `%LOCALAPPDATA%\AfterTake` | `$XDG_CACHE_HOME/aftertake`, `~/.cache/aftertake` |
//! | projects, by default | `~/AfterTake/Projects` | `%USERPROFILE%\AfterTake\Projects` | `~/AfterTake/Projects` |
//! | settings | `~/Library/Application Support/AfterTake` | `%APPDATA%\AfterTake` | `$XDG_CONFIG_HOME/aftertake`, `~/.config/aftertake` |
//!
//! The first two rows are the engine's (`_os.user_cache_dir`, `_os.default_projects_dir`): change them there
//! and here together. Both sides test against the same cases, `contract/cases/paths.json`.

use std::collections::BTreeMap;
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    Mac,
    Windows,
    Other,
}

impl Platform {
    pub const fn current() -> Platform {
        if cfg!(target_os = "macos") {
            Platform::Mac
        } else if cfg!(windows) {
            Platform::Windows
        } else {
            Platform::Other
        }
    }

    /// Python's `sys.platform` for it.
    pub const fn sys_platform(self) -> &'static str {
        match self {
            Platform::Mac => "darwin",
            Platform::Windows => "win32",
            Platform::Other => "linux",
        }
    }

    const fn separator(self) -> char {
        match self {
            Platform::Windows => '\\',
            _ => '/',
        }
    }
}

/// A machine as the path rules see it: its platform, the user's home, and the environment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Host {
    pub platform: Platform,
    pub home: String,
    pub env: BTreeMap<String, String>,
}

impl Host {
    /// This machine. Home is `%USERPROFILE%` on Windows and `$HOME` elsewhere.
    pub fn current() -> Host {
        let platform = Platform::current();
        let env: BTreeMap<String, String> = std::env::vars_os()
            .filter_map(|(k, v)| Some((k.into_string().ok()?, v.into_string().ok()?)))
            .collect();
        let key = if platform == Platform::Windows { "USERPROFILE" } else { "HOME" };
        let home = env.get(key).filter(|h| !h.is_empty()).cloned().unwrap_or_else(|| ".".to_string());
        Host { platform, home, env }
    }

    /// A made-up machine, for tests and for asking "where would it be on Windows".
    pub fn new(platform: Platform, home: &str, env: &[(&str, &str)]) -> Host {
        Host { platform, home: home.to_string(), env: env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect() }
    }

    fn var(&self, key: &str) -> Option<&str> {
        self.env.get(key).map(String::as_str).filter(|v| !v.is_empty())
    }

    /// Joins with this platform's separator (a Windows path asked for on a Mac still reads `C:\…\AfterTake`).
    fn join(&self, base: &str, parts: &[&str]) -> PathBuf {
        let sep = self.platform.separator();
        let mut out = base.trim_end_matches(['/', '\\']).to_string();
        if out.is_empty() || (out.len() == 2 && out.ends_with(':')) {
            out = base.to_string(); // "/" and "C:\" keep their separator
        }
        for part in parts {
            if !out.ends_with(['/', '\\']) {
                out.push(sep);
            }
            out.push_str(part);
        }
        PathBuf::from(out)
    }

    /// `~` and `~/…` (and `~\…` on Windows) mean the home folder, as Python's `expanduser` reads them.
    pub fn expand_user(&self, path: &str) -> PathBuf {
        if path == "~" {
            return PathBuf::from(&self.home);
        }
        let rest = path.strip_prefix("~/").or_else(|| {
            (self.platform == Platform::Windows).then(|| path.strip_prefix("~\\")).flatten()
        });
        match rest {
            Some(rest) => self.join(&self.home, &[rest]),
            None => PathBuf::from(path),
        }
    }

    /// This user's AfterTake cache folder: models, the native library, what the AI has seen.
    pub fn user_cache_dir(&self) -> PathBuf {
        match self.platform {
            Platform::Mac => self.join(&self.home, &["Library", "Caches", "AfterTake"]),
            Platform::Windows => match self.var("LOCALAPPDATA") {
                Some(local) => self.join(local, &["AfterTake"]),
                None => self.join(&self.home, &["AppData", "Local", "AfterTake"]),
            },
            Platform::Other => match self.var("XDG_CACHE_HOME") {
                Some(xdg) => self.join(xdg, &["aftertake"]),
                None => self.join(&self.home, &[".cache", "aftertake"]),
            },
        }
    }

    /// `mcp_seen.json`: what the MCP server (the AI's side) has seen and done. The server writes it, the app
    /// only reads it. `AFTERTAKE_MCP_STATE` moves it, for both.
    pub fn mcp_seen_path(&self) -> PathBuf {
        match self.var("AFTERTAKE_MCP_STATE") {
            Some(path) => self.expand_user(path),
            None => self.child(self.user_cache_dir(), "mcp_seen.json"),
        }
    }

    /// Where downloaded AI models are kept (`AFTERTAKE_MODEL_CACHE`, else `models/` in the cache folder).
    pub fn model_cache_dir(&self) -> PathBuf {
        match self.var("AFTERTAKE_MODEL_CACHE") {
            Some(path) => self.expand_user(path),
            None => self.child(self.user_cache_dir(), "models"),
        }
    }

    /// Where projects go when nothing says otherwise: `<home>/AfterTake/Projects`. On Windows under
    /// `%USERPROFILE%`, not Documents, which OneDrive often takes over: a sync client holding files breaks
    /// the rename that publishes them.
    pub fn default_projects_dir(&self) -> PathBuf {
        let home = match (self.platform, self.var("USERPROFILE")) {
            (Platform::Windows, Some(profile)) => profile,
            _ => &self.home,
        };
        self.join(home, &["AfterTake", "Projects"])
    }

    /// The projects folder: `AFTERTAKE_PROJECTS`, else the default. (A development build that runs the engine
    /// from the repo passes `AFTERTAKE_PROJECTS` itself; see `engine::EngineCommand`.)
    pub fn projects_dir(&self) -> PathBuf {
        match self.var("AFTERTAKE_PROJECTS") {
            Some(path) => self.expand_user(path),
            None => self.default_projects_dir(),
        }
    }

    /// The app's own settings folder. On Windows this is Roaming (`%APPDATA%`): small, and worth following
    /// the user to another PC; the cache above is Local.
    pub fn settings_dir(&self) -> PathBuf {
        match self.platform {
            Platform::Mac => self.join(&self.home, &["Library", "Application Support", "AfterTake"]),
            Platform::Windows => match self.var("APPDATA") {
                Some(roaming) => self.join(roaming, &["AfterTake"]),
                None => self.join(&self.home, &["AppData", "Roaming", "AfterTake"]),
            },
            Platform::Other => match self.var("XDG_CONFIG_HOME") {
                Some(xdg) => self.join(xdg, &["aftertake"]),
                None => self.join(&self.home, &[".config", "aftertake"]),
            },
        }
    }

    /// `settings.json` in [`Host::settings_dir`] (the Mac app keeps the same things in UserDefaults).
    pub fn settings_path(&self) -> PathBuf {
        self.child(self.settings_dir(), "settings.json")
    }

    /// User-global custom stem separation runners (`AFTERTAKE_STEM_RUNNERS`, else `stem_runners.json` in
    /// [`Host::settings_dir`]). Never stored inside a project directory.
    pub fn stem_runners_path(&self) -> PathBuf {
        match self.var("AFTERTAKE_STEM_RUNNERS") {
            Some(path) => self.expand_user(path),
            None => self.child(self.settings_dir(), "stem_runners.json"),
        }
    }

    fn child(&self, dir: PathBuf, name: &str) -> PathBuf {
        self.join(&dir.to_string_lossy(), &[name])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(p: PathBuf) -> String {
        p.to_string_lossy().into_owned()
    }

    #[test]
    fn windows_folders_are_under_the_users_appdata() {
        let pc = Host::new(Platform::Windows, r"C:\Users\가람", &[("LOCALAPPDATA", r"C:\Users\가람\AppData\Local"),
            ("APPDATA", r"C:\Users\가람\AppData\Roaming"), ("USERPROFILE", r"D:\Home\가람")]);
        assert_eq!(s(pc.user_cache_dir()), r"C:\Users\가람\AppData\Local\AfterTake");
        assert_eq!(s(pc.mcp_seen_path()), r"C:\Users\가람\AppData\Local\AfterTake\mcp_seen.json");
        assert_eq!(s(pc.model_cache_dir()), r"C:\Users\가람\AppData\Local\AfterTake\models");
        assert_eq!(s(pc.default_projects_dir()), r"D:\Home\가람\AfterTake\Projects");
        assert_eq!(s(pc.projects_dir()), r"D:\Home\가람\AfterTake\Projects");
        assert_eq!(s(pc.settings_dir()), r"C:\Users\가람\AppData\Roaming\AfterTake");
        assert_eq!(s(pc.settings_path()), r"C:\Users\가람\AppData\Roaming\AfterTake\settings.json");
        assert_eq!(s(pc.stem_runners_path()), r"C:\Users\가람\AppData\Roaming\AfterTake\stem_runners.json");
        // with nothing in the environment, the usual places under the home folder
        let bare = Host::new(Platform::Windows, r"C:\Users\a", &[("LOCALAPPDATA", "")]);
        assert_eq!(s(bare.user_cache_dir()), r"C:\Users\a\AppData\Local\AfterTake");
        assert_eq!(s(bare.settings_path()), r"C:\Users\a\AppData\Roaming\AfterTake\settings.json");
        assert_eq!(s(bare.default_projects_dir()), r"C:\Users\a\AfterTake\Projects");
    }

    #[test]
    fn mac_and_other_folders() {
        let mac = Host::new(Platform::Mac, "/Users/a", &[("XDG_CACHE_HOME", "/x"), ("LOCALAPPDATA", "C:\\no")]);
        assert_eq!(s(mac.user_cache_dir()), "/Users/a/Library/Caches/AfterTake");
        assert_eq!(s(mac.mcp_seen_path()), "/Users/a/Library/Caches/AfterTake/mcp_seen.json");
        assert_eq!(s(mac.default_projects_dir()), "/Users/a/AfterTake/Projects");
        assert_eq!(s(mac.settings_path()), "/Users/a/Library/Application Support/AfterTake/settings.json");
        assert_eq!(s(mac.stem_runners_path()), "/Users/a/Library/Application Support/AfterTake/stem_runners.json");
        let linux = Host::new(Platform::Other, "/home/a", &[]);
        assert_eq!(s(linux.user_cache_dir()), "/home/a/.cache/aftertake");
        assert_eq!(s(linux.settings_dir()), "/home/a/.config/aftertake");
        let xdg = Host::new(Platform::Other, "/home/a", &[("XDG_CACHE_HOME", "/x/"), ("XDG_CONFIG_HOME", "/c")]);
        assert_eq!((s(xdg.user_cache_dir()), s(xdg.settings_dir())), ("/x/aftertake".into(), "/c/aftertake".into()));
    }

    #[test]
    fn the_environment_moves_them() {
        let mac = Host::new(Platform::Mac, "/Users/a", &[("AFTERTAKE_PROJECTS", "~/곡"), ("AFTERTAKE_MCP_STATE", "/tmp/seen.json"),
            ("AFTERTAKE_MODEL_CACHE", "~"), ("AFTERTAKE_STEM_RUNNERS", "~/runners.json")]);
        assert_eq!(s(mac.projects_dir()), "/Users/a/곡");
        assert_eq!(s(mac.mcp_seen_path()), "/tmp/seen.json");
        assert_eq!(s(mac.model_cache_dir()), "/Users/a");
        assert_eq!(s(mac.stem_runners_path()), "/Users/a/runners.json");
        let pc = Host::new(Platform::Windows, r"C:\Users\a", &[("AFTERTAKE_PROJECTS", r"~\곡"), ("AFTERTAKE_MCP_STATE", r"E:\s.json")]);
        assert_eq!(s(pc.projects_dir()), r"C:\Users\a\곡");
        assert_eq!(s(pc.mcp_seen_path()), r"E:\s.json");
        assert_eq!(s(pc.expand_user("~x")), "~x");          // another user's home is not guessed
    }

    #[test]
    fn this_machine_has_a_home() {
        let here = Host::current();
        assert_eq!(here.platform, Platform::current());
        assert_ne!(here.home, "");
        assert!(here.user_cache_dir().ends_with(if cfg!(any(target_os = "macos", windows)) { "AfterTake" } else { "aftertake" }));
    }
}
