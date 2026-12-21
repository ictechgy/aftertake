//! A started engine and everything it started.
//!
//! One engine command is several processes: uv, the Python it runs, and ffmpeg under that. Stopping the
//! first one alone leaves the others running (an ffmpeg encoding into a file nobody will read). So the
//! child is started as the head of a group, and the group is what gets stopped.
//!
//! - **Windows**: a Job Object with `KILL_ON_JOB_CLOSE`. Every process the child starts joins the job;
//!   `TerminateJobObject` ends them all, and closing the handle (also when this app dies) does the same.
//!   The child is started with `CREATE_NO_WINDOW`: a console program started from a window app would
//!   otherwise flash a console for each command. And it is started **suspended** (`CREATE_SUSPENDED`),
//!   put in the job, and only then resumed: a child that ran first could start a process of its own before
//!   it was in the job, and that one would be outside it for good (nothing ends it when the engine is
//!   stopped).
//! - **elsewhere**: a process group. `SIGTERM` to the group, then `SIGKILL`.
//!
//! Windows has no polite signal for a process without a console, so a stop there is immediate. That is safe
//! for the engine: it publishes every file by rename, so a kill leaves at most a temp file.

use std::process::{Child, Command};

/// `CREATE_NO_WINDOW` (the engine's `_os.CREATE_NO_WINDOW`).
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// `CREATE_SUSPENDED`: the child's first thread does not run until it is resumed.
pub const CREATE_SUSPENDED: u32 = 0x0000_0004;

/// The creation flags of an engine process on Windows: no console window, and not running yet
/// ([`Tree::attach`] puts it in its job and starts it).
pub const fn creation_flags() -> u32 {
    CREATE_NO_WINDOW | CREATE_SUSPENDED
}

/// Sets the child up to be the head of its own group, without a console window. On Windows the child does
/// not run until [`Tree::attach`] is called for it: every `prepare` must be followed by an `attach`.
pub(crate) fn prepare(command: &mut Command) {
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        command.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(creation_flags());
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = command;
    }
}

#[cfg(unix)]
pub(crate) struct Tree {
    pgid: libc::pid_t,
}

#[cfg(unix)]
impl Tree {
    pub(crate) fn attach(child: &Child) -> std::io::Result<Tree> {
        Ok(Tree { pgid: child.id() as libc::pid_t })
    }

    fn signal(&self, signal: libc::c_int) {
        if self.pgid > 1 {
            // SAFETY: kill only sends a signal; a negative pid names the group this child heads.
            unsafe {
                libc::kill(-self.pgid, signal);
            }
        }
    }

    /// Asks every process of the tree to stop.
    pub(crate) fn terminate(&self) {
        self.signal(libc::SIGTERM);
    }

    /// Stops every process of the tree now.
    pub(crate) fn kill(&self) {
        self.signal(libc::SIGKILL);
    }
}

#[cfg(windows)]
pub(crate) struct Tree {
    job: windows_sys::Win32::Foundation::HANDLE,
}

// SAFETY: a job handle may be used from any thread; this type only terminates and closes it.
#[cfg(windows)]
unsafe impl Send for Tree {}

#[cfg(windows)]
impl Tree {
    /// Puts the child (started suspended by [`prepare`]) in a job of its own, then lets it run. Not one
    /// instruction of the child has run before it is in the job, so whatever it starts is in the job too.
    ///
    /// Fail closed. Drop closes the job and the caller releases the terminated child's handles.
    pub(crate) fn attach(child: &Child) -> std::io::Result<Tree> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::System::JobObjects::{
            AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        };
        use windows_sys::Win32::System::Threading::TerminateProcess;
        // SAFETY: plain Win32 calls on handles we own (the job) or borrow for the call (the child's process
        // handle, alive as long as `child`); the struct is zeroed, which is its documented empty state.
        unsafe {
            let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            let tree = Tree { job };
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if job.is_null()
                || SetInformationJobObject(
                    job,
                    JobObjectExtendedLimitInformation,
                    std::ptr::addr_of!(info).cast(),
                    std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                ) == 0
                || AssignProcessToJobObject(job, child.as_raw_handle() as _) == 0
                || !resume(child.id())
            {
                let error = std::io::Error::last_os_error();
                TerminateProcess(child.as_raw_handle() as _, 1);
                return Err(error);
            }
            Ok(tree)
        }
    }

    /// Whether the child is in this tree's job.
    #[cfg(test)]
    fn holds(&self, child: &Child) -> bool {
        use std::os::windows::io::AsRawHandle;
        let mut inside = 0;
        // SAFETY: both handles are open; the result is written to a local.
        unsafe { windows_sys::Win32::System::JobObjects::IsProcessInJob(child.as_raw_handle() as _, self.job, &mut inside) != 0 && inside != 0 }
    }

    pub(crate) fn terminate(&self) {
        self.kill();
    }

    pub(crate) fn kill(&self) {
        if !self.job.is_null() {
            // SAFETY: the handle is ours and open until drop.
            unsafe {
                windows_sys::Win32::System::JobObjects::TerminateJobObject(self.job, 1);
            }
        }
    }
}

#[cfg(windows)]
impl Drop for Tree {
    fn drop(&mut self) {
        if !self.job.is_null() {
            // SAFETY: closed once, here. KILL_ON_JOB_CLOSE ends whatever is still running in it.
            unsafe {
                windows_sys::Win32::Foundation::CloseHandle(self.job);
            }
        }
    }
}

/// Resumes every thread of a process started with `CREATE_SUSPENDED` (it has the one). `std::process`
/// keeps no handle to that thread, so it is found by the process id among the system's threads.
/// Returns whether a thread was resumed.
#[cfg(windows)]
fn resume(pid: u32) -> bool {
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Thread32First, Thread32Next, TH32CS_SNAPTHREAD, THREADENTRY32};
    use windows_sys::Win32::System::Threading::{OpenThread, ResumeThread, THREAD_SUSPEND_RESUME};
    let mut resumed = false;
    // SAFETY: the snapshot and each thread handle are ours and closed here; the entry is zeroed with its
    // size set, as the API asks.
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        if snapshot == INVALID_HANDLE_VALUE {
            return false;
        }
        let mut entry: THREADENTRY32 = std::mem::zeroed();
        entry.dwSize = std::mem::size_of::<THREADENTRY32>() as u32;
        let mut more = Thread32First(snapshot, &mut entry) != 0;
        while more {
            if entry.th32OwnerProcessID == pid {
                let thread = OpenThread(THREAD_SUSPEND_RESUME, 0, entry.th32ThreadID);
                if !thread.is_null() {
                    resumed |= ResumeThread(thread) != u32::MAX;
                    CloseHandle(thread);
                }
            }
            more = Thread32Next(snapshot, &mut entry) != 0;
        }
        CloseHandle(snapshot);
    }
    resumed
}

#[cfg(not(any(unix, windows)))]
pub(crate) struct Tree;

#[cfg(not(any(unix, windows)))]
impl Tree {
    pub(crate) fn attach(_child: &Child) -> std::io::Result<Tree> {
        Ok(Tree)
    }
    pub(crate) fn terminate(&self) {}
    pub(crate) fn kill(&self) {}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_flag_is_the_engines() {
        let src = std::fs::read_to_string(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../engine/src/aftertake_engine/_os.py")).unwrap();
        let line = src.lines().find(|l| l.starts_with("CREATE_NO_WINDOW = ")).expect("CREATE_NO_WINDOW in _os.py");
        let value = u32::from_str_radix(line["CREATE_NO_WINDOW = 0x".len()..].trim(), 16).unwrap();
        assert_eq!(value, CREATE_NO_WINDOW);
    }

    #[test]
    fn a_child_is_made_without_a_window_and_not_yet_running() {
        // the two values are Win32's (winbase.h): CREATE_SUSPENDED 0x4, CREATE_NO_WINDOW 0x08000000
        assert_eq!(CREATE_SUSPENDED, 0x4);
        assert_eq!(creation_flags(), 0x0800_0004);
    }

    /// The gap this closes: a child that ran before it was in the job could start a process outside it.
    #[cfg(windows)]
    #[test]
    fn a_child_started_suspended_is_in_the_job_and_then_runs() {
        use std::process::Stdio;
        let mut command = Command::new("cmd");
        command.args(["/c", "echo", "started"]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        prepare(&mut command);
        let child = command.spawn().unwrap();
        let tree = Tree::attach(&child).unwrap();
        assert!(tree.holds(&child), "in the job before it has run");
        let out = child.wait_with_output().unwrap();
        assert!(String::from_utf8_lossy(&out.stdout).contains("started"), "and it ran: it was resumed");
    }

    #[cfg(windows)]
    #[test]
    fn stopping_the_tree_ends_a_child_that_is_still_running() {
        use std::process::Stdio;
        let mut command = Command::new("cmd");
        // cmd starts ping as its first act: a process of the child's own, a minute long
        command.args(["/c", "ping", "-n", "60", "127.0.0.1"]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        prepare(&mut command);
        let mut child = command.spawn().unwrap();
        let tree = Tree::attach(&child).unwrap();
        assert!(tree.holds(&child));
        std::thread::sleep(std::time::Duration::from_millis(500));
        let began = std::time::Instant::now();
        tree.kill();
        let status = child.wait().unwrap();
        assert!(!status.success());
        assert!(began.elapsed() < std::time::Duration::from_secs(10), "ended at once, not after ping's minute");
    }
}
