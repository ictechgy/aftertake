using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using System.Runtime.InteropServices;

namespace AfterTake;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Contains("--self-check", StringComparer.Ordinal))
        {
            bool attached = AttachConsole(unchecked((uint)-1));
            if (!attached) AllocConsole();
            try
            {
                Console.SetOut(new StreamWriter(Console.OpenStandardOutput()) { AutoFlush = true });
                Console.SetError(new StreamWriter(Console.OpenStandardError()) { AutoFlush = true });
            }
            catch { }
            try { return SelfCheck.Run(); }
            catch (Exception e)
            {
                Console.Error.WriteLine($"AfterTake self-check failed: {e.Message}");
                return 1;
            }
        }

        using var runningMutex = new Mutex(false, @"Local\AfterTakeRunning");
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
                MessageBoxW(0, Core.Strings.T("AfterTake를 시작하지 못했어요. ZIP 파일 전체를 다시 풀어 주세요."), "AfterTake", 0x10);
                Environment.Exit(1);
            }
        });
        return 0;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MessageBoxW(nint owner, string text, string caption, uint type);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AttachConsole(uint processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AllocConsole();
}
