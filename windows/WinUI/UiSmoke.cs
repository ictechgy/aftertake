// UiSmoke.cs: AfterTake.exe --ui-smoke, the real window walked through on made-up projects, with no user and no UI
// Automation client. It starts only with AFTERTAKE_TEST_UI_SMOKE=1 as well, and only in a folder made for the run.
//
//   AfterTake.exe --ui-smoke [--ui-smoke-out ui-smoke.json]
//
// Exit code 0: every check passed. 1: the app failed (or the run was refused or timed out). 2: this machine cannot
// show a window at all. 2 is decided by one thing only, an empty window in a process of its own that has none of
// the app's code in it, before the app is started: whatever goes wrong after that is the app's.
//
// The checks are contract/product/invariants.json's W1-W4 and I18N-FALLBACK-01. scripts/harness.py runs this and
// reads the result.

using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.XamlTypeInfo;

namespace AfterTake;

internal static class UiSmoke
{
    private const string Flag = "--ui-smoke", OutFlag = "--ui-smoke-out", ProbeFlag = "--ui-smoke-probe", Gate = "AFTERTAKE_TEST_UI_SMOKE";
    private const int ProbeSeconds = 60, WalkSeconds = 240;
    /// <summary>What WinUI says of an element put in a second place while it is still in the first.</summary>
    internal const int AlreadyAChild = unchecked((int)0x800F1000);

    private static readonly SmokeReport Report = new(
        ["W1.window", "W1.controls", "W2.cycle", "W2.panes", "P1.playback", "W3.close_once", "W3.guard", "W4.theme", "I18N.locales", "END.quiet"]);
    private static readonly JsonObject Facts = new();
    private static readonly Stopwatch Clock = new();
    private static string? _out, _root;
    private static bool _running;
    private static int _alreadyAChild;
    private static string _at = "start";

    internal static int ReparentingErrors => Volatile.Read(ref _alreadyAChild);

    public static bool Asked(string[] args) => args.Contains(Flag, StringComparer.Ordinal) || args.Contains(ProbeFlag, StringComparer.Ordinal);

    private static string? After(string[] args, string flag)
    {
        int at = Array.IndexOf(args, flag);
        return at >= 0 && at + 1 < args.Length && !args[at + 1].StartsWith("--", StringComparison.Ordinal) ? args[at + 1] : null;
    }

    public static int Run(string[] args)
    {
        if (Environment.GetEnvironmentVariable(Gate) != "1")
        {
            Console.Error.WriteLine($"{Flag} is for tests: it also needs {Gate}=1.");
            return SmokeReport.FailCode;
        }
        if (After(args, ProbeFlag) is { } told) return Probe(told);

        Clock.Start();
        _out = After(args, OutFlag) is { } path ? Path.GetFullPath(path) : null;
        try
        {
            if (args.Contains(OutFlag, StringComparer.Ordinal) && _out is null) return Refuse($"{OutFlag} needs a file name.");
            (_root, string? problem) = SmokeIsolation.Root(Environment.GetEnvironmentVariable, TemporaryFolders());
            if (_root is null) return Refuse(problem!);
            string projects = Environment.GetEnvironmentVariable("AFTERTAKE_PROJECTS")!;
            if (Directory.Exists(projects) && Directory.EnumerateFileSystemEntries(projects).Any())
                return Refuse("AFTERTAKE_PROJECTS is not empty.");
            Isolate(_root);
            Describe();
            Save();    // until it says otherwise, the run failed: a crash of the process leaves this behind

            Desktop desktop = Desktop.Look();
            (bool shown, string stage) = AskProbe();
            Facts["probe"] = new JsonObject { ["window_shown"] = shown, ["stage"] = stage, ["interactive_desktop"] = desktop.Interactive, ["desktop"] = desktop.Detail };
            if (!shown)
            {
                if (desktop.Interactive) Report.Problem($"An empty window could not be shown on a desktop that is there (stage: {stage}).");
                else Report.Blocked($"No interactive desktop: {desktop.Detail} (an empty window got as far as: {stage}).");
                return Done();
            }

            AppDomain.CurrentDomain.FirstChanceException += (_, e) =>
            {
                if (e.Exception.HResult == AlreadyAChild) Interlocked.Increment(ref _alreadyAChild);
            };
            Watch();
            _running = true;
            WriteSongs(projects);
            Program.StartApp();
            _running = false;
            return Done();
        }
        catch (Exception e)
        {
            Report.Problem($"{_at}: {e.GetType().Name}: {e.Message}");
            return Done();
        }
    }

    // MARK: the result

    /// <summary>The app is about to be ended for an exception nobody caught (App.Abort): the result is written first.</summary>
    public static void Unhandled(string source, string? message)
    {
        if (!_running) return;
        Report.Unhandled(Clean($"{_at}: {source}: {message}"));
        Save();
        Console.Error.WriteLine($"ui-smoke: FAIL at {_at}: {source}: {message}");
    }

    private static int Refuse(string why)
    {
        Report.Problem($"Refused: {why}");
        return Done();
    }

    private static int Done()
    {
        Save();
        JsonObject result = Result();
        foreach (JsonNode? check in result["checks"]!.AsArray())
            Console.WriteLine($"ui-smoke: {check!["status"],-7} {check["id"]} {check["detail"]}");
        foreach (string key in new[] { "problem", "blocked_reason" })
            if (result[key] is { } said) Console.Error.WriteLine($"ui-smoke: {said}");
        Console.WriteLine($"ui-smoke: {result["status"]} (exit {result["exit_code"]})");
        return Report.ExitCode;
    }

    private static JsonObject Result()
    {
        lock (Facts)
        {
            Facts["reparenting_errors"] = ReparentingErrors;
            Facts["crash_log_lines"] = CrashLog().Length;
            Facts["elapsed_ms"] = Clock.ElapsedMilliseconds;
            return Report.ToJson(Facts);
        }
    }

    private static void Save()
    {
        if (_out is null) return;
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_out)!);
            string temp = _out + ".tmp";
            File.WriteAllText(temp, Result().ToJsonString(new() { WriteIndented = true }) + "\n", new UTF8Encoding(false));
            File.Move(temp, _out, overwrite: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Report.Problem($"The result could not be written: {e.Message}"); }
    }

    internal static void Fact(string name, JsonNode? value) { lock (Facts) Facts[name] = value; }

    /// <summary>What the app wrote in its crash log: exceptions it caught and went on after are failures here too.</summary>
    internal static string[] CrashLog()
    {
        string? log = Environment.GetEnvironmentVariable("AFTERTAKE_CRASH_LOG");
        return _root is not null && File.Exists(log) ? File.ReadAllLines(log).Where(line => line.Trim().Length > 0).ToArray() : [];
    }

    private static string Clean(string text) => _root is null ? text : text.Replace(_root, "<run>", StringComparison.OrdinalIgnoreCase);

    private static void Describe()
    {
        string here = AppContext.BaseDirectory;
        static string? Hash(string file)
        {
            if (!File.Exists(file)) return null;
            using var stream = File.OpenRead(file);
            return Convert.ToHexString(SHA256.HashData(stream)).ToLowerInvariant();
        }
        string? commit = null;
        try { commit = JsonNode.Parse(File.ReadAllText(Path.Combine(here, "bundle-manifest.json")))?["git_commit"]?.GetValue<string>(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException or InvalidOperationException) { }
        Fact("git_commit", commit);
        Fact("exe_sha256", Hash(Environment.ProcessPath ?? ""));
        // AfterTake.exe only starts the program: these two are the program.
        Fact("app_sha256", Hash(Path.Combine(here, "AfterTake.dll")));
        Fact("core_sha256", Hash(Path.Combine(here, "aftertake_core.dll")));
        Fact("os", Environment.OSVersion.VersionString);
        Fact("audio_output", AudioOutputs.Resolve(Environment.GetEnvironmentVariable("AFTERTAKE_AUDIO_OUTPUT")));
        Fact("theme_rgb", new JsonObject());
    }

    /// <summary>A window that hangs fails as well, and says where.</summary>
    private static void Watch() => new Thread(() =>
    {
        Thread.Sleep(TimeSpan.FromSeconds(WalkSeconds));
        if (!_running) return;
        Report.Problem($"Timed out after {WalkSeconds} s at {_at}.");
        Done();
        Ended(SmokeReport.FailCode);
    }) { IsBackground = true }.Start();

    // MARK: the run's own folder

    private static IEnumerable<string?> TemporaryFolders()
    {
        foreach (string? folder in new[] { Path.GetTempPath(), Environment.GetEnvironmentVariable("RUNNER_TEMP") })
        {
            yield return folder;
            // %TEMP% is often the short form of a user's folder (C:\Users\RUNNER~1\...).
            var whole = new StringBuilder(1024);
            if (folder is not null && GetLongPathNameW(folder, whole, whole.Capacity) is > 0 and < 1024) yield return whole.ToString();
        }
    }

    /// <summary>Whatever else the app, its core and its engine keep for a user goes in the run's folder too.</summary>
    private static void Isolate(string root)
    {
        void Set(string name, string value) => Environment.SetEnvironmentVariable(name, value);
        foreach (string name in new[] { "APPDATA", "LOCALAPPDATA", "AFTERTAKE_MODEL_CACHE", "AFTERTAKE_RUNNER_ROOT", "AFTERTAKE_NATIVE_CACHE" })
            Set(name, Directory.CreateDirectory(Path.Combine(root, "smoke-" + name.ToLowerInvariant())).FullName);
        Set("AFTERTAKE_MCP_STATE", Path.Combine(root, "smoke-mcp_seen.json"));
        Set("AFTERTAKE_STEM_RUNNERS", Path.Combine(root, "smoke-stem_runners.json"));
        Set("AFTERTAKE_TEST", "1");
        Set("AFTERTAKE_SKIP_ONBOARDING", "1");
        Set("AFTERTAKE_DISABLE_UPDATES", "1");
        Set("AFTERTAKE_STRICT_XAML", "1");
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("AFTERTAKE_AUDIO_OUTPUT"))) Set("AFTERTAKE_AUDIO_OUTPUT", AudioOutputs.HeadlessClocked);
    }

    internal const string FirstSong = "Smoke Song One", SecondSong = "Smoke Song Two", Beat = "Smoke Beat";

    /// <summary>Two made-up songs: one with a marker, one whose stems add up to it, so a retake can be made.</summary>
    private static void WriteSongs(string projects)
    {
        string one = Directory.CreateDirectory(Path.Combine(projects, "smoke-song-one")).FullName;
        string sha = WriteTones(Path.Combine(one, "audio.wav"), 6, 220, 330);
        WriteSong(one, FirstSong, 6, sha, 1.0, 2.5);

        string two = Directory.CreateDirectory(Path.Combine(projects, "smoke-song-two")).FullName;
        Directory.CreateDirectory(Path.Combine(two, "stems"));
        WriteTones(Path.Combine(two, "stems", "vocals.wav"), 6, 246.94);
        WriteTones(Path.Combine(two, "stems", "instrumental.wav"), 6, 110);
        sha = WriteTones(Path.Combine(two, "audio.wav"), 6, 246.94, 110);
        WriteSong(two, SecondSong, 6, sha, 1.5, 4.0);
        JsonObject Part(string part, string name) => new()
        {
            ["part"] = part, ["name"] = name, ["file"] = $"stems/{part}.wav", ["fix"] = true, ["pitch_ok"] = true, ["sample_locked"] = true,
        };
        WriteJson(Path.Combine(two, "stems.json"), new JsonObject
        {
            ["schema_version"] = 1, ["audio_sha256"] = sha,
            ["source"] = new JsonObject
            {
                ["provider"] = "aftertake-beat", ["license_tier"] = "cleared", ["commercial_safe"] = true, ["sample_locked"] = true, ["residual_rms_db"] = -140.0,
            },
            ["parts"] = new JsonArray(Part("vocals", "Vocals"), Part("instrumental", "Instrumental")),
        });
    }

    private static void WriteSong(string folder, string title, double seconds, string sha, double start, double end)
    {
        WriteJson(Path.Combine(folder, "project.json"), new JsonObject
        {
            ["schema_version"] = 1, ["title"] = title, ["slug"] = Path.GetFileName(folder), ["audio"] = "audio.wav",
            ["sample_rate"] = 48000, ["channels"] = 2, ["duration"] = seconds, ["audio_sha256"] = sha,
        });
        WriteJson(Path.Combine(folder, "marks.json"), new JsonObject
        {
            ["schema_version"] = 1,
            ["marks"] = new JsonArray(new JsonObject
            {
                ["id"] = "m1", ["start"] = start, ["end"] = end, ["kind"] = "noise", ["note"] = "", ["amount"] = "normal",
                ["keep"] = new JsonArray(), ["status"] = "open", ["created"] = "2026-12-22T00:00:00Z", ["updated"] = "2026-12-22T00:00:00Z",
            }),
        });
    }

    private static void WriteJson(string path, JsonObject json) =>
        File.WriteAllText(path, json.ToJsonString(new() { WriteIndented = true }) + "\n", new UTF8Encoding(false));

    /// <summary>A 48 kHz, 16-bit stereo sum of sines; its SHA-256.</summary>
    private static string WriteTones(string path, double seconds, params double[] tones)
    {
        const int rate = 48000;
        int frames = (int)(rate * seconds), bytes = frames * 4;
        using (var w = new BinaryWriter(File.Create(path)))
        {
            w.Write("RIFF"u8); w.Write(36 + bytes); w.Write("WAVEfmt "u8);
            w.Write(16); w.Write((short)1); w.Write((short)2); w.Write(rate); w.Write(rate * 4); w.Write((short)4); w.Write((short)16);
            w.Write("data"u8); w.Write(bytes);
            for (int i = 0; i < frames; i++)
            {
                // Rounded one by one, so the parts add up to the song exactly.
                int sum = tones.Sum(hz => (int)Math.Round(0.2 * short.MaxValue * Math.Sin(2 * Math.PI * hz * i / rate)));
                w.Write((short)sum); w.Write((short)sum);
            }
        }
        using var stream = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(stream)).ToLowerInvariant();
    }

    // MARK: can this machine show a window?

    private readonly record struct Desktop(bool Interactive, string Detail)
    {
        public static Desktop Look()
        {
            bool visible = GetUserObjectInformationW(GetProcessWindowStation(), 1, out UserObjectFlags flags, Marshal.SizeOf<UserObjectFlags>(), out _) && (flags.Flags & 1) != 0;
            nint input = OpenInputDesktop(0, false, 0x0001);
            if (input != 0) CloseDesktop(input);
            return new(visible && input != 0, $"window station {(visible ? "visible" : "not visible")}, input desktop {(input != 0 ? "open" : "not available")}");
        }
    }

    private static (bool Shown, string Stage) AskProbe()
    {
        string told = Path.Combine(_root!, "smoke-probe.txt");
        var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, WorkingDirectory = AppContext.BaseDirectory };
        start.ArgumentList.Add(ProbeFlag);
        start.ArgumentList.Add(told);
        using Process probe = Process.Start(start) ?? throw new InvalidOperationException("The probe did not start.");
        bool ended = probe.WaitForExit(ProbeSeconds * 1000);
        if (!ended) probe.Kill(entireProcessTree: true);
        string stage = File.Exists(told) ? File.ReadAllText(told).Trim() : "not started";
        return (ended && probe.ExitCode == 0 && stage == "shown", ended ? $"{stage}, exit {probe.ExitCode}" : $"{stage}, no answer in {ProbeSeconds} s");
    }

    /// <summary>An empty window and nothing else: no App, no resources, no core.</summary>
    private static int Probe(string told)
    {
        void Say(string stage) => File.WriteAllText(told, stage);
        try
        {
            Say("starting");
            WinRT.ComWrappersSupport.InitializeComWrappers();
            Application.Start(_ =>
            {
                SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
                new ProbeApp(Say);
                Say("constructed");
            });
            return SmokeReport.FailCode;    // it ends itself as soon as its window is there
        }
        catch (Exception e)
        {
            Say($"{e.GetType().Name} 0x{e.HResult:X8}");
            return SmokeReport.FailCode;
        }
    }

    /// <summary>It hands out the XAML types App.xaml would have: without them a C# Application dies with 0xC000027B before
    /// OnLaunched, on a machine whose desktop is fine (seen on Windows Server 2022 and 2025).</summary>
    private sealed partial class ProbeApp(Action<string> say) : Application, IXamlMetadataProvider
    {
        private readonly XamlControlsXamlMetaDataProvider _types = new();
        private Window? _window;

        public IXamlType GetXamlType(Type type) => _types.GetXamlType(type);
        public IXamlType GetXamlType(string fullName) => _types.GetXamlType(fullName);
        public XmlnsDefinition[] GetXmlnsDefinitions() => _types.GetXmlnsDefinitions();

        protected override void OnLaunched(LaunchActivatedEventArgs args)
        {
            say("launched");
            var content = new Grid();
            content.Loaded += (_, _) =>
            {
                say("shown");
                Ended(SmokeReport.PassCode);
            };
            _window = new Window { Content = content };
            say("made");
            _window.Activate();
            say("activated");
        }
    }

    // MARK: the walk

    /// <summary>Called for every launch; does nothing outside a smoke run.</summary>
    public static void Walk(MainWindow window)
    {
        if (_running) _ = WalkAsync(window);
    }

    private static async Task WalkAsync(MainWindow window)
    {
        try { await window.SmokeAsync(); }
        catch (SmokeFailure) { }    // written down where it happened
        catch (Exception e) { Report.Problem(Clean($"{_at}: {e.GetType().Name}: {e.Message}")); }
        Save();
        _at = "closing";
        window.SmokeClose();
    }

    internal sealed class SmokeFailure(string message) : Exception(message);

    /// <summary>One check: what it does, then the window looked over for anything that went wrong meanwhile.
    /// The first failure ends the walk; the checks after it stay not_run.</summary>
    internal static async Task CheckAsync(string id, Func<Task<string>> check, Func<string?> trouble)
    {
        var clock = Stopwatch.StartNew();
        _at = id;
        string detail;
        bool ok;
        try
        {
            detail = await check();
            string? wrong = trouble();
            ok = wrong is null;
            detail = wrong ?? detail;
        }
        catch (Exception e)
        {
            ok = false;
            detail = e is SmokeFailure ? e.Message : $"{e.GetType().Name} 0x{e.HResult:X8}: {e.Message}";
            if (trouble() is { } wrong) detail += $" | {wrong}";
        }
        Report.Checked(id, ok, Clean(detail), clock.ElapsedMilliseconds);
        Save();
        if (!ok) throw new SmokeFailure(detail);
    }

    private static void Ended(int code)
    {
        TerminateProcess(GetCurrentProcess(), (uint)code);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct UserObjectFlags
    {
        public int Inherit, Reserved, Flags;
    }

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint GetProcessWindowStation();
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool GetUserObjectInformationW(nint handle, int index, out UserObjectFlags flags, int size, out int needed);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool CloseDesktop(nint desktop);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int GetLongPathNameW(string path, StringBuilder whole, int size);
    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint GetCurrentProcess();
    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern bool TerminateProcess(nint process, uint code);
}

public sealed partial class MainWindow
{
    /// <summary>The walk itself. It presses the window's own buttons where there is one for the step.</summary>
    internal async Task SmokeAsync()
    {
        string projects = Path.GetFullPath(ProjectsPath);
        string beat = "";

        await UiSmoke.CheckAsync("W1.window", async () =>
        {
            await SmokeUntil(() => _root.IsLoaded && _root.XamlRoot is not null, "the window's content is not loaded");
            await SmokeUntil(() => _viewKind == WorkbenchView.Library, "the library is not shown");
            Must(Found<Button>("Import") && Found<Button>("NewBeat") && Found<Button>("Overflow") && Found<Button>("Theme") && Found<Button>("Language"), "a library button is missing");
            Must(ProjectRow(UiSmoke.FirstSong) is not null && ProjectRow(UiSmoke.SecondSong) is not null, "a made-up song is not in the list");
            beat = _core.CreateBeat(UiSmoke.Beat, "boombap")["dir"]!.GetValue<string>();
            Must(Path.GetFullPath(beat).StartsWith(projects, StringComparison.OrdinalIgnoreCase), "the beat was made outside the run's folder");
            _core.Command(new { type = "CloseProject", force = true });
            RefreshLibrary();
            await SmokeSettle();
            Must(ProjectRow(UiSmoke.Beat) is not null, "the made-up beat is not in the list");
            return $"library with {_catalog.Length} projects, {_root.ActualWidth:0}x{_root.ActualHeight:0}";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W1.controls", async () =>
        {
            int pressed = 0;
            Button[] buttons =
            [
                StudioUi.PrimaryButton("primary", () => pressed++), StudioUi.OutlineButton("outline", () => pressed++),
                StudioUi.QuietButton("quiet", () => pressed++), StudioUi.SymbolButton("\uE768", "symbol", () => pressed++),
            ];
            var shelf = StudioUi.StudioCard(StudioUi.Row(4, buttons));
            _root.Children.Add(shelf);
            await SmokeSettle();
            foreach (Button button in buttons)
            {
                Must(button.IsLoaded && button.ActualWidth > 0 && VisualTreeHelper.GetChildrenCount(button) > 0, $"the {AutomationProperties.GetName(button)}{button.Content} button has no template");
                // The hover and pressed looks come from these four: each must be there, as a brush.
                foreach (string key in new[] { "ButtonBackgroundPointerOver", "ButtonBackgroundPressed", "ButtonForegroundPointerOver", "ButtonForegroundPressed" })
                    Must(button.Resources.TryGetValue(key, out object brush) && brush is SolidColorBrush, $"{key} is not a brush");
                foreach (string state in new[] { "PointerOver", "Pressed", "Disabled", "Normal" })
                    Must(VisualStateManager.GoToState(button, state, false), $"no {state} state");
                Press(button);
            }
            await SmokeSettle();
            _root.Children.Remove(shelf);
            Must(pressed == buttons.Length, $"{pressed} of {buttons.Length} buttons answered");
            return $"{buttons.Length} StudioUi buttons in every state";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W2.cycle", async () =>
        {
            const int cycles = 2;
            for (int i = 0; i < cycles; i++)
            {
                await SmokeOpen(UiSmoke.FirstSong);
                await SmokeBack();
                await SmokeOpen(UiSmoke.SecondSong);
                await OpenProjectAsync(beat);    // from one project straight into another
                await SmokeUntil(() => _viewKind == WorkbenchView.Beat, "the beat is not shown");
                await SmokeSettle();
                Must(_beatPage is { IsLoaded: true } && Found<Button>("Play"), "the beat's workbench is not in the window");
                await SmokeBack();
                await SmokeOpen(UiSmoke.FirstSong);
                await SmokeBack();
            }
            return $"{cycles} rounds of library, song 1, library, song 2, beat, library, song 1";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W2.panes", async () =>
        {
            await SmokeOpen(UiSmoke.FirstSong);
            foreach (string pane in new[] { "Checkup", "Master", "Marks", "Master", "Marks" })
            {
                Press(Find<Button>("Pane." + pane));
                await SmokeSettle();
                Must(_pane.ToString() == pane, $"{pane} did not open");
            }
            Press(_sideFirst as Button ?? throw new UiSmoke.SmokeFailure("the marker is not in the list"));
            await SmokeUntil(() => _selectedMark == "m1" && Found<Button>("BackToMarks"), "the marker's page did not open");
            await Safe(() => ChangeSong(() => _core.SetShowSpectrum(true)));
            await SmokeSettle();
            return "marks, check-up and master, a marker's page, the spectrogram";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("P1.playback", async () =>
        {
            Must(_core.TrySnapshot(out var before), "no transport");
            Press(Find<Button>("Play"));
            await SmokeUntil(() => _core.TrySnapshot(out var now) && now.IsPlaying && now.Time > before.Time + 0.2, "the playhead does not move");
            await SmokeSettle();
            Press(Find<Button>("Play"));
            await SmokeUntil(() => _core.TrySnapshot(out var now) && !now.IsPlaying, "it does not pause");
            return "played and paused with the play button";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W4.theme", async () =>
        {
            var measured = new JsonObject();
            // Two live elements that take their colours from the theme's dictionaries themselves, not through Ui.Brush.
            var sample = (Grid)XamlReader.Load("""
                <Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Opacity="0" IsHitTestVisible="False">
                  <Border Width="1" Height="1" Background="{ThemeResource AfterTakeCanvasBrush}" />
                  <Border Width="1" Height="1" Background="{ThemeResource AfterTakeWellBrush}" />
                </Grid>
                """);
            _root.Children.Add(sample);
            int looks = 0;
            foreach (string view in new[] { "song", "library" })
            {
                if (view == "library") await SmokeBack();
                foreach (string theme in new[] { "light", "dark", "light" })
                {
                    SwitchTheme(theme);
                    await SmokeSettle();
                    (string canvas, string well) = Expected[theme];
                    Must(_root.ActualTheme.ToString().Equals(theme, StringComparison.OrdinalIgnoreCase), $"{view}: the window is {_root.ActualTheme}, not {theme}");
                    Must(Rgb(_root.Background) == canvas, $"{view}, {theme}: the window's ground is {Rgb(_root.Background)}, not {canvas}");
                    Must(Rgb(Ui.Brush("AfterTakeWellBrush")) == well, $"{view}, {theme}: a well is {Rgb(Ui.Brush("AfterTakeWellBrush"))}, not {well}");
                    Must(Rgb(((Border)sample.Children[0]).Background) == canvas, $"{view}, {theme}: ThemeResource gives {Rgb(((Border)sample.Children[0]).Background)} for the canvas, not {canvas}");
                    Must(Rgb(((Border)sample.Children[1]).Background) == well, $"{view}, {theme}: ThemeResource gives {Rgb(((Border)sample.Children[1]).Background)} for a well, not {well}");
                    Brush page = view == "song" ? _side!.Background : ((Panel)_contentHost.Children[0]).Background;
                    Must(Rgb(page) == canvas, $"{view}, {theme}: the page kept {Rgb(page)}");
                    measured[theme] = new JsonObject { ["canvas"] = Rgb(_root.Background), ["well"] = Rgb(((Border)sample.Children[1]).Background) };
                    looks++;
                }
            }
            _root.Children.Remove(sample);
            UiSmoke.Fact("theme_rgb", measured);
            return $"light, dark, light in a song and in the library ({looks} looks)";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("I18N.locales", async () =>
        {
            var said = new Dictionary<string, string>();
            foreach (string code in new[] { "ko", "en", "ja", "zh-Hans", "ko" })
            {
                SwitchLanguage(code);
                await SmokeSettle();
                Must(App.LanguageTag() == code, $"the language is {App.LanguageTag()}, not {code}");
                string songs = Strings.T("곡 목록");
                string[] words = Tree(_contentHost).OfType<TextBlock>().Select(t => t.Text).Where(t => t.Length > 0).ToArray();
                Must(words.Contains(songs), $"{code}: the library does not say {songs}");
                string? left = code == "ko" ? null : words.FirstOrDefault(w => w.Any(c => c is >= '\uAC00' and <= '\uD7A3'));
                Must(left is null, $"{code}: Korean is left on the screen: {left}");
                said[code] = songs;
                // A song's workbench is built from other words: it is opened in this language too.
                await SmokeOpen(UiSmoke.FirstSong);
                Must(AutomationProperties.GetName(Find<Button>("BackToLibrary")) == songs, $"{code}: the way back is not called {songs}");
                await SmokeBack();
            }
            Must(said.Values.Distinct().Count() == 4, "two languages say the same");
            return "ko, en, ja, zh-Hans, ko: " + string.Join(" / ", said.Values);
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W3.close_once", async () =>
        {
            for (int i = 0; i < 2; i++)
            {
                Task shown = await SmokeRetake();
                Must(!DialogPart<Button>("Retake.Commit").IsEnabled, "there is a take in a new session");
                Press(DialogPart<Button>("CloseButton"));
                await SmokeUntil(() => shown.IsCompleted, "one press did not close the dialog", 5000);
                await SmokeSettle();
                Must(!_dialogs.Busy && Popups().All(p => p is not ContentDialog), "the dialog is still there");
            }
            return "no take: closed by the first press, twice";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W3.guard", async () =>
        {
            Task shown = await SmokeRetake();
            string take = Path.Combine(projects, "smoke-song-two", "stems", "vocals.wav");
            await BlockingCommandAsync(() => _core.RetakeImportTake(take));
            // Any setting reads the session again, and with it the take.
            Press(DialogTree().OfType<Button>().First(b => b.Content is "10 ms"));
            await SmokeUntil(() => DialogPart<Button>("Retake.Commit").IsEnabled, "the take did not reach the dialog");

            Press(DialogPart<Button>("CloseButton"));
            await SmokeUntil(() => HasDialogPart("Retake.Keep"), "closing with a take did not ask");
            Must(!shown.IsCompleted, "the dialog closed over a take that is not a fix yet");
            Press(DialogPart<Button>("Retake.Keep"));
            await SmokeUntil(() => !HasDialogPart("Retake.Keep"), "the question stayed");
            Must(!shown.IsCompleted, "staying closed the dialog");

            Press(DialogPart<Button>("CloseButton"));
            await SmokeUntil(() => HasDialogPart("Retake.Discard"), "closing again did not ask");
            Press(DialogPart<Button>("Retake.Discard"));
            await SmokeUntil(() => shown.IsCompleted, "the dialog did not close after the answer", 5000);
            await SmokeSettle();
            Must(!_dialogs.Busy, "the dialog is still there");
            await SmokeBack();
            return "a take: asked, stayed, asked, closed";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("END.quiet", async () =>
        {
            for (int i = 0; i < 2; i++)
            {
                GC.Collect();
                GC.WaitForPendingFinalizers();    // a failed task nobody looked at speaks up here
                await SmokeSettle();
            }
            return "no crash log, no error bar, no element with two parents";
        }, SmokeTrouble);
    }

    internal void SmokeClose()
    {
        _forceClosing = true;
        Close();
    }

    // What Theme.swift says for `canvas` and `well` (scripts/harness.py tier0 holds these against it).
    private static readonly Dictionary<string, (string Canvas, string Well)> Expected = new()
    {
        ["light"] = ("#FFFFFF", "#F6F6F8"),
        ["dark"] = ("#1C1C1E", "#2C2C2E"),
    };

    private static string Rgb(Brush? brush) => brush is SolidColorBrush { Color: var c } ? SmokeReport.Rgb(c.R, c.G, c.B) : "none";

    private static void Must(bool ok, string otherwise)
    {
        if (!ok) throw new UiSmoke.SmokeFailure(otherwise);
    }

    /// <summary>What went wrong without anyone being told: the app catches much, writes it down and says so in a bar or a dialog.</summary>
    private string? SmokeTrouble()
    {
        string[] log = UiSmoke.CrashLog();
        if (log.Length > 0) return $"the crash log has {log.Length} lines: {string.Join(" ", log.Take(3))}";
        if (UiSmoke.ReparentingErrors > 0) return $"{UiSmoke.ReparentingErrors} x 0x{UiSmoke.AlreadyAChild:X8}: an element was put in a second place";
        foreach (UIElement child in _notices.Children)
            if (child is Border { Child: InfoBar { Severity: InfoBarSeverity.Error or InfoBarSeverity.Warning } bar }) return $"the window says: {bar.Title} {bar.Message}";
        return _dialogs.Busy ? "a dialog was left open: " + string.Join(" ", DialogTree().OfType<TextBlock>().Select(t => t.Text).Take(6)) : null;
    }

    /// <summary>Lets the window lay out, draw and hear the core out.</summary>
    private async Task SmokeSettle()
    {
        for (int i = 0; i < 3; i++)
        {
            _root.UpdateLayout();
            var idle = new TaskCompletionSource();
            Must(DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () => idle.TrySetResult()), "the window's thread has stopped");
            await idle.Task;
            await Task.Delay(40);
        }
        await SmokeUntil(() => !_blockingCommand && !_opening && !_pump.RefreshPending, "the window stays busy");
    }

    private async Task SmokeUntil(Func<bool> ready, string otherwise, int milliseconds = 15000)
    {
        var clock = Stopwatch.StartNew();
        while (!ready())
        {
            if (clock.ElapsedMilliseconds > milliseconds) throw new UiSmoke.SmokeFailure($"{otherwise} (waited {milliseconds} ms)");
            await Task.Delay(25);
        }
    }

    private async Task SmokeOpen(string title)
    {
        Press(ProjectRow(title) ?? throw new UiSmoke.SmokeFailure($"{title} is not in the list"));
        await SmokeUntil(() => _viewKind == WorkbenchView.Song && _state?["project"]?["title"]?.ToJsonString().Contains(title, StringComparison.Ordinal) == true, $"{title} did not open");
        await SmokeSettle();
        Must(_songLayout is { IsLoaded: true } && _side is { IsLoaded: true }, $"{title}: the workbench or its side panel is not in the window");
        Must(Found<Button>("BackToLibrary") && Found<Button>("Play") && Found<Button>("Save"), $"{title}: a transport button is missing");
        Must(Found<Button>("Pane.Marks") && Found<Button>("Pane.Checkup") && Found<Button>("Pane.Master"), $"{title}: a side panel tab is missing");
        CanvasControl[] canvases = Tree(_root).OfType<CanvasControl>().ToArray();
        Must(canvases.Length == 1 && canvases[0] is { IsLoaded: true, ActualWidth: > 0, ActualHeight: > 0 }, $"{title}: {canvases.Length} timelines in the window");
    }

    private async Task SmokeBack()
    {
        Press(Find<Button>("BackToLibrary"));
        await SmokeUntil(() => _viewKind == WorkbenchView.Library && _projectDir is null, "the library did not come back");
        await SmokeSettle();
    }

    /// <summary>The second song with its marker's retake dialog open. The task ends when the dialog has closed.</summary>
    private async Task<Task> SmokeRetake()
    {
        if (_viewKind == WorkbenchView.Library) await SmokeOpen(UiSmoke.SecondSong);
        await Safe(() => ChangeSong(() => _selectedMark = _core.SelectMark("m1")));
        await SmokeUntil(() => _state?["open_mark"]?["can_retake"]?.GetValue<bool>() == true, "a retake is not offered");
        JsonObject mark = Marks().First(m => m["id"]?.GetValue<string>() == "m1");
        Task shown = Safe(() => ShowVocalRetakeAsync("m1", mark));
        await SmokeUntil(() => HasDialogPart("Retake.Record") && HasDialogPart("CloseButton"), "the retake dialog did not open");
        await SmokeSettle();
        return shown;
    }

    // MARK: finding and pressing

    private static IEnumerable<DependencyObject> Tree(DependencyObject at)
    {
        yield return at;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(at); i++)
            foreach (DependencyObject below in Tree(VisualTreeHelper.GetChild(at, i))) yield return below;
    }

    private static bool Is(FrameworkElement element, string id) => AutomationProperties.GetAutomationId(element) == id || element.Name == id;

    private T Find<T>(string id) where T : FrameworkElement =>
        Tree(_root).OfType<T>().FirstOrDefault(e => Is(e, id)) ?? throw new UiSmoke.SmokeFailure($"{id} is not in the window");

    private bool Found<T>(string id) where T : FrameworkElement => Tree(_root).OfType<T>().Any(e => Is(e, id));

    private Button? ProjectRow(string title) => _libraryList is null ? null
        : Tree(_libraryList).OfType<Button>().FirstOrDefault(b => AutomationProperties.GetName(b) == title);

    private IEnumerable<UIElement> Popups() => _root.XamlRoot is { } root
        ? VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Select(p => p.Child).OfType<UIElement>() : [];

    private IEnumerable<DependencyObject> DialogTree() => Popups().SelectMany(Tree);

    private bool HasDialogPart(string id) => DialogTree().OfType<FrameworkElement>().Any(e => Is(e, id) && e.IsLoaded);

    private T DialogPart<T>(string id) where T : FrameworkElement =>
        DialogTree().OfType<T>().FirstOrDefault(e => Is(e, id)) ?? throw new UiSmoke.SmokeFailure($"{id} is not in the dialog");

    /// <summary>As a screen reader presses it: refused when the button is disabled.</summary>
    private static void Press(Button button) =>
        ((IInvokeProvider)FrameworkElementAutomationPeer.CreatePeerForElement(button).GetPattern(PatternInterface.Invoke)).Invoke();
}
