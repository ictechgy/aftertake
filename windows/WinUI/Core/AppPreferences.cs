using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;

namespace AfterTake.Core;

public sealed class AppPreferences
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower, WriteIndented = true };
    private static string DefaultPath => Environment.GetEnvironmentVariable("AFTERTAKE_PREFERENCES") is { Length: > 0 } path
        ? path : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "AfterTake", "preferences.json");

    public string Theme { get; set; } = "system";
    public string Language { get; set; } = "system";
    public string LibrarySort { get; set; } = "recent";
    public bool LanguagePromptSeen { get; set; }
    public bool LibraryTourSeen { get; set; }
    public bool SpotlightTourSeen { get; set; }
    public bool OnboardingSkipped { get; set; }
    public Dictionary<string, bool> GuidesSeen { get; set; } = new();

    public static AppPreferences Load(string? path = null)
    {
        try
        {
            var p = JsonSerializer.Deserialize<AppPreferences>(File.ReadAllText(path ?? DefaultPath), Json) ?? new();
            if (p.Theme is not ("light" or "dark")) p.Theme = "system";
            if (p.Language is not ("ko" or "en" or "ja" or "zh-Hans")) p.Language = "system";
            if (p.LibrarySort != "name") p.LibrarySort = "recent";
            p.GuidesSeen ??= new();
            return p;
        }
        catch (Exception e) when (e is JsonException or IOException or UnauthorizedAccessException) { return new(); }
    }

    public void Save(string? path = null)
    {
        path = Path.GetFullPath(path ?? DefaultPath);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        string temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(stream, this, Json);
                stream.Flush(true);
            }
            File.Move(temp, path, overwrite: true);
        }
        finally { File.Delete(temp); }
    }
}
