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
    internal static readonly AppPreferences Preferences = AppPreferences.Load();
    internal static readonly ReswStringLoader Loader = new(Path.Combine(AppContext.BaseDirectory, "Strings"));
    internal static string CoreLanguage { get; private set; } = "";
    private MainWindow? _window;

    public App()
    {
        InitializeComponent();
        ApplyLanguage();
#if DEBUG
        string manifest = Path.Combine(AppContext.BaseDirectory, "Strings", "strings.manifest.json");
        if (File.Exists(manifest)) Strings.LoadManifest(manifest);
#endif
        CreateSession();
        UnhandledException += (_, e) =>
        {
            LogCrash("Xaml.UnhandledException", e.Exception, e.Message);
            e.Handled = true;
            _window?.ShowError(EngineJobs.ErrorMessage(e.Exception));
        };
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
            LogCrash("AppDomain.UnhandledException", e.ExceptionObject as Exception, e.ExceptionObject?.ToString());
        TaskScheduler.UnobservedTaskException += (_, e) =>
            LogCrash("TaskScheduler.UnobservedTaskException", e.Exception, e.Exception.Message);
    }

    private static string? CrashLogPath()
    {
        string? logPath = Environment.GetEnvironmentVariable("AFTERTAKE_CRASH_LOG");
        return string.IsNullOrWhiteSpace(logPath)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AfterTake", "logs", $"crash-{DateTime.UtcNow:yyyy-MM-dd}.log")
            : logPath;
    }

    internal static void LogCrash(string source, Exception? ex, string? message)
    {
        if (CrashLogPath() is not string logPath) return;
        try
        {
            string entry = $"[{DateTimeOffset.UtcNow:O}] {source}: {message}\n{ex}\n\n";
            lock (LogLock)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(logPath))!);
                File.AppendAllText(logPath, entry);
            }
        }
        catch { }
    }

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

    internal static void ApplyLanguage()
    {
        Loader.Use(LanguageTag() switch { "ja" => "ja-JP", "zh-Hans" => "zh-Hans", "en" => "en-US", _ => "ko-KR" });
    }

    internal static AfterTakeCoreClient CreateSession()
    {
        string language = LanguageTag();
        var next = new AfterTakeCoreClient(new { output = "device", lang = language });
        CoreLanguage = language;
        Core?.Dispose();
        return Core = next;
    }

    internal static string LanguageTag()
    {
        if (Preferences.Language != "system") return Preferences.Language;
        string name = System.Globalization.CultureInfo.CurrentUICulture.Name;
        return name.StartsWith("ja", StringComparison.OrdinalIgnoreCase) ? "ja" :
            name.StartsWith("zh", StringComparison.OrdinalIgnoreCase) ? "zh-Hans" :
            name.StartsWith("en", StringComparison.OrdinalIgnoreCase) ? "en" : "ko";
    }
}
