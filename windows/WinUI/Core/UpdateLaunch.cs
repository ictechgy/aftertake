// SetupLdr can outlive a declined elevation prompt. Only Setup's signal authorizes shutdown.
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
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

    // A program in the install folder other than this one, such as the MCP server of a connected AI tool. Setup
    // could not replace its files. The dialog asks before it downloads, and Start asks again right before Setup.
    internal static bool ToolRunning(string installDir)
    {
        var processes = Process.GetProcesses();
        try
        {
            foreach (var process in processes)
            {
                try
                {
                    if (UsesInstallFolder(installDir, process.Id, process.MainModule?.FileName)) return true;
                }
                // Processes can exit mid-scan, and protected system processes deny module access.
                catch (Exception e) when (e is Win32Exception or InvalidOperationException or NotSupportedException) { }
            }
            return false;
        }
        finally { foreach (var process in processes) process.Dispose(); }
    }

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
