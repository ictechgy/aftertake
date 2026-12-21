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
            p.Save(file);
            var loaded = AppPreferences.Load(file);
            Check(loaded.Theme == "dark" && loaded.LibrarySort == "name" && loaded.Language == "ja" && loaded.GuidesSeen.Count == 1 &&
                loaded.LibraryTourSeen && loaded.SpotlightTourSeen && loaded.LanguagePromptSeen, "Atomic replace and round trip");
            Check(File.ReadAllText(file).Contains("\"library_tour_seen\"") && Directory.GetFiles(root).Length == 1, "Wire keys and temp cleanup");
            File.WriteAllText(file, """{"theme":"blue","language":"bad","guides_seen":null}""");
            Check(AppPreferences.Load(file) is { Language: "system", Theme: "system", GuidesSeen.Count: 0 }, "Invalid settings");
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
            foreach (AiTool tool in Enum.GetValues<AiTool>())
            {
                string cmd = SetupGuideLogic.RegisterCommand(tool, SetupGuideLogic.BundledLauncher(appRoot), root);
                Check(cmd.Contains("aftertake ") && cmd.Contains("O''Brien Audio") && cmd.EndsWith("aftertake-mcp.cmd'"), tool + " quoted launcher");
            }
            Check(SetupGuideLogic.RegisterCommand(AiTool.Codex, null, root).Contains("uv run --project '"), "Development MCP command");
            var now = DateTimeOffset.UtcNow;
            Check(SetupGuideLogic.Status(file, now) == Connection.NotConnected, "Invalid receipt");
            File.WriteAllText(file, "{\"last_seen\":\"" + now.ToString("O") + "\"}");
            Check(SetupGuideLogic.Status(file, now.AddMinutes(30)) == Connection.Connected &&
                SetupGuideLogic.Status(file, now.AddSeconds(1801)) == Connection.SeenBefore, "MCP inclusive 30 minute threshold");
        }
        finally { Directory.Delete(root, true); }
    }
}
