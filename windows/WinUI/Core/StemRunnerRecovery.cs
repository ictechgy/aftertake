// StemRunnerRecovery.cs: locates stem_runners.json and safely backs up a corrupt registry before reset.

using System;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text.Json;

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

    public static string? TryHashFile(string path)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return null;
            if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) return null;
            byte[] bytes = File.ReadAllBytes(path);
            return Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
        }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
    }

    public static string BackupAndReset(string path, string? expectedSha256 = null)
    {
        if (string.IsNullOrWhiteSpace(path))
            throw new ArgumentException("Runner registry path is required.", nameof(path));
        string dir = Path.GetDirectoryName(path) ?? ".";
        Directory.CreateDirectory(dir);
        string lockPath = Path.Combine(dir, ".stem_runners.lock");
        if (File.Exists(lockPath) && (File.GetAttributes(lockPath) & FileAttributes.ReparsePoint) != 0)
            throw new InvalidOperationException("Symlinked stem_runners lock cannot be used.");

        using var lockStream = new FileStream(lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        if (!File.Exists(path))
            throw new FileNotFoundException("Runner registry file not found.", path);
        FileAttributes attrs = File.GetAttributes(path);
        if ((attrs & FileAttributes.ReparsePoint) != 0)
            throw new InvalidOperationException("Symlinked stem_runners.json cannot be moved automatically.");

        byte[] bytes = File.ReadAllBytes(path);
        if (expectedSha256 is not null)
        {
            string actual = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
            if (!string.Equals(actual, expectedSha256.Trim(), StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("stem_runners_changed");
        }
        InspectBeforeReset(bytes);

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

    private static void InspectBeforeReset(byte[] bytes)
    {
        JsonDocument doc;
        try
        {
            doc = JsonDocument.Parse(bytes);
        }
        catch (JsonException)
        {
            return; // Confirmed corrupt JSON; safe to back up and reset.
        }
        using (doc)
        {
            if (doc.RootElement.ValueKind != JsonValueKind.Object) return;
            if (doc.RootElement.TryGetProperty("schema_version", out JsonElement verElem)
                && verElem.ValueKind == JsonValueKind.Number
                && verElem.TryGetInt64(out long schemaVer))
            {
                if (schemaVer < 1 || schemaVer > 1)
                    throw new InvalidOperationException("unsupported_schema_version");
                if (schemaVer == 1
                    && doc.RootElement.TryGetProperty("runners", out JsonElement runnersElem)
                    && runnersElem.ValueKind == JsonValueKind.Array
                    && AllRunnersLookValid(runnersElem))
                {
                    throw new InvalidOperationException("stem_runners_repaired");
                }
            }
        }
    }

    private static bool AllRunnersLookValid(JsonElement runnersElem)
    {
        foreach (JsonElement item in runnersElem.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object) return false;
            if (!HasNonEmptyString(item, "id")
                || !HasNonEmptyString(item, "name")
                || !HasNonEmptyString(item, "executable"))
            {
                return false;
            }
            if (!item.TryGetProperty("args", out JsonElement argsElem)
                || argsElem.ValueKind != JsonValueKind.Array
                || argsElem.GetArrayLength() == 0
                || argsElem.EnumerateArray().Any(a => a.ValueKind != JsonValueKind.String))
            {
                return false;
            }
        }
        return true;
    }

    private static bool HasNonEmptyString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out JsonElement elem)
        && elem.ValueKind == JsonValueKind.String
        && !string.IsNullOrWhiteSpace(elem.GetString());

    private static string GetHome(Func<string, string?> env)
    {
        string? profile = OperatingSystem.IsWindows() ? env("USERPROFILE") : env("HOME");
        if (!string.IsNullOrWhiteSpace(profile)) return profile;
        return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    }
}
