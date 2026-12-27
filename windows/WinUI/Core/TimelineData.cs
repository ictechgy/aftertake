// TimelineData.cs: what the song timeline's lanes show, as it is read from the song's files (lyrics.json, tempo.json
// and melody.json through ReadJson): the lyric lines and words, the sections, the bars and the notes, with the
// questions the drawing and the pointer ask of them, and the waveforms of the lanes. The Mac's counterparts are
// AppModel's words and lineSpans, and TimelineView's sectionSpans, barStride and noteHit.
//
// A file that is missing, or not what it should be, gives nothing to draw and never an error.
//
// No WinUI type is used here, so Core.Tests runs all of it.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

/// <summary>Values out of a JSON file someone else wrote: a wrong type is a missing value.</summary>
internal static class Loose
{
    public static double? Number(this JsonNode? node)
    {
        if (node is not JsonValue value) return null;
        double number;
        if (value.TryGetValue(out double real)) number = real;
        else if (value.TryGetValue(out long whole)) number = whole;
        else if (value.TryGetValue(out int small)) number = small;
        else return null;
        return double.IsFinite(number) ? number : null;
    }

    public static string? Word(this JsonNode? node) => node is JsonValue value && value.TryGetValue(out string? text) ? text : null;
    public static bool Yes(this JsonNode? node) => node is JsonValue value && value.TryGetValue(out bool yes) && yes;
    /// <summary>A member of an object; null for anything else.</summary>
    public static JsonNode? At(this JsonNode? node, string key) => node is JsonObject o && o.TryGetPropertyValue(key, out JsonNode? value) ? value : null;
    public static IEnumerable<JsonNode?> Items(this JsonNode? node) => node as JsonArray ?? Enumerable.Empty<JsonNode?>();

    /// <summary>[[a, b], …] as spans in seconds.</summary>
    public static (double Start, double End)[] Spans(this JsonNode? node) =>
        node.Items().Select(Span).Where(s => s is not null).Select(s => s!.Value).ToArray();

    /// <summary>[a, b] with b after a, or null.</summary>
    public static (double Start, double End)? Span(this JsonNode? node) =>
        node is JsonArray { Count: 2 } ends && ends[0].Number() is { } a && ends[1].Number() is { } b && b >= a ? (a, b) : null;
}

// MARK: lyrics.json

/// <summary>A sung word. <see cref="Line"/> and <see cref="Index"/> count from 0; an estimated time is <see cref="Est"/>.</summary>
public readonly record struct LyricWord(int Line, int Index, string Text, double S, double E, bool Est);

/// <summary>A lyric line from its first word to its last; its words are [<see cref="First"/>, <see cref="End"/>) of all of them.</summary>
public readonly record struct LyricSpan(int Index, string Text, string? Section, double S, double E, int First, int End);

/// <summary>A part of the song under one name (1절, 후렴), as the file has it.</summary>
public readonly record struct SectionSpan(string Name, double Start, double End)
{
    private static readonly string[] Known = ["절", "후렴", "마지막 후렴", "프리코러스", "후렴 뒤", "브릿지", "전주", "후주", "간주"];

    /// <summary>The name in the app's language: the importer writes the Korean ones; one of the song's own is shown as it is.</summary>
    public string Shown => Name.EndsWith('절') && int.TryParse(Name.AsSpan(0, Name.Length - 1), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out int number)
        ? Strings.T("%lld절", number) : Known.Contains(Name) ? Strings.T(Name) : Name;
}

/// <summary>The song's lyrics with the user's timing offset in them.</summary>
public sealed class TimelineLyrics
{
    public static readonly TimelineLyrics None = new([], [], 0);

    private readonly LyricWord[] _words;
    private readonly LyricSpan[] _lines;

    private TimelineLyrics(LyricWord[] words, LyricSpan[] lines, double offset)
    {
        (_words, _lines, Offset) = (words, lines, offset);
        Words = Array.ConvertAll(words, w => w with { S = w.S + offset, E = w.E + offset });
        Lines = Array.ConvertAll(lines, l => l with { S = l.S + offset, E = l.E + offset });
    }

    public double Offset { get; }
    /// <summary>Every word of the song in order.</summary>
    public LyricWord[] Words { get; }
    public LyricSpan[] Lines { get; }

    /// <summary>lyrics.json's value (null when the song has none), moved by <paramref name="offset"/> seconds.</summary>
    public static TimelineLyrics Parse(JsonNode? file, double offset = 0)
    {
        var words = new List<LyricWord>();
        var lines = new List<LyricSpan>();
        foreach (JsonNode? line in file.At("lines").Items())
        {
            if (line is not JsonObject) continue;
            int first = words.Count, index = lines.Count;
            foreach (JsonNode? word in line.At("words").Items())
                if (word.At("s").Number() is { } s)
                    words.Add(new LyricWord(index, words.Count - first, word.At("w").Word() ?? "", s, Math.Max(s, word.At("e").Number() ?? s), word.At("est").Yes()));
            // a line's own times count only for one with no timed words
            bool sung = words.Count > first;
            if (!sung && line.At("start").Number() is null) continue;
            double start = sung ? words[first].S : line.At("start").Number()!.Value;
            double end = sung ? words.Skip(first).Max(w => w.E) : line.At("end").Number() ?? start;
            lines.Add(new LyricSpan(index, line.At("text").Word() ?? "", line.At("section").Word(), start, Math.Max(start, end), first, words.Count));
        }
        return words.Count + lines.Count == 0 ? None : new TimelineLyrics(words.ToArray(), lines.ToArray(), Finite(offset));
    }

    /// <summary>The same lyrics under another offset, without reading the file again.</summary>
    public TimelineLyrics WithOffset(double offset) => Finite(offset) == Offset || _lines.Length == 0 ? this : new(_words, _lines, Finite(offset));

    private static double Finite(double offset) => double.IsFinite(offset) ? offset : 0;

    /// <summary>The word sung at a time (an index into <see cref="Words"/>), or null between words.</summary>
    public int? WordAt(double time)
    {
        int found = Array.FindIndex(Words, w => time >= w.S && time < w.E);
        return found < 0 ? null : found;
    }

    /// <summary>The line sung at a time, or null between lines.</summary>
    public int? LineAt(double time)
    {
        int found = Array.FindIndex(Lines, l => time >= l.S && time <= l.E);
        return found < 0 ? null : found;
    }

    /// <summary>Each section from its first line to the next section's first line, the last to the song's end. A name
    /// that comes back later in the song is a new section; a line with no name belongs to the one it is in.</summary>
    public SectionSpan[] Sections(double duration)
    {
        var spans = new List<SectionSpan>();
        foreach (LyricSpan line in Lines)
        {
            if (line.Section is not { } name || spans.Count > 0 && spans[^1].Name == name) continue;
            if (spans.Count > 0) spans[^1] = spans[^1] with { End = line.S };
            spans.Add(new SectionSpan(name, line.S, duration));
        }
        return spans.ToArray();
    }
}

// MARK: tempo.json

/// <summary>A bar; <see cref="Number"/> counts from 1.</summary>
public readonly record struct TimelineBar(int Number, double Start, double End);

public sealed class TimelineTempo
{
    public static readonly TimelineTempo None = new([]);

    private TimelineTempo(TimelineBar[] bars)
    {
        Bars = bars;
        double[] lengths = bars.Select(b => b.End - b.Start).Where(length => length > 0).Order().ToArray();
        BarSeconds = lengths.Length == 0 ? 0 : lengths[lengths.Length / 2];
    }

    public TimelineBar[] Bars { get; }
    /// <summary>How long a bar usually is (the middle one of their lengths); 0 when there are none.</summary>
    public double BarSeconds { get; }

    public static TimelineTempo Parse(JsonNode? file)
    {
        TimelineBar[] bars = file.At("bars").Items()
            .Select(b => (Number: b.At("bar").Number(), Start: b.At("start").Number(), End: b.At("end").Number()))
            .Where(b => b is { Number: not null, Start: not null, End: not null })
            .Select(b => new TimelineBar((int)b.Number!.Value, b.Start!.Value, b.End!.Value)).ToArray();
        return bars.Length == 0 ? None : new TimelineTempo(bars);
    }

    /// <summary>Every how many bars one gets its number, so that numbers are at least <paramref name="minGap"/>
    /// apart: 1, 2, 4, 8, … <see cref="int.MaxValue"/> (no numbers) for bars with no width.</summary>
    public static int BarStride(double barWidth, double minGap = 28)
    {
        if (!(barWidth > 0) || !double.IsFinite(barWidth)) return int.MaxValue;
        int stride = 1;
        while (stride * barWidth < minGap && stride < 1 << 20) stride *= 2;
        return stride;
    }

    /// <summary>Whether a bar's number is drawn at a stride: the first, then every stride-th.</summary>
    public static bool IsNumbered(int bar, int stride) => stride != int.MaxValue && (bar - 1) % stride == 0;
}

// MARK: melody.json

/// <summary>The lowest and the highest pitch of the piano roll (MIDI, both in it).</summary>
public readonly record struct PitchRange(int Low, int High)
{
    public int Count => High - Low + 1;

    /// <summary>The range worth showing: almost every note (the outer 2% on each side do not count), with a little room.</summary>
    public static PitchRange Of(IEnumerable<int> pitches)
    {
        int[] sorted = pitches.Order().ToArray();
        if (sorted.Length == 0) return new(57, 72);
        int low = sorted[(int)((sorted.Length - 1) * 0.02)], high = sorted[(int)((sorted.Length - 1) * 0.98)];
        return new(low - 1, Math.Max(low + 12, high + 1));
    }
}

public readonly record struct MelodyNote(double S, double E, int Pitch);

/// <summary>One part's notes, and for a voice the pitch it sang every <see cref="TimelineMelody.Hop"/> seconds.</summary>
public sealed record MelodyTrack(string Part, string Name, MelodyNote[] Notes, double?[] Contour)
{
    public PitchRange Range { get; } = PitchRange.Of(Notes.Select(n => n.Pitch));
}

public sealed class TimelineMelody
{
    public static readonly TimelineMelody None = new(0.01, []);

    private TimelineMelody(double hop, MelodyTrack[] tracks) => (Hop, Tracks) = (hop, tracks);

    public double Hop { get; }
    public MelodyTrack[] Tracks { get; }

    public MelodyTrack? Track(string? part) => part is null ? null : Array.Find(Tracks, t => t.Part == part);

    public static TimelineMelody Parse(JsonNode? file)
    {
        var tracks = new List<MelodyTrack>();
        foreach (JsonNode? track in file.At("tracks").Items())
        {
            if (track.At("part").Word() is not { Length: > 0 } part) continue;
            MelodyNote[] notes = track.At("notes").Items()
                .Select(n => (S: n.At("s").Number(), E: n.At("e").Number(), Pitch: n.At("pitch").Number()))
                .Where(n => n is { S: not null, E: not null, Pitch: >= 0 and <= 127 } && n.E >= n.S)
                .Select(n => new MelodyNote(n.S!.Value, n.E!.Value, (int)n.Pitch!.Value)).ToArray();
            tracks.Add(new MelodyTrack(part, track.At("name").Word() ?? part, notes, track.At("contour").Items().Select(v => v.Number()).ToArray()));
        }
        double hop = file.At("hop").Number() is { } h && h > 0 ? h : 0.01;
        return tracks.Count == 0 ? None : new TimelineMelody(hop, tracks.ToArray());
    }

    private static readonly string[] Names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"];

    /// <summary>A MIDI pitch by name: 60 is C4, 69 is A4, 0 is C-1.</summary>
    public static string NoteName(int pitch) => $"{Names[Step(pitch)]}{(pitch - Step(pitch)) / 12 - 1}";

    /// <summary>The pitch inside its octave: 0 is C.</summary>
    public static int Step(int pitch) => (pitch % 12 + 12) % 12;

    public static bool IsBlackKey(int pitch) => Step(pitch) is 1 or 3 or 6 or 8 or 10;

    /// <summary>The sung pitch between two times as the lines to draw: a line ends where there is no clear pitch, and
    /// where the pitch jumps by half an octave or more (a slip of the analysis, not something sung).
    /// <paramref name="step"/> is the least time between two points.</summary>
    public static IEnumerable<List<(double Time, double Pitch)>> ContourLines(double?[] contour, double hop, double from, double to, double step)
    {
        if (!(hop > 0) || !(to > from)) yield break;
        int first = (int)Math.Clamp(Math.Floor(from / hop), 0, contour.Length), last = (int)Math.Clamp(Math.Ceiling(to / hop) + 1, first, contour.Length);
        int stride = (int)Math.Clamp(Math.Round(step / hop), 1, 1 << 20);
        // on the same points however the view has moved, so the line does not shimmer while it scrolls
        first -= first % stride;
        var line = new List<(double, double)>();
        double before = 0;
        for (int i = first; i < last; i += stride)
        {
            if (contour[i] is { } pitch && (line.Count == 0 || Math.Abs(pitch - before) < 6))
            {
                line.Add((i * hop, pitch));
                before = pitch;
                continue;
            }
            if (line.Count > 1) yield return line;
            line = [];
            if (contour[i] is { } next)
            {
                line.Add((i * hop, next));
                before = next;
            }
        }
        if (line.Count > 1) yield return line;
    }
}

/// <summary>Where a part's notes are in the piano roll: one row a semitone, the highest at the top.
/// <paramref name="xOf"/> gives the x of a time, the same one the lane is drawn with.</summary>
public sealed class NoteGrid(LaneRect lane, PitchRange range, Func<double, double> xOf)
{
    public LaneRect Lane { get; } = lane;
    public PitchRange Range { get; } = range;
    public double RowHeight { get; } = (lane.Height - 4) / range.Count;

    /// <summary>The middle of a pitch's row (pitches between two semitones are between their rows).</summary>
    public double YOf(double pitch) => Lane.Bottom - 2 - (pitch - Range.Low + 0.5) * RowHeight;

    /// <summary>A note's box. One outside the range sits on the edge row.</summary>
    public LaneRect Box(MelodyNote note)
    {
        double left = xOf(note.S), right = Math.Max(left + 2, xOf(note.E) - 1);
        return new LaneRect(left, YOf(Math.Clamp(note.Pitch, Range.Low, Range.High)) - RowHeight / 2 + 0.5, right - left, Math.Max(2, RowHeight - 1));
    }

    /// <summary>The note under a point, with a little slack around short and thin boxes; of several the one whose
    /// middle is nearest.</summary>
    public MelodyNote? Hit(IEnumerable<MelodyNote> notes, double x, double y)
    {
        if (!Lane.Contains(x, y)) return null;
        double slack = Math.Max(0, (6 - RowHeight) / 2);
        MelodyNote? best = null;
        double nearest = double.MaxValue;
        foreach (MelodyNote note in notes)
        {
            LaneRect box = Box(note);
            if (x < box.X - 2 || x >= box.Right + 2 || y < box.Y - slack || y >= box.Bottom + slack) continue;
            double far = Math.Abs(box.Middle - y);
            if (far < nearest) (best, nearest) = (note, far);
        }
        return best;
    }
}

// MARK: waveforms

/// <summary>A sound as the lowest and highest sample of every block of it, over <paramref name="seconds"/>. The arrays
/// are kept, not copied.</summary>
public sealed class Waveform(float[] min, float[] max, double seconds)
{
    public static readonly Waveform None = new([], [], 0);

    public double Seconds { get; } = double.IsFinite(seconds) ? seconds : 0;
    public bool IsEmpty => min.Length == 0 || max.Length == 0 || !(Seconds > 0);
    public float Peak { get; } = ComputePeak(min, max, seconds);

    private static float ComputePeak(float[] min, float[] max, double seconds)
    {
        if (min.Length == 0 || max.Length == 0 || !(seconds > 0) || !double.IsFinite(seconds)) return 0;
        float top = 0;
        int n = Math.Min(min.Length, max.Length);
        for (int i = 0; i < n; i++)
        {
            float lo = Math.Abs(min[i]), hi = Math.Abs(max[i]);
            if (float.IsFinite(lo) && lo > top) top = lo;
            if (float.IsFinite(hi) && hi > top) top = hi;
        }
        return top;
    }

    /// <summary>The lowest and highest sample between two times (seconds); 0 where the sound is not.</summary>
    public (float Min, float Max) Between(double from, double to) => IsEmpty ? (0, 0) : TimelineMath.Peak(min, max, from / Seconds, to / Seconds);

    /// <summary>How far another sound's peaks are from this one's between two times.</summary>
    public (float Min, float Max) Apart(Waveform other, double from, double to)
    {
        var (one, two) = (Between(from, to), other.Between(from, to));
        float low = two.Min - one.Min, high = two.Max - one.Max;
        return (Math.Min(low, high), Math.Max(low, high));
    }

    /// <summary>The farthest they are apart over a stretch, block by block: what a lane of the difference is scaled to.</summary>
    public float MostApart(Waveform other, double from, double to)
    {
        if (IsEmpty || other.IsEmpty || !(to > from)) return 0;
        double block = Seconds / Math.Min(min.Length, max.Length);
        long first = (long)Math.Floor(Math.Max(0, from) / block), last = (long)Math.Ceiling(Math.Min(to, Math.Max(Seconds, other.Seconds)) / block);
        float most = 0;
        for (long i = first; i < last; i++)
        {
            var (low, high) = Apart(other, i * block, (i + 1) * block);
            most = Math.Max(most, Math.Max(Math.Abs(low), Math.Abs(high)));
        }
        return most;
    }
}

/// <summary>A fix's waveform to read: the slot it plays in, the file that is in it, and since which change of the files.</summary>
public readonly record struct TakeFile(int Slot, string File, int Round);

/// <summary>The waveforms of the open marker's fixes, by the slot each plays in and the file in it, so that going from
/// one fix to another reads nothing again. A slot given to another file lets the old one go.</summary>
public sealed class TakeWaveforms
{
    private readonly Dictionary<(int Slot, string File), (Waveform Wave, int Round)> _kept = [];
    private int _round;

    public int Count => _kept.Count;

    /// <summary>A lane's waveform; <see cref="Waveform.None"/> until it is there.</summary>
    public Waveform Of(int? slot, string? file) => slot is { } s && file is not null && _kept.TryGetValue((s, file), out var kept) ? kept.Wave : Waveform.None;

    /// <summary>What was read for one of <see cref="Missing"/>. One that could not be read is kept as
    /// <see cref="Waveform.None"/>, so it is not asked for again.</summary>
    public void Set(TakeFile read, Waveform wave) => _kept[(read.Slot, read.File)] = (wave, read.Round);

    /// <summary>What the lanes now have in their slots and is not here, or is here from before
    /// <see cref="ReadAgain"/>. What another file took the slot of is dropped.</summary>
    public TakeFile[] Missing(IEnumerable<(int Slot, string File)> lanes)
    {
        (int Slot, string File)[] now = lanes.Distinct().ToArray();
        foreach (var gone in _kept.Keys.Where(k => now.Any(n => n.Slot == k.Slot && n.File != k.File)).ToArray()) _kept.Remove(gone);
        return now.Where(n => !_kept.TryGetValue(n, out var kept) || kept.Round < _round).Select(n => new TakeFile(n.Slot, n.File, _round)).ToArray();
    }

    /// <summary>The files may have new audio under the same names: each is read once more (one that is being read now
    /// too), and drawn as it was until then.</summary>
    public void ReadAgain() => _round++;

    public void Clear() => _kept.Clear();
}
