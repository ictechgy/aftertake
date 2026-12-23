using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using System.Runtime.InteropServices;

namespace AfterTake;

internal static class Program
{
    // Inno checks the existence of this object, so close the handle before starting Setup.
    private static Mutex? runningMutex;
    internal static void ReleaseRunningMutex() => Interlocked.Exchange(ref runningMutex, null)?.Dispose();
    internal static void ReacquireRunningMutex() => runningMutex ??= new Mutex(false, Core.UpdateLaunch.RunningMutex);

    [STAThread]
    private static int Main(string[] args)
    {
        if (UiSmoke.Asked(args))
        {
            OpenConsole();
            return UiSmoke.Run(args);
        }
        if (args.Contains("--self-check", StringComparer.Ordinal))
        {
            OpenConsole();
            try { return SelfCheck.Run(); }
            catch (Exception e)
            {
                Console.Error.WriteLine($"AfterTake self-check failed: {e.Message}");
                return 1;
            }
        }

        ReacquireRunningMutex();
        try { StartApp(); }
        finally { ReleaseRunningMutex(); }
        return 0;
    }

    /// <summary>Runs the app until its window is closed.</summary>
    internal static void StartApp()
    {
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(p =>
        {
            var context = new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread());
            SynchronizationContext.SetSynchronizationContext(context);
            _ = p;
            try { _ = new App(); }
            catch (Exception e)
            {
                App.LogCrash("App.Start", e, e.Message);
                if (App.StrictXaml) App.Abort("App.Start", e.Message);
                MessageBoxW(0, Core.Strings.T("AfterTake를 시작하지 못했어요. ZIP 파일 전체를 다시 풀어 주세요."), "AfterTake", 0x10);
                Environment.Exit(1);
            }
        });
    }

    private static void OpenConsole()
    {
        // Started with its output going to a file or a pipe, the program already has somewhere to write.
        if (GetStdHandle(-11) is 0 or -1 && !AttachConsole(unchecked((uint)-1))) AllocConsole();
        try
        {
            Console.SetOut(new StreamWriter(Console.OpenStandardOutput()) { AutoFlush = true });
            Console.SetError(new StreamWriter(Console.OpenStandardError()) { AutoFlush = true });
        }
        catch { }
    }

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint GetStdHandle(int which);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MessageBoxW(nint owner, string text, string caption, uint type);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AttachConsole(uint processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AllocConsole();
}
