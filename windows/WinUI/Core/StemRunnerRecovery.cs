// StemRunnerRecovery.cs: locates stem_runners.json and safely backs up a corrupt registry before reset.

using System;
using System.Globalization;
using System.IO;

namespace AfterTake.Core;

public static class StemRunnerRecovery
{
    public static string ResolvePath(Func<string, string?>? env = null)
    {
        env ??= Environment.GetEnvironmentVariable;
        string? overridePath = env("AFTERTAKE_STEM_RUNNERS");
        if (!string.IsNullOrWhiteSpace(overridePath))
        {
            string trimmed = overridePath.Trim();
            string home = GetHome(env);
            if (trimmed == "~") return home;
            if (trimmed.StartsWith("~/", StringComparison.Ordinal) || trimmed.StartsWith(@"~\", StringComparison.Ordinal))
                return Path.Combine(home, trimmed[2..]);
            return trimmed;
        }
        return Path.Combine(UserFolders.Roaming, "AfterTake", "stem_runners.json");
    }

    public static string BackupAndReset(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
            throw new ArgumentException("Runner registry path is required.", nameof(path));
        if (!File.Exists(path))
            throw new FileNotFoundException("Runner registry file not found.", path);
        FileAttributes attrs = File.GetAttributes(path);
        if ((attrs & FileAttributes.ReparsePoint) != 0)
            throw new InvalidOperationException("Symlinked stem_runners.json cannot be moved automatically.");

        string dir = Path.GetDirectoryName(path) ?? ".";
        string stamp = DateTime.UtcNow.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture);
        string backup = Path.Combine(dir, $"stem_runners.broken-{stamp}.json");
        int counter = 2;
        while (File.Exists(backup))
        {
            backup = Path.Combine(dir, $"stem_runners.broken-{stamp}-{counter}.json");
            counter++;
        }
        File.Move(path, backup);
        return backup;
    }

    private static string GetHome(Func<string, string?> env)
    {
        string? profile = OperatingSystem.IsWindows() ? env("USERPROFILE") : env("HOME");
        if (!string.IsNullOrWhiteSpace(profile)) return profile;
        return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    }
}
