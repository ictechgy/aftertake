// UiLogic.cs: the window's decisions that need no window: which language, what a drop means, where a zoom
// lands, what one pixel of a waveform holds, which marker is under the pointer, and a beat's bars.
//
// No WinUI type is used here, so Core.Tests runs all of it.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

/// <summary>The app's languages (the Mac's AppLanguage.swift, with the same reading of the system's).</summary>
public static class AppLanguages
{
    public const string System = "system";
    /// <summary>The languages the app has texts for.</summary>
    public static readonly string[] Supported = ["ko", "en", "ja", "zh-Hans"];

    /// <summary>The language the system's own means here. Traditional Chinese is not Simplified Chinese: like
    /// every language the app has no texts for, it gets English. Korean only without any system language. The Mac app
    /// answers the same (AppLanguage.swift): contract/cases/language-resolution.json.</summary>
    public static string OfSystem(string? name)
    {
        string[] parts = (name ?? "").Trim().Replace('_', '-').ToLowerInvariant().Split('-', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0) return "ko";
        if (parts[0] is "ko" or "en" or "ja") return parts[0];
        if (parts[0] != "zh") return "en";
        if (parts.Contains("hans")) return "zh-Hans";
        return parts.Contains("hant") || parts.Any(p => p is "tw" or "hk" or "mo" or "cht") ? "en" : "zh-Hans";
    }

    public static string Resolve(string choice, string? system) => choice == System ? OfSystem(system) : choice;

    /// <summary>What the first launch saves: picking the language the system already gives keeps following the
    /// system, so a later change of the system's language is still taken.</summary>
    public static string FirstChoice(string picked, string? system) => picked == OfSystem(system) ? System : picked;
}

public enum DropAction { Nothing, OpenProject, Import, Unsupported, OnlyOneProject, SeveralBundles, SeveralSongs }

/// <summary>What files dropped on the library (or picked) mean, all of them looked at before anything starts.</summary>
public sealed record DropPlan(DropAction Action, IReadOnlyList<string> Paths, IReadOnlyList<string> Rejected)
{
    public static readonly string[] AudioTypes = [".wav", ".mp3", ".flac", ".m4a", ".aif", ".aiff"];
    public static readonly string[] MidiTypes = [".mid", ".midi"];
    public static readonly string[] LyricsTypes = [".lrc", ".srt", ".txt", ".md", ".json"];
    public const string ArchiveExtension = ".aftertake";
    // Lyrics and the song's own sheet are read beside a mix, never alone.
    private static readonly string[] TextTypes = [".lrc", ".srt", ".txt", ".md", ".json"];
    private static readonly string[] Parts =
        ["vocal", "vocals", "backing", "bgv", "instrumental", "inst", "accompaniment", "music", "drum", "drums", "bass", "guitar", "guitars",
         "piano", "keyboard", "keyboards", "keys", "percussion", "perc", "string", "strings", "synth", "synths", "synthesizer",
         "fx", "sfx", "effects", "brass", "wind", "winds", "woodwind", "woodwinds", "other", "sitar"];

    public static bool IsLyricsFile(string path) => LyricsTypes.Contains(Path.GetExtension(path).ToLowerInvariant());

    public static bool IsArchiveFile(string path) => Path.GetExtension(path).Equals(ArchiveExtension, StringComparison.OrdinalIgnoreCase);

    public static DropPlan Of(IReadOnlyList<(string Path, bool Folder)> items, Func<string, bool> isProject)
    {
        DropPlan Refuse(DropAction action, IEnumerable<string> rejected) => new(action, [], rejected.Select(Name).ToArray());
        if (items.Count == 0) return Refuse(DropAction.Nothing, []);
        var projects = items.Where(i => i.Folder && isProject(i.Path)).Select(i => i.Path).ToArray();
        if (projects.Length > 0)
            return items.Count == 1 ? new(DropAction.OpenProject, projects, []) : Refuse(DropAction.OnlyOneProject, projects);
        string Type(string path) => Path.GetExtension(path).ToLowerInvariant();
        bool Audio(string path) => AudioTypes.Contains(Type(path));
        bool IsArchive(string path) => Type(path) is ".zip" or ArchiveExtension;
        bool alone = items.Count == 1;
        var unsupported = items.Where(i => !i.Folder && !IsArchive(i.Path) && !Audio(i.Path)
            && (alone || !MidiTypes.Contains(Type(i.Path)) && !TextTypes.Contains(Type(i.Path)))).Select(i => i.Path).ToArray();
        if (unsupported.Length > 0) return Refuse(DropAction.Unsupported, unsupported);
        var bundles = items.Where(i => i.Folder || IsArchive(i.Path)).Select(i => i.Path).ToArray();
        if (bundles.Length > 1) return Refuse(DropAction.SeveralBundles, bundles);
        var songs = items.Where(i => !i.Folder && Audio(i.Path) && !IsPart(i.Path)).Select(i => i.Path).ToArray();
        // Several mixes with no part among them are several songs. Beside parts, the engine finds the mix by name.
        if (songs.Length > 1 && !items.Any(i => !i.Folder && Audio(i.Path) && IsPart(i.Path)))
            return Refuse(DropAction.SeveralSongs, songs);
        return new(DropAction.Import, items.Select(i => i.Path).ToArray(), []);
    }

    private static string Name(string path) => Path.GetFileName(path.TrimEnd('/', '\\'));

    private static bool IsPart(string path) => Path.GetFileNameWithoutExtension(path).ToLowerInvariant()
        .Split([' ', '_', '-', '(', ')', '–', '—', '.'], StringSplitOptions.RemoveEmptyEntries).Any(Parts.Contains);
}

/// <summary>The stretch of the song in view: <see cref="Zoom"/> times the whole, from <see cref="Pan"/> (0..1).</summary>
public readonly record struct TimeView(double Zoom, double Pan)
{
    public const double MaxZoom = 32;
    public static readonly TimeView Whole = new(1, 0);

    public double End => Pan + 1 / Zoom;

    public TimeView Panned(double pan) => new(Zoom, Math.Clamp(pan, 0, Math.Max(0, 1 - 1 / Zoom)));

    /// <summary>Zoomed so that <paramref name="anchor"/> (0..1 of the song) stays where it is on the screen;
    /// one that is out of view comes to the middle.</summary>
    public TimeView ZoomedAt(double factor, double anchor)
    {
        double at = (anchor - Pan) * Zoom;
        if (!(at >= 0 && at <= 1)) at = 0.5;
        double zoom = Math.Clamp(Zoom * factor, 1, MaxZoom);
        return new TimeView(zoom, 0).Panned(anchor - at / zoom);
    }
}

public static class TimelineMath
{
    /// <summary>The lowest and highest peak of the blocks that touch [from, to) (0..1 of the song).</summary>
    public static (float Min, float Max) Peak(float[] min, float[] max, double from, double to)
    {
        int count = Math.Min(min.Length, max.Length);
        if (count == 0 || to <= 0 || from >= 1) return (0, 0);
        int first = Math.Clamp((int)Math.Floor(from * count), 0, count - 1);
        int last = Math.Clamp((int)Math.Ceiling(to * count), first + 1, count);
        float low = min[first], high = max[first];
        for (int i = first + 1; i < last; i++)
        {
            if (min[i] < low) low = min[i];
            if (max[i] > high) high = max[i];
        }
        return (low, high);
    }

    private static readonly double[] Steps = [0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1200, 3600];

    /// <summary>Round times for the ruler, at least <paramref name="gap"/> apart on a ruler <paramref name="width"/> wide.</summary>
    public static double[] Ticks(double start, double end, double width, double gap)
    {
        double span = end - start;
        if (!(span > 0) || !(width > 0)) return [];
        double needed = span * gap / width;
        double step = Steps.FirstOrDefault(s => s >= needed, Steps[^1]);
        long first = (long)Math.Ceiling(start / step - 1e-9);
        long last = (long)Math.Floor(end / step + 1e-9);
        return Enumerable.Range(0, (int)Math.Clamp(last - first + 1, 0, 1000)).Select(i => (first + i) * step).ToArray();
    }

    /// <summary>The marker a click at <paramref name="time"/> means, or null: the shortest one it falls in, else
    /// the one with the nearest edge within <paramref name="slop"/> seconds.</summary>
    public static string? MarkAt(IEnumerable<(string Id, double Start, double End)> marks, double time, double slop) => marks
        .Select(m => (m.Id, Length: m.End - m.Start, Far: Math.Max(0, Math.Max(m.Start - time, time - m.End))))
        .Where(m => m.Far <= slop)
        .OrderBy(m => m.Far > 0).ThenBy(m => m.Far).ThenBy(m => m.Length)
        .Select(m => m.Id).FirstOrDefault();

    /// <summary>A marker and its flag's horizontal bounds in draw order (selected last).</summary>
    public readonly record struct MarkHitBox(string Id, double Start, double End, double FlagLeft, double FlagRight, bool IsPoint);

    /// <summary>Exact Mac <c>TimelineView.markHit</c> edge/body hit-test: returns edge -1 (start), 0 (body), or +1 (end).</summary>
    public static (string Id, int Edge)? HitMarkEdge(
        IReadOnlyList<MarkHitBox> drawOrder,
        double x,
        bool inMarkersLane,
        bool inScrolledBody,
        Func<double, double> xOf)
    {
        if (inMarkersLane)
        {
            for (int i = drawOrder.Count - 1; i >= 0; i--)
            {
                MarkHitBox m = drawOrder[i];
                double a = xOf(m.Start), b = xOf(m.End);
                if (m.IsPoint)
                {
                    if (x >= a - 4 && x <= m.FlagRight + 2) return (m.Id, 0);
                    continue;
                }
                if (x < a - 6 || x > Math.Max(b + 5, m.FlagRight + 2)) continue;
                if (Math.Abs(x - b) <= 5 && (x > m.FlagRight || b - a > (m.FlagRight - m.FlagLeft) + 10)) return (m.Id, 1);
                if (Math.Abs(x - a) <= 5) return (m.Id, -1);
                return (m.Id, 0);
            }
            return null;
        }
        if (inScrolledBody)
        {
            for (int i = drawOrder.Count - 1; i >= 0; i--)
            {
                MarkHitBox m = drawOrder[i];
                if (m.IsPoint && Math.Abs(x - xOf(m.Start)) <= 3) return (m.Id, 0);
            }
        }
        return null;
    }

    /// <summary>Computes clamped marker start/end during a body move (edge 0) or edge resize (-1 / +1).</summary>
    public static (double Start, double End) ComputeMarkDrag(
        double origStart,
        double origEnd,
        int edge,
        double grabOffset,
        double pointerTime,
        double duration)
    {
        if (!double.IsFinite(pointerTime) || !double.IsFinite(origStart) || !double.IsFinite(origEnd) || !double.IsFinite(grabOffset))
            return (origStart, origEnd);
        if (edge == 0)
        {
            double len = Math.Max(0, origEnd - origStart);
            double maxStart = duration > 0 && double.IsFinite(duration) ? Math.Max(0, duration - len) : double.PositiveInfinity;
            double s = Math.Clamp(pointerTime - grabOffset, 0, maxStart);
            return (s, s + len);
        }
        if (edge < 0)
        {
            double s = Math.Clamp(pointerTime, 0, Math.Max(0, origEnd));
            return (s, Math.Max(s, origEnd));
        }
        double cap = duration > 0 && double.IsFinite(duration) ? Math.Max(origStart, duration) : double.PositiveInfinity;
        double e = Math.Clamp(pointerTime, Math.Max(0, origStart), cap);
        return (Math.Max(0, origStart), e);
    }
}

public static class UiText
{
    /// <summary>One line end for text that is saved or compared: a TextBox gives back "\r" for every "\n" set in it.</summary>
    public static string Lines(string text) => text.Replace("\r\n", "\n").Replace('\r', '\n');
}

/// <summary>A beat's bars: a section's pattern bar is a bar of the song, and a clip's notes count from the clip's own start.</summary>
public static class BeatGrid
{
    public const int StepsPerBar = 16;

    /// <summary>Where a section starts (song bars from 0), or null when it is not there.</summary>
    public static int? SectionStart(IEnumerable<(string Id, int Bars)> sections, string? id)
    {
        int bar = 0;
        foreach (var section in sections)
        {
            if (section.Id == id) return bar;
            bar += Math.Max(0, section.Bars);
        }
        return null;
    }

    /// <summary>A column of a song bar as a step of the clip, or null outside the clip. A clip that repeats a
    /// shorter stretch (<paramref name="loopBars"/>) holds its notes in the first round.</summary>
    public static int? ClipStep(int songBar, int column, int clipStart, int clipBars, int? loopBars = null)
    {
        int step = (songBar - clipStart) * StepsPerBar + column;
        if (songBar < clipStart || step >= clipBars * StepsPerBar) return null;
        return loopBars is int round && round > 0 ? step % (round * StepsPerBar) : step;
    }

    /// <summary>Where a new clip begins: the four bars of the section the bar shown is in.</summary>
    public static int NewClipStart(int sectionStart, int bar) => sectionStart + bar / 4 * 4;

    /// <summary>The section a song bar is in and its bar there, or null past the end.</summary>
    public static (string Id, int Bar)? SectionAt(IEnumerable<(string Id, int Bars)> sections, int songBar)
    {
        foreach (var section in sections)
        {
            int bars = Math.Max(0, section.Bars);
            if (songBar < bars) return songBar >= 0 ? (section.Id, songBar) : null;
            songBar -= bars;
        }
        return null;
    }
}

/// <summary>Parses engine JSON results from stdout, tolerating warning lines before the final result object.</summary>
public static class EngineStdout
{
    public static JsonObject? LastObject(string? stdout, string requiredKey)
    {
        if (string.IsNullOrEmpty(stdout)) return null;
        string[] lines = stdout.Split('\n');
        for (int i = lines.Length - 1; i >= 0; i--)
        {
            string line = lines[i].Trim();
            if (!line.StartsWith('{')) continue;
            try
            {
                if (JsonNode.Parse(line) is JsonObject obj && obj.TryGetPropertyValue(requiredKey, out JsonNode? val) && val is not null)
                    return obj;
            }
            catch (JsonException) { }
        }
        return null;
    }

    public static int? LastInt(string? stdout, string key)
    {
        if (LastObject(stdout, key)?[key] is JsonValue val && val.TryGetValue<int>(out int number))
            return number;
        return null;
    }

    public static string? LastString(string? stdout, string key)
    {
        if (LastObject(stdout, key)?[key] is JsonValue val && val.TryGetValue<string>(out string? text))
            return text;
        return null;
    }
}
