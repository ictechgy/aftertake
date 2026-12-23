// SmokeReport.cs: what a --ui-smoke run may touch and what its result means (UiSmoke.cs walks the window).
//
// No WinUI type is used here, so Core.Tests runs all of it.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

/// <summary>Where the core's sound goes (AFTERTAKE_AUDIO_OUTPUT): the device, or a clock that plays into nothing
/// for a machine without one. Anything else is the device.</summary>
public static class AudioOutputs
{
    public const string Device = "device", HeadlessClocked = "headless_clocked";

    public static string Resolve(string? asked) => asked?.Trim() == HeadlessClocked ? HeadlessClocked : Device;
}

/// <summary>A smoke run works only in a folder made for it, so it can never open a user's projects or settings.</summary>
public static class SmokeIsolation
{
    public static readonly string[] Needed = ["AFTERTAKE_PROJECTS", "AFTERTAKE_PREFERENCES", "AFTERTAKE_CRASH_LOG"];

    /// <summary>The run's folder (the one right under a temporary folder that holds all three paths), or why there is none.</summary>
    public static (string? Root, string? Problem) Root(Func<string, string?> env, IEnumerable<string?> temporaryFolders)
    {
        string[] temps = temporaryFolders.Where(t => !string.IsNullOrWhiteSpace(t)).Select(t => Folder(t!)).Distinct().ToArray();
        string? root = null;
        foreach (string name in Needed)
        {
            string? value = env(name);
            if (string.IsNullOrWhiteSpace(value)) return (null, $"{name} is not set.");
            if (!Path.IsPathFullyQualified(value)) return (null, $"{name} is not a full path.");
            string path = Path.GetFullPath(value);
            string? temp = temps.Where(t => path.StartsWith(t, StringComparison.OrdinalIgnoreCase)).MaxBy(t => t.Length);
            if (temp is null) return (null, $"{name} is not inside a temporary folder.");
            string[] below = path[temp.Length..].Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries);
            if (below.Length < 2) return (null, $"{name} is not inside a folder made for this run.");
            string its = temp + below[0];
            if (root is not null && !root.Equals(its, StringComparison.OrdinalIgnoreCase)) return (null, "The three paths are not in one folder.");
            root = its;
        }
        return (root, null);
    }

    /// <summary>Where a run keeps what the app, its core and its engine otherwise keep for a user, temporary files included.
    /// A folder has to be there before the app looks for it; a file does not. TMP and TEMP are one folder, because
    /// Windows reads the first and some programs the second.</summary>
    public static (string Name, string Path, bool IsFolder)[] Places(string root) =>
    [
        ("APPDATA", Path.Combine(root, "smoke-appdata"), true),
        ("LOCALAPPDATA", Path.Combine(root, "smoke-localappdata"), true),
        ("TEMP", Path.Combine(root, "smoke-temp"), true),
        ("TMP", Path.Combine(root, "smoke-temp"), true),
        ("AFTERTAKE_MODEL_CACHE", Path.Combine(root, "smoke-aftertake_model_cache"), true),
        ("AFTERTAKE_RUNNER_ROOT", Path.Combine(root, "smoke-aftertake_runner_root"), true),
        ("AFTERTAKE_NATIVE_CACHE", Path.Combine(root, "smoke-aftertake_native_cache"), true),
        ("AFTERTAKE_MCP_STATE", Path.Combine(root, "smoke-mcp_seen.json"), false),
        ("AFTERTAKE_STEM_RUNNERS", Path.Combine(root, "smoke-stem_runners.json"), false),
    ];

    private static string Folder(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path)) + Path.DirectorySeparatorChar;
}

public enum SmokeStatus { Pass, Fail, BlockedEnv }

/// <summary>The result of a run. It is a pass only when every check it was to make was made and passed, and nothing
/// was thrown or logged on the way. Blocked says only that this machine has no desktop to show a window on, and
/// only before the first check: after that a failure is the app's.</summary>
public sealed class SmokeReport(IReadOnlyList<string> expected)
{
    public const int PassCode = 0, FailCode = 1, BlockedCode = 2;

    private readonly object _gate = new();
    private readonly Dictionary<string, (bool Ok, string Detail, long Ms)> _checks = new();
    private readonly List<string> _unhandled = [];
    private string? _blocked, _problem;

    public void Checked(string id, bool ok, string detail, long ms)
    {
        lock (_gate)
        {
            if (!expected.Contains(id)) throw new ArgumentException($"{id} is not one of this run's checks.", nameof(id));
            // A check that failed once has failed.
            if (_checks.TryGetValue(id, out var before) && !before.Ok) return;
            _checks[id] = (ok, detail, ms);
        }
    }

    /// <summary>An exception nobody caught, or one the app caught and wrote in its crash log.</summary>
    public void Unhandled(string what)
    {
        lock (_gate) _unhandled.Add(what);
    }

    /// <summary>The run itself could not go on (refused, timed out). A failure, never a pass.</summary>
    public void Problem(string what)
    {
        lock (_gate) _problem ??= what;
    }

    public void Blocked(string why)
    {
        lock (_gate)
        {
            if (_checks.Count > 0 || _unhandled.Count > 0) throw new InvalidOperationException("The app was already running: that is a failure, not a blocked machine.");
            _blocked = why;
        }
    }

    public SmokeStatus Status
    {
        get
        {
            lock (_gate)
            {
                if (_problem is null && _unhandled.Count == 0 && _checks.Count == 0 && _blocked is not null) return SmokeStatus.BlockedEnv;
                return _problem is null && _unhandled.Count == 0 && _blocked is null && expected.Count > 0
                    && expected.All(id => _checks.TryGetValue(id, out var check) && check.Ok) ? SmokeStatus.Pass : SmokeStatus.Fail;
            }
        }
    }

    public int ExitCode => Status switch { SmokeStatus.Pass => PassCode, SmokeStatus.BlockedEnv => BlockedCode, _ => FailCode };

    /// <summary><paramref name="facts"/> are added as they are (what was measured, what was run).</summary>
    public JsonObject ToJson(JsonObject? facts = null)
    {
        lock (_gate)
        {
            var status = Status;
            var json = new JsonObject
            {
                ["schema_version"] = 1,
                ["kind"] = "ui-smoke",
                ["status"] = status switch { SmokeStatus.Pass => "pass", SmokeStatus.BlockedEnv => "blocked_env", _ => "fail" },
                ["exit_code"] = ExitCode,
                ["checks"] = new JsonArray(expected.Select(id => (JsonNode)(_checks.TryGetValue(id, out var check)
                    ? new JsonObject { ["id"] = id, ["status"] = check.Ok ? "pass" : "fail", ["detail"] = check.Detail, ["elapsed_ms"] = check.Ms }
                    : new JsonObject { ["id"] = id, ["status"] = "not_run" })).ToArray()),
                ["unhandled_exceptions"] = _unhandled.Count,
                ["unhandled"] = new JsonArray(_unhandled.Take(20).Select(u => (JsonNode)u).ToArray()),
                ["blocked_reason"] = _blocked,
                ["problem"] = _problem,
            };
            foreach (var (key, value) in facts ?? []) json[key] = value?.DeepClone();
            return json;
        }
    }

    /// <summary>#RRGGBB, as Theme.swift's numbers are written.</summary>
    public static string Rgb(byte r, byte g, byte b) => string.Create(CultureInfo.InvariantCulture, $"#{r:X2}{g:X2}{b:X2}");
}
