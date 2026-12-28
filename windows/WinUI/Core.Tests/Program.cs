// Program.cs: the WinUI app's core binding (NativeCore, AfterTakeCoreClient, Strings) against the real
// aftertake_core library, with no WinUI and no audio device: the layout check, the strings in all four
// languages, then a made-up Song and Beat with headless output, as their workbenches walk them.
//
//   dotnet run --project windows/WinUI/Core.Tests -c Release
//
// Needs, beside the program (the project file copies them when they are there): aftertake_core.dll from
// `cargo build --release` in windows/, and Strings/ from scripts/export-winui-strings.py. Exit code 0: every
// check passed; 1: a check failed (each failure is printed); 2: the test could not run.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json.Nodes;
using System.Xml.Linq;
using AfterTake.Core;

namespace AfterTake.Core.Tests;

internal static partial class Program
{
    private static int _failures;
    private static int _checks;

    private static int Main(string[] args)
    {
        if (args is [SecondWindow])
        {
            Console.WriteLine("open");
            Console.In.ReadToEnd();
            return 0;
        }
        Console.OutputEncoding = Encoding.UTF8;
        try
        {
            ShellTests();
            UiLogicTests();
            TimelineTests();
            SmokeTests();
            Layout();
            StringsInEveryLanguage();
            HandledRefusals();
            UpdateCheckerChecks();
            UpdateInstallerChecksAsync().GetAwaiter().GetResult();
            GuardedMasterAndWrites();
            ASongThroughTheCore();
            ABeatThroughTheCore();
            LinkOnTheLoopback();
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"could not run: {e}");
            return 2;
        }
        Console.WriteLine($"{_checks - _failures} of {_checks} checks passed");
        return _failures == 0 ? 0 : 1;
    }

    private static void Check(bool ok, string what)
    {
        _checks++;
        if (ok)
        {
            Console.WriteLine($"  ok   {what}");
        }
        else
        {
            _failures++;
            Console.WriteLine($"  FAIL {what}");
        }
    }

    private static bool HasHangul(string text) => text.Any(c => c is >= '가' and <= '힣' or >= 'ㄱ' and <= 'ㆎ');

    private static void HandledRefusals()
    {
        foreach (string code in new[] { "mac_beat_audio", "unsupported_format", "invalid_argument", "invalid_state" })
            Check(new CoreException(code, "refused").IsExpectedRefusal, $"{code} is a user-facing refusal");
        foreach (string code in new[] { "internal", "unknown" })
            Check(!new CoreException(code, "unexpected").IsExpectedRefusal, $"{code} stays diagnostic");
    }

    private static void UpdateCheckerChecks()
    {
        Console.WriteLine("update checker");
        Check(UpdateChecker.TryCompareVersions("0.1.0", 1, "0.1.0", 2, out int c1) && c1 < 0, "build tie-breaker");
        Check(UpdateChecker.TryCompareVersions("0.10.0", 1, "0.2.0", 9, out int c2) && c2 > 0, "numeric semver comparison");
        Check(!UpdateChecker.TryCompareVersions("0.1.0-beta", 1, "0.1.0", 1, out _), "prerelease rejected");
        Check(UpdateChecker.IsAllowedUpdateUrl("https://github.com/ictechgy/aftertake/releases"), "github HTTPS allowed");
        Check(UpdateChecker.IsAllowedUpdateUrl("https://justd2veloper.com/aftertake/"), "justd2veloper HTTPS allowed");
        Check(!UpdateChecker.IsAllowedUpdateUrl("http://github.com/ictechgy/aftertake/releases"), "HTTP rejected");
        Check(!UpdateChecker.IsAllowedUpdateUrl("https://evil.example/AfterTake.exe"), "unknown host rejected");
        Check(!UpdateChecker.IsAllowedUpdateUrl("https://user:pass@github.com/ictechgy/aftertake"), "credentials in URL rejected");
        Check(!UpdateChecker.IsAllowedUpdateUrl("file:///C:/AfterTake.exe"), "file URL rejected");

        string sha = new string('a', 64);
        string manifest = "{\"schema_version\":1,\"version\":\"0.2.0\",\"build\":3,\"published_at\":\"2026-12-21T00:00:00Z\",\"min_windows_build\":19041," +
            "\"installer_url\":\"https://github.com/ictechgy/aftertake/releases/download/v0.2.0/AfterTake-0.2.0-win-x64-setup.exe\"," +
            "\"installer_sha256\":\"" + sha + "\",\"installer_size\":1024,\"release_notes_url\":\"https://github.com/ictechgy/aftertake/releases/tag/v0.2.0\"}";
        UpdateCheckResult avail = UpdateChecker.ParseManifest(manifest, "0.1.0", 1, 22631);
        Check(avail.Status == UpdateCheckStatus.Available && avail.Update?.Version == "0.2.0" && avail.Update.Build == 3, "newer manifest parsed");
        Check(UpdateChecker.ParseManifest(manifest, "0.2.0", 3, 22631).Status == UpdateCheckStatus.UpToDate, "same version/build is up to date");
        Check(UpdateChecker.ParseManifest(manifest.Replace("19041", "26100"), "0.1.0", 1, 19045).Status == UpdateCheckStatus.UpToDate, "min_windows_build gates older OS");
        Check(UpdateChecker.ParseManifest(manifest.Replace("https://github.com", "https://evil.example"), "0.1.0", 1, 22631).Status == UpdateCheckStatus.Failed, "manifest rejects untrusted host");

        DirectoryInfo dir = Directory.CreateTempSubdirectory("aftertake-update-");
        try
        {
            string prefs = Path.Combine(dir.FullName, "update.json");
            var now = new DateTimeOffset(2026, 12, 21, 12, 0, 0, TimeSpan.Zero);
            var checker = new UpdateChecker(prefs, currentVersion: "0.1.0", currentBuild: 1, currentOsBuild: 22631, clock: () => now);
            Check(checker.ShouldRunScheduledCheck(false, _ => null), "scheduled check allowed initially");
            Check(!checker.ShouldRunScheduledCheck(true, _ => null), "self-check skips scheduled check");
            Check(!checker.ShouldRunScheduledCheck(false, k => k == "AFTERTAKE_DISABLE_UPDATES" ? "1" : null), "env disables scheduled check");
            checker.DismissBadge(avail.Update!);
            Check(!checker.IsBadgeVisible(avail.Update), "dismissed exact update hidden");
            var newer = avail.Update! with { Build = 4 };
            Check(checker.IsBadgeVisible(newer), "newer build re-surfaces badge");
            checker.AutoCheck = false;
            var reloaded = new UpdateChecker(prefs, currentVersion: "0.1.0", currentBuild: 1, currentOsBuild: 22631, clock: () => now);
            Check(!reloaded.AutoCheck && !reloaded.ShouldRunScheduledCheck(false, _ => null), "auto_check=false persists");

            using var listener = new System.Net.HttpListener();
            int port = GetFreeLoopbackPort();
            listener.Prefixes.Add($"http://127.0.0.1:{port}/");
            listener.Start();
            string mode = "ok";
            var server = System.Threading.Tasks.Task.Run(async () =>
            {
                for (int i = 0; i < 3; i++)
                {
                    var ctx = await listener.GetContextAsync();
                    byte[] payload = mode switch
                    {
                        "ok" => Encoding.UTF8.GetBytes(manifest),
                        "large" => new byte[UpdateChecker.MaxManifestBytes + 10],
                        _ => Array.Empty<byte>(),
                    };
                    ctx.Response.StatusCode = mode == "404" ? 404 : 200;
                    ctx.Response.ContentType = "application/json";
                    ctx.Response.ContentLength64 = payload.Length;
                    if (payload.Length > 0) await ctx.Response.OutputStream.WriteAsync(payload);
                    ctx.Response.Close();
                }
            });
            var httpChecker = new UpdateChecker(Path.Combine(dir.FullName, "http.json"),
                feedUrl: $"http://127.0.0.1:{port}/windows-update.json",
                currentVersion: "0.1.0", currentBuild: 1, currentOsBuild: 22631,
                clock: () => now, allowLoopbackHttp: true);
            Check(httpChecker.CheckAsync(manual: true).GetAwaiter().GetResult().Status == UpdateCheckStatus.Available, "loopback HTTP returns Available");
            Check(!httpChecker.ShouldRunScheduledCheck(false, _ => null), "24 h cooldown active after check");
            mode = "404";
            Check(httpChecker.CheckAsync(manual: true).GetAwaiter().GetResult().Status == UpdateCheckStatus.NotPublished, "404 returns NotPublished");
            mode = "large";
            Check(httpChecker.CheckAsync(manual: true).GetAwaiter().GetResult().Status == UpdateCheckStatus.Failed, "oversize manifest rejected");
            server.GetAwaiter().GetResult();
        }
        finally { dir.Delete(recursive: true); }
    }

    private static int GetFreeLoopbackPort()
    {
        var l = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
        l.Start();
        int port = ((System.Net.IPEndPoint)l.LocalEndpoint).Port;
        l.Stop();
        return port;
    }

    // MARK: the layout

    private static void Layout()
    {
        Console.WriteLine("layout");
        NativeCore.CheckLayout(); // throws on a mismatch
        Check(NativeCore.aftertake_core_abi_version() == NativeCore.AbiVersion, "ABI version " + NativeCore.AbiVersion);
        Check(NativeCore.aftertake_core_transport_snapshot_size() == NativeCore.TransportSnapshotSize, "the snapshot is 96 bytes on both sides");
    }

    // MARK: the strings

    private static string StringsDir()
    {
        string beside = Path.Combine(AppContext.BaseDirectory, "Strings");
        if (File.Exists(Path.Combine(beside, "strings.manifest.json")))
        {
            return beside;
        }
        // run from a checkout without the copy: windows/WinUI/Strings, found upwards
        for (DirectoryInfo? d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            string there = Path.Combine(d.FullName, "windows", "WinUI", "Strings");
            if (File.Exists(Path.Combine(there, "strings.manifest.json")))
            {
                return there;
            }
        }
        throw new FileNotFoundException("strings.manifest.json: run scripts/export-winui-strings.py first");
    }

    /// <summary>A Resources.resw as WinUI's ResourceLoader reads it: resource name to text.</summary>
    private static Dictionary<string, string> ReadResw(string path)
    {
        var table = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (XElement data in XDocument.Load(path).Root!.Elements("data"))
        {
            string? name = data.Attribute("name")?.Value;
            string? value = data.Element("value")?.Value;
            if (name is not null && value is not null)
            {
                table[name] = value;
            }
        }
        return table;
    }

    private static void StringsInEveryLanguage()
    {
        Console.WriteLine("strings");
        string dir = StringsDir();
        Strings.LoadManifest(Path.Combine(dir, "strings.manifest.json"));
        const string Reading = "%lld번 수정본을 읽는 중이에요";
        const string Offset = "가사 오프셋 %+.2f초";
        const string Saved = "marks.json을 저장하지 못했어요";
        const string WindowsAac = "Apple Music처럼 AAC 256kbps로 압축했어요. Windows에는 Apple 인코더가 없어 FFmpeg 인코더로 비슷하게 만들었어요. Apple Music에서 들리는 소리와 조금 다를 수 있어요";
        Check(Strings.Name(Reading).StartsWith("S_", StringComparison.Ordinal) && Strings.Name(Reading).Length == 14, "a resource name is S_ and 12 hex digits");
        foreach (string locale in new[] { "ko-KR", "en-US", "ja-JP", "zh-Hans" })
        {
            Dictionary<string, string> table = ReadResw(Path.Combine(dir, locale, "Resources.resw"));
            Strings.Use(name => table.TryGetValue(name, out string? text) ? text : null, CultureInfo.GetCultureInfo(locale));
            Check(table.Count > 1000, $"{locale}: {table.Count} texts");
            string reading = Strings.T(Reading, 3L);
            string offset = Strings.T(Offset, 0.25);
            Check(reading.Contains('3') && !reading.Contains("{0", StringComparison.Ordinal), $"{locale}: {reading}");
            Check(offset.Contains("+0", StringComparison.Ordinal) && offset.Contains("25", StringComparison.Ordinal), $"{locale}: {offset}");
            Check(Strings.Has(Saved) && Strings.Has(WindowsAac), $"{locale}: the catalogue's and the Windows-only text are there");
            CheckModelNotices(locale);
            CheckLaunchMessages(locale);
            // a text object as the core gives it (GetAppState), argument within argument
            JsonNode said = JsonNode.Parse("{\"key\":\"%lld번 수정본을 읽는 중이에요\",\"args\":[3],\"ko\":\"3번 수정본을 읽는 중이에요\"}")!;
            Check(Strings.Render(said) == reading, $"{locale}: Render gives what T gives");
            Check(Strings.Render(JsonNode.Parse("{\"text\":\"칙 소리\",\"ko\":\"칙 소리\"}")) == "칙 소리", $"{locale}: a memo stays as it is");
            JsonNode joined = JsonNode.Parse("{\"parts\":[{\"text\":\"A \"},{\"key\":\"%lld번 수정본을 읽는 중이에요\",\"args\":[3]}],\"ko\":\"\"}")!;
            Check(Strings.Render(joined) == "A " + reading, $"{locale}: parts one after another");
            if (locale == "ko-KR")
            {
                Check(reading == "3번 수정본을 읽는 중이에요", "ko-KR: the Korean as the Mac says it");
                Check(offset == "가사 오프셋 +0.25초", "ko-KR: %+.2f keeps its sign");
            }
            else
            {
                Check(!HasHangul(reading) && !HasHangul(Strings.T(WindowsAac)), $"{locale}: no Korean left in the translation");
            }
        }
        Strings.Use(_ => null, CultureInfo.InvariantCulture);
        Check(Strings.T(Reading, 3L) == Reading, "a key without a resource shows as itself");
        Check(Strings.Render(JsonNode.Parse("{\"key\":\"mark.kind.other\",\"args\":[],\"default\":\"그 외\"}")) == "그 외", "a symbolic key falls back to its default");
    }

    private static void CheckModelNotices(string locale)
    {
        DirectoryInfo bundle = Directory.CreateTempSubdirectory("aftertake-notices-");
        try
        {
            string plain = Strings.ModelNotice(bundle.FullName);
            Check(plain.Contains("YIN") && !plain.Contains("swift-f0") && HasHangul(plain) == (locale == "ko-KR"),
                  $"{locale}: no weights in the YIN build");
            string model = Path.Combine(bundle.FullName, "engine", "python", "Lib", "site-packages", "swift_f0", "model.onnx");
            Directory.CreateDirectory(Path.GetDirectoryName(model)!);
            File.WriteAllBytes(model, [1]);
            string bundled = Strings.ModelNotice(bundle.FullName);
            Check(bundled.Contains("swift-f0") && bundled.Contains("135 KB") && bundled.Contains("MIT")
                  && HasHangul(bundled) == (locale == "ko-KR"), $"{locale}: bundled pitch model notice");
        }
        finally { bundle.Delete(recursive: true); }
    }

    // MARK: a song through the core

    /// <summary>Two seconds of a 440 Hz tone at 0.5, 16-bit stereo 48 kHz, as a WAV file.</summary>
    private static void WriteTone(string path)
    {
        const int rate = 48000, channels = 2, frames = 96000;
        using var w = new BinaryWriter(File.Create(path));
        int dataBytes = frames * channels * 2;
        w.Write(Encoding.ASCII.GetBytes("RIFF"));
        w.Write(36 + dataBytes);
        w.Write(Encoding.ASCII.GetBytes("WAVEfmt "));
        w.Write(16);
        w.Write((short)1);
        w.Write((short)channels);
        w.Write(rate);
        w.Write(rate * channels * 2);
        w.Write((short)(channels * 2));
        w.Write((short)16);
        w.Write(Encoding.ASCII.GetBytes("data"));
        w.Write(dataBytes);
        for (int i = 0; i < frames; i++)
        {
            short v = (short)(0.5 * Math.Sin(2 * Math.PI * 440 * i / rate) * short.MaxValue);
            w.Write(v);
            w.Write(v);
        }
    }

    private static string MakeProject()
    {
        string root = Path.Combine(Path.GetTempPath(), $"aftertake-core-tests-{Environment.ProcessId}-{DateTime.UtcNow.Ticks}", "가상의-노래");
        Directory.CreateDirectory(root);
        WriteTone(Path.Combine(root, "audio.wav"));
        File.WriteAllText(Path.Combine(root, "project.json"),
            "{\"schema_version\":1,\"title\":\"가상의 노래\",\"slug\":\"가상의-노래\",\"audio\":\"audio.wav\",\"sample_rate\":48000,\"channels\":2,\"duration\":2.0}",
            new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(root, "marks.json"), "{\"schema_version\":1,\"marks\":[]}", new UTF8Encoding(false));
        return root;
    }

    private static void GuardedMasterAndWrites()
    {
        string root = MakeProject();
        try
        {
            // Deliberately fail the synthetic child immediately. Its job remains reserved
            // until PollEvents handles the completion, even if the process never ran.
            using var core = new AfterTakeCoreClient(new { output = "headless", poll_ms = 0,
                engine_program = Path.Combine(root, "missing-test-engine.exe") });
            static bool Refuses(Func<JsonObject> command, string expected)
            {
                try { command(); return false; }
                catch (CoreException e) { return e.Code == expected; }
            }
            Check(Refuses(core.StartMaster, "no_project"), "StartMaster needs a song");
            core.Command(new { type = "OpenProject", dir = root });
            foreach (string name in new[] { "project.json", "candidates.json", "stems.json", "../app.json" })
                Check(Refuses(() => core.Command(new { type = "WriteJson", name, value = new { } }), "invalid_argument"),
                      "WriteJson protects " + name);
            var approvedSettings = core.GetAppState()["master_settings"]!.AsObject().DeepClone().AsObject();
            var staleSettings = approvedSettings.DeepClone().AsObject();
            staleSettings["target"] = -11.0;
            Check(Refuses(() => core.StartMaster(false, null, staleSettings), "invalid_argument"),
                  "StartMaster rejects mismatched expected_settings");
            var editedDraft = approvedSettings.DeepClone().AsObject();
            editedDraft["denoise"] = true;
            File.WriteAllText(Path.Combine(root, "app.json"),
                "{\"schema_version\":1,\"lyrics_offset\":2.4,\"master\":{\"denoise\":false,\"soften\":false,\"polish\":false,\"loudness\":true,\"target\":-11.0,\"ceiling\":-1.0,\"loudness_mode\":\"gain\",\"lra\":11.0},\"custom_ext\":{\"keep\":true}}",
                new UTF8Encoding(false));
            Check(Refuses(() => { core.SetMasterSettings(editedDraft, approvedSettings); return new JsonObject(); }, "invalid_argument"),
                  "SetMasterSettings rejects stale initial snapshot without overwriting disk");
            JsonNode? preserved = JsonNode.Parse(File.ReadAllText(Path.Combine(root, "app.json")));
            Check(preserved?["master"]?["target"]?.GetValue<double>() == -11.0
                  && preserved?["lyrics_offset"]?.GetValue<double>() == 2.4
                  && preserved?["custom_ext"]?["keep"]?.GetValue<bool>() == true,
                  "SetMasterSettings preserves external target, lyrics_offset, and extension fields on conflict");
            Check(core.GetAppState()["master_settings"]?["target"]?.GetValue<double>() == -11.0,
                  "SetMasterSettings conflict reloads disk target into memory");
            var reloadedBaseline = core.GetAppState()["master_settings"]!.AsObject().DeepClone().AsObject();
            var editedOnReloaded = reloadedBaseline.DeepClone().AsObject();
            editedOnReloaded["denoise"] = true;
            core.SetMasterSettings(editedOnReloaded, reloadedBaseline);
            JsonNode? merged = JsonNode.Parse(File.ReadAllText(Path.Combine(root, "app.json")));
            Check(merged?["master"]?["target"]?.GetValue<double>() == -11.0
                  && merged?["master"]?["denoise"]?.GetValue<bool>() == true
                  && merged?["lyrics_offset"]?.GetValue<double>() == 2.4
                  && merged?["custom_ext"]?["keep"]?.GetValue<bool>() == true,
                  "SetMasterSettings preserves unrelated disk fields on valid update");
            var startedJobs = new List<long>();
            void OnJobStarted(long j) => startedJobs.Add(j);
            core.JobStarted += OnJobStarted;
            long job;
            try
            {
                job = core.StartMaster(false, null, editedOnReloaded)["job"]!.GetValue<long>();
            }
            finally
            {
                core.JobStarted -= OnJobStarted;
            }
            Check(job > 0 && startedJobs.Contains(job) && core.HasLiveJobs(),
                  "StartMaster fires JobStarted and reports HasLiveJobs=true while active");
            Check(Refuses(core.StartMaster, "invalid_argument"), "StartMaster reserves one job per song");
            JsonObject? completion = null;
            bool received = System.Threading.SpinWait.SpinUntil(() =>
            {
                completion = core.PollEvents().FirstOrDefault(e => e["type"]?.GetValue<string>() == "engine_done"
                    && e["job"]?.GetValue<long>() == job);
                return completion is not null;
            }, TimeSpan.FromSeconds(10));
            Check(received && completion?["app"]?.GetValue<string>() == "master" && completion["ok"]?.GetValue<bool>() == false,
                  "a fast failing master is correlated and released");
            Check(!core.HasLiveJobs(), "HasLiveJobs returns false after master completion is drained");
            // Bound stale approval passes allowed_stale_marks cleanly and rejects unapproved stale items.
            Directory.CreateDirectory(Path.Combine(root, "candidates"));
            File.Copy(Path.Combine(root, "audio.wav"), Path.Combine(root, "candidates", "cards-s1.wav"), overwrite: true);
            File.Copy(Path.Combine(root, "audio.wav"), Path.Combine(root, "candidates", "cards-s2.wav"), overwrite: true);
            File.WriteAllText(Path.Combine(root, "marks.json"),
                "{\"schema_version\":1,\"marks\":[{\"id\":\"s1\",\"start\":0.2,\"end\":0.3,\"kind\":\"noise\",\"note\":\"A\",\"amount\":\"normal\",\"keep\":[\"melody\",\"timing\"],\"status\":\"resolved\",\"chosen_candidate_id\":\"cards-s1\",\"created\":\"2026-12-14T10:00:00Z\",\"updated\":\"2026-12-14T10:00:00Z\"},{\"id\":\"s2\",\"start\":0.7,\"end\":0.8,\"kind\":\"noise\",\"note\":\"B\",\"amount\":\"normal\",\"keep\":[\"melody\",\"timing\"],\"status\":\"resolved\",\"chosen_candidate_id\":\"cards-s2\",\"created\":\"2026-12-14T10:00:00Z\",\"updated\":\"2026-12-14T10:00:00Z\"}]}",
                new UTF8Encoding(false));
            File.WriteAllText(Path.Combine(root, "candidates.json"),
                "{\"schema_version\":1,\"candidates\":[{\"id\":\"cards-s1\",\"mark_id\":\"s1\",\"file\":\"candidates/cards-s1.wav\",\"label\":\"fx1\",\"created\":\"2026-12-14T10:00:00Z\",\"rendered_mark\":{\"start\":0.1,\"end\":0.2}},{\"id\":\"cards-s2\",\"mark_id\":\"s2\",\"file\":\"candidates/cards-s2.wav\",\"label\":\"fx2\",\"created\":\"2026-12-14T10:00:00Z\",\"rendered_mark\":{\"start\":0.5,\"end\":0.6}}]}",
                new UTF8Encoding(false));
            core.Command(new { type = "OpenProject", dir = root });
            Check(Refuses(() => core.StartMaster(true, null, editedOnReloaded,
                [new JsonObject { ["mark_id"] = "s1", ["candidate_id"] = "cards-s1", ["candidate_file"] = "candidates/cards-s1.wav" }]), "stale_fixes"),
                "StartMaster rejects unapproved stale marker s2");
            Check(Refuses(() => core.StartMaster(true, null, editedOnReloaded,
                [
                    new JsonObject { ["mark_id"] = "s1", ["candidate_id"] = "cards-s1", ["candidate_file"] = "candidates/cards-s1-old.wav" },
                    new JsonObject { ["mark_id"] = "s2", ["candidate_id"] = "cards-s2", ["candidate_file"] = "candidates/cards-s2.wav" },
                ]), "stale_fixes"),
                "StartMaster rejects replaced candidate_file under same candidate_id");
            File.WriteAllText(Path.Combine(root, "marks.json"), "{");
            Check(Refuses(core.StartMaster, "invalid_argument") && File.ReadAllText(Path.Combine(root, "marks.json")) == "{",
                  "StartMaster preserves unreadable marks");
            // ResetStemRunners refuses healthy/newer/mismatched files and backs up corrupt JSON cleanly.
            string runnersPath = Path.Combine(Path.GetDirectoryName(root)!, "stem_runners.json");
            using var runnerCore = new AfterTakeCoreClient(new { output = "headless", poll_ms = 0, lang = "ko", stem_runners_path = runnersPath });
            File.WriteAllText(runnersPath, "{\"schema_version\":1,\"runners\":[]}");
            Check(Refuses(() => runnerCore.ResetStemRunners(), "invalid_argument") && File.Exists(runnersPath),
                "ResetStemRunners refuses healthy registry");
            File.WriteAllText(runnersPath, "{\"schema_version\":99,\"runners\":[]}");
            Check(Refuses(() => runnerCore.ResetStemRunners(), "unsupported_schema_version") && File.Exists(runnersPath),
                "ResetStemRunners refuses newer schema version");
            foreach (string futureJson in new[] { "{\"schema_version\":2,\"future\":true,\"runners\":[]}", "{\"schema_version\":2,\"runners\":{\"id\":\"x\"}}" })
            {
                File.WriteAllText(runnersPath, futureJson);
                Check(Refuses(() => runnerCore.ListStemRunners(), "unsupported_schema_version")
                    && Refuses(() => runnerCore.ResetStemRunners(), "unsupported_schema_version")
                    && File.ReadAllText(runnersPath) == futureJson,
                    "List/ResetStemRunners refuse future schema with unknown fields or object runners");
            }
            File.WriteAllText(runnersPath, "{bad");
            string? badSha = StemRunnerRecovery.TryHashFile(runnersPath);
            Check(badSha is { Length: 64 } && Refuses(() => runnerCore.ResetStemRunners("0000"), "invalid_argument") && File.Exists(runnersPath),
                "ResetStemRunners refuses hash mismatch");
            string backupFile = runnerCore.ResetStemRunners(badSha)["backup"]!.GetValue<string>();
            Check(!File.Exists(runnersPath) && File.ReadAllText(backupFile) == "{bad",
                "ResetStemRunners backs up confirmed corrupt file");
        }
        finally { Directory.Delete(Path.GetDirectoryName(root)!, recursive: true); }
    }

    private static void ASongThroughTheCore()
    {
        Console.WriteLine("a song through the core");
        static bool Refused(Action command)
        {
            try { command(); return false; }
            catch (CoreException) { return true; }
        }
        string root = MakeProject();
        try
        {
            string runnersPath = Path.Combine(Path.GetDirectoryName(root)!, "stem_runners.json");
            var core = new AfterTakeCoreClient(new { output = "headless", poll_ms = 1, lang = "ko", stem_runners_path = runnersPath });
            using (core)
            {
                try
                {
                    core.Command(new { type = "Play" });
                    Check(false, "Play before a project is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "no_project", "Play before a project is refused: " + e.Code);
                }

                JsonObject opened = core.Command(new { type = "OpenProject", dir = root });
                Check(opened["project"]?["title"]?.GetValue<string>() == "가상의 노래", "OpenProject reads project.json (a path that is not ASCII)");
                JsonObject slot = core.Command(new { type = "LoadAudioSlot", slot = 0, path = "audio.wav" });
                Check(slot["frames"]?.GetValue<long>() == 96000, "LoadAudioSlot(0): 96000 frames");

                // the waveform
                JsonObject peaks = core.Command(new { type = "ComputePeaks", slot = 0 });
                int blocks = peaks["blocks"]!.GetValue<int>();
                var min = new float[blocks];
                var max = new float[blocks];
                int copied = core.CopyPeaks(0, 0, min, max);
                Check(blocks > 0 && copied == blocks, $"CopyPeaks: {copied} of {blocks} blocks");
                Check(max.Max() is > 0.45f and < 0.55f && min.Min() is < -0.45f and > -0.55f, $"the peaks are the tone's: {min.Min():F3} to {max.Max():F3}");
                Waveform whole = core.ReadWaveform(0);
                Check(whole.Seconds == 2 && whole.Between(0, 2) == (min.Min(), max.Max()) && whole.Between(2.5, 3) == (0, 0), $"ReadWaveform: the same peaks, by the second ({whole.Seconds} s)");
                Check(Refused(() => core.ReadWaveform(3)), "ReadWaveform of an empty slot is refused");

                // the files the timeline's lanes are read from
                Check(core.ReadJson("lyrics.json") is null && TimelineLyrics.Parse(core.ReadJson("lyrics.json")) == TimelineLyrics.None, "ReadJson: a song with no lyrics.json");
                File.WriteAllText(Path.Combine(root, "tempo.json"), "{\"schema_version\":1,\"bpm\":120.0,\"bars\":[{\"bar\":1,\"start\":0.0,\"end\":2.0}]}");
                Check(TimelineTempo.Parse(core.ReadJson("tempo.json")).Bars.Length == 1, "ReadJson: tempo.json's bars");
                Check(Refused(() => core.ReadJson("../project.json")), "ReadJson stays in the project");
                File.Delete(Path.Combine(root, "tempo.json"));

                // the spectrogram, as BGRA for a Win2D bitmap
                JsonObject sp = core.Command(new { type = "ComputeSpectrogram", slot = 0 });
                int tiles = sp["tiles"]!.GetValue<int>();
                Check(tiles > 0, $"ComputeSpectrogram: {tiles} tiles, {sp["rows"]} rows");
                using (SpectrogramTilePixels tile = core.CopySpectrogramTile(0, 0, dark: false))
                {
                    ReadOnlySpan<byte> px = tile.Pixels;
                    bool opaque = true;
                    var colours = new HashSet<int>();
                    for (int i = 0; i + 3 < px.Length; i += 4)
                    {
                        opaque &= px[i + 3] == 255;
                        colours.Add(px[i] | px[i + 1] << 8 | px[i + 2] << 16);
                    }
                    Check(tile.Width > 0 && tile.Height > 0 && px.Length == tile.Width * tile.Height * 4, $"a tile of {tile.Width}x{tile.Height} BGRA pixels");
                    Check(opaque, "every pixel is opaque");
                    Check(colours.Count > 1, $"the tone shows: {colours.Count} colours");
                }
                using (SpectrogramTilePixels rgba = core.CopySpectrogramTileRgba(0, 0, dark: false))
                using (SpectrogramTilePixels bgra = core.CopySpectrogramTile(0, 0, dark: false))
                {
                    bool swapped = rgba.ByteCount == bgra.ByteCount;
                    for (int i = 0; swapped && i + 3 < rgba.ByteCount; i += 4)
                    {
                        swapped = rgba.Pixels[i] == bgra.Pixels[i + 2] && rgba.Pixels[i + 2] == bgra.Pixels[i];
                    }
                    Check(swapped, "BGRA is RGBA with red and blue swapped");
                }

                var tiled = SpectrogramLayout.From(core.Command(new { type = "ComputeSpectrogram", slot = 0, fft_size = 16, hop = 4, rows = 8 }));
                Check(tiled.VisibleTiles(2, 0, 1) == (0, 2), "full timeline spans both spectrogram tiles");
                Check(tiled.VisibleTiles(2, 0.75, 4) == (1, 2), "panned timeline loads only the last tile");
                using (var last = core.CopySpectrogramTile(0, 1, dark: true))
                    Check(last.Width == tiled.Columns - tiled.TileColumns && last.Height == 8 &&
                        Math.Abs(tiled.Edge(2) - tiled.Edge(1) - last.Width * tiled.SecondsPerColumn) < 1e-9,
                        "short final tile has its precise time span");
                Check(tiled.Edge(0) > 0 && tiled.Edge(2) < 2, "FFT margins are preserved");

                // the transport, pulled a buffer at a time as a device would
                core.Command(new { type = "Play" });
                core.Command(new { type = "Pump", frames = 4800 });
                Check(core.TrySnapshot(out TransportSnapshot now), "TrySnapshot");
                Check(now.IsPlaying && now.IsProjectOpen && now.SampleRate == 48000, $"playing at {now.SampleRate} Hz");
                Check(now.Time > 0.05 && now.Time < 0.2, $"the cursor moved: {now.Time:F3} s");
                Check(now.HasSlot(0) && now.Duration == 2.0, "slot 0 holds the 2 s song");
                core.Command(new { type = "Pause" });

                // the song screen
                JsonObject state = core.GetAppState();
                Check(state["open"]?.GetValue<bool>() == true, "GetAppState: the song is open");
                Check(Strings.Render(state["status"]) is { Length: > 0 }, "the status is a text: " + Strings.Render(state["status"]));
                string? id = core.MarkRange(0.5, 0.9);
                Check(id is not null, "MarkRange makes a marker: " + id);
                state = core.GetAppState();
                JsonArray marks = state["marks"]!.AsArray();
                Check(marks.Count == 1 && marks[0]!["id"]!.GetValue<string>() == id, "GetAppState shows it");
                Check(marks[0]!["has_chain"]?.GetValue<bool>() == false, "Fresh noise mark reports has_chain=false");
                Check(marks[0]!["revision"]?.GetValue<string>() is { Length: > 0 }, "Mark exposes canonical revision hash");
                Check(marks[0]!["start"]!.GetValue<double>() == 0.5 && marks[0]!["end"]!.GetValue<double>() == 0.9, "from 0.5 to 0.9 s");
                Check(state["selected_mark"]?.GetValue<string>() == id, "and opens it");
                bool foldable = state["folds"]!["can_fold_takes"]!.GetValue<bool>();
                core.ToggleTakesFold();
                state = core.GetAppState();
                Check(!foldable && state["folds"]!["takes_folded"]!.GetValue<bool>() == false, "no fixes: nothing to fold");
                core.SetKind(id!, "beat");
                Check(core.GetAppState()["marks"]![0]!["kind"]!.GetValue<string>() == "beat", "SetKind");
                Check(core.Undo(), "Undo");
                state = core.GetAppState();
                Check(state["marks"]![0]!["kind"]!.GetValue<string>() == "noise", "Undo puts the kind back");
                Check(state["undo"]!["can_redo"]!.GetValue<bool>(), "and Redo can bring it again");
                string m2 = core.MarkRange(1.0, 1.2)!;
                string m3 = core.MarkRange(1.4, 1.6)!;
                string staleRev = core.GetAppState()["marks"]!.AsArray().First(x => x!["id"]!.GetValue<string>() == m3)!["revision"]!.GetValue<string>();
                core.SetKeep(m3, ["timing"]);
                Check(Refused(() => core.DeleteMarks([m3], new Dictionary<string, string> { [m3] = staleRev })),
                      "DeleteMarks rejects stale keep revision");
                string freshRev = core.GetAppState()["marks"]!.AsArray().First(x => x!["id"]!.GetValue<string>() == m3)!["revision"]!.GetValue<string>();
                JsonObject batchDel = core.DeleteMarks([id!, m2, m3], new Dictionary<string, string>
                {
                    [id!] = core.GetAppState()["marks"]!.AsArray().First(x => x!["id"]!.GetValue<string>() == id)!["revision"]!.GetValue<string>(),
                    [m2] = core.GetAppState()["marks"]!.AsArray().First(x => x!["id"]!.GetValue<string>() == m2)!["revision"]!.GetValue<string>(),
                    [m3] = freshRev,
                });
                Check(batchDel["deleted"]?["count"]?.GetValue<int>() == 3 && core.GetAppState()["marks"]!.AsArray().Count == 0, "DeleteMarks removes all 3 marks atomically");
                Check(core.DeleteMarks(["nonexistent"])["deleted"] is null, "No-op DeleteMarks returns null instead of reusing prior delete");
                Check(core.Undo() && core.GetAppState()["marks"]!.AsArray().Count == 3, "Undo restores batch DeleteMarks in one step");
                Check(core.Redo() && core.GetAppState()["marks"]!.AsArray().Count == 0, "Redo re-deletes batch DeleteMarks in one step");
                Check(core.Undo() && core.GetAppState()["marks"]!.AsArray().Count == 3, "Undo restores batch again");
                core.DeleteMarks([m2, m3]);
                Check(core.GetAppState()["marks"]!.AsArray().Count == 1, "Cleanup extra test marks");
                JsonObject sheet = core.ReleaseChecklist();
                JsonArray rows = sheet["rows"]!.AsArray();
                Check(rows.Count == 6, $"ReleaseChecklist: {rows.Count} rows");
                Check(rows.All(r => r!["title"]!["key"] is not null && r!["state"] is not null), "each row has a catalogue key and a state");
                try
                {
                    core.PressDigit(12);
                    Check(false, "PressDigit(12) is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "PressDigit(12) is refused: " + e.Code);
                }

                // stems: nothing split here, so nothing to bring back; all local split modes require the license/dataset notice
                // (no split is started: that would run the engine)
                JsonObject stems = core.GetAppState()["stems"]!.AsObject();
                Check(stems["is_local_split"]!.GetValue<bool>() == false && stems["can_restore_backup"]!.GetValue<bool>() == false
                      && stems["running"] is null && stems["backup"] is null, "GetAppState: stems, none local, none kept");
                foreach ((string mode, string quality, bool accept, string? model, string why) in new (string, string, bool, string?, string)[]
                {
                    ("vocals", "fast", false, null, "vocals without the dataset notice"),
                    ("4stems", "fast", false, null, "4stems without the research notice"),
                    ("7stems", "fast", true, null, "a mode the engine has not"),
                    ("vocals", "best", true, null, "a quality the engine has not"),
                    ("vocals", "fast", true, "subroformer", "model override outside 4stems"),
                    ("4stems", "fast", true, "bogus", "an unknown 4stems model"),
                })
                {
                    try
                    {
                        core.SeparateLocalStems(mode, quality, accept, model);
                        Check(false, $"SeparateLocalStems: {why} is refused");
                    }
                    catch (CoreException e)
                    {
                        Check(e.Code == "invalid_argument", $"SeparateLocalStems: {why} is refused: {e.Code}");
                    }
                }
                Check(core.GetAppState()["stems"]!["running"] is null, "a refused split starts nothing");
                try
                {
                    core.RestoreStemsBackup();
                    Check(false, "RestoreStemsBackup without a kept set is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "RestoreStemsBackup without a kept set is refused: " + e.Code);
                }
                try
                {
                    core.ImportStems(Array.Empty<string>(), tool: "Logic Pro", sampleLocked: true);
                    Check(false, "ImportStems with empty paths is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "ImportStems with empty paths is refused: " + e.Code);
                }
                Check(core.GetAppState()["stems"]!["running"] is null, "a refused external import starts nothing");

                // custom stem runners: list, save (validation + upsert), run refusal checks, delete
                Check((core.ListStemRunners()["runners"] as JsonArray)?.Count == 0, "custom stem runners start empty");
                try
                {
                    core.SaveStemRunner(new JsonObject { ["name"] = "Bad", ["executable"] = "tool", ["args"] = new JsonArray("{input}") });
                    Check(false, "SaveStemRunner without {output_dir} is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "SaveStemRunner without {output_dir} is refused: " + e.Code);
                }
                JsonObject savedRunner = core.SaveStemRunner(new JsonObject
                {
                    ["name"] = "My CLI Separator",
                    ["executable"] = "audio-separator",
                    ["args"] = new JsonArray("--output_dir", "{output_dir}", "{input}"),
                    ["sample_locked"] = "auto",
                })["runner"]!.AsObject();
                string? savedRunnerId = savedRunner["id"]?.GetValue<string>();
                Check(savedRunnerId == "my-cli-separator", "SaveStemRunner returns slugified runner id");
                Check((core.ListStemRunners()["runners"] as JsonArray)?.Count == 1, "ListStemRunners returns saved runner");
                try
                {
                    core.RunCustomStemRunner("../bad");
                    Check(false, "RunCustomStemRunner with invalid id is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "RunCustomStemRunner with invalid id is refused: " + e.Code);
                }
                try
                {
                    core.RunCustomStemRunner("my-cli-separator", "bogus");
                    Check(false, "RunCustomStemRunner with invalid sample_locked is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "RunCustomStemRunner with invalid sample_locked is refused: " + e.Code);
                }
                Check(core.DeleteStemRunner("my-cli-separator"), "DeleteStemRunner removes saved runner");
                Check(!core.DeleteStemRunner("my-cli-separator"), "DeleteStemRunner returns false when absent");

                // similar-place suggestions, donor search, card reference, harmonics, ListenAt
                string simId = core.MarkRange(0.2, 0.35)!;
                File.WriteAllText(Path.Combine(root, "suggestions.json"),
                    "{\"schema_version\":1,\"searches\":[{\"mark_id\":\"" + simId + "\",\"suggestions\":[{\"id\":\"" + simId + "@1100\",\"start\":1.1,\"end\":1.2,\"score\":0.9},{\"id\":\"" + simId + "@1350\",\"start\":1.35,\"end\":1.45,\"score\":0.8},{\"id\":\"" + simId + "@1600\",\"start\":1.6,\"end\":1.7,\"score\":0.7}]}]}",
                    new UTF8Encoding(false));
                File.WriteAllText(Path.Combine(root, "donors.json"),
                    "{\"schema_version\":1,\"searches\":[{\"mark_id\":\"" + simId + "\",\"mark\":[0.2,0.35],\"lyrics_offset\":0,\"donors\":[{\"id\":\"" + simId + "@L2\",\"line\":2,\"section\":\"후렴\",\"start\":1.4,\"end\":1.55,\"offset\":1.2,\"score\":0.88,\"flags\":[]}]}]}",
                    new UTF8Encoding(false));
                core.Command(new { type = "OpenProject", dir = root });
                core.Command(new { type = "SelectMark", id = simId });
                core.ListenAt(1.1, 1.2);
                JsonObject simState = core.GetAppState();
                Check((simState["shown_suggestions"] as JsonArray)?.Count == 3, "suggestions loaded into state");
                Check(simState["open_mark"]?["similar_search"]?["suggestions"]?[0]?["hearing"]?.GetValue<bool>() == true, "ListenAt marks suggestion hearing");
                Check(core.DismissSuggestion($"{simId}@1350"), "DismissSuggestion drops one suggestion");
                string? accepted = core.AcceptSuggestion(simId, $"{simId}@1100");
                Check(accepted is not null, "AcceptSuggestion creates a mark");
                JsonArray acceptedBatch = core.AcceptAllSuggestions(simId);
                Check(acceptedBatch.Count == 1 && core.GetAppState()["can_undo_accept_all"]?.GetValue<bool>() == true, "AcceptAllSuggestions enables undo");
                Check(core.UndoAcceptAll(), "UndoAcceptAll reverts batch");
                core.SetHarmonics(simId, "gaps");
                Check(core.GetAppState()["open_mark"]?["harmonics"]?.GetValue<string>() == "gaps", "SetHarmonics records gaps");
                core.SetHarmonics(simId, null);
                Check(core.GetAppState()["open_mark"]?["harmonics"] is null, "SetHarmonics clears restriction");
                Check(core.UseDonor(simId, $"{simId}@L2"), "UseDonor picks donor offset");
                Check(Math.Abs((core.GetAppState()["open_mark"]?["donor_offset"]?.GetValue<double>() ?? 0) - 1.2) < 1e-6, "donor_offset exposed");
                core.SetCardReference(simId, "near");
                Check(core.GetAppState()["open_mark"]?["donor_offset"] is null, "SetCardReference(near) clears donor offset");
                try
                {
                    core.SetCardReference(simId, "bogus");
                    Check(false, "SetCardReference(bogus) is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "SetCardReference(bogus) is refused: " + e.Code);
                }
                try
                {
                    core.SetHarmonics(simId, "bogus");
                    Check(false, "SetHarmonics(bogus) is refused");
                }
                catch (CoreException e)
                {
                    Check(e.Code == "invalid_argument", "SetHarmonics(bogus) is refused: " + e.Code);
                }

                // events: the screen's own writes are no news
                System.Threading.Thread.Sleep(20);
                IReadOnlyList<JsonObject> events = core.PollEvents();
                Check(events.All(e => e["type"]?.GetValue<string>() != "files_changed"), $"PollEvents: {events.Count} events, no files_changed for the screen's own marks.json");
                string saved = File.ReadAllText(Path.Combine(root, "marks.json"), Encoding.UTF8);
                Check(saved.Contains(id!, StringComparison.Ordinal), "marks.json holds the marker");
                JsonObject extMarksDoc = JsonNode.Parse(saved)!.AsObject();
                extMarksDoc["marks"]![0]!["note"] = "external poll check";
                File.WriteAllText(Path.Combine(root, "marks.json"), extMarksDoc.ToJsonString(), new UTF8Encoding(false));
                bool sawMarksChanged = System.Threading.SpinWait.SpinUntil(() =>
                    core.PollEvents().Any(e => e["type"]?.GetValue<string>() == "files_changed"
                        && e["files"] is JsonArray arr && arr.Any(x => x?.GetValue<string>() == "marks.json")),
                    TimeSpan.FromSeconds(5));
                Check(sawMarksChanged, "External marks.json edit emits files_changed");
                core.SetCard(id!, "denoise", on: true, amount: 0.5, render: false);
                Check(core.GetAppState()["marks"]!.AsArray().First(x => x!["id"]!.GetValue<string>() == id)!["has_chain"]?.GetValue<bool>() == true,
                      "SetCard flips has_chain to true");

                // vocal retake: inactive before start, eligible with sample-locked stems, import/update/preview/delete/close
                Check(core.RetakeGetState()["active"]?.GetValue<bool>() == false, "RetakeGetState inactive before start");
                string stemsDir = Path.Combine(root, "stems");
                Directory.CreateDirectory(stemsDir);
                File.Copy(Path.Combine(root, "audio.wav"), Path.Combine(stemsDir, "vocals.wav"), overwrite: true);
                File.Copy(Path.Combine(root, "audio.wav"), Path.Combine(stemsDir, "instrumental.wav"), overwrite: true);
                File.WriteAllText(
                    Path.Combine(root, "stems.json"),
                    "{\"schema_version\":1,\"generation\":\"gen1\",\"parts\":[{\"part\":\"vocals\",\"name\":\"vocals\",\"file\":\"stems/vocals.wav\",\"fix\":true,\"pitch_ok\":true},{\"part\":\"instrumental\",\"name\":\"instrumental\",\"file\":\"stems/instrumental.wav\",\"fix\":true,\"pitch_ok\":true}],\"source\":{\"provider\":\"local-onnx\",\"model\":\"kim-melband-roformer\",\"license_tier\":\"dataset_notice\",\"sample_locked\":true,\"residual_rms_db\":-140.0}}",
                    new UTF8Encoding(false));
                core.Command(new { type = "OpenProject", dir = root });
                core.Command(new { type = "SelectMark", id = simId });
                JsonObject retakeReady = core.GetAppState();
                Check(retakeReady["stems"]?["retake_eligible"]?.GetValue<bool>() == true, "stems marked retake_eligible");
                Check(retakeReady["open_mark"]?["can_retake"]?.GetValue<bool>() == true, "open range marker exposes can_retake");
                JsonObject retakeStarted = core.StartRetakeSession(simId);
                Check(retakeStarted["active"]?.GetValue<bool>() == true && retakeStarted["mark_id"]?.GetValue<string>() == simId, "StartRetakeSession activates session");
                JsonObject retakeImported = core.RetakeImportTake(Path.Combine(root, "audio.wav"));
                JsonArray? importedTakes = retakeImported["takes"] as JsonArray;
                string? takeId = retakeImported["active_take_id"]?.GetValue<string>();
                Check(importedTakes?.Count == 1 && !string.IsNullOrEmpty(takeId), "RetakeImportTake registers WAV take");
                JsonObject retakeUpdated = core.RetakeUpdate(gainDb: 1.5, latencyCompMs: 10.0, tailFadeMs: 150.0, roomBlend: 0.2);
                Check(Math.Abs((retakeUpdated["gain_db"]?.GetValue<double>() ?? 0) - 1.5) < 1e-6
                      && Math.Abs((retakeUpdated["tail_fade_ms"]?.GetValue<double>() ?? 0) - 150.0) < 1e-6
                      && Math.Abs((retakeUpdated["room_blend"]?.GetValue<double>() ?? 0) - 0.2) < 1e-6, "RetakeUpdate updates splice parameters");
                JsonObject retakePreview = core.RetakePreview(false);
                Check(retakePreview["playing"]?.GetValue<bool>() == true, "RetakePreview starts playback");
                JsonObject retakeDeleted = core.RetakeDeleteTake(takeId!);
                Check((retakeDeleted["takes"] as JsonArray)?.Count == 0, "RetakeDeleteTake removes take");
                Check(core.RetakeClose()["active"]?.GetValue<bool>() == false, "RetakeClose ends session");
                Check(core.RetakeGetState()["active"]?.GetValue<bool>() == false, "RetakeGetState confirms closed");

                JsonObject song = core.GetAppState();
                Check(song["analyzing_beats"]?.GetValue<bool>() == false, "GetAppState exposes analyzing_beats");
                double beforeOffset = song["lyrics_offset"]?.GetValue<double>() ?? 0;
                double nudged = core.NudgeLyrics(-0.01);
                Check(Math.Abs(nudged - (beforeOffset - 0.01)) < 1e-6, "NudgeLyrics updates lyrics_offset");
                core.ResetLyricsOffset();
                Check(Math.Abs((core.GetAppState()["lyrics_offset"]?.GetValue<double>() ?? 1)) < 1e-6, "ResetLyricsOffset clears lyrics_offset");

                JsonObject origMark = song["marks"]!.AsArray().OfType<JsonObject>().First(x => x["id"]!.GetValue<string>() == simId);
                double origStart = origMark["start"]!.GetValue<double>(), origEnd = origMark["end"]!.GetValue<double>();
                Check(!core.BeginMarkDrag(simId, origStart + 0.5, origEnd), "BeginMarkDrag rejects mismatched UI baseline");
                Check(core.BeginMarkDrag(simId, origStart, origEnd), "BeginMarkDrag accepts matching baseline");
                core.SetMarkTiming(simId, origStart + 0.02, origEnd + 0.03);
                core.SetMarkTiming(simId, origStart + 0.05, origEnd + 0.06);
                core.EndMarkDrag(simId);
                Check(core.Undo(), "single Undo reverts entire BeginMarkDrag..SetMarkTiming..EndMarkDrag sequence");
                JsonObject revertedMark = core.GetAppState()["marks"]!.AsArray().OfType<JsonObject>().First(x => x["id"]!.GetValue<string>() == simId);
                Check(Math.Abs(revertedMark["start"]!.GetValue<double>() - origStart) < 1e-6
                      && Math.Abs(revertedMark["end"]!.GetValue<double>() - origEnd) < 1e-6, "mark timing returns to original span in one undo step");
                string? undoBeforeCancel = core.GetAppState()["undo"]?.ToJsonString();
                Check(core.BeginMarkDrag(simId, origStart, origEnd), "BeginMarkDrag starts cancel check");
                core.SetMarkTiming(simId, origStart + 0.04, origEnd + 0.04);
                core.EndMarkDrag(simId, cancel: true);
                JsonObject afterCancel = core.GetAppState();
                JsonObject cancelledMark = afterCancel["marks"]!.AsArray().OfType<JsonObject>().First(x => x["id"]!.GetValue<string>() == simId);
                Check(Math.Abs(cancelledMark["start"]!.GetValue<double>() - origStart) < 1e-6
                      && Math.Abs(cancelledMark["end"]!.GetValue<double>() - origEnd) < 1e-6
                      && afterCancel["undo"]?.ToJsonString() == undoBeforeCancel,
                      "EndMarkDrag(cancel: true) restores original span without adding an undo step");

                string[] noteKeys = (song["note_keys"] as JsonArray)?.Select(k => k!.GetValue<string>()).ToArray() ?? [];
                core.SetNoteWords(noteKeys.Where(k => !k.Contains('%')).ToDictionary(k => k, k => "word"));
                Check(noteKeys.Length > 0 && core.GetAppState()["note_keys"] is JsonArray, "an open song says which memo words it writes, and takes them in another language");
                JsonNode recovery = JsonNode.Parse(core.MarksRecovery())!;
                Check(recovery["marks"]?.AsArray().Count == (song["marks"] as JsonArray)?.Count && recovery["schema_version"] is not null, "MarksRecovery gives marks.json as it would be written");
                Check(new CoreException("io", "could not write marks.json").IsUnsavedMarks && !new CoreException("io", "could not write app.json").IsUnsavedMarks, "only marks that did not save are unsaved edits");

                core.Command(new { type = "CloseProject" });
                Check(core.TrySnapshot(out TransportSnapshot closed) && !closed.IsProjectOpen, "CloseProject");
            }
            Check(!core.TrySnapshot(out _), "after Dispose the handle is gone");
        }
        finally
        {
            try
            {
                Directory.Delete(Path.GetDirectoryName(root)!, recursive: true);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // a temp folder left behind is no failure of the core
            }
        }
    }

    // MARK: one made-up Beat through the core

    private static void ABeatThroughTheCore()
    {
        Console.WriteLine("a beat through the core");
        string parent = Path.Combine(Path.GetTempPath(), $"aftertake-beat-tests-{Environment.ProcessId}-{DateTime.UtcNow.Ticks}");
        string root = Path.Combine(parent, "synthetic-beat");
        string song = Path.Combine(parent, "synthetic-song");
        Directory.CreateDirectory(parent);
        try
        {
            using var core = new AfterTakeCoreClient(new { output = "headless", poll_ms = 1, lang = "en", projects_dir = parent });
            JsonObject created = core.CreateBeat("Synthetic Beat", "boombap", root);
            Check(created["kind"]?.GetValue<string>() == "beat" && created["dir"]?.GetValue<string>() == root, "CreateBeat returns a Beat project folder");
            JsonObject opened = core.Command(new { type = "OpenProject", dir = root });
            Check(opened["kind"]?.GetValue<string>() == "beat" && opened["project"]?["kind"]?.GetValue<string>() == "beat", "OpenProject detects the Beat project kind");
            JsonObject state = core.GetBeatState();
            string section = state["beat"]?["sections"]?[0]?["id"]?.GetValue<string>() ?? "";
            Check(!string.IsNullOrEmpty(section), "GetBeatState returns the initial section");
            var changed = AfterTakeCoreClient.WithChord(["C", null, "Am", "F"], 1, "G");
            core.BeatSetSection(section, chords: changed);
            var saved = core.GetBeatState()["beat"]!["sections"]![0]!["chords"]!.AsArray();
            Check(saved.Select(c => c?.GetValue<string>()).SequenceEqual(new[] { "C", "G", "Am", "F" }),
                  "saving one chord leaves the other bars intact");
            Check(AfterTakeCoreClient.WithChord(["C", null], 3, "Dm").SequenceEqual(new string?[] { "C", null, "C", "Dm" }),
                  "extending a repeated progression keeps earlier bars and rests");
            core.BeatSetTempo(137);
            core.BeatToggleHit(section, "kick", 0);
            core.BeatSetMetronome(true);
            JsonObject loop = core.BeatSetLoop(0, 1, true);
            Check(loop["looping"]?.GetValue<bool>() == true, "Beat loop reports its effective state");
            Check(core.GetBeatState()["beat"]?["tempo"]?.GetValue<double>() == 137, "Beat edits persist through the typed state");
            core.BeatSetKeys(gainDb: -6, pan: -0.25, roomSend: 0.75, muted: true);
            core.BeatSetTrackMix("kick", gainDb: -3, mute: true);
            JsonObject mixBeat = core.GetBeatState()["beat"]!.AsObject();
            JsonObject? kickTrack = (mixBeat["tracks"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(t => t["id"]?.GetValue<string>() == "kick");
            Check(kickTrack?["gain_db"]?.GetValue<double>() == -3 && mixBeat["mixer"]?["kick"]?["mute"]?.GetValue<bool>() == true, "Beat mixer settings persist by row");
            Check(core.BeatUndo() && core.GetBeatState()["beat"]?["mixer"]?["kick"] is null, "Beat undo restores a mixer edit");
            Check(core.BeatRedo() && core.GetBeatState()["beat"]?["mixer"]?["kick"]?["mute"]?.GetValue<bool>() == true, "Beat redo reapplies a mixer edit");
            string second = core.BeatAddSection("Second", 4)["id"]!.GetValue<string>();
            core.BeatSetSection(second, name: "Chorus", bars: 6, patternBars: 2);
            JsonObject secondObj = (core.GetBeatState()["beat"]!["sections"] as JsonArray)!.OfType<JsonObject>().First(s => s["id"]?.GetValue<string>() == second);
            Check(secondObj["name"]?.GetValue<string>() == "Chorus"
                  && secondObj["bars"]?.GetValue<int>() == 6
                  && secondObj["pattern"]?["bars"]?.GetValue<int>() == 2,
                  "BeatSetSection updates name, bars, and pattern_bars");
            string dupSec = core.BeatDuplicateSection(second)["id"]!.GetValue<string>();
            Check(dupSec != second, "BeatDuplicateSection returns a fresh section id");
            core.BeatMoveSection(dupSec, -1);
            var orderAfterUp = (core.GetBeatState()["beat"]!["sections"] as JsonArray)!.OfType<JsonObject>().Select(s => s["id"]!.GetValue<string>()).ToArray();
            int dupPos = Array.IndexOf(orderAfterUp, dupSec);
            Check(dupPos >= 0 && dupPos < Array.IndexOf(orderAfterUp, second), "BeatMoveSection(-1) moves section earlier");
            Check(core.BeatUndo(), "Beat undo reverts BeatMoveSection");
            var orderAfterUndo = (core.GetBeatState()["beat"]!["sections"] as JsonArray)!.OfType<JsonObject>().Select(s => s["id"]!.GetValue<string>()).ToArray();
            Check(Array.IndexOf(orderAfterUndo, dupSec) > Array.IndexOf(orderAfterUndo, second), "undo restores section order");
            Check(core.BeatRedo(), "Beat redo reapplies BeatMoveSection");
            core.BeatMoveSection(dupSec, 1);
            string lead = core.BeatAddInstrument("Lead", "lead")["id"]!.GetValue<string>();
            var secBars = (core.GetBeatState()["beat"]!["sections"] as JsonArray)!
                .OfType<JsonObject>()
                .Select(s => (Id: s["id"]!.GetValue<string>(), Bars: s["bars"]!.GetValue<int>()))
                .ToArray();
            int clipStart = (BeatGrid.SectionStart(secBars, second) ?? throw new InvalidOperationException("missing second section")) + 1;
            core.BeatSetMidiNote("clip-new", lead, "note-1", 60, 3, 2, startBar: clipStart);
            JsonNode Clip() => core.GetBeatState()["beat"]!["clips"]!.AsArray().Single(c => c!["id"]!.GetValue<string>() == "clip-new")!;
            Check(!string.IsNullOrEmpty(second) && Clip()["start_bar"]!.GetValue<int>() == clipStart && Clip()["notes"]![0]!["step"]!.GetValue<double>() == 3, "a new clip begins where its first note was put");
            core.BeatSetMidiNote("clip-new", lead, "note-2", 62, 5, 2, startBar: 0);
            Check(Clip()["start_bar"]!.GetValue<int>() == clipStart && Clip()["notes"]!.AsArray().Count == 2, "a clip that is there stays where it is");
            JsonObject dupWithClip = core.BeatDuplicateSection(second);
            string? mappedClipId = dupWithClip["cloned_clips"]?["clip-new"]?.GetValue<string>();
            Check(!string.IsNullOrEmpty(mappedClipId) && mappedClipId != "clip-new"
                  && dupWithClip["beat"]?["clips"]?.AsArray().Any(c => c?["id"]?.GetValue<string>() == mappedClipId) == true,
                  "BeatDuplicateSection returns cloned_clips map pointing to fresh clip id");
            try { core.BeatSetSection(second, bars: 1); Check(false, "shrinking a section over a clip is refused"); }
            catch (CoreException e) { Check(e.Code == "invalid_argument", "shrinking a section over a clip is refused"); }
            try { core.BeatSetMidiNote("clip-out", lead, "note-3", 60, 0, 1, startBar: 4000); Check(false, "a clip outside the song is refused"); }
            catch (CoreException e) { Check(e.Code == "invalid_argument", "a clip outside the song is refused"); }
            core.BeatTogglePlay();
            core.Command(new { type = "Pump", frames = 4800 });
            Check(core.TrySnapshot(out TransportSnapshot snapshot) && snapshot.IsProjectOpen && snapshot.SampleRate == 48000, "Beat playback uses the shared 48 kHz transport");
            core.BeatPause();
            JsonObject bounced = core.BeatBounceWav();
            string wav = bounced["path"]!.GetValue<string>();
            Check(File.Exists(wav) && Encoding.ASCII.GetString(File.ReadAllBytes(wav), 0, 4) == "RIFF", "BeatBounceWav writes a RIFF WAV");
            JsonObject exported = core.BeatExportToSong("Synthetic Beat Song", song);
            Check(exported["sample_locked"]?.GetValue<bool>() == true && Directory.Exists(song), "BeatExportToSong creates a linked sample-locked song");
            Check(File.Exists(Path.Combine(song, "audio.wav")) && File.Exists(Path.Combine(song, "stems.json")), "the exported song contains audio and stem metadata");
            core.Command(new { type = "CloseProject" });
            Check(core.TrySnapshot(out TransportSnapshot closed) && !closed.IsProjectOpen, "CloseProject closes a Beat session");
        }
        finally
        {
            try { Directory.Delete(parent, recursive: true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    // MARK: AfterTake Link on the loopback

    /// <summary>StartLink → GetLinkStatus → RotateLinkPin → StopLink, with /api/v1/info and a pairing asked
    /// over HTTP as the iPhone app asks: a test token file, port 0, the loopback only.</summary>
    private static void LinkOnTheLoopback()
    {
        Console.WriteLine("AfterTake Link on the loopback");
        string dir = Path.Combine(Path.GetTempPath(), $"aftertake-link-tests-{Environment.ProcessId}-{DateTime.UtcNow.Ticks}");
        Directory.CreateDirectory(dir);
        string store = Path.Combine(dir, "link.json");
        try
        {
            using var core = new AfterTakeCoreClient(new { output = "headless", poll_ms = 1, lang = "ko", projects_dir = dir });
            Check(core.GetLinkStatus()["running"]?.GetValue<bool>() == false, "GetLinkStatus before StartLink: not running");

            JsonObject started = core.StartLink(bindHost: "127.0.0.1", allowLan: true, port: 0, tokenStorePath: store, pairingSeconds: 60, cacheDir: Path.Combine(dir, "cache"));
            int port = started["port"]!.GetValue<int>();
            string pin = started["pin"]!.GetValue<string>();
            Check(started["running"]?.GetValue<bool>() == true && port > 0, $"StartLink: listening on 127.0.0.1:{port}");
            Check(pin.Length == 6 && pin.All(char.IsAsciiDigit), "a 6-digit PIN");

            JsonObject status = core.GetLinkStatus();
            string? uri = status["pairing_uri"]?.GetValue<string>();
            Check(uri is not null && uri.StartsWith($"aftertake-link://pair?host=127.0.0.1&port={port}&pin={pin}", StringComparison.Ordinal), "GetLinkStatus: the pairing link " + uri);
            Check(status["pairing_open"]?.GetValue<bool>() == true && status["connected"]?.GetValue<int>() == 0, "the pairing window is open, no phone connected");
            Check(status["tailscale_addresses"] is JsonArray && status["tailscale_connected"] is not null, "the Tailscale addresses are listed");

            using (var http = new System.Net.Http.HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}"), Timeout = TimeSpan.FromSeconds(10) })
            {
                var info = http.GetAsync("/api/v1/info").GetAwaiter().GetResult();
                JsonNode? infoJson = JsonNode.Parse(info.Content.ReadAsStringAsync().GetAwaiter().GetResult());
                Check((int)info.StatusCode == 200 && infoJson?["port"]?.GetValue<int>() == port, "GET /api/v1/info answers without a token");
                var projects = http.GetAsync("/api/v1/projects").GetAwaiter().GetResult();
                Check((int)projects.StatusCode == 401, "GET /api/v1/projects without a token: 401");
                var body = new System.Net.Http.StringContent("{\"pin\":\"" + pin + "\",\"device_name\":\"가상의 iPhone\",\"device_id\":\"dev-test\"}", Encoding.UTF8, "application/json");
                var paired = http.PostAsync("/api/v1/pair", body).GetAwaiter().GetResult();
                string? token = JsonNode.Parse(paired.Content.ReadAsStringAsync().GetAwaiter().GetResult())?["token"]?.GetValue<string>();
                Check((int)paired.StatusCode == 200 && token is { Length: 64 }, "POST /api/v1/pair with the PIN gives a token");
                Check(!File.ReadAllText(store).Contains(token ?? "-", StringComparison.Ordinal), "the token file keeps only the token's hash");
                var withToken = new System.Net.Http.HttpRequestMessage(System.Net.Http.HttpMethod.Get, "/api/v1/projects");
                withToken.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", token ?? "");
                Check((int)http.Send(withToken).StatusCode == 200, "GET /api/v1/projects with the token: 200");
            }

            JsonObject rotated = core.RotateLinkPin();
            Check(rotated["pin"]?.GetValue<string>() is { Length: 6 } next && next != pin, "RotateLinkPin: a new PIN");
            Check(rotated["pairing_open"]?.GetValue<bool>() == true, "and the pairing window open");
            Check(core.GetLinkStatus()["devices"]!.AsArray().Count == 1, "one phone paired");
            Check(core.RevokeLinkDevices()["devices"]!.AsArray().Count == 0, "RevokeLinkDevices: none paired");
            Check(core.PollEvents().Any(e => e["type"]?.GetValue<string>() == "link_changed"), "link_changed events");
            Check(core.StopLink(), "StopLink");
            Check(core.GetLinkStatus()["running"]?.GetValue<bool>() == false, "GetLinkStatus after StopLink: not running");
        }
        finally
        {
            try
            {
                Directory.Delete(dir, recursive: true);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // a temp folder left behind is no failure of the core
            }
        }
    }
}
