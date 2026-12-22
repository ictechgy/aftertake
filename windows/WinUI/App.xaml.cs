using System;
using System.IO;
using System.Runtime.InteropServices;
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
            if (StrictXaml) Abort("Xaml.UnhandledException", e.Message);
            e.Handled = true;
            _window?.ShowError(EngineJobs.ErrorMessage(e.Exception));
        };
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
        {
            LogCrash("AppDomain.UnhandledException", e.ExceptionObject as Exception, e.ExceptionObject?.ToString());
            if (StrictXaml) Abort("AppDomain.UnhandledException", (e.ExceptionObject as Exception)?.Message);
        };
        TaskScheduler.UnobservedTaskException += (_, e) =>
        {
            LogCrash("TaskScheduler.UnobservedTaskException", e.Exception, e.Exception.Message);
            if (StrictXaml) Abort("TaskScheduler.UnobservedTaskException", e.Exception.InnerException?.Message ?? e.Exception.Message);
        };
    }

    /// <summary>For tests (AFTERTAKE_STRICT_XAML=1, and always in --ui-smoke): an exception nobody caught ends the app
    /// with a failing exit code. Otherwise the app says so in a bar and goes on, which a test would read as a pass.</summary>
    internal static bool StrictXaml => Environment.GetEnvironmentVariable("AFTERTAKE_STRICT_XAML") == "1";

    /// <summary>Ends the process at once: no more handlers run and nothing can turn the exit code into 0.</summary>
    internal static void Abort(string source, string? message)
    {
        UiSmoke.Unhandled(source, message);
        TerminateProcess(GetCurrentProcess(), 1);
    }

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint GetCurrentProcess();
    [DllImport("kernel32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TerminateProcess(nint process, uint code);

    private static string? CrashLogPath()
    {
        string? logPath = Environment.GetEnvironmentVariable("AFTERTAKE_CRASH_LOG");
        return string.IsNullOrWhiteSpace(logPath)
            ? Path.Combine(UserFolders.Local, "AfterTake", "logs", $"crash-{DateTime.UtcNow:yyyy-MM-dd}.log")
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
        UiSmoke.Walk(_window);
    }

    internal static void ApplyLanguage()
    {
        Loader.Use(LanguageTag() switch { "ja" => "ja-JP", "zh-Hans" => "zh-Hans", "en" => "en-US", _ => "ko-KR" });
    }

    internal static AfterTakeCoreClient CreateSession()
    {
        string language = LanguageTag();
        string output = AudioOutputs.Resolve(Environment.GetEnvironmentVariable("AFTERTAKE_AUDIO_OUTPUT"));
        var next = new AfterTakeCoreClient(new { output, lang = language });
        CoreLanguage = language;
        Core?.Dispose();
        return Core = next;
    }

    internal static string LanguageTag()
    {
        return AppLanguages.Resolve(Preferences.Language, SystemLanguage);
    }

    internal static string SystemLanguage => System.Globalization.CultureInfo.CurrentUICulture.Name;
}
