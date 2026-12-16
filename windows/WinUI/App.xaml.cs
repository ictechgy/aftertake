using System;
using System.IO;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;

namespace AfterTake;

public partial class App : Application
{
    public static AfterTakeCoreClient Core { get; private set; } = null!;
    private static readonly object LogLock = new();
    [ThreadStatic] private static bool _inFirstChance;
    private static int _firstChanceCount;
    private MainWindow? _window;

    public App()
    {
        InitializeComponent();
        Trace("App.ctor");
        if (CrashLogPath() is not null)
        {
            AppDomain.CurrentDomain.FirstChanceException += (_, e) =>
            {
                if (_inFirstChance) return;
                _inFirstChance = true;
                try
                {
                    int n = Interlocked.Increment(ref _firstChanceCount);
                    if (n > 40) return;
                    Exception ex = e.Exception;
                    string compactStack = string.Join(" | ",
                        (ex.StackTrace ?? Environment.StackTrace)
                        .Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries)
                        .Select(static s => s.Trim())
                        .Take(6));
                    WriteCrashEntry($"[{DateTimeOffset.UtcNow:O}] FirstChance #{n}: {ex.GetType().FullName} (0x{ex.HResult:X8}): {ex.Message} || {compactStack}\n");
                }
                catch { }
                finally { _inFirstChance = false; }
            };
        }
        var strings = new ReswStringLoader(Path.Combine(AppContext.BaseDirectory, "Strings"));
        strings.UseCurrentLanguage();
#if DEBUG
        string manifest = Path.Combine(AppContext.BaseDirectory, "Strings", "strings.manifest.json");
        if (File.Exists(manifest)) Strings.LoadManifest(manifest);
#endif
        Core = new AfterTakeCoreClient(new { output = "device", lang = LanguageTag() });
        UnhandledException += (_, e) =>
        {
            LogCrash("Xaml.UnhandledException", e.Exception, e.Message);
            e.Handled = true;
            _window?.ShowError(e.Message);
        };
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
            LogCrash("AppDomain.UnhandledException", e.ExceptionObject as Exception, e.ExceptionObject?.ToString());
        TaskScheduler.UnobservedTaskException += (_, e) =>
            LogCrash("TaskScheduler.UnobservedTaskException", e.Exception, e.Exception.Message);
    }

    private static string? CrashLogPath()
    {
        string? logPath = Environment.GetEnvironmentVariable("AFTERTAKE_CRASH_LOG");
        return string.IsNullOrWhiteSpace(logPath) ? null : logPath;
    }

    private static void WriteCrashEntry(string entry)
    {
        if (CrashLogPath() is not string logPath) return;
        try
        {
            lock (LogLock)
            {
                File.AppendAllText(logPath, entry);
            }
        }
        catch { }
    }

    internal static void Trace(string message) =>
        WriteCrashEntry($"[{DateTimeOffset.UtcNow:O}] TRACE: {message}\n");

    internal static void LogCrash(string source, Exception? ex, string? message) =>
        WriteCrashEntry($"[{DateTimeOffset.UtcNow:O}] {source}: {message}\n{ex}\n\n");

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _window = new MainWindow(Core);
        _window.Closed += (_, _) =>
        {
            _window?.Dispose();
            Core.Dispose();
        };
        _window.Activate();
    }

    private static string LanguageTag()
    {
        string name = System.Globalization.CultureInfo.CurrentUICulture.Name;
        return name.StartsWith("ja", StringComparison.OrdinalIgnoreCase) ? "ja" :
            name.StartsWith("zh", StringComparison.OrdinalIgnoreCase) ? "zh-Hans" :
            name.StartsWith("en", StringComparison.OrdinalIgnoreCase) ? "en" : "ko";
    }
}
