using System;
using System.IO;
using System.Linq;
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

            // ReleaseNotesCatalog launch policy
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", null, hasExistingUserHistory: false, isShowingFirstLaunchLanguage: false, suppressed: false).Kind == ReleaseNotesLaunchKind.RecordSilently, "Fresh install records release notes silently");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", null, hasExistingUserHistory: true, isShowingFirstLaunchLanguage: false, suppressed: false) is { Kind: ReleaseNotesLaunchKind.PresentAndRecord, Version: "0.2.0" }, "Existing user upgrading from 0.1.0 sees 0.2.0 notes");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", "0.2.0", hasExistingUserHistory: true, isShowingFirstLaunchLanguage: false, suppressed: false).Kind == ReleaseNotesLaunchKind.None, "Same version skips release notes");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", "0.1.0", hasExistingUserHistory: true, isShowingFirstLaunchLanguage: false, suppressed: true).Kind == ReleaseNotesLaunchKind.None, "Suppressed test/self-check never shows release notes");
            Check(ReleaseNotesCatalog.EvaluateLaunch("0.2.0", "0.1.0", hasExistingUserHistory: true, isShowingFirstLaunchLanguage: true, suppressed: false).Kind == ReleaseNotesLaunchKind.PresentAndRecord, "Upgrading with seen version shows notes");
            Check(ReleaseNotesCatalog.CompareVersions("0.10.0", "0.2.0") > 0 && ReleaseNotesCatalog.HasNotes("v0.2.0") && !ReleaseNotesCatalog.HasNotes("9.9.9"), "ReleaseNotesCatalog version helpers");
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
        }
        finally { Directory.Delete(root, true); }
    }
}
