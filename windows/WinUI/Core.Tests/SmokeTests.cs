using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using AfterTake.Core;

namespace AfterTake.Core.Tests;

// What --ui-smoke may touch and what its result means (Core/SmokeReport.cs), and the user's folders
// (Core/UserFolders.cs). The walk itself needs a window: .github/workflows/windows-core.yml runs it.
internal static partial class Program
{
    private static void SmokeTests()
    {
        Console.WriteLine("the window smoke run");
        SoundOutput();
        OnlyInItsOwnFolder();
        EveryPlaceIsInTheRun();
        WhatAResultMeans();
        FoldersOfTheUser();
    }

    private static void SoundOutput()
    {
        Check(new[] { null, "", "device", "speakers", "headless" }.All(v => AudioOutputs.Resolve(v) == "device"), "the sound goes to the device unless a test says otherwise");
        Check(AudioOutputs.Resolve("headless_clocked") == "headless_clocked" && AudioOutputs.Resolve(" headless_clocked ") == "headless_clocked",
            "a test can play into nothing at the real speed");
    }

    private static void OnlyInItsOwnFolder()
    {
        string temp = Path.GetFullPath(Path.GetTempPath()), run = Path.Combine(temp, "aftertake-ui-smoke-1");
        string home = Path.GetFullPath(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
        (string? Root, string? Problem) Ask(string? projects, string? preferences, string? crashLog, params string?[] temps)
        {
            var env = new Dictionary<string, string?>
            {
                ["AFTERTAKE_PROJECTS"] = projects, ["AFTERTAKE_PREFERENCES"] = preferences, ["AFTERTAKE_CRASH_LOG"] = crashLog,
            };
            return SmokeIsolation.Root(name => env[name], temps.Length == 0 ? [temp, null, " "] : temps);
        }
        string projects = Path.Combine(run, "projects"), preferences = Path.Combine(run, "preferences.json"), log = Path.Combine(run, "crash.log");

        Check(Ask(projects, preferences, log) is { Root: { } root, Problem: null } && root == run, "a run's own folder under the temporary one is taken");
        Check(Ask(projects, preferences, log, temp.TrimEnd(Path.DirectorySeparatorChar)).Root == run, "with or without the last separator");
        foreach (var (what, answer) in new[]
                 {
                     ("no projects folder", Ask(null, preferences, log)), ("no preferences file", Ask(projects, "", log)), ("no crash log", Ask(projects, preferences, " ")),
                     ("a relative path", Ask("projects", preferences, log)),
                     ("the user's own projects", Ask(Path.Combine(home, "Music", "AfterTake"), preferences, log)),
                     ("a path that climbs out of it", Ask(Path.Combine(run, "..", "..", "AfterTake"), preferences, log)),
                     ("the temporary folder itself", Ask(temp, preferences, log)),
                     ("a file right in the temporary folder", Ask(projects, preferences, Path.Combine(temp, "crash.log"))),
                     ("two folders", Ask(projects, Path.Combine(temp, "another-run", "preferences.json"), log)),
                     ("a folder that only starts like the temporary one", Ask(temp.TrimEnd(Path.DirectorySeparatorChar) + "-mine" + Path.DirectorySeparatorChar + "a" + Path.DirectorySeparatorChar + "b", preferences, log)),
                 })
            Check(answer.Root is null && answer.Problem is { Length: > 0 }, $"refused: {what}");
    }

    private static void EveryPlaceIsInTheRun()
    {
        string run = Path.Combine(Path.GetFullPath(Path.GetTempPath()), "aftertake-smoke-places-" + Guid.NewGuid().ToString("N"));
        var places = SmokeIsolation.Places(run);
        foreach (string name in new[]
                 {
                     "APPDATA", "LOCALAPPDATA", "TEMP", "TMP", "AFTERTAKE_MODEL_CACHE", "AFTERTAKE_MCP_STATE", "AFTERTAKE_STEM_RUNNERS",
                     "AFTERTAKE_RUNNER_ROOT", "AFTERTAKE_NATIVE_CACHE",
                 })
            Check(places.Count(p => p.Name == name && p.Path.StartsWith(run + Path.DirectorySeparatorChar, StringComparison.Ordinal)) == 1, $"{name} is in the run's folder");
        string Of(string name) => places.Single(p => p.Name == name).Path;
        Check(Of("TEMP") == Of("TMP") && places.Where(p => p.Name is "TEMP" or "TMP").All(p => p.IsFolder), "TEMP and TMP are one folder, made before the walk");
        Check(places.Where(p => p.Name != "TMP").Select(p => p.Path).Distinct().Count() == places.Length - 1, "and every other place is one of its own");

        // What the app, its core and its engine ask Windows for from then on.
        if (!OperatingSystem.IsWindows()) return;
        string? temp = Environment.GetEnvironmentVariable("TEMP"), tmp = Environment.GetEnvironmentVariable("TMP");
        try
        {
            Directory.CreateDirectory(Of("TEMP"));
            Environment.SetEnvironmentVariable("TEMP", Of("TEMP"));
            Environment.SetEnvironmentVariable("TMP", Of("TMP"));
            string file = Path.GetTempFileName();
            Check(Path.TrimEndingDirectorySeparator(Path.GetTempPath()).Equals(Of("TEMP"), StringComparison.OrdinalIgnoreCase)
                  && Directory.GetFiles(Of("TEMP")).Contains(file, StringComparer.OrdinalIgnoreCase), "a temporary file of the run lands in it");
        }
        finally
        {
            Environment.SetEnvironmentVariable("TEMP", temp);
            Environment.SetEnvironmentVariable("TMP", tmp);
            if (Directory.Exists(run)) Directory.Delete(run, recursive: true);
        }
    }

    private static void WhatAResultMeans()
    {
        SmokeReport Run(Action<SmokeReport>? also = null, params string[] passed)
        {
            var report = new SmokeReport(["A", "B"]);
            foreach (string id in passed) report.Checked(id, true, "", 1);
            also?.Invoke(report);
            return report;
        }
        bool Means(SmokeReport report, SmokeStatus status, int code) => report.Status == status && report.ExitCode == code
            && (int)report.ToJson()["exit_code"]! == code;

        Check(Means(Run(null, "A", "B"), SmokeStatus.Pass, 0), "every check passed: a pass");
        Check(Means(Run(), SmokeStatus.Fail, 1) && Means(Run(null, "A"), SmokeStatus.Fail, 1), "a check that was not made is not a pass");
        Check(Means(Run(r => r.Checked("B", false, "no", 1), "A"), SmokeStatus.Fail, 1), "one failed check fails the run");
        Check(Means(Run(r => { r.Checked("B", false, "no", 1); r.Checked("B", true, "", 1); }, "A"), SmokeStatus.Fail, 1), "a failed check stays failed");
        Check(Means(Run(r => r.Unhandled("0x800F1000"), "A", "B"), SmokeStatus.Fail, 1), "an exception on the way fails a run whose checks passed");
        Check(Means(Run(r => r.Problem("timed out"), "A", "B"), SmokeStatus.Fail, 1), "a run that could not go on fails");
        Check(Means(new SmokeReport([]), SmokeStatus.Fail, 1), "a run with nothing to check is not a pass");
        Check(Means(Run(r => r.Blocked("no desktop")), SmokeStatus.BlockedEnv, 2), "no desktop before the first check: blocked");
        Check(Means(Run(r => { r.Blocked("no desktop"); r.Unhandled("boom"); }), SmokeStatus.Fail, 1), "blocked and an exception is a failure");
        Check(Throws<InvalidOperationException>(() => Run(r => r.Blocked("no desktop"), "A")), "blocked cannot be said once the app is running");
        Check(Throws<ArgumentException>(() => Run().Checked("C", true, "", 1)), "a check the run does not know is refused");

        var json = Run(r => r.Checked("B", false, "단추가 없어요", 7), "A").ToJson(new JsonObject { ["elapsed_ms"] = 12, ["theme_rgb"] = new JsonObject { ["light"] = "#FFFFFF" } });
        Check((int)json["schema_version"]! == 1 && (string)json["status"]! == "fail" && (int)json["unhandled_exceptions"]! == 0
              && (int)json["elapsed_ms"]! == 12 && (string)json["theme_rgb"]!["light"]! == "#FFFFFF", "the report holds its result and the facts of the run");
        var checks = json["checks"]!.AsArray();
        Check(checks.Count == 2 && (string)checks[1]!["id"]! == "B" && (string)checks[1]!["status"]! == "fail" && (string)checks[1]!["detail"]! == "단추가 없어요", "every check says how it went");
        Check((string)Run().ToJson()["checks"]![0]!["status"]! == "not_run", "and a check that was not made says so");
        Check(SmokeReport.Rgb(0x1C, 0x1C, 0x1E) == "#1C1C1E" && SmokeReport.Rgb(255, 255, 255) == "#FFFFFF", "colours are written as Theme.swift's are");
    }

    // Environment.GetFolderPath does not see a test run's own %APPDATA%, so the app asks UserFolders.
    private static void FoldersOfTheUser()
    {
        string? roaming = Environment.GetEnvironmentVariable("APPDATA"), local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
        try
        {
            string own = Path.Combine(Path.GetTempPath(), "aftertake-folders");
            Environment.SetEnvironmentVariable("APPDATA", Path.Combine(own, "roaming"));
            Environment.SetEnvironmentVariable("LOCALAPPDATA", Path.Combine(own, "local"));
            Check(UserFolders.Roaming == Path.Combine(own, "roaming") && UserFolders.Local == Path.Combine(own, "local"), "a test run's own folders are used");
            Environment.SetEnvironmentVariable("APPDATA", null);
            Environment.SetEnvironmentVariable("LOCALAPPDATA", null);
            Check(UserFolders.Roaming == Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData)
                  && UserFolders.Local == Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "without them, the system's");
        }
        finally
        {
            Environment.SetEnvironmentVariable("APPDATA", roaming);
            Environment.SetEnvironmentVariable("LOCALAPPDATA", local);
        }
    }

    private static bool Throws<T>(Action action) where T : Exception
    {
        try { action(); return false; }
        catch (T) { return true; }
    }
}
