// SetupLdr can outlive a declined elevation prompt. Only Setup's signal authorizes shutdown.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace AfterTake.Core;

internal enum UpdateLaunchResult { Ready, OtherWindow, ToolRunning, Cancelled, TimedOut }

internal static class UpdateLaunch
{
    internal const string RunningMutex = @"Local\AfterTakeRunning";
    internal const string EventPrefix = @"Local\AfterTakeUpdateReady-";

    internal static bool AnotherWindow(string name = RunningMutex)
    {
        if (!Mutex.TryOpenExisting(name, out var other)) return false;
        other.Dispose();
        return true;
    }

    internal static bool UsesInstallFolder(string installDir, int pid, string? executable)
    {
        if (pid == Environment.ProcessId || string.IsNullOrEmpty(executable)) return false;
        string prefix = Path.GetFullPath(installDir);
        if (!Path.EndsInDirectorySeparator(prefix)) prefix += Path.DirectorySeparatorChar;
        return Path.GetFullPath(executable).StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
    }

    private static IEnumerable<(int Pid, string? Executable)> Programs()
    {
        var processes = Process.GetProcesses();
        try
        {
            foreach (var process in processes)
            {
                string? executable = null;
                try { executable = process.MainModule?.FileName; }
                // Processes can exit mid-scan, and protected system processes deny module access.
                catch (Exception e) when (e is Win32Exception or InvalidOperationException or NotSupportedException) { }
                yield return (process.Id, executable);
            }
        }
        finally { foreach (var process in processes) process.Dispose(); }
    }

    // A program in the install folder other than this one, such as the MCP server of a connected AI tool. Setup
    // could not replace its files.
    internal static bool ToolRunning(string installDir) =>
        Programs().Any(p => UsesInstallFolder(installDir, p.Pid, p.Executable));

    // What Start would refuse, known before the download. This window holds RunningMutex until Start, so another one is
    // told by its program instead: the same executable in another process. A window of another copy is left to Start.
    internal static UpdateLaunchResult? PreDownloadBlocker(string installDir) =>
        Blocker(installDir, Environment.ProcessPath, Programs());

    internal static UpdateLaunchResult? Blocker(string installDir, string? app, IEnumerable<(int Pid, string? Executable)> programs)
    {
        string? window = string.IsNullOrEmpty(app) ? null : Path.GetFullPath(app);
        UpdateLaunchResult? found = null;
        foreach (var (pid, executable) in programs)
        {
            if (pid == Environment.ProcessId || string.IsNullOrEmpty(executable)) continue;
            // As in Start, a window is said before a tool.
            if (string.Equals(Path.GetFullPath(executable), window, StringComparison.OrdinalIgnoreCase)) return UpdateLaunchResult.OtherWindow;
            if (UsesInstallFolder(installDir, pid, executable)) found = UpdateLaunchResult.ToolRunning;
        }
        return found;
    }

    // Nothing is asked of the server while something has to be closed first.
    internal static async Task DownloadUnlessBlockedAsync(Func<UpdateLaunchResult?> blocker, Action<UpdateLaunchResult> say, Func<Task> download)
    {
        if (await Task.Run(blocker) is UpdateLaunchResult blocked) say(blocked);
        else await download();
    }

    // The same words before the download and before Setup.
    internal static string Message(UpdateLaunchResult result) => result switch
    {
        UpdateLaunchResult.OtherWindow => Strings.T("다른 AfterTake 창을 닫고 다시 업데이트해 주세요."),
        UpdateLaunchResult.ToolRunning => Strings.T("AfterTake에 연결된 AI 도구를 종료한 뒤 다시 업데이트해 주세요."),
        UpdateLaunchResult.TimedOut => Strings.T("설치 승인을 기다리는 시간이 지났어요. 업데이트를 다시 시도해 주세요."),
        _ => Strings.T("설치가 취소되었거나 시작되지 않았어요. 업데이트를 다시 시도해 주세요."),
    };

    [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern bool SetKernelObjectSecurity(SafeWaitHandle handle, uint information, byte[] descriptor);

    internal static EventWaitHandle CreateReadyEvent(out string name)
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        name = EventPrefix + Guid.NewGuid().ToString("N");
        var ready = new EventWaitHandle(false, EventResetMode.ManualReset, name, out bool created);
        try
        {
            if (!created) throw new IOException("Update event already exists");
            using var identity = WindowsIdentity.GetCurrent();
            var sid = identity.User ?? throw new UnauthorizedAccessException();
            // SYNCHRONIZE | EVENT_MODIFY_STATE for this user, EVENT_MODIFY_STATE for an
            // alternate administrator approving UAC. No System.Threading.AccessControl package.
            var acl = new RawSecurityDescriptor($"D:P(A;;0x00100002;;;{sid.Value})(A;;0x00000002;;;BA)");
            byte[] descriptor = new byte[acl.BinaryLength];
            acl.GetBinaryForm(descriptor, 0);
            if (!SetKernelObjectSecurity(ready.SafeWaitHandle, 4 /* DACL_SECURITY_INFORMATION */, descriptor))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return ready;
        }
        catch { ready.Dispose(); throw; }
    }

    internal static UpdateLaunchResult WaitForReady(WaitHandle ready, WaitHandle exited, TimeSpan timeout) =>
        WaitHandle.WaitAny([ready, exited], timeout) switch
        {
            0 => UpdateLaunchResult.Ready,
            1 => UpdateLaunchResult.Cancelled,
            _ => UpdateLaunchResult.TimedOut,
        };

    // The owning Process is kept alive for the entire wait. Never close its native handle here.
    private sealed class ExitHandle : WaitHandle
    {
        internal ExitHandle(Process setup) =>
            SafeWaitHandle = new SafeWaitHandle(setup.SafeHandle.DangerousGetHandle(), ownsHandle: false);
    }

    internal static UpdateLaunchResult Start(FileStream verified, UpdateInstallPlan plan)
    {
        if (AnotherWindow()) return UpdateLaunchResult.OtherWindow;
        if (ToolRunning(AppContext.BaseDirectory)) return UpdateLaunchResult.ToolRunning;
        using var ready = CreateReadyEvent(out string name);
        var setup = Process.Start(new ProcessStartInfo(verified.Name)
        {
            UseShellExecute = true,
            Arguments = $"{plan.Arguments} /AFTERTAKE_READY_EVENT={name}",
        }) ?? throw new InvalidOperationException("Setup did not start");
        bool pending = false;
        try
        {
            using var exited = new ExitHandle(setup);
            var result = WaitForReady(ready, exited, TimeSpan.FromSeconds(60));
            if (result == UpdateLaunchResult.TimedOut)
            {
                // Invalidate the handshake. A delayed UAC approval must neither continue Setup
                // nor leave a gap where the executable can change before the loader exits.
                ready.Dispose();
                var pin = File.OpenRead(verified.Name);
                pending = true;
                _ = HoldUntilExitAsync(setup, pin);
            }
            return result;
        }
        finally { if (!pending) setup.Dispose(); }
    }

    private static async Task HoldUntilExitAsync(Process setup, FileStream pin)
    {
        using (setup)
        using (pin)
        {
            try { await setup.WaitForExitAsync().ConfigureAwait(false); }
            catch (Exception e) { UpdateInstaller.LogFailure("setup exit", e); }
        }
    }
}
