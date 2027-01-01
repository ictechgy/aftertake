using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace AfterTake.Core;

public sealed class AppPreferences
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower, WriteIndented = true };
    private static string DefaultPath => Environment.GetEnvironmentVariable("AFTERTAKE_PREFERENCES") is { Length: > 0 } path
        ? path : Path.Combine(UserFolders.Roaming, "AfterTake", "preferences.json");

    public string Theme { get; set; } = "system";
    public string Language { get; set; } = "system";
    public string LibrarySort { get; set; } = "recent";
    public bool LanguagePromptSeen { get; set; }
    public bool LibraryTourSeen { get; set; }
    public bool SpotlightTourSeen { get; set; }
    public bool OnboardingSkipped { get; set; }
    public bool WelcomeThankYouPending { get; set; }
    public bool WelcomeThankYouSeen { get; set; }
    public bool FeedbackTipSeen { get; set; }
    public string? LastSeenReleaseNotesVersion { get; set; }
    public Dictionary<string, bool> GuidesSeen { get; set; } = new();
    public bool ShowLyrics { get; set; } = true;
    public double? GutterWidth { get; set; }
    public double? InspectorWidth { get; set; }
    public double? OverviewHeight { get; set; }
    public double? WaveHeight { get; set; }
    public double? SpectroHeight { get; set; }
    public double? StemRowHeight { get; set; }

    private static double? ClampAxis(double? value, double min, double max) =>
        value is { } v && double.IsFinite(v) ? Math.Clamp(v, min, max) : null;

    public static AppPreferences Load(string? path = null)
    {
        try
        {
            var p = JsonSerializer.Deserialize<AppPreferences>(File.ReadAllText(path ?? DefaultPath), Json) ?? new();
            if (p.Theme is not ("light" or "dark")) p.Theme = "system";
            if (!AppLanguages.Supported.Contains(p.Language)) p.Language = AppLanguages.System;
            if (p.LibrarySort != "name") p.LibrarySort = "recent";
            p.LastSeenReleaseNotesVersion = string.IsNullOrWhiteSpace(p.LastSeenReleaseNotesVersion)
                ? null : p.LastSeenReleaseNotesVersion.Trim();
            p.GuidesSeen ??= new();
            p.GutterWidth = ClampAxis(p.GutterWidth, TimelineLayout.GutterMin, TimelineLayout.GutterMax);
            p.InspectorWidth = ClampAxis(p.InspectorWidth, TimelineLayout.InspectorMin, TimelineLayout.InspectorMax);
            p.OverviewHeight = ClampAxis(p.OverviewHeight, TimelineLayout.OverviewDragMin, TimelineLayout.OverviewDragMax);
            p.WaveHeight = ClampAxis(p.WaveHeight, TimelineLayout.WaveDragMin, TimelineLayout.WaveDragMax);
            p.SpectroHeight = ClampAxis(p.SpectroHeight, TimelineLayout.SpectroDragMin, TimelineLayout.SpectroDragMax);
            p.StemRowHeight = ClampAxis(p.StemRowHeight, TimelineLayout.StemRowDragMin, TimelineLayout.StemRowDragMax);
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
