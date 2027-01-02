using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using AfterTake.Core;

namespace AfterTake.Core.Tests;

internal static partial class Program
{
    private static void ShellTests()
    {
        string root = Directory.CreateTempSubdirectory("aftertake-shell-").FullName;
        try
        {
            string file = Path.Combine(root, "preferences.json");
            var p = AppPreferences.Load(file);
            Check(p.Theme == "system" && p.Language == "system" && p.LibrarySort == "recent", "First launch defaults");
            var tour = new OnboardingLogic(p, false);
            Check(tour.ShouldShowFirstLaunchLanguage(false) && !tour.ShouldShowFirstLaunchLanguage(true), "Language precedes first empty library");
            Check(tour.Start(true) && tour.Count == 3 && !tour.Trigger(ContextualGuide.MarkerDetail), "One library overlay");
            tour.Next(); tour.Previous(); tour.Previous();
            Check(tour.Index == 0, "Back stops at first step");
            tour.Next(); tour.Next(); tour.Next();
            Check(!tour.IsOpen && !tour.Start(true) && !tour.ShouldShowFirstLaunchLanguage(false), "Library completion persisted in state");
            Check(tour.Start(false) && tour.Count == 4, "Song steps");
            tour.Skip();
            Check(tour.Trigger(ContextualGuide.DetailOpened), "Detail first trigger");
            tour.Skip();
            Check(!tour.Trigger(ContextualGuide.DetailClosed), "One detail guide in either direction");
            tour.DisableAll();
            Check(!tour.Trigger(ContextualGuide.MasterTab) && !tour.Start(false), "No automatic guides after opt-out");
            Check(tour.Start(false, true), "Explicit replay");
            tour.Skip();
            Check(tour.Trigger(ContextualGuide.DetailClosed), "Replay resets guides");
            tour.Skip();
            var multiPrefs = new AppPreferences { SpotlightTourSeen = true };
            var multiTour = new OnboardingLogic(multiPrefs, false);
            Check(multiTour.Trigger(ContextualGuide.MarkerDetail, 2) && multiTour.Count == 2 && multiTour.Index == 0, "Multi-step guide opens at step 0");
            multiTour.Next();
            Check(multiTour.IsOpen && multiTour.Index == 1, "Multi-step guide advances to step 1");
            multiTour.Previous();
            Check(multiTour.IsOpen && multiTour.Index == 0, "Multi-step guide steps back to 0");
            Check(!OnboardingLogic.CanShowMarkerDetailGuide(hasAskAnchors: false, isComparable: false), "Marker guide waits while a marker only waits on AI");
            Check(OnboardingLogic.CanShowMarkerDetailGuide(true, false) && OnboardingLogic.CanShowMarkerDetailGuide(false, true)
                && OnboardingLogic.CanShowMarkerDetailGuide(true, true), "Marker guide shows on a marker to ask about or compare");
            multiTour.Next();
            multiTour.Next();
            Check(!multiTour.IsOpen && !multiTour.Trigger(ContextualGuide.MarkerDetail, 2), "Multi-step guide closes and marks seen");
            foreach (var name in new[] { "AFTERTAKE_TEST", "AFTERTAKE_SKIP_ONBOARDING", "--self-check" })
            {
                var blocked = new OnboardingLogic(new(), OnboardingLogic.Suppressed(name == "--self-check", k => k == name ? "1" : null));
                Check(!blocked.ShouldShowFirstLaunchLanguage(false) && !blocked.Start(true) && !blocked.Trigger(ContextualGuide.CheckupTab), name);
            }
            p.Theme = "light"; p.Save(file);
            p.Theme = "dark"; p.Language = "ja"; p.LibrarySort = "name"; p.LanguagePromptSeen = true;
            p.LastSeenReleaseNotesVersion = "0.2.0";
            p.Save(file);
            var loaded = AppPreferences.Load(file);
            Check(loaded.Theme == "dark" && loaded.LibrarySort == "name" && loaded.Language == "ja" && loaded.GuidesSeen.Count == 1 &&
                loaded.LibraryTourSeen && loaded.SpotlightTourSeen && loaded.LanguagePromptSeen &&
                loaded.LastSeenReleaseNotesVersion == "0.2.0", "Atomic replace and round trip");
            Check(File.ReadAllText(file).Contains("\"library_tour_seen\"") && File.ReadAllText(file).Contains("\"last_seen_release_notes_version\"") && Directory.GetFiles(root).Length == 1, "Wire keys and temp cleanup");
            File.WriteAllText(file, """{"theme":"blue","language":"bad","guides_seen":null,"last_seen_release_notes_version":"  "}""");
            Check(AppPreferences.Load(file) is { Language: "system", Theme: "system", GuidesSeen.Count: 0, LastSeenReleaseNotesVersion: null }, "Invalid settings");

            var layoutPrefs = new AppPreferences
            {
                ShowLyrics = false,
                GutterWidth = 180,
                InspectorWidth = 400,
                OverviewHeight = 140,
                WaveHeight = 180,
                SpectroHeight = 240,
                StemRowHeight = 44,
            };
            layoutPrefs.Save(file);
            var loadedLayout = AppPreferences.Load(file);
            Check(!loadedLayout.ShowLyrics && loadedLayout.GutterWidth == 180 && loadedLayout.InspectorWidth == 400
                && loadedLayout.OverviewHeight == 140 && loadedLayout.WaveHeight == 180
                && loadedLayout.SpectroHeight == 240 && loadedLayout.StemRowHeight == 44,
                "Workbench layout preferences round-trip");
            File.WriteAllText(file, """{"show_lyrics":true,"gutter_width":999,"inspector_width":50,"overview_height":10,"wave_height":999,"spectro_height":5,"stem_row_height":999}""");
            var clampedLayout = AppPreferences.Load(file);
            Check(clampedLayout.ShowLyrics
                && clampedLayout.GutterWidth == TimelineLayout.GutterMax
                && clampedLayout.InspectorWidth == TimelineLayout.InspectorMin
                && clampedLayout.OverviewHeight == TimelineLayout.OverviewDragMin
                && clampedLayout.WaveHeight == TimelineLayout.WaveDragMax
                && clampedLayout.SpectroHeight == TimelineLayout.SpectroDragMin
                && clampedLayout.StemRowHeight == TimelineLayout.StemRowDragMax,
                "Workbench layout preferences clamp out-of-range values");
            File.WriteAllText(file, """{"theme":"dark"}""");
            var upgraded = AppPreferences.Load(file);
            Check(upgraded.ShowLyrics && upgraded.GutterWidth is null && upgraded.InspectorWidth is null
                && upgraded.OverviewHeight is null && upgraded.WaveHeight is null
                && upgraded.SpectroHeight is null && upgraded.StemRowHeight is null,
                "Upgrading older preferences keeps default null overrides and ShowLyrics=true");
            File.WriteAllText(file, """{"spectro_height":530,"gutter_width":null,"inspector_width":null}""");
            var tallSpec = AppPreferences.Load(file);
            Check(tallSpec.SpectroHeight == 530 && tallSpec.GutterWidth is null && tallSpec.InspectorWidth is null,
                "Tall-window spectrogram preference survives save/load without clamping to 380");
            File.WriteAllText(file, """{"gutter_width":"oops","wave_height":true}""");
            var badTypes = AppPreferences.Load(file);
            Check(badTypes.GutterWidth is null && badTypes.WaveHeight is null && badTypes.ShowLyrics,
                "Wrong-type layout preference fields safely reset to defaults");

            // ReleaseNotesCatalog launch policy
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", null, hasExistingUserHistory: false, isShowingFirstLaunchLanguage: false, suppressed: false).Kind == ReleaseNotesLaunchKind.RecordSilently, "Fresh install records release notes silently");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", null, hasExistingUserHistory: true, isShowingFirstLaunchLanguage: false, suppressed: false) is { Kind: ReleaseNotesLaunchKind.PresentAndRecord, Version: "0.2.0" }, "Existing user upgrading from 0.1.0 sees 0.2.0 notes");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", "0.2.0", hasExistingUserHistory: true, isShowingFirstLaunchLanguage: false, suppressed: false).Kind == ReleaseNotesLaunchKind.None, "Same version skips release notes");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", "0.1.0", hasExistingUserHistory: true, isShowingFirstLaunchLanguage: false, suppressed: true).Kind == ReleaseNotesLaunchKind.None, "Suppressed test/self-check never shows release notes");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", "0.1.0", hasExistingUserHistory: true, isShowingFirstLaunchLanguage: true, suppressed: false).Kind == ReleaseNotesLaunchKind.PresentAndRecord, "Upgrading with seen version shows notes");
            Check(ReleaseNotesCatalog.CompareVersions("0.10.0", "0.2.0") > 0 && ReleaseNotesCatalog.HasNotes("v0.2.0") && !ReleaseNotesCatalog.HasNotes("9.9.9"), "ReleaseNotesCatalog version helpers");
            Check(ReleaseNotesCatalog.LatestNotesVersion == "0.2.2" && ReleaseNotesCatalog.HasNotes("v0.2.2") && ReleaseNotesCatalog.HasNotes("v0.2.1"), "ReleaseNotesCatalog tracks v0.2.2");
            var v022Notes = ReleaseNotesCatalog.Entries("0.2.2");
            Check(v022Notes.Primary.Version == "0.2.2" && v022Notes.Primary.Items.Count == 4 && v022Notes.Previous.Count == 3 && v022Notes.Previous[0].Version == "0.2.1" && v022Notes.Previous[1].Version == "0.2.0" && v022Notes.Previous[2].Version == "0.1.0", "ReleaseNotesCatalog v0.2.2 has 4 items and v0.2.1/v0.2.0/v0.1.0 previous entries");
            var v021Notes = ReleaseNotesCatalog.Entries("0.2.1");
            Check(v021Notes.Primary.Version == "0.2.1" && v021Notes.Primary.Items.Count == 5 && v021Notes.Previous.Count == 2 && v021Notes.Previous[0].Version == "0.2.0" && v021Notes.Previous[1].Version == "0.1.0", "ReleaseNotesCatalog v0.2.1 has 5 items and v0.2.0/v0.1.0 previous entries");
            var notesEntries = ReleaseNotesCatalog.Entries("0.2.0");
            Check(notesEntries.Primary.Version == "0.2.0" && notesEntries.Primary.Items.Count == 6 && notesEntries.Previous.Count == 1 && notesEntries.Previous[0].Version == "0.1.0", "ReleaseNotesCatalog v0.2.0 has 6 items and v0.1.0 previous entry");

            // StemTimeEstimator and StemProgressTracker
            string cacheRoot = Directory.CreateDirectory(Path.Combine(root, "models")).FullName;
            var voxEst = StemTimeEstimator.Estimate(StemEstimateTarget.LocalVocals, 180.0, "fast", cacheRoot: cacheRoot);
            var voxPrecise = StemTimeEstimator.Estimate(StemEstimateTarget.LocalVocals, 180.0, "precise", cacheRoot: cacheRoot);
            var refEst = StemTimeEstimator.Estimate(StemEstimateTarget.LocalFour("scnet"), null, "fast", cacheRoot: cacheRoot);
            Check(!voxEst.WeightsCached && voxEst.MinSeconds > 0 && voxPrecise.MaxSeconds > voxEst.MaxSeconds && refEst.UsesReferenceSongDuration, "StemTimeEstimator uncached, precise > fast, reference duration");
            Directory.CreateDirectory(Path.Combine(cacheRoot, "kim-melband-roformer-onnx"));
            File.WriteAllBytes(Path.Combine(cacheRoot, "kim-melband-roformer-onnx", "mel-roformer.fp16.onnx"), [1]);
            File.WriteAllBytes(Path.Combine(cacheRoot, "kim-melband-roformer-onnx", "LICENSE"), [1]);
            Check(StemTimeEstimator.AreWeightsCached(StemEstimateTarget.LocalVocals, cacheRoot), "StemTimeEstimator detects cached ONNX vocals weights");
            string customRoot = Path.Combine(root, "custom-models");
            Check(StemTimeEstimator.ModelCacheRoot(k => k == "AFTERTAKE_MODEL_CACHE" ? customRoot : null) == customRoot, "ModelCacheRoot respects AFTERTAKE_MODEL_CACHE");
            Check(StemTimeEstimator.DisplayModelCacheRoot(k => k == "AFTERTAKE_MODEL_CACHE" ? customRoot : null).StartsWith(customRoot, StringComparison.Ordinal), "DisplayModelCacheRoot shows custom root");
            string homeDir = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrWhiteSpace(homeDir))
                Check(StemTimeEstimator.ModelCacheRoot(k => k == "AFTERTAKE_MODEL_CACHE" ? "~/models" : null) == Path.Combine(homeDir, "models"), "ModelCacheRoot expands leading tilde");
            Check(StemTimeEstimator.DisplayModelCacheRoot(_ => null) == @"%LOCALAPPDATA%\AfterTake\models\", "DisplayModelCacheRoot defaults to LocalAppData");
            Check(StemProgressTracker.ParsePercent("12스텝 분리 중... 42.5%, (50/116)") == 42.5, "StemProgressTracker parses percent followed by comma");
            Check(StemProgressTracker.ParsePercent("1,5%") is null, "ParsePercent rejects comma-decimal token");
            Check(StemProgressTracker.ParsePercent("-5%") is null, "ParsePercent rejects negative token");
            Check(StemProgressTracker.ParsePercent("song100%.wav") is null, "ParsePercent rejects filename token");
            Check(StemProgressTracker.ParsePercent("200%") is null, "ParsePercent rejects out-of-range token");
            Check(StemProgressTracker.ParsePercent("42% then 200%") == 42.0, "ParsePercent falls back to last valid token");
            Check(StemProgressTracker.ResolveDisplayTimeHint(false, null, true, "약 3분") == "", "Post-progress phase hides initial estimate");
            Check(StemProgressTracker.ResolveDisplayTimeHint(true, "약 10초 남음", false, "약 3분") == "", "Cancelling hides all ETA hints");
            Check(StemProgressTracker.ResolveDisplayTimeHint(false, "약 10초 남음", false, "약 3분") == "약 10초 남음", "Live ETA beats initial estimate");
            Check(StemProgressTracker.ResolveDisplayTimeHint(false, null, false, "약 3분") == "약 3분", "Initial estimate shows before progress ETA");
            var tracker = new StemProgressTracker();
            var t0 = new DateTimeOffset(2026, 12, 27, 0, 0, 0, TimeSpan.Zero);
            tracker.Reset(t0);
            tracker.ObservePercent(20.0, t0.AddSeconds(10));
            Check(tracker.SmoothedRemainingSeconds is double rem && rem > 35 && rem < 45, "StemProgressTracker estimates remaining seconds");
            tracker.ObservePercent(null, t0.AddSeconds(12));
            Check(!tracker.EnteredPostProgressPhase, "StemProgressTracker stays in progress below 90%");
            tracker.ObservePercent(95.0, t0.AddSeconds(40));
            tracker.ObservePercent(null, t0.AddSeconds(42));
            Check(tracker.EnteredPostProgressPhase && tracker.SmoothedRemainingSeconds is null, "StemProgressTracker clears ETA in post-progress phase");
            tracker.ObservePercent(10.0, t0.AddSeconds(45));
            Check(tracker.SmoothedRemainingSeconds is null && !tracker.EnteredPostProgressPhase, "StemProgressTracker resets cleanly on percentage drop");
            File.WriteAllText(file, "{");
            Check(AppPreferences.Load(file).LibrarySort == "recent", "Corrupt settings");

            string song = Directory.CreateDirectory(Path.Combine(root, "demo")).FullName;
            string beat = Directory.CreateDirectory(Path.Combine(root, "drums")).FullName;
            File.WriteAllText(Path.Combine(song, "project.json"), """{"title":"Take 10","kind":"song"}""");
            File.WriteAllText(Path.Combine(beat, "project.json"), """{"title":"Take 2","kind":"beat"}""");
            string marks = Path.Combine(song, "marks.json");
            string fixes = Path.Combine(song, "candidates.json");
            var summary = LibraryCatalog.Read(song);
            Check(summary.Status == LibraryStatus.Fresh, "Absent marks");
            File.WriteAllText(marks, """{"marks":[{"id":"m","status":"open"}]}""");
            Check(LibraryCatalog.Read(song).Status == LibraryStatus.InProgress, "Unresolved, no fixes");
            File.WriteAllText(fixes, """{"candidates":[{"id":"f","mark_id":"m"}]}""");
            Check(LibraryCatalog.Read(song).Waiting == 1, "Visible fix needs decision");
            File.WriteAllText(Path.Combine(song, "app.json"), """{"archived_candidates":["f"]}""");
            Check(LibraryCatalog.Read(song).Waiting == 0, "Archive hidden");
            File.WriteAllText(marks, """{"marks":[{"id":"m","status":"resolved","chosen_candidate_id":"missing"}]}""");
            Check(LibraryCatalog.Read(song).Waiting == 1, "Missing selection needs decision");
            File.WriteAllText(marks, """{"marks":[{"id":"m","status":"resolved","chosen_candidate_id":"original"}]}""");
            Check(LibraryCatalog.Read(song) is { Status: LibraryStatus.Done, Done: 1 }, "Keep original counts as done");
            File.WriteAllText(fixes, "{");
            Check(LibraryCatalog.Read(song) is { Status: LibraryStatus.Unreadable, Waiting: null }, "Corrupt candidates never report zero");
            File.WriteAllText(marks, "{}");
            Check(LibraryCatalog.Read(song).MarkCount == null, "Malformed marks");
            string session = Path.Combine(song, "session.json");
            File.WriteAllText(session, "{}");
            File.SetLastWriteTimeUtc(session, DateTime.UtcNow.AddHours(2));
            var all = LibraryCatalog.Scan(root);
            Check(LibraryCatalog.SortedProjects(all, "recent", "").First().Folder == song, "Session mtime");
            Check(LibraryCatalog.SortedProjects(all, "name", " TAKE ").First().Status == LibraryStatus.Beat, "Numeric title sort and trimmed search");
            Check(LibraryCatalog.SortedProjects(all, "name", "DeMo").Single().Folder == song, "Folder search");
            string appRoot = Path.Combine(root, "O'Brien Audio");
            string python = Directory.CreateDirectory(Path.Combine(appRoot, "engine", "python")).FullName;
            File.WriteAllText(Path.Combine(python, "python.exe"), "");
            Check(SetupGuideLogic.BundledLauncher(appRoot) == null, "Python alone cannot register MCP");
            string launcher = Path.Combine(appRoot, "aftertake-mcp.cmd");
            File.WriteAllText(launcher, "");
            Check(SetupGuideLogic.BundledLauncher(appRoot) == launcher, "MCP launcher beside AfterTake.exe");
            string expectedQuoted = "\"" + Path.GetFullPath(launcher) + "\"";
            foreach (AiTool tool in Enum.GetValues<AiTool>())
            {
                string cmd = SetupGuideLogic.RegisterCommand(tool, SetupGuideLogic.BundledLauncher(appRoot), root);
                Check(cmd.Contains("aftertake ") && cmd.EndsWith("cmd.exe /d /c " + expectedQuoted), tool + " double-quoted launcher");
            }
            string dollarRoot = Path.Combine(root, "O'Brien $Test");
            Directory.CreateDirectory(dollarRoot);
            string dollarLauncher = Path.Combine(dollarRoot, "aftertake-mcp.cmd");
            File.WriteAllText(dollarLauncher, "");
            string dollarCmd = SetupGuideLogic.RegisterCommand(AiTool.Codex, dollarLauncher, root);
            string expectedDollarQuoted = "'" + Path.GetFullPath(dollarLauncher).Replace("'", "''") + "'";
            Check(dollarCmd == "codex mcp add aftertake -- cmd.exe /d /c " + expectedDollarQuoted, "Dollar path uses PowerShell single quotes");
            Check(SetupGuideLogic.RegisterCommand(AiTool.Codex, null, root).Contains("uv run --project \""), "Development MCP command");
            string statusDir = Directory.CreateDirectory(Path.Combine(root, "mcp-state")).FullName;
            string seenPath = Path.Combine(statusDir, "mcp_seen.json");
            string legacyPath = Path.Combine(statusDir, "mcp-status.json");
            Check(SetupGuideLogic.ResolveStatusPath(statusDir, null) == seenPath, "Defaults to mcp_seen.json");
            File.WriteAllText(legacyPath, "{}");
            Check(SetupGuideLogic.ResolveStatusPath(statusDir, null) == legacyPath, "Falls back to legacy mcp-status.json when mcp_seen.json is absent");
            File.WriteAllText(seenPath, "{}");
            Check(SetupGuideLogic.ResolveStatusPath(statusDir, null) == seenPath, "Prefers mcp_seen.json over stale mcp-status.json");
            Check(SetupGuideLogic.ResolveStatusPath(statusDir, "custom.json") == "custom.json", "Env override wins");
            var now = DateTimeOffset.UtcNow;
            Check(SetupGuideLogic.Status(file, now) == Connection.NotConnected, "Invalid receipt");
            File.WriteAllText(file, "{\"last_seen\":\"" + now.ToString("O") + "\"}");
            Check(SetupGuideLogic.Status(file, now.AddMinutes(30)) == Connection.Connected &&
                SetupGuideLogic.Status(file, now.AddSeconds(1801)) == Connection.SeenBefore, "MCP inclusive 30 minute threshold");

            // StemRunnerRecovery backup preserves exact corrupt bytes and recovers cleanly.
            string runnerDir = Directory.CreateDirectory(Path.Combine(root, "runner-recovery")).FullName;
            string runnerPath = Path.Combine(runnerDir, "stem_runners.json");
            File.WriteAllText(runnerPath, "{bad");
            Check(StemRunnerRecovery.ResolvePath(k => k == "AFTERTAKE_STEM_RUNNERS" ? runnerPath : null) == runnerPath,
                "StemRunnerRecovery respects AFTERTAKE_STEM_RUNNERS");
            string backupPath = StemRunnerRecovery.BackupAndReset(runnerPath);
            Check(!File.Exists(runnerPath) && File.Exists(backupPath) && File.ReadAllText(backupPath) == "{bad",
                "StemRunnerRecovery preserves exact corrupt bytes in backup");
            File.WriteAllText(runnerPath, "{bad2");
            string backupPath2 = StemRunnerRecovery.BackupAndReset(runnerPath);
            Check(backupPath2 != backupPath && File.ReadAllText(backupPath2) == "{bad2",
                "StemRunnerRecovery picks a unique backup filename");
            File.WriteAllText(runnerPath, "{\"schema_version\":1,\"runners\":[{\"id\":\"r1\",\"name\":\"R1\",\"executable\":\"tool\",\"args\":[\"{input}\",\"{output_dir}\"]}]}");
            bool healthyRefused = false;
            try { StemRunnerRecovery.BackupAndReset(runnerPath); }
            catch (InvalidOperationException ex) when (ex.Message == "stem_runners_repaired") { healthyRefused = true; }
            Check(healthyRefused && File.Exists(runnerPath), "StemRunnerRecovery refuses healthy repaired registry");
            File.WriteAllText(runnerPath, "{\"schema_version\":99,\"runners\":[]}");
            bool schemaRefused = false;
            try { StemRunnerRecovery.BackupAndReset(runnerPath); }
            catch (InvalidOperationException ex) when (ex.Message == "unsupported_schema_version") { schemaRefused = true; }
            Check(schemaRefused && File.Exists(runnerPath), "StemRunnerRecovery refuses newer schema version");
            foreach (string futureJson in new[] { "{\"schema_version\":2,\"future\":true,\"runners\":[]}", "{\"schema_version\":2,\"runners\":{\"id\":\"x\"}}" })
            {
                File.WriteAllText(runnerPath, futureJson);
                bool futureRefused = false;
                try { StemRunnerRecovery.BackupAndReset(runnerPath); }
                catch (InvalidOperationException ex) when (ex.Message == "unsupported_schema_version") { futureRefused = true; }
                Check(futureRefused && File.ReadAllText(runnerPath) == futureJson, "StemRunnerRecovery refuses future schema with unknown fields or object runners");
            }
            File.WriteAllText(runnerPath, "{bad3");
            string? badHash = StemRunnerRecovery.TryHashFile(runnerPath);
            bool hashRefused = false;
            try { StemRunnerRecovery.BackupAndReset(runnerPath, "0000"); }
            catch (InvalidOperationException ex) when (ex.Message == "stem_runners_changed") { hashRefused = true; }
            Check(badHash is { Length: 64 } && hashRefused && File.Exists(runnerPath), "StemRunnerRecovery refuses SHA mismatch");
            string linkPath = Path.Combine(runnerDir, "link_runners.json");
            bool symlinkMade = false;
            try { File.CreateSymbolicLink(linkPath, backupPath); symlinkMade = true; }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            if (symlinkMade)
            {
                bool refused = false;
                try { StemRunnerRecovery.BackupAndReset(linkPath); }
                catch (InvalidOperationException) { refused = true; }
                Check(refused, "StemRunnerRecovery refuses symlinked stem_runners.json");
            }

            // ManagedStemRunners parsing, consent gates, ownership matching, IDs, and path helpers.
            const string sampleCatalogJson = """
                {
                  "runners": [
                    {
                      "id": "deformer-m",
                      "name": "DeFormer-M 12스템 (비상업·연구용)",
                      "stems_label": "12스템 → 최대 10레인 · 고품질",
                      "code_license": "CC-BY-NC-4.0",
                      "weights_license": "CC-BY-NC-4.0",
                      "license_tier": "author_restricted",
                      "non_commercial_only": true,
                      "approx_size_mb": 1350,
                      "venv_group": "deformer",
                      "entrypoint": "deformer-separate",
                      "terms_url": "https://huggingface.co/facebook/DeFormer",
                      "source_url": "https://github.com/facebookresearch/DeFormer",
                      "summary": "12개 소리",
                      "sample_locked": "off",
                      "installed": true,
                      "partial": false,
                      "registered": true,
                      "registered_id": "managed-deformer-m",
                      "executable": "C:\\runners\\_venvs\\deformer\\Scripts\\deformer-separate.exe",
                      "checkpoint_path": "C:\\runners\\checkpoints\\deformer_m.pt",
                      "default_args": ["--ckpt", "C:\\runners\\checkpoints\\deformer_m.pt", "{input}", "-o", "{output_dir}"],
                      "installed_bytes": 104857600,
                      "installed_at": "2026-12-27T00:00:00Z",
                      "system_executable": "C:\\tools\\deformer-separate.exe"
                    },
                    {
                      "id": "audio-separator",
                      "name": "audio-separator (MIT · 다중 모델)",
                      "stems_label": "2~6+ 스템 · RoFormer/MDX",
                      "code_license": "MIT",
                      "weights_license": "모델별 상이",
                      "license_tier": "unverified",
                      "non_commercial_only": false,
                      "approx_size_mb": 1600,
                      "venv_group": "audio-separator",
                      "entrypoint": "audio-separator",
                      "terms_url": "https://github.com/nomadkaraoke/python-audio-separator",
                      "source_url": "https://github.com/nomadkaraoke/python-audio-separator",
                      "summary": "MIT CLI",
                      "sample_locked": "auto",
                      "installed": false,
                      "partial": true,
                      "registered": false,
                      "registered_id": null,
                      "executable": null,
                      "checkpoint_path": null,
                      "default_args": ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
                      "installed_bytes": 0,
                      "installed_at": null,
                      "system_executable": "C:\\tools\\audio-separator.exe"
                    },
                    {
                      "id": "demucs-cli",
                      "name": "Demucs CLI (연구용 가중치 · 비상업)",
                      "stems_label": "4·6스템 · htdemucs",
                      "code_license": "MIT",
                      "weights_license": "Research / MUSDB18 (#327)",
                      "license_tier": "author_restricted",
                      "non_commercial_only": true,
                      "approx_size_mb": 1600,
                      "venv_group": "demucs-cli",
                      "entrypoint": "demucs",
                      "terms_url": "https://github.com/facebookresearch/demucs",
                      "source_url": "https://github.com/adefossez/demucs",
                      "summary": "Demucs CLI",
                      "sample_locked": "auto",
                      "installed": false,
                      "partial": false,
                      "registered": false,
                      "registered_id": null,
                      "executable": null,
                      "checkpoint_path": null,
                      "default_args": ["-n", "htdemucs", "-o", "{output_dir}", "{input}"],
                      "installed_bytes": 0,
                      "installed_at": null,
                      "system_executable": "C:\\tools\\demucs.exe"
                    }
                  ]
                }
                """;
            var catalog = ManagedRunnerLogic.ParseRunnerList(sampleCatalogJson);
            Check(catalog.Count == 3 && catalog[0].InstalledSizeMb == 100 && catalog[0].KindIsDeFormer && catalog[0].IsRestricted, "ManagedRunnerLogic parses runner catalog");
            Check(ManagedRunnerLogic.ParseRunnerList("").Count == 0 && ManagedRunnerLogic.ParseRunnerList("{}").Count == 0, "ManagedRunnerLogic handles empty catalog JSON");

            var deformerM = catalog[0];
            var audioSep = catalog[1];
            var demucsCli = catalog[2];
            var ncInstallArgs = ManagedRunnerLogic.BuildInstallArgs(demucsCli, acceptNonCommercial: true, _ => null);
            Check(ncInstallArgs.SequenceEqual(["stems-runner-install", "demucs-cli", "--accept-terms", "--accept-noncommercial"]), "BuildInstallArgs omits --json and passes noncommercial flag");
            var mitInstallArgs = ManagedRunnerLogic.BuildInstallArgs(audioSep, acceptNonCommercial: false, _ => "1");
            Check(mitInstallArgs.SequenceEqual(["stems-runner-install", "audio-separator", "--accept-terms"]), "BuildInstallArgs allows MIT runner when NC disabled");
            bool ncConsentRefused = false;
            try { ManagedRunnerLogic.BuildInstallArgs(demucsCli, acceptNonCommercial: false, _ => null); }
            catch (InvalidOperationException) { ncConsentRefused = true; }
            bool ncDisabledRefused = false;
            try { ManagedRunnerLogic.BuildInstallArgs(demucsCli, acceptNonCommercial: true, k => k == "AFTERTAKE_DISABLE_NC_RUNNER_INSTALL" ? "1" : null); }
            catch (InvalidOperationException) { ncDisabledRefused = true; }
            Check(ncConsentRefused && ncDisabledRefused, "BuildInstallArgs enforces consent and NC disable flag");
            Check(ManagedRunnerLogic.BuildListArgs().SequenceEqual(["stems-runner-list", "--json"]), "BuildListArgs uses --json");
            Check(ManagedRunnerLogic.BuildUninstallArgs("demucs-cli").SequenceEqual(["stems-runner-uninstall", "demucs-cli", "--json"]), "BuildUninstallArgs uses --json");

            Check(ManagedRunnerLogic.RouteForSystemRunner(deformerM) == SystemRunnerRoute.Advanced, "DeFormer system route is Advanced");
            Check(ManagedRunnerLogic.RouteForSystemRunner(demucsCli) == SystemRunnerRoute.Consent, "Demucs system route is Consent");
            Check(ManagedRunnerLogic.RouteForSystemRunner(audioSep) == SystemRunnerRoute.Register, "audio-separator system route is Register");
            Check(ManagedRunnerLogic.DisplayRunnersRoot(_ => null) == @"%APPDATA%\AfterTake\runners\", "DisplayRunnersRoot defaults to Roaming AppData");
            string customRunnersRoot = Path.Combine(root, "custom-runners");
            Check(ManagedRunnerLogic.DisplayRunnersRoot(k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : null) == customRunnersRoot + '\\', "DisplayRunnersRoot respects AFTERTAKE_RUNNER_ROOT");

            var matchEntry = new JsonObject { ["id"] = "managed-deformer-m", ["executable"] = deformerM.Executable };
            var editedEntry = new JsonObject { ["id"] = "managed-deformer-m", ["executable"] = "C:\\other\\tool.exe" };
            Check(ManagedRunnerLogic.ManagedRegistration(deformerM, [matchEntry]) == matchEntry, "ManagedRegistration returns owned matching entry");
            Check(ManagedRunnerLogic.ManagedRegistration(deformerM, [editedEntry]) is null, "ManagedRegistration rejects entry repointed by user");
            Check(ManagedRunnerLogic.ManagedRegistration(audioSep, [matchEntry]) is null, "ManagedRegistration rejects uninstalled runner");

            var directPayload = ManagedRunnerLogic.BuildSystemRunnerPayload(audioSep, consented: false);
            Check(!directPayload.ContainsKey("id") && directPayload["executable"]?.GetValue<string>() == audioSep.SystemExecutable, "BuildSystemRunnerPayload omits id for direct route");
            bool consentBlocked = false;
            try { ManagedRunnerLogic.BuildSystemRunnerPayload(demucsCli, consented: false); }
            catch (InvalidOperationException) { consentBlocked = true; }
            var consentPayload = ManagedRunnerLogic.BuildSystemRunnerPayload(demucsCli, consented: true);
            Check(consentBlocked && !consentPayload.ContainsKey("id") && consentPayload["executable"]?.GetValue<string>() == demucsCli.SystemExecutable, "BuildSystemRunnerPayload gates consent and omits id");
            bool deformerNoCkptBlocked = false;
            try { ManagedRunnerLogic.BuildSystemRunnerPayload(deformerM with { CheckpointPath = null }, consented: true); }
            catch (InvalidOperationException) { deformerNoCkptBlocked = true; }
            Check(deformerNoCkptBlocked, "BuildSystemRunnerPayload requires checkpoint for DeFormer");
            Check(ManagedRunnerLogic.IsLibraryWarningLine("foo.py:1: UserWarning: noisy") && !ManagedRunnerLogic.IsLibraryWarningLine("패키지 내려받는 중…"), "IsLibraryWarningLine filters warnings only");

            // Real C ABI stale-registration check: saving a detected runner with no explicit id
            // preserves a concurrently saved manual runner on both direct and consent routes.
            string staleRegistry = Path.Combine(root, "stale-runners", "stem_runners.json");
            using (var coreA = new AfterTakeCoreClient(new { output = "headless", stem_runners_path = staleRegistry }))
            using (var coreB = new AfterTakeCoreClient(new { output = "headless", stem_runners_path = staleRegistry }))
            {
                var manualSep = new JsonObject
                {
                    ["id"] = "audio-separator",
                    ["name"] = audioSep.Name,
                    ["executable"] = "C:\\manual\\my-sep.exe",
                    ["args"] = new JsonArray("--output_dir", "{output_dir}", "{input}"),
                    ["sample_locked"] = "auto",
                    ["timeout_seconds"] = 900,
                };
                coreB.SaveStemRunner(manualSep);
                coreA.SaveStemRunner(ManagedRunnerLogic.BuildSystemRunnerPayload(audioSep, consented: false));
                var sepRows = (coreA.ListStemRunners()["runners"] as JsonArray)!;
                Check(sepRows.Count == 2
                    && sepRows.Any(n => n?["id"]?.GetValue<string>() == "audio-separator" && n?["executable"]?.GetValue<string>() == "C:\\manual\\my-sep.exe")
                    && sepRows.Any(n => n?["id"]?.GetValue<string>() != "audio-separator" && n?["executable"]?.GetValue<string>() == audioSep.SystemExecutable),
                    "Direct system registration preserves concurrent manual audio-separator");

                var manualDemucs = new JsonObject
                {
                    ["id"] = "demucs-cli",
                    ["name"] = demucsCli.Name,
                    ["executable"] = "C:\\manual\\my-demucs.exe",
                    ["args"] = new JsonArray("-n", "htdemucs_ft", "-o", "{output_dir}", "{input}"),
                    ["sample_locked"] = "auto",
                    ["timeout_seconds"] = 900,
                };
                coreB.SaveStemRunner(manualDemucs);
                coreA.SaveStemRunner(ManagedRunnerLogic.BuildSystemRunnerPayload(demucsCli, consented: true));
                var allRows = (coreA.ListStemRunners()["runners"] as JsonArray)!;
                Check(allRows.Count == 4
                    && allRows.Any(n => n?["id"]?.GetValue<string>() == "demucs-cli" && n?["executable"]?.GetValue<string>() == "C:\\manual\\my-demucs.exe")
                    && allRows.Any(n => n?["id"]?.GetValue<string>() != "demucs-cli" && n?["executable"]?.GetValue<string>() == demucsCli.SystemExecutable),
                    "Consented system registration preserves concurrent manual demucs-cli");
            }

            string managedDeformerExe = Path.Combine(customRunnersRoot, "_venvs", "deformer", "Scripts", "deformer-separate.exe");
            string customDeformerExe = Path.Combine(root, "elsewhere", "deformer-separate.exe");
            Check(StemTimeEstimator.IsManagedDeFormerExecutable(managedDeformerExe, k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : null), "IsManagedDeFormerExecutable matches managed venv");
            Check(!StemTimeEstimator.IsManagedDeFormerExecutable(customDeformerExe, k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : null), "IsManagedDeFormerExecutable rejects external path");

            // Meta Stem Fission: MIT, unverified training audio, strict sample lock, its own estimates.
            string stemFissionJson = """
                {
                  "runners": [
                    {
                      "id": "stem-fission-small",
                      "name": "Stem Fission v1-Small 4스템 (MIT)",
                      "stems_label": "스템",
                      "code_license": "MIT",
                      "weights_license": "MIT (Meta / PupuM2D 고지 포함 · 학습 음원 미확인)",
                      "license_tier": "unverified",
                      "non_commercial_only": false,
                      "approx_size_mb": 2900,
                      "venv_group": "stem-fission",
                      "entrypoint": "aftertake-stem-fission",
                      "terms_url": "https://huggingface.co/facebook/stem-fission",
                      "source_url": "https://github.com/facebookresearch/stem-fission",
                      "summary": "요약",
                      "sample_locked": "require",
                      "installed": false,
                      "checkpoints": [],
                      "default_args": ["--weights-dir", "C:\\runners\\checkpoints\\stem-fission", "--model", "v1-Small", "--mode", "four", "--quality", "medium", "--device", "auto", "{input}", "--output-dir", "{output_dir}"]
                    },
                    {
                      "id": "stem-fission-large-vocals",
                      "name": "Stem Fission v1-Large 보컬 전용 2스템 (MIT)",
                      "stems_label": "스템",
                      "code_license": "MIT",
                      "weights_license": "MIT (Meta / PupuM2D 고지 포함 · 학습 음원 미확인)",
                      "license_tier": "unverified",
                      "non_commercial_only": false,
                      "approx_size_mb": 2900,
                      "venv_group": "stem-fission",
                      "entrypoint": "aftertake-stem-fission",
                      "terms_url": "https://huggingface.co/facebook/stem-fission",
                      "source_url": "https://github.com/facebookresearch/stem-fission",
                      "summary": "요약",
                      "sample_locked": "require",
                      "installed": false,
                      "checkpoints": [],
                      "default_args": ["--weights-dir", "C:\\runners\\checkpoints\\stem-fission", "--model", "v1-Large", "--mode", "pair", "--quality", "medium", "--device", "auto", "{input}", "--output-dir", "{output_dir}"]
                    }
                  ]
                }
                """;
            var stemFission = ManagedRunnerLogic.ParseRunnerList(stemFissionJson);
            Check(stemFission.Count == 2
                && stemFission.All(r => !r.IsRestricted && !r.KindIsDeFormer && r.SampleLocked == "require" && r.LicenseTier == "unverified"),
                "Stem Fission runners parse as unrestricted, strict sample lock, not DeFormer");
            Check(ManagedRunnerLogic.BuildInstallArgs(stemFission[0], acceptNonCommercial: false, _ => "1").SequenceEqual(["stems-runner-install", "stem-fission-small", "--accept-terms"]),
                "Stem Fission install needs no noncommercial consent");
            Check(StemEstimateTarget.FromCustomRunner(stemFission[0].Id, stemFission[0].Name, stemFission[0].Entrypoint, stemFission[0].DefaultArgs) == StemEstimateTarget.StemFissionSmall
                && StemEstimateTarget.FromCustomRunner(stemFission[1].Id, stemFission[1].Name, stemFission[1].Entrypoint, stemFission[1].DefaultArgs) == StemEstimateTarget.StemFissionLargeVocals
                && StemEstimateTarget.FromCustomRunner("large", "Mine", "aftertake-stem-fission.exe", ["--model", "v1-Small"]) == StemEstimateTarget.StemFissionSmall,
                "FromCustomRunner tells the Stem Fission models apart by --model");
            var sfSmallCpu = StemTimeEstimator.Estimate(StemEstimateTarget.StemFissionSmall, 200.0, "fast", isManagedRunner: true);
            var sfLargeCpu = StemTimeEstimator.Estimate(StemEstimateTarget.StemFissionLargeVocals, 200.0, "fast", isManagedRunner: true);
            Check((sfSmallCpu.MinSeconds, sfSmallCpu.MaxSeconds) == (240, 360) && (sfLargeCpu.MinSeconds, sfLargeCpu.MaxSeconds) == (1200, 2040), "Stem Fission CPU estimates match the Mac");
            Check(StemTimeEstimator.Estimate(StemEstimateTarget.StemFissionSmall, 200.0, "precise", isManagedRunner: true) == sfSmallCpu, "Stem Fission estimate ignores the app's quality setting");
            Check(StemTimeEstimator.Estimate(StemEstimateTarget.StemFissionSmall, 200.0, "fast", isManagedRunner: true, useCudaGpu: true).MaxSeconds < sfSmallCpu.MinSeconds
                && StemTimeEstimator.Estimate(StemEstimateTarget.StemFissionLargeVocals, 200.0, "fast", isManagedRunner: true, useCudaGpu: true).MaxSeconds < sfLargeCpu.MinSeconds,
                "Stem Fission CUDA estimates are faster than CPU");
            string managedStemFissionExe = Path.Combine(customRunnersRoot, "_venvs", "stem-fission", "Scripts", "aftertake-stem-fission.exe");
            Func<string, string?> runnersEnv = k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : null;
            Check(StemTimeEstimator.IsManagedStemFissionExecutable(managedStemFissionExe, runnersEnv) && StemTimeEstimator.IsManagedRunnerExecutable(managedStemFissionExe, runnersEnv)
                && StemTimeEstimator.IsManagedRunnerExecutable(managedDeformerExe, runnersEnv) && !StemTimeEstimator.IsManagedDeFormerExecutable(managedStemFissionExe, runnersEnv)
                && !StemTimeEstimator.IsManagedRunnerExecutable(customDeformerExe, runnersEnv),
                "IsManagedRunnerExecutable covers the DeFormer and Stem Fission venvs only");

            // CUDA accelerator metadata, upgrade hint state, ETA speedup, and receipt fallback.
            string cudaCatalogJson = """
                {
                  "runners": [
                    {
                      "id": "deformer-m",
                      "name": "DeFormer-M",
                      "stems_label": "12 stems",
                      "code_license": "CC-BY-NC-4.0",
                      "weights_license": "CC-BY-NC-4.0",
                      "license_tier": "author_restricted",
                      "non_commercial_only": true,
                      "approx_size_mb": 4100,
                      "venv_group": "deformer",
                      "entrypoint": "deformer-separate",
                      "terms_url": "https://huggingface.co/facebook/DeFormer",
                      "source_url": "https://github.com/facebookresearch/DeFormer",
                      "summary": "summary",
                      "sample_locked": "off",
                      "installed": true,
                      "partial": false,
                      "registered": true,
                      "registered_id": "deformer-m",
                      "executable": "C:\\runners\\_venvs\\deformer\\Scripts\\deformer-separate.exe",
                      "checkpoint_path": "C:\\runners\\checkpoints\\deformer_m.pt",
                      "default_args": ["--ckpt", "x", "{input}", "-o", "{output_dir}"],
                      "installed_bytes": 104857600,
                      "installed_at": "2026-12-28T00:00:00Z",
                      "system_executable": null,
                      "accelerator": "cpu",
                      "available_accelerator": "cuda",
                      "gpu_name": "RTX 4070"
                    },
                    {
                      "id": "audio-separator",
                      "name": "audio-separator",
                      "stems_label": "2-6+",
                      "code_license": "MIT",
                      "weights_license": "varies",
                      "license_tier": "unverified",
                      "non_commercial_only": false,
                      "approx_size_mb": 4400,
                      "venv_group": "audio-separator",
                      "entrypoint": "audio-separator",
                      "terms_url": "https://github.com/nomadkaraoke/python-audio-separator",
                      "source_url": "https://github.com/nomadkaraoke/python-audio-separator",
                      "summary": "summary",
                      "sample_locked": "auto",
                      "installed": true,
                      "partial": false,
                      "registered": true,
                      "registered_id": "audio-separator",
                      "executable": "C:\\runners\\_venvs\\audio-separator\\Scripts\\audio-separator.exe",
                      "checkpoint_path": null,
                      "default_args": ["--output_dir", "{output_dir}", "{input}"],
                      "installed_bytes": 104857600,
                      "installed_at": "2026-12-28T00:00:00Z",
                      "system_executable": null,
                      "accelerator": "cuda",
                      "available_accelerator": "cuda",
                      "gpu_name": "RTX 4070"
                    }
                  ]
                }
                """;
            var cudaCatalog = ManagedRunnerLogic.ParseRunnerList(cudaCatalogJson);
            Check(cudaCatalog[0].CanUpgradeToCuda && !cudaCatalog[0].UsesCuda && cudaCatalog[0].GpuName == "RTX 4070", "CPU install on CUDA host exposes CanUpgradeToCuda");
            Check(cudaCatalog[1].UsesCuda && !cudaCatalog[1].CanUpgradeToCuda, "CUDA install exposes UsesCuda and hides upgrade flag");
            Check(StemTimeEstimator.IsCudaManagedRunner(cudaCatalog[1].Executable, cudaCatalog), "IsCudaManagedRunner matches CUDA runner list");
            Check(!StemTimeEstimator.IsCudaManagedRunner(cudaCatalog[0].Executable, cudaCatalog), "IsCudaManagedRunner rejects CPU runner list");
            string receiptsDir = Directory.CreateDirectory(Path.Combine(customRunnersRoot, "receipts")).FullName;
            File.WriteAllText(Path.Combine(receiptsDir, "00-corrupt.json"), "{broken");
            File.WriteAllText(
                Path.Combine(receiptsDir, "deformer-m.json"),
                $$"""{"executable": {{System.Text.Json.JsonSerializer.Serialize(managedDeformerExe)}}, "accelerator": "cuda"}""");
            Check(StemTimeEstimator.IsCudaManagedRunner(managedDeformerExe, null, k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : null), "IsCudaManagedRunner reads receipt fallback past corrupt sibling");
            Check(!StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, ["--device", "cpu", "{input}", "-o", "{output_dir}"], null, k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : null), "EffectiveCudaGpu disables CUDA ETA when --device cpu is set");
            Check(StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, ["-o", "{output_dir}", "{input}"], null, k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : null), "EffectiveCudaGpu enables CUDA ETA by default for CUDA receipt");
            foreach (string cpu in new[] { "cpu", " CPU " })
            {
                Func<string, string?> cpuEnv = k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : k == "AFTERTAKE_RUNNER_DEVICE" ? cpu : null;
                Check(!StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, ["--device", "auto", "{input}"], null, cpuEnv)
                    && !StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, ["--device=AUTO", "{input}"], null, cpuEnv)
                    && !StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, ["{input}"], null, cpuEnv)
                    && !StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, null, null, cpuEnv), $"AFTERTAKE_RUNNER_DEVICE='{cpu}' disables CUDA ETA where the runner picks the device");
                Check(StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, ["--device", "cuda", "{input}"], null, cpuEnv), $"AFTERTAKE_RUNNER_DEVICE='{cpu}' leaves an explicit --device cuda alone");
            }
            Check(StemTimeEstimator.EffectiveCudaGpu(managedDeformerExe, ["--device", "auto"], null, k => k == "AFTERTAKE_RUNNER_ROOT" ? customRunnersRoot : k == "AFTERTAKE_RUNNER_DEVICE" ? "cuda" : null),
                "AFTERTAKE_RUNNER_DEVICE=cuda keeps the CUDA ETA");
            Check(StemTimeEstimator.Estimate(StemEstimateTarget.DeformerM, 180.0, "fast", isManagedRunner: true, useCudaGpu: true).MaxSeconds
                < StemTimeEstimator.Estimate(StemEstimateTarget.DeformerM, 180.0, "fast", isManagedRunner: true, useCudaGpu: false).MinSeconds,
                "DeFormer-M CUDA estimate is faster than CPU");
            Check(StemTimeEstimator.Estimate(StemEstimateTarget.DeformerS, 180.0, "fast", isManagedRunner: true, useCudaGpu: true).MaxSeconds
                < StemTimeEstimator.Estimate(StemEstimateTarget.DeformerS, 180.0, "fast", isManagedRunner: true, useCudaGpu: false).MinSeconds,
                "DeFormer-S CUDA estimate is faster than CPU");
            Check(StemTimeEstimator.Estimate(StemEstimateTarget.DemucsCli, 180.0, "fast", useCudaGpu: true).MaxSeconds
                < StemTimeEstimator.Estimate(StemEstimateTarget.DemucsCli, 180.0, "fast", useCudaGpu: false).MinSeconds,
                "Demucs CUDA estimate is faster than CPU");
            Check(StemTimeEstimator.Estimate(StemEstimateTarget.AudioSeparator, 180.0, "fast", useCudaGpu: true).MaxSeconds
                < StemTimeEstimator.Estimate(StemEstimateTarget.AudioSeparator, 180.0, "fast", useCudaGpu: false).MinSeconds,
                "audio-separator CUDA estimate is faster than CPU");

            // Welcome thank-you alert fires once only after genuine initial Library tour.
            var welcomePrefs = new AppPreferences { WelcomeThankYouPending = false, WelcomeThankYouSeen = false };
            string welcomePath = Path.Combine(root, "welcome-prefs.json");
            welcomePrefs.Save(welcomePath);
            var loadedWelcome = AppPreferences.Load(welcomePath);
            Check(!loadedWelcome.WelcomeThankYouPending && !loadedWelcome.WelcomeThankYouSeen, "Welcome flags roundtrip false");
            var welcomeTour = new OnboardingLogic(loadedWelcome, false);
            welcomeTour.ArmWelcomeThankYou();
            loadedWelcome.Save(welcomePath);
            var reloadedWelcome = AppPreferences.Load(welcomePath);
            Check(reloadedWelcome.WelcomeThankYouPending && !reloadedWelcome.WelcomeThankYouSeen, "Welcome pending survives relaunch");
            var replayTour = new OnboardingLogic(reloadedWelcome, false);
            Check(replayTour.Start(library: true, replay: true), "Replay library tour starts");
            replayTour.Skip();
            Check(!replayTour.TakeWelcomeThankYouReady() && reloadedWelcome.WelcomeThankYouPending && !reloadedWelcome.WelcomeThankYouSeen,
                "Replaying library tour never fires or clears pending welcome");
            var firstTour = new OnboardingLogic(reloadedWelcome, false);
            reloadedWelcome.LibraryTourSeen = false;
            Check(firstTour.Start(library: true, replay: false), "Initial library tour starts");
            firstTour.Skip();
            Check(firstTour.TakeWelcomeThankYouReady() && !firstTour.TakeWelcomeThankYouReady()
                && !reloadedWelcome.WelcomeThankYouPending && reloadedWelcome.WelcomeThankYouSeen,
                "Initial library tour fires welcome once and marks seen");
            var disablePrefs = new AppPreferences();
            var disableTour = new OnboardingLogic(disablePrefs, false);
            disableTour.ArmWelcomeThankYou();
            disableTour.Start(library: true, replay: false);
            disableTour.DisableAll();
            Check(!disableTour.TakeWelcomeThankYouReady() && !disablePrefs.WelcomeThankYouPending,
                "DisableAll clears pending welcome without showing");
            var upgradePrefs = new AppPreferences { LastSeenReleaseNotesVersion = "0.2.0" };
            var upgradeTour = new OnboardingLogic(upgradePrefs, false);
            upgradeTour.ArmWelcomeThankYou();
            Check(!upgradePrefs.WelcomeThankYouPending,
                "Prior release notes version blocks welcome arming on upgrade");

            // One-time feedback tip callout policy & JSON round-trip.
            string tipPath = Path.Combine(root, "feedback-tip-prefs.json");
            var tipPrefs = new AppPreferences { OnboardingSkipped = true, FeedbackTipSeen = false };
            tipPrefs.Save(tipPath);
            var loadedTip = AppPreferences.Load(tipPath);
            Check(!loadedTip.FeedbackTipSeen, "FeedbackTipSeen roundtrips false");
            var tipTour = new OnboardingLogic(loadedTip, false);
            Check(tipTour.ShouldShowFeedbackTip(modalOpen: false, firstLaunchPending: false),
                "Feedback tip shows for existing users even when onboarding is skipped");
            Check(!tipTour.ShouldShowFeedbackTip(modalOpen: true, firstLaunchPending: false),
                "Feedback tip waits while a modal dialog is open");
            Check(!tipTour.ShouldShowFeedbackTip(modalOpen: false, firstLaunchPending: true),
                "Feedback tip waits while first-launch setup is pending");
            var pendingWelcomeTipPrefs = new AppPreferences { WelcomeThankYouPending = true };
            Check(!new OnboardingLogic(pendingWelcomeTipPrefs, false).ShouldShowFeedbackTip(modalOpen: false, firstLaunchPending: false),
                "Feedback tip waits while welcome thank-you is pending");
            Check(!new OnboardingLogic(new AppPreferences(), true).ShouldShowFeedbackTip(modalOpen: false, firstLaunchPending: false),
                "Feedback tip suppressed in test/self-check runs");
            var tourOpenTip = new OnboardingLogic(new AppPreferences(), false);
            tourOpenTip.Start(library: true, replay: false);
            Check(!tourOpenTip.ShouldShowFeedbackTip(modalOpen: false, firstLaunchPending: false),
                "Feedback tip waits while spotlight tour is open");
            Check(tipTour.DismissFeedbackTip() && !tipTour.DismissFeedbackTip(),
                "DismissFeedbackTip transitions once");
            loadedTip.Save(tipPath);
            var reloadedTip = AppPreferences.Load(tipPath);
            Check(reloadedTip.FeedbackTipSeen
                && !new OnboardingLogic(reloadedTip, false).ShouldShowFeedbackTip(modalOpen: false, firstLaunchPending: false),
                "FeedbackTipSeen roundtrips true and suppresses future display");

            // FeedbackClient allowlist, validation, diagnostics toggle and mocked transport.
            Check(FeedbackClient.IsAllowedEndpoint(FeedbackClient.DefaultEndpointUrl), "Default feedback endpoint allowed");
            Check(!FeedbackClient.IsAllowedEndpoint("http://justd2veloper.com/api/aftertake/feedback"), "HTTP feedback endpoint rejected");
            Check(!FeedbackClient.IsAllowedEndpoint("https://example.com/api/aftertake/feedback"), "Foreign feedback host rejected");
            Check(!FeedbackClient.IsAllowedEndpoint("https://user:pass@justd2veloper.com/api/aftertake/feedback"), "Userinfo feedback URL rejected");
            Check(!FeedbackClient.IsAllowedEndpoint("https://justd2veloper.com:8443/api/aftertake/feedback"), "Non-default port feedback URL rejected");
            Check(!FeedbackClient.IsAllowedEndpoint("https://justd2veloper.com/api/aftertake/feedback?x=1"), "Query feedback URL rejected");
            Check(FeedbackClient.IsAllowedEndpoint("http://127.0.0.1:8787/api/aftertake/feedback", allowLoopbackHttp: true), "Loopback HTTP allowed in tests");
            Check(!FeedbackClient.Validate("  1234 ", ""), "Short feedback message rejected");
            Check(FeedbackClient.Validate("12345", ""), "5-char feedback message accepted");
            Check(FeedbackClient.Validate("line1\nline2", ""), "Multiline feedback message accepted");
            Check(!FeedbackClient.Validate("hello\0world", ""), "NUL feedback message rejected");
            Check(!FeedbackClient.Validate("valid message", new string('a', 201)), "Overlong feedback contact rejected");
            Check(!FeedbackClient.Validate("valid message", "a\r\nb"), "CRLF feedback contact rejected");
            Check(!FeedbackClient.Validate("valid message", "a\nb"), "LF feedback contact rejected");
            var diagPayload = FeedbackClient.CreatePayload(FeedbackCategory.Bug, "  UI bug  ", " a@b.com ", includeDiagnostics: true, appVersion: "0.2.1", appBuild: 3, osVersion: "Windows 10.0.26100", locale: "ko");
            var noDiagPayload = FeedbackClient.CreatePayload(FeedbackCategory.Feature, "More presets", "  ", includeDiagnostics: false, appVersion: "0.2.1", appBuild: 3, osVersion: "Windows 10.0.26100", locale: "en");
            Check(diagPayload is { SchemaVersion: 1, Category: "bug", Message: "UI bug", Contact: "a@b.com", AppVersion: "0.2.1", AppBuild: "3", Platform: "windows", OsVersion: "Windows 10.0.26100", Locale: "ko" }, "Diagnostics payload populated");
            Check(noDiagPayload is { Contact: null, AppVersion: null, AppBuild: null, Platform: null, OsVersion: null, Locale: null }, "No-diagnostics payload omits metadata");
            var koPayload = FeedbackClient.CreatePayload(FeedbackCategory.Bug, new string('가', 3000), null, includeDiagnostics: false);
            var emojiPayload = FeedbackClient.CreatePayload(FeedbackCategory.Bug, string.Concat(Enumerable.Repeat("😀", 4000)), new string('가', 200), includeDiagnostics: true, appVersion: "0.2.1", appBuild: 3, osVersion: "Windows 10.0.26100", locale: "ko");
            Check(koPayload is not null && FeedbackClient.FitsPayloadBudget(koPayload) && FeedbackClient.SerializeUtf8(koPayload).Length < 10000, "Korean 3000 chars serialized as raw UTF-8 under 10 KB");
            byte[] emojiBytes = emojiPayload is null ? [] : FeedbackClient.SerializeUtf8(emojiPayload);
            bool emojiRoundTrip = false;
            if (emojiPayload is not null && emojiBytes.Length < 20000)
            {
                using var doc = JsonDocument.Parse(emojiBytes);
                var r = doc.RootElement;
                emojiRoundTrip = r.GetProperty("schema_version").GetInt32() == 1
                    && r.GetProperty("category").GetString() == "bug"
                    && r.GetProperty("message").GetString() == emojiPayload.Message
                    && r.GetProperty("contact").GetString() == emojiPayload.Contact
                    && r.GetProperty("app_version").GetString() == "0.2.1"
                    && r.GetProperty("app_build").GetString() == "3"
                    && r.GetProperty("platform").GetString() == "windows"
                    && r.GetProperty("os_version").GetString() == "Windows 10.0.26100"
                    && r.GetProperty("locale").GetString() == "ko";
            }
            Check(emojiPayload is not null && FeedbackClient.FitsPayloadBudget(emojiPayload) && emojiRoundTrip, "4000 emoji + 200 Hangul fits 24 KiB budget and round-trips");
            var escapedPayload = new FeedbackPayload(1, "bug", "quote \" slash \\ nl \n tab \t cr \r ctrl \u0001", "c@d.example", null, null, null, null, null);
            using (var escapedDoc = JsonDocument.Parse(FeedbackClient.SerializeUtf8(escapedPayload)))
            {
                var er = escapedDoc.RootElement;
                Check(er.GetProperty("message").GetString() == escapedPayload.Message
                    && er.GetProperty("contact").GetString() == "c@d.example",
                    "Custom UTF-8 JSON serializer escapes special and control characters cleanly");
            }
            string copiedDraft = FeedbackClient.PublicCopyText("Bug Report", "UI bug", true, "AfterTake v0.2.1");
            Check(copiedDraft.Contains("UI bug") && copiedDraft.Contains("AfterTake v0.2.1") && !copiedDraft.Contains("a@b.com") && !copiedDraft.Contains("Contact:"), "PublicCopyText excludes contact");
            var captureHandler = new StubFeedbackHandler(HttpStatusCode.Created, """{"ok":true,"id":"win-1"}""");
            using (var okClient = new HttpClient(captureHandler))
            {
                var okRes = FeedbackClient.SubmitAsync(noDiagPayload!, httpClient: okClient).GetAwaiter().GetResult();
                Check(okRes is { Status: FeedbackSubmitStatus.Sent, Id: "win-1" }, "Feedback 201 ok");
                string ua = captureHandler.LastRequest?.Headers.UserAgent.ToString() ?? "";
                string lang = captureHandler.LastRequest?.Headers.AcceptLanguage.ToString() ?? "";
                Check(ua == FeedbackClient.UserAgent && lang == FeedbackClient.AcceptLanguage, "Fixed User-Agent and Accept-Language headers");
                string rawBody = captureHandler.LastBody ?? "";
                Check(!rawBody.Contains("\"app_version\"") && !rawBody.Contains("\"app_build\"") && !rawBody.Contains("\"platform\"")
                    && !rawBody.Contains("\"os_version\"") && !rawBody.Contains("\"locale\"") && !rawBody.Contains("\"contact\""),
                    "No-diagnostics JSON omits null keys");
            }
            using (var fakeOkClient = new HttpClient(new StubFeedbackHandler(HttpStatusCode.OK, """{"ok":false}""")))
            {
                var fakeRes = FeedbackClient.SubmitAsync(diagPayload!, httpClient: fakeOkClient).GetAwaiter().GetResult();
                Check(fakeRes.Status == FeedbackSubmitStatus.ServerError, "Feedback 200 ok=false rejected");
            }
            using (var tooLargeClient = new HttpClient(new StubFeedbackHandler(HttpStatusCode.RequestEntityTooLarge, """{"ok":false}""")))
            {
                var largeRes = FeedbackClient.SubmitAsync(diagPayload!, httpClient: tooLargeClient).GetAwaiter().GetResult();
                Check(largeRes.Status == FeedbackSubmitStatus.PayloadTooLarge, "Feedback 413 mapped to PayloadTooLarge");
            }
            var hugeHandler = new StubFeedbackHandler(HttpStatusCode.OK, "{}");
            using (var hugeBodyClient = new HttpClient(hugeHandler))
            {
                // Passes the 4,000-rune validation check, yet JSON-escaped control chars exceed the 24 KiB wire budget.
                var hugePayload = new FeedbackPayload(1, "bug", new string('\u0001', 4000), new string('\u0002', 200), null, null, null, null, null);
                var hugeRes = FeedbackClient.SubmitAsync(hugePayload, httpClient: hugeBodyClient).GetAwaiter().GetResult();
                Check(hugeRes.Status == FeedbackSubmitStatus.PayloadTooLarge && hugeHandler.Calls == 0, "Oversized feedback rejected pre-send without calling handler");
            }
            var hugeStream = new OversizedCountingStream(64 * 1024);
            using (var streamClient = new HttpClient(new StubFeedbackHandler(HttpStatusCode.OK, streamContent: hugeStream)))
            {
                var streamRes = FeedbackClient.SubmitAsync(diagPayload!, httpClient: streamClient).GetAwaiter().GetResult();
                Check(streamRes.Status == FeedbackSubmitStatus.NetworkError && hugeStream.BytesRead < 16384, "Oversized streaming response aborts cleanly");
            }
            using (var limitClient = new HttpClient(new StubFeedbackHandler(HttpStatusCode.TooManyRequests, """{"ok":false}""")))
            {
                var limitRes = FeedbackClient.SubmitAsync(diagPayload!, httpClient: limitClient).GetAwaiter().GetResult();
                Check(limitRes.Status == FeedbackSubmitStatus.RateLimited, "Feedback 429 rate limited");
            }
            using (var downClient = new HttpClient(new StubFeedbackHandler(HttpStatusCode.ServiceUnavailable, """{"ok":false}""")))
            {
                var downRes = FeedbackClient.SubmitAsync(diagPayload!, httpClient: downClient).GetAwaiter().GetResult();
                Check(downRes.Status == FeedbackSubmitStatus.ServerError, "Feedback 503 server error");
            }
            using (var netClient = new HttpClient(new StubFeedbackHandler(fail: true)))
            {
                var netRes = FeedbackClient.SubmitAsync(diagPayload!, httpClient: netClient).GetAwaiter().GetResult();
                Check(netRes.Status == FeedbackSubmitStatus.NetworkError, "Feedback network error");
            }
        }
        finally { Directory.Delete(root, true); }
    }

    private sealed class OversizedCountingStream(int totalBytes) : Stream
    {
        public int BytesRead { get; private set; }
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => BytesRead; set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override int Read(byte[] buffer, int offset, int count)
        {
            int left = totalBytes - BytesRead;
            if (left <= 0) return 0;
            int n = Math.Min(count, Math.Min(left, 2048));
            Array.Fill(buffer, (byte)'x', offset, n);
            BytesRead += n;
            return n;
        }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    private sealed class StubFeedbackHandler(HttpStatusCode status = HttpStatusCode.OK, string body = "{}", bool fail = false, Stream? streamContent = null) : HttpMessageHandler
    {
        public int Calls { get; private set; }
        public HttpRequestMessage? LastRequest { get; private set; }
        public string? LastBody { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Calls++;
            LastRequest = request;
            LastBody = request.Content is null ? null : await request.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
            if (fail) throw new HttpRequestException("offline");
            HttpContent content = streamContent is not null
                ? new StreamContent(streamContent)
                : new StringContent(body, Encoding.UTF8, "application/json");
            return new HttpResponseMessage(status) { Content = content };
        }
    }
}
