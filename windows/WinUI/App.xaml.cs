using AfterTake.Core;
using Microsoft.UI.Xaml;

namespace AfterTake;

public partial class App : Application
{
    public static AfterTakeCoreClient Core { get; private set; } = null!;
    private MainWindow? _window;

    public App()
    {
        InitializeComponent();
        var strings = new ReswStringLoader(Path.Combine(AppContext.BaseDirectory, "Strings"));
        strings.UseCurrentLanguage();
#if DEBUG
        string manifest = Path.Combine(AppContext.BaseDirectory, "Strings", "strings.manifest.json");
        if (File.Exists(manifest)) Strings.LoadManifest(manifest);
#endif
        Core = new AfterTakeCoreClient(new { output = "device", lang = LanguageTag() });
        UnhandledException += (_, e) =>
        {
            e.Handled = true;
            _window?.ShowError(e.Message);
        };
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

    private static string LanguageTag()
    {
        string name = System.Globalization.CultureInfo.CurrentUICulture.Name;
        return name.StartsWith("ja", StringComparison.OrdinalIgnoreCase) ? "ja" :
            name.StartsWith("zh", StringComparison.OrdinalIgnoreCase) ? "zh-Hans" :
            name.StartsWith("en", StringComparison.OrdinalIgnoreCase) ? "en" : "ko";
    }
}
