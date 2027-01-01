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
using System.IO.Compression;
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
        ["W1.window", "W1.controls", "W2.cycle", "W2.panes", "W2.lanes", "P1.playback", "W5.master", "W4.theme", "I18N.locales", "W3.close_once", "W3.guard", "W5.lyrics", "W5.archive", "END.quiet"]);
    private static readonly JsonObject Facts = new();
    private static readonly Stopwatch Clock = new();
    private static string? _out, _root;
    private static bool _running;
    private static int _alreadyAChild;
    private static string _at = "start";

    internal static int ReparentingErrors => Volatile.Read(ref _alreadyAChild);
    internal static string RunRoot => _root!;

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
        foreach (var (name, path, isFolder) in SmokeIsolation.Places(root))
        {
            if (isFolder) Directory.CreateDirectory(path);
            Set(name, path);
        }
        Set("AFTERTAKE_TEST", "1");
        Set("AFTERTAKE_SKIP_ONBOARDING", "1");
        Set("AFTERTAKE_DISABLE_UPDATES", "1");
        Set("AFTERTAKE_STRICT_XAML", "1");
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("AFTERTAKE_AUDIO_OUTPUT"))) Set("AFTERTAKE_AUDIO_OUTPUT", AudioOutputs.HeadlessClocked);
    }

    internal const string FirstSong = "Smoke Song One", SecondSong = "Smoke Song Two", Beat = "Smoke Beat";

    /// <summary>Two made-up songs: one with something in every lane of the timeline, one whose stems add up to it, so a
    /// retake can be made.</summary>
    private static void WriteSongs(string projects)
    {
        string one = Directory.CreateDirectory(Path.Combine(projects, "smoke-song-one")).FullName;
        // long enough that the whole of it shows its lyrics line by line, and a closer look word by word
        string sha = WriteTones(Path.Combine(one, "audio.wav"), FirstSeconds, 220, 330);
        WriteSong(one, FirstSong, FirstSeconds, sha, 1.0, 2.5);
        WriteLanes(one);
        WriteMasterAndCodec(one, FirstSeconds, sha);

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

    internal const double FirstSeconds = 30;

    /// <summary>What the timeline draws under the ruler: lyrics in named sections, bars, two parts' notes, and two fixes of
    /// the marker.</summary>
    private static void WriteLanes(string folder)
    {
        JsonObject Line(int index, string section, double start, params string[] words) => new()
        {
            ["index"] = index, ["text"] = string.Join(" ", words), ["section"] = section, ["start"] = start, ["end"] = start + words.Length * 0.6,
            ["words"] = new JsonArray(words.Select((word, i) => (JsonNode)new JsonObject
            {
                ["w"] = word, ["s"] = start + i * 0.6, ["e"] = start + i * 0.6 + 0.5, ["est"] = i == 2,
            }).ToArray()),
        };
        WriteJson(Path.Combine(folder, "lyrics.json"), new JsonObject
        {
            ["schema_version"] = 1, ["source"] = "manual",
            ["lines"] = new JsonArray(Line(0, "1절", 0.8, "하나", "둘", "셋"), Line(1, "1절", 5, "넷", "다섯"), Line(2, "후렴", 12, "la", "la", "la", "la"), Line(3, "smoke part", 21, "one", "two", "three")),
        });
        WriteJson(Path.Combine(folder, "tempo.json"), new JsonObject
        {
            ["schema_version"] = 1, ["algorithm"] = "ui-smoke", ["bpm"] = 120.0, ["time_signature"] = "4/4",
            ["beats"] = new JsonArray(), ["downbeats"] = new JsonArray(),
            ["bars"] = new JsonArray(Enumerable.Range(0, (int)FirstSeconds / 2).Select(i => (JsonNode)new JsonObject
            {
                ["bar"] = i + 1, ["start"] = i * 2.0, ["end"] = i * 2.0 + 2, ["bpm"] = 120.0,
            }).ToArray()),
        });
        static JsonArray Notes(int low, params int[] steps) => new(steps.Select((step, i) => (JsonNode)new JsonObject
        {
            ["s"] = 0.8 + i * 1.5, ["e"] = 1.6 + i * 1.5, ["pitch"] = low + step,
        }).ToArray());
        WriteJson(Path.Combine(folder, "melody.json"), new JsonObject
        {
            ["schema_version"] = 1, ["hop"] = 0.01,
            ["tracks"] = new JsonArray(
                new JsonObject
                {
                    ["part"] = "vocals", ["name"] = "Vocals", ["source"] = "pitch", ["algorithm"] = "ui-smoke", ["notes"] = Notes(60, 0, 2, 4, 7, 9, 12),
                    // a voice that slides, rests and comes back an octave higher
                    ["contour"] = new JsonArray(Enumerable.Range(0, 1000).Select(i => i is < 80 or (> 400 and < 450) ? null : (JsonNode)(60 + i % 300 / 75.0 + (i > 700 ? 12 : 0))).ToArray()),
                },
                new JsonObject { ["part"] = "bass", ["name"] = "Bass", ["source"] = "suno", ["notes"] = Notes(36, 0, 5, 7, 0) }),
        });
        Directory.CreateDirectory(Path.Combine(folder, "candidates"));
        WriteTones(Path.Combine(folder, "candidates", "smoke-a.wav"), FirstSeconds, 220);
        WriteTones(Path.Combine(folder, "candidates", "smoke-b.wav"), FirstSeconds, 220, 330, 440);
        WriteJson(Path.Combine(folder, "candidates.json"), new JsonObject
        {
            ["schema_version"] = 1,
            ["candidates"] = new JsonArray(
                new JsonObject
                {
                    ["id"] = "smoke-a", ["number"] = 1, ["label"] = "smoke a", ["file"] = "candidates/smoke-a.wav", ["mark_id"] = "m1",
                    ["region"] = new JsonArray(0.9, 2.6), ["changed"] = new JsonArray(new JsonArray(1.0, 2.5)),
                    ["melody"] = new JsonObject { ["kept"] = false, ["similarity"] = 0.8, ["differs"] = new JsonArray(new JsonArray(1.2, 1.6)), ["removed"] = new JsonArray(new JsonArray(1.8, 2.2)) },
                },
                new JsonObject { ["id"] = "smoke-b", ["number"] = 2, ["label"] = "smoke b", ["file"] = "candidates/smoke-b.wav", ["mark_id"] = "m1" }),
        });
    }

    private static void WriteMasterAndCodec(string folder, double seconds, string audioSha)
    {
        const int rate = 48000;
        int frames = (int)(rate * seconds);
        File.Copy(Path.Combine(folder, "audio.wav"), Path.Combine(folder, "master-smoke.wav"), overwrite: true);
        float[] pcm = new float[frames * 2];
        for (int i = 0; i < frames; i++)
        {
            float sample = (float)(0.2 * Math.Sin(2 * Math.PI * 220.0 * i / rate));
            pcm[i * 2] = sample;
            pcm[i * 2 + 1] = sample;
        }
        byte[] raw = new byte[pcm.Length * 4];
        Buffer.BlockCopy(pcm, 0, raw, 0, raw.Length);
        File.WriteAllBytes(Path.Combine(folder, "codec-youtube-smoke.f32"), raw);

        JsonObject settings = new()
        {
            ["denoise"] = false, ["soften"] = false, ["polish"] = false,
            ["loudness"] = true, ["target"] = -14.0, ["ceiling"] = -1.0,
            ["loudness_mode"] = "true_peak_limit", ["lra"] = 9.5,
        };
        WriteJson(Path.Combine(folder, "app.json"), new JsonObject { ["schema_version"] = 1, ["lyrics_offset"] = 0.0, ["master"] = (JsonObject)settings.DeepClone() });
        WriteJson(Path.Combine(folder, "master.json"), new JsonObject
        {
            ["schema_version"] = 1, ["created"] = "2026-12-22T00:00:00Z", ["file"] = "master-smoke.wav",
            ["sample_rate"] = rate, ["channels"] = 2, ["duration"] = seconds,
            ["inputs"] = new JsonObject { ["fixes"] = new JsonArray(), ["bases"] = new JsonArray(), ["settings"] = settings, ["audio_sha256"] = audioSha },
            ["fixes"] = new JsonArray(), ["members"] = new JsonArray(), ["changed"] = new JsonArray(), ["warnings"] = new JsonArray(),
            ["loudness"] = new JsonObject
            {
                ["on"] = true, ["target"] = -14.0, ["ceiling"] = -1.0,
                ["before"] = new JsonObject { ["i"] = -20.7, ["tp"] = -3.5, ["lra"] = 6.2 },
                ["gain_db"] = 2.4,
                ["after"] = new JsonObject { ["i"] = -14.0, ["tp"] = -1.0, ["lra"] = 6.1 },
                ["stopped_by_peak"] = false, ["mode"] = "true_peak_limit", ["effective_mode"] = "true_peak_limit",
                ["target_met"] = true, ["lra_before"] = 6.2, ["lra_after"] = 6.1,
                ["max_gr_db"] = 2.4, ["max_gr_time_s"] = 3.0,
                ["gr_peaks"] = new JsonArray(new JsonObject { ["at"] = 3.0, ["db"] = 2.4 }),
            },
            ["diagnostics"] = new JsonObject
            {
                ["true_peak_4x_db"] = -1.0, ["peak_time_s"] = 3.0, ["crest_db"] = 14.0,
                ["plr_db"] = 13.0, ["low_corr"] = 0.94, ["clip_runs"] = 0, ["dc_offset_db"] = -78.2,
            },
        });
        WriteJson(Path.Combine(folder, "codec.json"), new JsonObject
        {
            ["schema_version"] = 1, ["recipe"] = 3, ["created"] = "2026-12-22T00:01:00Z",
            ["master_file"] = "master-smoke.wav", ["master_tp"] = -1.0,
            ["sample_rate"] = rate, ["channels"] = 2, ["frames"] = frames, ["format"] = "f32le",
            ["versions"] = new JsonArray(new JsonObject
            {
                ["preset"] = "youtube", ["service"] = "YouTube", ["codec"] = "Opus", ["kbps"] = 128, ["encoder"] = "libopus",
                ["rate"] = rate, ["stream"] = new JsonObject { ["rate"] = rate, ["channels"] = 2 },
                ["delay_measured"] = 0, ["delay_applied"] = 0, ["tail_trimmed"] = 0,
                ["size_bytes"] = raw.Length, ["file"] = "codec-youtube-smoke.f32",
                ["peak_db"] = 0.12, ["tp"] = 0.3, ["i"] = -14.0,
                ["overs"] = new JsonObject
                {
                    ["samples"] = 8, ["count"] = 1,
                    ["places"] = new JsonArray(new JsonArray(4.0, 4.01)),
                },
                ["peak_margin"] = -1.3, ["peak_time_s"] = 4.0,
                ["tp_peaks"] = new JsonArray(new JsonObject { ["at"] = 4.0, ["tp"] = 0.3 }),
            }),
            ["skipped"] = new JsonArray(),
            ["suggested_ceiling"] = -1.5,
            ["previous_summary"] = new JsonObject
            {
                ["master_file"] = "master-old.wav", ["ceiling"] = -0.5, ["master_i"] = -14.0, ["master_tp"] = -0.5,
                ["worst_tp"] = 0.9, ["over_ceiling_count"] = 3, ["overs_samples"] = 24,
            },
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
            foreach (string aid in new[] { "DetailToggle", "SpectrumToggle", "StemsButton", "LyricsToggle", "AiSetup", "FeedbackButton", "Settings", "InspectorSplitter" })
                Must(Tree(_root).OfType<FrameworkElement>().Count(e => AutomationProperties.GetAutomationId(e) == aid) == 1, $"AutomationId {aid} is not unique");
            Must(Tree(_contentHost).OfType<TextBlock>().Any(t => t.Text.Contains("48 kHz", StringComparison.Ordinal)), "song TopBar missing 48 kHz metadata");
            foreach (string pane in new[] { "Checkup", "Master", "Marks", "Master", "Marks" })
            {
                Press(Find<Button>("Pane." + pane));
                await SmokeSettle();
                Must(_pane.ToString() == pane, $"{pane} did not open");
            }
            // Closing detail then pressing SpectrumToggle must open detail AND turn spectrum ON.
            Press(Find<Button>("DetailToggle"));
            await SmokeUntil(() => !_detailStage, "DetailToggle did not close detail stage");
            Press(Find<Button>("SpectrumToggle"));
            await SmokeUntil(() => _detailStage && _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true,
                "SpectrumToggle from closed detail did not open detail with spectrum on");
            Press(Find<Button>("SpectrumToggle"));
            await SmokeUntil(() => _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == false,
                "SpectrumToggle did not turn spectrum off");
            Press(_sideFirst as Button ?? throw new UiSmoke.SmokeFailure("the marker is not in the list"));
            await SmokeUntil(() => _selectedMark == "m1" && Found<Button>("BackToMarks"), "the marker's page did not open");
            await Safe(() => ChangeSong(() => _core.SetShowSpectrum(true)));
            await SmokeSettle();
            return "marks, check-up, master, unique rail IDs, 48 kHz metadata, spectrum from closed detail";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W2.lanes", async () =>
        {
            foreach (string theme in new[] { "dark", "light" })
            {
                SwitchTheme(theme);
                await SmokeSettle();
                await SmokeLanes(theme);
            }
            return "sections, bars, lyrics, two fixes, their difference, the spectrogram and the notes, drawn and pressed in dark and light";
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

        await UiSmoke.CheckAsync("W5.master", async () =>
        {
            Press(Find<Button>("Pane.Master"));
            await SmokeUntil(() =>
                _state?["master"]?["loaded"]?.GetValue<bool>() == true
                && (_state?["codec"] as JsonArray)?.Any(c => c?["preset"]?.GetValue<string>() == "youtube" && c["ready"]?.GetValue<bool>() == true) == true
                && Found<Button>("Master.GrPeak.0") && Found<Button>("Codec.Peak.youtube_0")
                && Found<TextBlock>("Codec.PreviousSummary") && Found<Button>("Codec.LowerCeiling"),
                "master/codec peak controls did not appear");
            await SmokeSettle();

            string prevSummary = Find<TextBlock>("Codec.PreviousSummary").Text;
            foreach (string token in new[] { "-0.5 dBTP", "-1.0 dBTP", "0.9 dBTP", "0.3 dBTP", "→" })
                Must(prevSummary.Contains(token, StringComparison.Ordinal),
                    $"Codec.PreviousSummary missing {token}: {prevSummary}");

            Press(Find<Button>("Master.GrPeak.0"));
            await SmokeUntil(() => _core.TrySnapshot(out var now)
                && now.ActiveSlot == 11 && now.IsPlaying && now.IsLooping
                && Math.Abs(now.LoopStart - 2.0) < 0.05 && Math.Abs(now.LoopEnd - 4.0) < 0.05,
                "GR peak button did not play and loop master 2.0..4.0 s");

            Press(Find<Button>("Codec.Peak.youtube_0"));
            await SmokeUntil(() => _core.TrySnapshot(out var now)
                && now.ActiveSlot == 13 && now.IsPlaying && now.IsLooping
                && Math.Abs(now.LoopStart - 3.5) < 0.05 && Math.Abs(now.LoopEnd - 4.51) < 0.05,
                "codec peak button did not play and loop youtube 3.5..4.51 s");

            Press(Find<Button>("Codec.LowerCeiling"));
            await SmokeUntil(() => Math.Abs((_state?["master_settings"]?["ceiling"]?.GetValue<double>() ?? 0.0) - (-1.5)) < 0.01,
                "lower ceiling button did not persist -1.5 dBTP");
            string appJsonPath = Path.Combine(_projectDir!, "app.json");
            Must(File.Exists(appJsonPath), "app.json missing after lower ceiling");
            double? diskCeil = JsonNode.Parse(File.ReadAllText(appJsonPath))?["master"]?["ceiling"]?.GetValue<double>();
            Must(diskCeil is double dc && Math.Abs(dc - (-1.5)) < 0.01,
                $"on-disk app.json master.ceiling did not persist -1.5: {diskCeil}");

            await Safe(() => ChangeSong(() =>
            {
                if (_core.TrySnapshot(out var now) && now.IsPlaying) _core.SongTogglePlay();
                _core.PressDigit(0);
            }));
            Press(Find<Button>("Pane.Marks"));
            await SmokeSettle();
            return "GR peak, codec peak, previous summary, and lower ceiling verified";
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
                    Must(Ui.Brush("AfterTakeClearBrush") is SolidColorBrush { Color.A: 0 }, $"{view}, {theme}: AfterTakeClearBrush is not transparent");
                    Must(Rgb(((Border)sample.Children[0]).Background) == canvas, $"{view}, {theme}: ThemeResource gives {Rgb(((Border)sample.Children[0]).Background)} for the canvas, not {canvas}");
                    Must(Rgb(((Border)sample.Children[1]).Background) == well, $"{view}, {theme}: ThemeResource gives {Rgb(((Border)sample.Children[1]).Background)} for a well, not {well}");
                    string expectedPage = view == "song" ? (theme == "dark" ? "#1C1E23" : "#F5F6F9") : canvas;
                    Brush page = view == "song" ? _side!.Background : ((Panel)_contentHost.Children[0]).Background;
                    Must(Rgb(page) == expectedPage, $"{view}, {theme}: the page kept {Rgb(page)}, not {expectedPage}");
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

        await UiSmoke.CheckAsync("W5.lyrics", async () =>
        {
            await SmokeOpen(UiSmoke.SecondSong);
            Must(_detailStage, "detail stage must be open for lyrics check");
            Must(_state?["folds"]?["has_lyrics"]?.GetValue<bool>() == false, "song two should start without lyrics");
            Must(!Find<Button>("LyricsToggle").IsEnabled, "LyricsToggle must be disabled without lyrics (open detail)");
            Press(Find<Button>("DetailToggle"));
            await SmokeUntil(() => !_detailStage, "DetailToggle did not close detail for empty lyrics check");
            Must(_state?["folds"]?["has_lyrics"]?.GetValue<bool>() == false && !Find<Button>("LyricsToggle").IsEnabled,
                "LyricsToggle must remain disabled without lyrics when detail stage is closed");
            Press(Find<Button>("DetailToggle"));
            await SmokeUntil(() => _detailStage, "DetailToggle did not reopen detail for lyrics check");
            Must(!_timeline.Drawn.Contains("Lyrics") && !_timeline.Drawn.Contains("Words"), "timeline drew lyrics before attach");
            string srtPath = Path.Combine(UiSmoke.RunRoot, "smoke-attach.srt");
            File.WriteAllText(srtPath, "1\n00:00:00,500 --> 00:00:02,000\n첫째 줄\n\n2\n00:00:02,500 --> 00:00:04,500\n둘째 줄\n", new UTF8Encoding(false));
            await AttachLyricsFileAsync(srtPath, _projectDir!, _projectVersion);
            Must(_lyricsAttachJob is not null, "attach-lyrics job did not start");
            await SmokeUntil(() => _lyricsAttachJob is null && !_jobs.Busy && _state?["folds"]?["has_lyrics"]?.GetValue<bool>() == true,
                "attached SRT lyrics did not update state folds.has_lyrics", 60000);
            Press(Find<Button>("DetailToggle"));
            await SmokeUntil(() => !_detailStage, "DetailToggle did not close detail after lyrics attach");
            Press(Find<Button>("LyricsToggle"));
            await SmokeUntil(() => _detailStage && _prefs.ShowLyrics,
                "LyricsToggle from closed detail did not open detail with lyrics enabled");
            _timeline.ScrollLanes(0);
            await SmokeUntil(() => _timeline.Drawn.Contains("Lyrics") || _timeline.Drawn.Contains("Words"),
                "timeline did not draw attached SRT lyrics", 15000);
            string lyrFile = Path.Combine(_projectDir!, "lyrics.json");
            Must(File.Exists(lyrFile), "lyrics.json was not written");
            VerifySmokeSrt(JsonNode.Parse(File.ReadAllText(lyrFile)), "disk");
            VerifySmokeSrt(_core.ReadJson("lyrics.json"), "core");
            return "attached 2-line SRT onto smoke song two and verified state, timeline, and timestamps";
        }, SmokeTrouble);

        await UiSmoke.CheckAsync("W5.archive", async () =>
        {
            string archivePath = Path.Combine(UiSmoke.RunRoot, "smoke-exported.aftertake");
            string songDir = _projectDir!;
            string origVocalsSha = FileSha256(Path.Combine(songDir, "stems", "vocals.wav"));
            string origInstSha = FileSha256(Path.Combine(songDir, "stems", "instrumental.wav"));
            string[] requiredEntries = ["aftertake-archive.json", "project.json", "marks.json", "lyrics.json", "stems.json", "stems/vocals.wav", "stems/instrumental.wav"];
            await ExportProjectArchiveToPathAsync(archivePath, songDir, _projectVersion);
            Must(_archiveExportJob is not null, "export-project job did not start");
            await SmokeUntil(() => _archiveExportJob is null && !_jobs.Busy && File.Exists(archivePath),
                "project archive export did not finish", 60000);
            using (var zip = ZipFile.OpenRead(archivePath))
            {
                string[] missing = requiredEntries.Where(entry => zip.GetEntry(entry) is null).ToArray();
                Must(missing.Length == 0, $"exported .aftertake is missing entries: {string.Join(", ", missing)}");
            }
            await SmokeBack();
            for (int attempt = 1; ; attempt++)
            {
                try
                {
                    Directory.Delete(songDir, recursive: true);
                    break;
                }
                catch (Exception ex) when (attempt < 10 && ex is IOException or UnauthorizedAccessException)
                {
                    await Task.Delay(100);
                }
            }
            RefreshLibrary();
            await SmokeSettle();
            Must(ProjectRow(UiSmoke.SecondSong) is null, "deleted song still appears in library");
            await TakeInAsync([(archivePath, false)], allowCloseCurrent: true);
            Must(_importJob is not null, "archive import job did not start");
            await SmokeUntil(() => _importJob is null && !_jobs.Busy && !_opening && _viewKind == WorkbenchView.Song
                && _projectDir is not null
                && _state?["project"]?["title"]?.GetValue<string>() == UiSmoke.SecondSong
                && Marks().Count() == 1,
                "re-imported .aftertake did not restore song and marker", 60000);
            await SmokeSettle();
            JsonObject[] restoredMarks = Marks().ToArray();
            Must(restoredMarks.Length == 1
                && restoredMarks[0]["id"]?.GetValue<string>() == "m1"
                && Math.Abs((restoredMarks[0]["start"]?.GetValue<double>() ?? -1) - 1.5) < 0.01
                && Math.Abs((restoredMarks[0]["end"]?.GetValue<double>() ?? -1) - 4.0) < 0.01,
                $"re-imported mark mismatch: {string.Join(", ", restoredMarks.Select(m => m.ToJsonString()))}");
            VerifySmokeSrt(JsonNode.Parse(File.ReadAllText(Path.Combine(_projectDir!, "lyrics.json"))), "restored disk");
            VerifySmokeSrt(_core.ReadJson("lyrics.json"), "restored core");
            Must(File.Exists(Path.Combine(_projectDir!, "stems.json")), "restored stems.json missing");
            Must(FileSha256(Path.Combine(_projectDir!, "stems", "vocals.wav")) == origVocalsSha, "restored stems/vocals.wav SHA-256 mismatch");
            Must(FileSha256(Path.Combine(_projectDir!, "stems", "instrumental.wav")) == origInstSha, "restored stems/instrumental.wav SHA-256 mismatch");
            await SmokeBack();
            return "exported, removed, and re-imported .aftertake with marker m1, stem hashes, and SRT lyrics";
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
        ["light"] = ("#ECEEF2", "#E5E8EE"),
        ["dark"] = ("#17181C", "#262930"),
    };

    private static string Rgb(Brush? brush) => brush is SolidColorBrush { Color: var c } ? SmokeReport.Rgb(c.R, c.G, c.B) : "none";

    private static void Must(bool ok, string otherwise)
    {
        if (!ok) throw new UiSmoke.SmokeFailure(otherwise);
    }

    private static string FileSha256(string path)
    {
        Must(File.Exists(path), $"missing file for sha256: {path}");
        return Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(path)));
    }

    private static void VerifySmokeSrt(JsonNode? doc, string where)
    {
        Must(doc?["source"]?.GetValue<string>() == "srt", $"{where}: lyrics source is {doc?["source"]}, not srt");
        JsonArray? lines = doc?["lines"] as JsonArray;
        Must(lines is not null && lines.Count == 2, $"{where}: expected 2 SRT lines, got {lines?.Count}");
        (string Text, double Start, double End)[] expected = [("첫째 줄", 0.5, 2.0), ("둘째 줄", 2.5, 4.5)];
        for (int i = 0; i < expected.Length; i++)
        {
            JsonObject? item = lines![i] as JsonObject;
            string? text = item?["text"]?.GetValue<string>();
            double start = item?["start"]?.GetValue<double>() ?? -1;
            double end = item?["end"]?.GetValue<double>() ?? -1;
            Must(text == expected[i].Text && Math.Abs(start - expected[i].Start) < 0.01 && Math.Abs(end - expected[i].End) < 0.01,
                $"{where}[{i}]: expected ({expected[i].Text}, {expected[i].Start}, {expected[i].End}), got ({text}, {start}, {end})");
        }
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

    // MARK: the timeline's lanes

    /// <summary>The first song's marker with every lane of the timeline there is: each drawn, folded, and pressed where a
    /// pointer would press it. It ends as it began, with the marker open and the original heard.</summary>
    private async Task SmokeLanes(string look)
    {
        void Pause() { if (_core.TrySnapshot(out var now) && now.IsPlaying) _core.SongTogglePlay(); }
        bool Folds(string key) => _state?["folds"]?[key]?.GetValue<bool>() == true;
        int Heard() => _state!["audio"]!["active_slot"]!.GetValue<int>();
        JsonArray Fixes() => _state?["open_mark"]?["lanes"] as JsonArray ?? [];

        await Safe(() => ChangeSong(() => _selectedMark = _core.SelectMark("m1")));
        await SmokeUntil(() => Fixes().Count == 2 && Fixes().All(l => l!["loaded"]!.GetValue<bool>()), $"{look}: the marker's two fixes are not in their slots");
        await SmokeUntil(() => _timeline.MissingTakes().Length == 0, $"{look}: the fixes' waveforms were not read");
        Must(_detailStage && Folds("has_sections") && Folds("has_lyrics") && Folds("notes_shown") && Folds("show_spectrum") && Folds("can_fold_takes"), $"{look}: a lane is missing from {_state!["folds"]!.ToJsonString()}");
        JsonObject drawn = await SmokeDrawn(look, "Sections", "Bars", "Lyrics", "Sung", "Wave", "Takes", "Diff", "Spectrum", "Notes", "Contour");
        // all of them at once, on a window taller than this machine's may be: only the result is kept of a run, so it goes in there
        drawn["picture"] = "data:image/png;base64," + await _timeline.PictureAsync(1100, 860);
        UiSmoke.Fact("timeline_" + look, drawn);

        // the words one by one, closer up
        for (int i = 0; i < 4; i++) await _timeline.ZoomInAsync();
        await SmokeDrawn(look, "Sections", "Bars", "Words");
        _timeline.ScrollLanes(double.MaxValue);    // the notes are last
        drawn["picture_closer"] = "data:image/png;base64," + await _timeline.PictureAsync(1100, 860);
        _timeline.ScrollLanes(0);
        _timeline.ResetZoom();

        // the fixes: pressed, folded with the button, unfolded at their header
        await SmokePress(l => l.TakeRect(1), false);
        Must(Heard() == Fixes()[1]!["slot"]!.GetValue<int>(), $"{look}: a press on the second fix's lane plays slot {Heard()}");
        await SmokePress(l => l.DiffRect, true);
        Must(_state!["audio"]!["hearing_removed"]!.GetValue<bool>(), $"{look}: a press on 차이 does not play the difference");
        await SmokePress(l => l.TakeRect(0), true);
        Must(Heard() == Fixes()[0]!["slot"]!.GetValue<int>() && !_state!["audio"]!["hearing_removed"]!.GetValue<bool>(), $"{look}: a press on the first fix's name plays slot {Heard()}");
        await SmokePress(l => l.Wave, true);
        Must(Heard() == 0, $"{look}: a press on 원본 plays slot {Heard()}");
        await SmokePress(l => l.TakeHeaderRect, true);
        await SmokeUntil(() => Folds("takes_folded") && _timeline.Layout?.TakeCount == 1, $"{look}: the fixes did not fold to the one compared");
        await SmokeSettle();
        await SmokePress(l => l.TakeHeaderRect, true);
        await SmokeUntil(() => !Folds("takes_folded") && _timeline.Layout?.TakeCount == 2, $"{look}: the fixes did not unfold at their header");

        // the lyrics: a press goes to where the line begins (and a fix that is pressed plays)
        Pause();
        await SmokePress(l => l.LyricsLane, false, 5.4);
        await SmokeUntil(() => _core.TrySnapshot(out var now) && Math.Abs(now.Time - 5) < 0.02, $"{look}: a press on a lyric line does not go to its start");

        // the notes: folded and unfolded at their header, another part, a note picked and marked
        await SmokePress(l => l.NotesHeader, true);
        await SmokeUntil(() => !Folds("notes_shown") && _timeline.Layout is { ShowNotes: false, NotesFoldLane.Shown: true }, $"{look}: the notes did not fold");
        await SmokeSettle();
        await SmokePress(l => l.NotesHeader, true);
        await SmokeUntil(() => Folds("notes_shown") && _timeline.Layout is { ShowNotes: true }, $"{look}: the notes did not unfold at their header");
        await SmokeSettle();
        Must((_state?["melody"]?["tracks"] as JsonArray)?.Count > 1, $"{look}: two parts have notes, and none can be chosen");
        await Safe(() => ChangeSong(() => _core.SetNotePart("bass")));
        await SmokeDrawn(look, "Notes");
        Must(_state!["folds"]!["note_part"]!.GetValue<string>() == "bass", $"{look}: the bass's notes are not shown");
        await Safe(() => ChangeSong(() => _core.SetNotePart("vocals")));
        await SmokeSettle();
        await SmokePress(l => l.NotesLane, false, null, () => _timeline.FirstNote);
        Must(_state!["folds"]!["picked_note"]?["pitch"]?.GetValue<int>() == 60, $"{look}: a press on a note does not pick it");
        await SmokePress(l => l.NotesLane, false, null, () => _timeline.FirstNote, twice: true);
        JsonObject? made = Marks().FirstOrDefault(m => m["pitch_part"] is JsonValue);
        Must(made?["pitch"]?.GetValue<int>() == 60 && _selectedMark == made["id"]!.GetValue<string>(), $"{look}: two presses on a note do not mark it");
        await SmokeDrawn(look, "Notes", "Contour");

        await Safe(() => ChangeSong(() =>
        {
            _core.DeleteMark(made!["id"]!.GetValue<string>());
            _selectedMark = _core.SelectMark("m1");
            _core.PressDigit(0);
        }));
        Pause();
        await SmokeSettle();
        Must(_selectedMark == "m1" && Heard() == 0 && Marks().Count() == 1, $"{look}: the song is not as it was");
    }

    /// <summary>Scrolls through the lanes until each of <paramref name="lanes"/> was drawn with something in it.</summary>
    private async Task<JsonObject> SmokeDrawn(string look, params string[] lanes)
    {
        var drawn = new HashSet<string>();
        var clock = Stopwatch.StartNew();
        while (true)
        {
            for (double y = 0; ; y += 120)
            {
                _timeline.ScrollLanes(y);
                await SmokeSettle();
                drawn.UnionWith(_timeline.Drawn);
                if (y >= _timeline.Layout!.MaxScrollY) break;
            }
            if (lanes.All(drawn.Contains)) break;
            Must(clock.ElapsedMilliseconds < 15000, $"{look}: nothing was drawn in {string.Join(", ", lanes.Except(drawn))} (drawn: {string.Join(", ", drawn)})");
        }
        _timeline.ScrollLanes(0);
        TimelineLayout at = _timeline.Layout!;
        return new JsonObject
        {
            ["size"] = $"{at.Width:0}x{at.Height:0}", ["content_bottom"] = Math.Round(at.ContentBottom), ["max_scroll"] = Math.Round(at.MaxScrollY),
            ["drawn"] = new JsonArray(drawn.Order(StringComparer.Ordinal).Select(d => (JsonNode)d).ToArray()),
        };
    }

    /// <summary>Scrolls a lane into view and presses it: at its name, at a time, or where <paramref name="spot"/> is.</summary>
    private async Task SmokePress(Func<TimelineLayout, LaneRect> lane, bool name, double? time = null, Func<Windows.Foundation.Point?>? spot = null, bool twice = false)
    {
        TimelineLayout layout = _timeline.Layout!;
        _timeline.ScrollLanes(layout.ClampedScrollY + lane(layout).Middle - (layout.PinnedHeight + layout.Height) / 2);
        await SmokeSettle();
        layout = _timeline.Layout!;
        LaneRect at = lane(layout);
        double x = name ? 12 : time is { } t ? _timeline.XOf(t) : (layout.Gutter + layout.Width) / 2;
        Windows.Foundation.Point point = spot?.Invoke() ?? new(x, at.Middle);
        Must(at.Contains(point.X, point.Y) && point.Y > layout.PinnedHeight && point.Y < layout.Height, $"a lane at {at.Y:0} to {at.Bottom:0} is not in view ({layout.PinnedHeight:0} to {layout.Height:0})");
        await _timeline.ClickAsync(point);
        if (twice) await _timeline.ClickAsync(point, again: true);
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
