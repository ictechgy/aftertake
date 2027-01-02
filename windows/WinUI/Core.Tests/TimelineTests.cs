using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json.Nodes;
using AfterTake.Core;

namespace AfterTake.Core.Tests;

// The song timeline's decisions that need no window: where its lanes are (Core/TimelineLayout.cs) and what they show
// of the song's files (Core/TimelineData.cs). The layout's numbers are what windows/core/src/layout.rs gives for the
// same song, which are the Mac's.
internal static partial class Program
{
    private static void TimelineTests()
    {
        Console.WriteLine("the timeline's lanes");
        LaneHeights();
        LaneOrder();
        LaneScroll();
        StuckHeader();
        LyricTimes();
        SectionBlocks();
        BarNumbers();
        NoteNamesAndRanges();
        NoteHits();
        SungLines();
        LaneWaveforms();
        AxisOverrides();
        LaneDividers();
        LaneFilesThatAreWrong();
        ContractFixtures();
    }

    private static bool At(LaneRect lane, double y, double height) => Math.Abs(lane.Y - y) < 0.001 && Math.Abs(lane.Height - height) < 0.001;
    private static bool Near(double a, double b) => Math.Abs(a - b) < 1e-9;

    private static void LaneHeights()
    {
        var closed = new TimelineLayout(1200, 700) { DetailOpen = false, TakeCount = 3, NoteRows = 14, ShowSpectrum = true, ScrollY = 50 };
        Check(At(closed.OverviewLane, 0, 700) && closed.PinnedHeight == 700 && closed.MaxScrollY == 0
            && new[] { closed.RulerLane, closed.MarkersLane, closed.SectionsLane, closed.LyricsLane, closed.Wave, closed.TakesLane, closed.TakeRect(0), closed.DiffRect,
                closed.TakeHeaderRect, closed.Spectro, closed.SpectroFoldLane, closed.NotesLane, closed.NotesFoldLane, closed.NotesHeader, closed.SpectroHeader, closed.ScrollThumb }.All(l => l == LaneRect.None),
            "closed: the whole song has all the room and no other lane is there");

        Check(new[] { (200.0, 84.0), (447, 84), (448, 84), (460, 96), (484, 120), (2000, 120) }.All(c => new TimelineLayout(1200, c.Item1).OverviewHeight == c.Item2),
            "the whole song is 120 tall, down to 84 in a low window");

        var plain = new TimelineLayout(1200, 540) { ShowSpectrum = true };
        Check(At(plain.OverviewLane, 0, 120) && At(plain.RulerLane, 120, 24) && At(plain.MarkersLane, 144, 28) && plain.PinnedHeight == 172,
            "ruler 24 and markers 28 are pinned under the whole song");
        Check(At(plain.SectionsLane, 172, 24) && At(plain.LyricsLane, 196, 38) && At(plain.Wave, 234, 136) && At(plain.Spectro, 370, 170) && plain.MaxScrollY == 0,
            "sections 24, lyrics 38, the waveform 136 with a spectrogram, which takes the rest");
        Check(plain.TakesLane == LaneRect.None && plain.NotesHeader == LaneRect.None && plain.SpectroFoldLane == LaneRect.None, "no fixes, no notes: no room for them");

        var bare = plain with { HasSections = false, HasLyrics = false };
        Check(At(bare.SectionsLane, 172, 0) && At(bare.LyricsLane, 172, 0) && !bare.LyricsLane.Shown && bare.Wave.Y == 172, "a song without sections or lyrics keeps no empty lane for them");
        Check(At((plain with { HasLyrics = false }).LyricsLane, 196, 0) && (plain with { HasLyrics = false }).Wave.Y == 196, "nor one without lyrics alone");

        Check((plain with { Height = 1400 }).Wave.Height == 136 && (plain with { Height = 1400, ShowSpectrum = false }).Wave.Height == 260, "the waveform is at most 136 with a spectrogram, 260 without");
        Check((plain with { Height = 200 }).Wave.Height == 96 && (plain with { Height = 200 }).Spectro.Height == 140, "and never under 96, nor the spectrogram under 140: the rest is scrolled");
        Check(new[] { (1, 96.0), (11, 96), (12, 100), (16, 132), (29, 236), (30, 240), (60, 240) }.All(c => (plain with { NoteRows = c.Item1 }).NotesLane.Height == c.Item2),
            "the notes are 8 a semitone and 4 more, from 96 to 240");
    }

    private static void LaneOrder()
    {
        var open = new TimelineLayout(1200, 850) { ShowSpectrum = true, TakeCount = 3, NoteRows = 14 };
        Check(open.SpectroFirst && At(open.Wave, 234, 136) && At(open.TakesLane, 370, 204) && At(open.TakeHeaderRect, 370, 36)
            && At(open.TakeRect(0), 406, 40) && At(open.TakeRect(2), 486, 40) && At(open.DiffRect, 526, 48), "an open marker's fixes come under the original, 40 each, then the difference");
        Check(At(open.Spectro, 574, 242) && At(open.NotesLane, 816, 116), "the spectrogram right under the difference, and the notes after it, 34 of them in view");
        Check(At((open with { TakeCount = 1, NoteRows = 0, NotesFolded = true, Height = 1200 }).Spectro, 494, 678)
            && At((open with { TakeCount = 1, NoteRows = 0, NotesFolded = true, Height = 1200 }).NotesFoldLane, 1172, 28), "folded notes are all in view");

        var none = new TimelineLayout(1200, 850) { NoteRows = 14, HasSections = false, HasLyrics = false };
        Check(!none.SpectroFirst && At(none.Wave, 172, 260) && At(none.NotesLane, 432, 116) && At(none.SpectroFoldLane, 548, 28), "with no fixes the notes come first and the spectrogram is last");
        Check(At(none.NotesHeader, 432, 28) && At(none.SpectroHeader, 548, 28) && none.NotesHeader.Width == none.Gutter, "a group's header is the top 28 of its cell in the header column");

        var many = new TimelineLayout(1200, 700) { TakeCount = 1, NoteRows = 40, HasSections = true, HasLyrics = true, ScrollY = 57.5 };
        Check(At(many.SectionsLane, 114.5, 24) && At(many.Wave, 176.5, 260) && At(many.DiffRect, 512.5, 48) && At(many.SpectroFoldLane, 560.5, 28) && At(many.NotesLane, 588.5, 240),
            "every lane under the markers scrolls by the same");
        var stack = new[] { many.SectionsLane, many.LyricsLane, many.Wave, many.TakesLane, many.SpectroFoldLane, many.NotesLane };
        Check(stack.Zip(stack.Skip(1)).All(p => Near(p.First.Bottom, p.Second.Y)), "and each begins where the one before it ends");
    }

    private static void LaneScroll()
    {
        var layout = new TimelineLayout(1200, 850) { ShowSpectrum = true, TakeCount = 3, NoteRows = 14 };
        Check(layout.MaxScrollY == 82 && layout.ContentBottom == 932, "what does not fit can be scrolled to");
        Check((layout with { ScrollY = 1e9 }).ClampedScrollY == 82 && (layout with { ScrollY = -20 }).ClampedScrollY == 0 && (layout with { ScrollY = double.NaN }).ClampedScrollY == 0
            && (layout with { ScrollY = 40 }).ClampedScrollY == 40, "the scroll stays between the top and the end");
        var end = layout with { ScrollY = 1e9 };
        Check(Near(end.NotesLane.Bottom, 850) && At(end.OverviewLane, 0, 120) && At(end.MarkersLane, 144, 28), "at the end the last lane is whole, and the pinned lanes have not moved");
        // a spectrogram that was just switched on, from the top
        var pair = new TimelineLayout(1200, 600) { TakeCount = 6, NoteRows = 40, ShowSpectrum = true };
        double shown = pair.ScrollToSpectrum;
        Check(shown > 0 && (pair with { ScrollY = shown }) is var at && at.DiffRect.Y == at.TakeHeaderRect.Bottom && at.Spectro.Y == at.DiffRect.Bottom, "switched on, it comes into view with the difference over it");
        Check((pair with { ScrollY = shown }).ScrollToSpectrum == shown, "one that is in view already does not move");
        var last = pair with { NoteRows = 0 };
        Check((last with { ScrollY = last.ScrollToSpectrum }) is var both && both.DiffRect.Y >= both.TakeHeaderRect.Bottom && both.Spectro.Bottom == 600, "with nothing under it, it ends at the bottom");
        var low = pair with { Height = 300 };
        Check((low with { ScrollY = low.ScrollToSpectrum }) is var small && small.Spectro.Y == small.TakeHeaderRect.Bottom, "with no room for both the spectrogram comes first");
        var alone = new TimelineLayout(1200, 400) { NoteRows = 40, ShowSpectrum = true };
        Check(alone.ScrollToSpectrum == alone.MaxScrollY && alone.MaxScrollY > 0 && (alone with { ShowSpectrum = false, ScrollY = 5 }).ScrollToSpectrum == 5, "with no marker open it is the last lane; folded it calls for nothing");
        Check((end with { NoteRows = 0, NotesFolded = false }).ClampedScrollY == (end with { NoteRows = 0, NotesFolded = false }).MaxScrollY, "a lane that folds takes the scroll back with it");
        Check(new[] { 200.0, 300, 420, 540, 700 }.All(h => (layout with { Height = h, ScrollY = 1e9 }) is var l && l.NotesLane.Bottom <= h + 0.001 && l.Spectro.Height >= 140 && l.Wave.Height >= 96),
            "in a window of any height every lane can be reached");

        LaneRect top = layout.ScrollThumb, bottom = end.ScrollThumb;
        Check(top.Y == 176 && Near(bottom.Bottom, 846) && top.Height is >= 24 and < 670 && top.X == 1194, "the thumb goes from under the pinned lanes to the bottom of the right edge");
        Check((layout with { TakeCount = 0, NoteRows = 0 }).ScrollThumb == LaneRect.None, "and is not there when everything is in view");
    }

    private static void StuckHeader()
    {
        var layout = new TimelineLayout(1200, 540) { ShowSpectrum = true, TakeCount = 9, NotesFolded = true };
        Check(!layout.IsTakeHeaderStuck && layout.TakeHeaderRect.Y == layout.TakesLane.Y, "the fixes' header is on top of them");
        var end = layout with { ScrollY = 1e9 };
        Check(end.IsTakeHeaderStuck && At(end.TakeHeaderRect, 172, 36) && At(end.TakesLane, -72, 444) && At(end.TakeRect(8), 284, 40) && At(end.DiffRect, 324, 48) && At(end.Spectro, 372, 140),
            "and stays under the markers while they scroll by, through the spectrogram");
        var past = new TimelineLayout(1200, 300) { TakeCount = 1, NoteRows = 40, ScrollY = 1e9 };
        Check(past.IsTakeHeaderStuck && past.TakeHeaderRect.Y < past.PinnedHeight && Near(past.TakeHeaderRect.Bottom, past.DiffRect.Bottom), "until the last of its lanes is gone, which it leaves with");
        Check(new TimelineLayout(1200, 540) { ScrollY = 1e9 }.TakeHeaderRect == LaneRect.None && !new TimelineLayout(1200, 540).IsTakeHeaderStuck, "with no fixes there is none");

        var stems2 = new TimelineLayout(1200, 850) { ShowSpectrum = true, StemCount = 2 };
        Check(stems2.StemRow == 48 && stems2.StemsHeaderRect.Height == 28 && stems2.StemsLane.Height == 96, "two stems use 48pt rows");
        var stems4 = new TimelineLayout(1200, 850) { ShowSpectrum = true, StemCount = 4 };
        Check(stems4.StemRow == 36 && stems4.StemsLane.Height == 144 && stems4.StemRect(3).Bottom == stems4.StemsLane.Bottom, "four stems use 36pt rows");
        var stems6 = new TimelineLayout(1200, 850) { ShowSpectrum = true, StemCount = 6 };
        Check(stems6.StemRow == 26 && stems6.StemsLane.Height == 156, "six+ stems use 26pt rows");
        var folded = new TimelineLayout(1200, 850) { ShowSpectrum = true, StemsFolded = true };
        Check(!folded.StemsLane.Shown && folded.StemsFoldLane.Height == 28 && folded.StemsHeader == folded.StemsHeader with { Width = folded.Gutter, Height = 28 }, "folded stems collapse to 28pt header");
        var withTakes = new TimelineLayout(1200, 620) { ShowSpectrum = true, TakeCount = 2, NoteRows = 12, StemCount = 4 };
        Check(withTakes.SpectroFirst && withTakes.StemsLane.Y > withTakes.NotesLane.Bottom && withTakes.ContentBottom == withTakes.StemsLane.Bottom && withTakes.ScrollToStems > 0, "at an open marker stems follow spectrogram and notes");
    }

    private const string Lyrics = """
        {"lines": [
          {"text": "one two", "start": 0.5, "end": 9, "section": "1절", "words": [{"w": "one", "s": 1.0, "e": 1.5}, {"w": "two", "s": 1.5, "e": 2.25, "est": true}]},
          {"text": "three", "start": 3, "end": 4, "section": "1절", "words": [{"w": "three", "s": 3.0, "e": 4.0}]},
          {"text": "(la)", "start": 5, "end": 6},
          {"text": "four", "start": 7, "end": 8, "section": "후렴", "words": [{"w": "four", "s": 7.0, "e": 8.0}]},
          {"text": "five", "start": 9, "end": 10, "section": "1절", "words": [{"w": "five", "s": 9.0, "e": 10.0}]}]}
        """;

    private static void LyricTimes()
    {
        TimelineLyrics lyrics = TimelineLyrics.Parse(JsonNode.Parse(Lyrics));
        Check(lyrics.Lines.Length == 5 && lyrics.Words.Select(w => (w.Text, w.Line, w.Index)).SequenceEqual([("one", 0, 0), ("two", 0, 1), ("three", 1, 0), ("four", 3, 0), ("five", 4, 0)]),
            "every word knows its line and its place in it");
        Check(lyrics.Lines[0] is { S: 1.0, E: 2.25, First: 0, End: 2 } && lyrics.Lines[2] is { S: 5, E: 6, First: 3, End: 3, Section: null }, "a line goes from its first word to its last; one with no words has its own times");
        Check(!lyrics.Words[0].Est && lyrics.Words[1].Est, "an estimated word says so");
        Check(lyrics.WordAt(1.0) == 0 && lyrics.WordAt(1.4999) == 0 && lyrics.WordAt(1.5) == 1 && lyrics.WordAt(2.25) is null && lyrics.WordAt(0) is null, "a word is sung from its start to just before its end");
        Check(lyrics.LineAt(2.25) == 0 && lyrics.LineAt(2.5) is null && lyrics.LineAt(5.5) == 2 && lyrics.LineAt(99) is null, "a line to its end; between lines none is");

        TimelineLyrics later = lyrics.WithOffset(0.25);
        Check(later.Offset == 0.25 && Near(later.Words[0].S, 1.25) && Near(later.Words[0].E, 1.75) && Near(later.Lines[2].S, 5.25) && later.WordAt(1.1) is null && later.WordAt(1.3) == 0,
            "the user's offset moves the words, the lines and what is sung");
        Check(Near(later.WithOffset(-0.1).Words[0].S, 0.9) && Near(lyrics.Words[0].S, 1.0), "a new offset counts from the file, not from the one before it");
        Check(ReferenceEquals(later, later.WithOffset(0.25)) && lyrics.WithOffset(double.NaN).Offset == 0, "the same offset changes nothing, and one that is no number is none");
        Check(Near(TimelineLyrics.Parse(JsonNode.Parse(Lyrics), -0.5).Lines[0].S, 0.5), "a file can be read with its offset");
    }

    private static void SectionBlocks()
    {
        SectionSpan[] spans = TimelineLyrics.Parse(JsonNode.Parse(Lyrics)).Sections(12);
        Check(spans.SequenceEqual([new("1절", 1.0, 7.0), new("후렴", 7.0, 9.0), new("1절", 9.0, 12)]),
            "a section goes from its first line to the next one's, over lines of the same name or none, the last to the song's end");
        Check(TimelineLyrics.Parse(JsonNode.Parse(Lyrics), 0.5).Sections(12)[1] is { Start: 7.5, End: 9.5 }, "and moves with the lyrics");
        var english = new[] { ("%lld절", "Verse {0}"), ("후렴", "Chorus"), ("마커", "Marker") }.ToDictionary(t => Strings.Name(t.Item1), t => t.Item2);
        Strings.Use(english.GetValueOrDefault);
        Check(new[] { ("2절", "Verse 2"), ("후렴", "Chorus"), ("전주", "전주"), ("Drop", "Drop"), ("마커", "마커"), ("구절", "구절"), ("", "") }.All(c => new SectionSpan(c.Item1, 0, 1).Shown == c.Item2),
            "the importer's names are in the app's language, the song's own as they are");
        Strings.Use(_ => null);
        Check(TimelineLyrics.None.Sections(12).Length == 0
            && TimelineLyrics.Parse(JsonNode.Parse("""{"lines": [{"text": "a", "start": 1, "end": 2}]}""")).Sections(12).Length == 0, "no names, no sections");
    }

    private static void BarNumbers()
    {
        Check(new[] { (30.0, 1), (28, 1), (27.9, 2), (14, 2), (13.9, 4), (7, 4), (3.5, 8), (1, 32) }.All(c => TimelineTempo.BarStride(c.Item1) == c.Item2), "bar numbers are 28 apart or more, every 1, 2, 4, 8… bars");
        Check(TimelineTempo.BarStride(10, 40) == 4 && TimelineTempo.BarStride(1e-12) == 1 << 20, "or as far apart as asked, up to a limit");
        Check(new[] { 0, -3, double.NaN, double.PositiveInfinity }.All(w => TimelineTempo.BarStride(w) == int.MaxValue), "bars with no width have no numbers");
        Check(Enumerable.Range(1, 9).Where(b => TimelineTempo.IsNumbered(b, 4)).SequenceEqual([1, 5, 9]) && !TimelineTempo.IsNumbered(1, int.MaxValue), "counted from bar 1");

        TimelineTempo tempo = TimelineTempo.Parse(JsonNode.Parse("""{"bpm": 120, "bars": [{"bar": 1, "start": 0.5, "end": 2.5}, {"bar": 2, "start": 2.5, "end": 4.5, "bpm": 119.9}, {"bar": 3, "start": 4.5, "end": 5}]}"""));
        Check(tempo.Bars.SequenceEqual([new(1, 0.5, 2.5), new(2, 2.5, 4.5), new(3, 4.5, 5)]) && tempo.BarSeconds == 2, "a bar is as wide as most of them, not as the last one cut short");
    }

    private static void NoteNamesAndRanges()
    {
        Check(new[] { (60, "C4"), (61, "C#4"), (69, "A4"), (0, "C-1"), (59, "B3"), (127, "G9"), (-1, "B-2") }.All(c => TimelineMelody.NoteName(c.Item1) == c.Item2), "a pitch by name: 60 is C4");
        Check(Enumerable.Range(60, 12).Where(TimelineMelody.IsBlackKey).SequenceEqual([61, 63, 66, 68, 70]), "the five black keys");

        Check(PitchRange.Of([]) == new PitchRange(57, 72), "no notes: A3 to C5");
        Check(PitchRange.Of([60]) == new PitchRange(59, 72) && PitchRange.Of([60, 62, 64]) == new PitchRange(59, 72), "at least an octave over the lowest note, with room under it");
        Check(PitchRange.Of([40, 70]) == new PitchRange(39, 52) && PitchRange.Of(Enumerable.Repeat(40, 10).Concat(Enumerable.Repeat(70, 10))) == new PitchRange(39, 71), "the highest note counts when it is more than an outlier");
        PitchRange trimmed = PitchRange.Of(Enumerable.Range(0, 100).Select(i => 50 + i % 20).Append(120));
        Check(trimmed == new PitchRange(49, 70) && trimmed.Count == 22, "a stray note far from the rest does not stretch it");
    }

    private static TimelineMelody TwoParts() => TimelineMelody.Parse(JsonNode.Parse("""
        {"hop": 0.01, "tracks": [
          {"part": "vocals", "name": "보컬", "source": "pitch", "notes": [{"s": 1, "e": 2, "pitch": 60}, {"s": 2, "e": 2.01, "pitch": 62}, {"s": 3, "e": 4, "pitch": 64}, {"s": 3, "e": 4, "pitch": 65}],
           "contour": [null, 60, 60.5, null, 61, 62, 69, 69.5, null, 50]},
          {"part": "bass", "name": "베이스", "source": "suno", "notes": [{"s": 0, "e": 1, "pitch": 36}]}]}
        """));

    private static void NoteHits()
    {
        TimelineMelody melody = TwoParts();
        MelodyTrack vocals = melody.Track("vocals")!;
        Check(melody.Tracks.Length == 2 && melody.Track("bass")!.Notes.Single().Pitch == 36 && melody.Track("drums") is null && melody.Track(null) is null, "a part's notes by its name");
        Check(vocals.Range == new PitchRange(59, 72), "with the range they are shown in");

        // 14 semitones, 8 each; 100 a second from x 200
        var grid = new NoteGrid(new LaneRect(0, 300, 1000, 14 * 8 + 4), vocals.Range, t => 200 + t * 100);
        Check(Near(grid.RowHeight, 8) && Near(grid.YOf(59), 410) && Near(grid.YOf(72), 306) && Near(grid.YOf(60.5), 398), "one row a semitone, the highest at the top");
        LaneRect c4 = grid.Box(vocals.Notes[0]);
        Check(Near(c4.X, 300) && Near(c4.Width, 99) && Near(c4.Height, 7) && Near(c4.Middle, grid.YOf(60)), "a note is a box from its start to its end, on its row");
        Check(Near(grid.Box(vocals.Notes[1]).Width, 2), "never narrower than 2");
        Check(Near(grid.Box(new MelodyNote(0, 1, 100)).Y, grid.Box(new MelodyNote(0, 1, 72)).Y) && Near(grid.Box(new MelodyNote(0, 1, 10)).Y, grid.Box(new MelodyNote(0, 1, 59)).Y), "one outside the range sits on the edge row");

        Check(grid.Hit(vocals.Notes, 350, c4.Middle) == vocals.Notes[0], "a click on a note is that note");
        Check(grid.Hit(vocals.Notes, 298.5, c4.Middle) == vocals.Notes[0] && grid.Hit(vocals.Notes, 297.5, c4.Middle) is null, "with 2 of slack beside it");
        Check(grid.Hit(vocals.Notes, 350, c4.Y - 6) is null && grid.Hit(vocals.Notes, 700, c4.Middle) is null, "beside a note there is none");
        Check(grid.Hit(vocals.Notes, 350, 299) is null && grid.Hit(vocals.Notes, 350, 500) is null, "and none outside the lane");

        // thin rows: a click between two notes is the nearer one
        var thin = new NoteGrid(new LaneRect(0, 300, 1000, 14 * 2 + 4), vocals.Range, t => 200 + t * 100);
        Check(Near(thin.RowHeight, 2) && thin.Hit(vocals.Notes, 550, thin.YOf(65) - 1)?.Pitch == 65 && thin.Hit(vocals.Notes, 550, thin.YOf(64) + 1)?.Pitch == 64, "thin rows give more slack, and the nearer note wins");
        Check(thin.Hit(vocals.Notes, 350, thin.YOf(60) - 2.5) == vocals.Notes[0], "so a note 2 tall can still be hit");
    }

    private static void SungLines()
    {
        TimelineMelody melody = TwoParts();
        double?[] contour = melody.Track("vocals")!.Contour;
        Check(contour.Length == 10 && contour[0] is null && contour[2] == 60.5 && melody.Track("bass")!.Contour.Length == 0, "the sung pitch is read with its gaps");
        var lines = TimelineMelody.ContourLines(contour, melody.Hop, 0, 1, 0.01).Select(l => string.Join(" ", l.Select(p => p.Pitch))).ToArray();
        Check(lines.SequenceEqual(["60 60.5", "61 62", "69 69.5"]), $"a line ends at a gap and at a jump of 6 semitones ({string.Join(" / ", lines)})");
        Check(TimelineMelody.ContourLines([60, 65.9, 60], 0.01, 0, 1, 0.01).Single().Count == 3 && !TimelineMelody.ContourLines([60, 66], 0.01, 0, 1, 0.01).Any(), "under 6 it goes on");
        var part = TimelineMelody.ContourLines(Enumerable.Repeat<double?>(60, 1000).ToArray(), 0.01, 2.03, 3.03, 0.05).Single();
        Check(part.Count is >= 20 and <= 22 && Near(part[0].Time, 2.0) && part[^1].Time >= 3.0, "only what is in view, no closer together than asked, on the same points wherever the view begins");
        Check(!TimelineMelody.ContourLines(contour, 0, 0, 1, 0.01).Any() && !TimelineMelody.ContourLines([], 0.01, 0, 1, 0.01).Any() && !TimelineMelody.ContourLines(contour, 0.01, 50, 60, 0.01).Any(), "nothing sung, no line");
    }

    private static void LaneWaveforms()
    {
        var song = new Waveform([-0.1f, -0.2f, -0.3f, -0.4f], [0.1f, 0.2f, 0.3f, 0.4f], 4);
        Check(song.Between(0, 1) == (-0.1f, 0.1f) && song.Between(1, 3) == (-0.3f, 0.3f) && song.Between(1.2, 1.3) == (-0.2f, 0.2f), "a waveform between two times");
        Check(song.Between(4, 5) == (0f, 0f) && song.Between(-2, -1) == (0f, 0f) && Waveform.None.Between(0, 1) == (0f, 0f) && new Waveform([1], [1], double.NaN).IsEmpty, "is flat where there is no sound");
        var shorter = new Waveform([-0.1f, -0.2f], [0.1f, 0.2f], 2);
        var loud = new Waveform([-0.4f, 0.0f], [0.2f, 0.4f], 2);
        var soft = new Waveform([-0.1f, 0.0f], [0.05f, 0.1f], 2);
        var silent = new Waveform([0f, 0f], [0f, 0f], 2);
        Check(Math.Abs(loud.Peak - 0.4f) < 1e-6f && Math.Abs(soft.Peak - 0.1f) < 1e-6f
            && silent.Peak == 0f && Waveform.None.Peak == 0f, "waveform peak tracks per-part maximum with zero for silence");
        Check(shorter.Between(1, 2) == (-0.2f, 0.2f) && shorter.Between(2, 3) == (0f, 0f), "a shorter fix is not stretched to the song");
        var quiet = new Waveform([-0.1f, -0.1f, -0.3f, -0.4f], [0.1f, 0.05f, 0.3f, 0.4f], 4);
        Check(song.Apart(quiet, 0, 1) == (0f, 0f) && song.Apart(quiet, 1, 2) is var (low, high) && Math.Abs(low + 0.15) < 1e-6 && Math.Abs(high - 0.1) < 1e-6, "how far two are apart");
        Check(Math.Abs(song.MostApart(quiet, 0, 4) - 0.15) < 1e-6 && song.MostApart(quiet, 2, 4) == 0 && song.MostApart(Waveform.None, 0, 4) == 0, "and the most over a stretch");

        var kept = new TakeWaveforms();
        (int, string) a = (1, "a.wav"), b = (2, "b.wav"), c = (1, "c.wav");
        static bool Asks(TakeFile[] missing, params (int, string)[] files) => missing.Select(m => (m.Slot, m.File)).SequenceEqual(files);
        Check(Asks(kept.Missing([a, b, a]), a, b) && kept.Of(1, "a.wav").IsEmpty, "a fix's waveform is asked for once");
        kept.Set(kept.Missing([a])[0], song);
        TakeFile late = kept.Missing([b])[0];
        kept.Set(late, Waveform.None);
        Check(kept.Missing([a, b]).Length == 0 && kept.Of(1, "a.wav") == song && kept.Of(null, "a.wav").IsEmpty && kept.Of(1, null).IsEmpty, "and not again, even one that could not be read");
        Check(kept.Missing([a]).Length == 0 && kept.Missing([a, b]).Length == 0 && kept.Count == 2, "folding the lanes keeps them");
        kept.ReadAgain();
        Check(Asks(kept.Missing([a]), a) && kept.Of(1, "a.wav") == song, "new audio under the same name is read again, and the old drawn until then");
        kept.Set(kept.Missing([a])[0], quiet);
        Check(kept.Missing([a]).Length == 0 && kept.Of(1, "a.wav") == quiet, "once");
        kept.Set(late, song);
        Check(Asks(kept.Missing([a, b]), b), "what was being read while the files changed is read again");
        Check(Asks(kept.Missing([c, b]), c, b) && kept.Of(1, "a.wav").IsEmpty && kept.Count == 1, "another marker's fix in the slot takes the place of the one before it");
        kept.Clear();
        Check(kept.Count == 0 && Asks(kept.Missing([b]), b), "nothing is left for the next song");
    }

    private static void AxisOverrides()
    {
        var baseLayout = new TimelineLayout(1200, 800) { ShowSpectrum = true, StemCount = 4 };
        var nonFinite = baseLayout with
        {
            OverviewOverride = double.NaN,
            WaveOverride = double.PositiveInfinity,
            SpectroOverride = double.NegativeInfinity,
            StemRowOverride = double.NaN,
        };
        Check(nonFinite.OverviewHeight == baseLayout.OverviewHeight
            && nonFinite.Wave.Height == baseLayout.Wave.Height
            && nonFinite.Spectro.Height == baseLayout.Spectro.Height
            && nonFinite.StemRow == baseLayout.StemRow, "non-finite overrides fall back to defaults");

        var clampedLow = baseLayout with { OverviewOverride = 10, WaveOverride = 10, SpectroOverride = 10, StemRowOverride = 5 };
        Check(clampedLow.OverviewHeight == TimelineLayout.OverviewDragMin
            && clampedLow.Wave.Height == TimelineLayout.WaveDragMin
            && clampedLow.Spectro.Height == TimelineLayout.SpectroDragMin
            && clampedLow.StemRow == TimelineLayout.StemRowDragMin, "small overrides clamp to drag mins");

        var clampedHigh = baseLayout with { OverviewOverride = 999, WaveOverride = 999, SpectroOverride = 999, StemRowOverride = 999 };
        Check(clampedHigh.OverviewHeight == TimelineLayout.OverviewDragMax
            && clampedHigh.Wave.Height == TimelineLayout.WaveDragMax
            && clampedHigh.Spectro.Height == TimelineLayout.SpectroDragMax
            && clampedHigh.StemRow == TimelineLayout.StemRowDragMax, "large overrides clamp to drag maxes");

        var lowWindow = new TimelineLayout(960, 460) { ShowSpectrum = true, OverviewOverride = 220 };
        Check(lowWindow.OverviewHeight == 460 - TimelineLayout.DetailMinRoom, "overview override respects detail min room");

        Check(TimelineLayout.GutterMin == 148 && TimelineLayout.InspectorMin == 328, "updated minimum axis widths");

        // Monotonic stem-row drag at height 650 (wave height stays pinned so dragged edge moves downward).
        var h650 = new TimelineLayout(1200, 650) { ShowSpectrum = true, StemCount = 4 };
        var h650Grow = h650 with { StemRowOverride = 38 };
        Check(h650Grow.Wave.Height == h650.Wave.Height
            && h650Grow.StemRect(0).Bottom > h650.StemRect(0).Bottom,
            "stem row drag moves monotonically without shrinking auto wave");

        // Tall 900-high timeline: spectrogram drag near auto height (530) does not snap down to 380.
        var h900 = new TimelineLayout(1200, 900) { ShowSpectrum = true };
        double autoSpec = h900.Spectro.Height;
        Check(autoSpec > TimelineLayout.SpectroDragMax
            && (h900 with { SpectroOverride = autoSpec - 1 }).Spectro.Height == autoSpec - 1,
            "tall window spectrogram override stays continuous up to available height");

        // 12 stems at max scroll stay reachable and folded lanes preserve zero height.
        var stems12 = new TimelineLayout(960, 540) { ShowSpectrum = true, StemCount = 12, ScrollY = 1e9 };
        Check(stems12.StemRect(11).Bottom <= 540.001 && stems12.StemsFoldLane == LaneRect.None,
            "12 stems reach bottom at max scroll");
        var folded = new TimelineLayout(960, 540) { ShowSpectrum = false, StemsFolded = true, NotesFolded = true };
        Check(folded.StemsFoldLane.Height == TimelineLayout.GroupHeader && folded.NotesFoldLane.Height == TimelineLayout.GroupHeader,
            "folded stem and note lanes keep group header height");
    }

    private static void LaneDividers()
    {
        var open = new TimelineLayout(1000, 700) { ShowSpectrum = true, StemCount = 2, TakeCount = 2 };
        AxisResizeKind? Hit(TimelineLayout at, double y) => at.HitLaneDivider(y)?.Kind;
        double edge = open.Wave.Bottom;
        Check(open.TakeHeaderRect.Y == edge && new[] { edge - 4, edge - 2, edge, edge + 2 }.All(y => Hit(open, y) == AxisResizeKind.Wave),
            "with fixes open the waveform's divider is at the top edge of their header");
        Check(new[] { edge + 3, open.TakeHeaderRect.Middle, open.TakeHeaderRect.Bottom - 1 }.All(y => Hit(open, y) is null), "and the header's body is no divider");
        var nudged = open with { ScrollY = 30 };
        Check(nudged.ClampedScrollY == 30 && Hit(nudged, nudged.Wave.Bottom) == AxisResizeKind.Wave && Hit(nudged, edge) is null, "the divider scrolls with the waveform");

        var low = new TimelineLayout(1000, 420) { ShowSpectrum = true, StemCount = 12, TakeCount = 2 };
        int stuck = 0;
        bool covered = true;
        for (double scroll = 0; scroll <= low.MaxScrollY; scroll += 3)
        {
            var at = low with { ScrollY = scroll };
            if (at.IsTakeHeaderStuck) stuck++;
            for (double y = Math.Max(at.PinnedHeight, at.TakeHeaderRect.Y) + 2.5; y < at.TakeHeaderRect.Bottom; y++) covered &= Hit(at, y) is null;
        }
        Check(stuck > 50 && covered, "nothing that scrolls under the stuck header is taken through it");
        var under = low with { ScrollY = low.Spectro.Bottom - low.PinnedHeight - TimelineLayout.TakeHeader };
        Check(Near(under.TakeHeaderRect.Bottom, under.Spectro.Bottom) && Hit(under, under.Spectro.Bottom - 2) is null && Hit(under, under.Spectro.Bottom + 2) == AxisResizeKind.Spectro,
            "the spectrogram's divider is taken only below the header");
        Check(under.HitLaneDivider(under.StemRect(0).Bottom) == (AxisResizeKind.StemRow, 1) && under.HitLaneDivider(under.StemRect(1).Bottom) == (AxisResizeKind.StemRow, 2),
            "a stem row's divider says how many rows share the drag");

        var plain = new TimelineLayout(1000, 700) { ShowSpectrum = true };
        Check(Hit(plain, plain.Wave.Bottom) == AxisResizeKind.Wave && Hit(plain, plain.Wave.Bottom + 4) == AxisResizeKind.Wave && Hit(plain, plain.Spectro.Bottom) == AxisResizeKind.Spectro
            && Hit(plain, plain.PinnedHeight - 1) is null && Hit(plain, 701) is null && Hit(plain with { DetailOpen = false }, 300) is null, "without fixes the dividers are as they were");
    }

    private static void LaneFilesThatAreWrong()
    {
        foreach (string? text in new[] { null, "null", "3", "\"x\"", "[]", "{}", """{"lines": 3, "bars": {}, "tracks": "x"}""", """{"lines": [null, 3, {}, {"words": [{}, null]}], "bars": [null, {"bar": 1}], "tracks": [null, {"name": "x"}]}""" })
        {
            JsonNode? file = text is null ? null : JsonNode.Parse(text);
            Check(TimelineLyrics.Parse(file, 0.3).Lines.Length == 0 && TimelineTempo.Parse(file).Bars.Length == 0 && TimelineMelody.Parse(file).Tracks.Length == 0, $"{text ?? "no file"}: nothing to draw, and no error");
        }
        TimelineLyrics some = TimelineLyrics.Parse(JsonNode.Parse("""{"lines": [{"text": 3, "section": 4, "words": [{"w": "a", "s": "x"}, {"w": "b", "s": 2, "e": 1}]}]}"""));
        Check(some.Words is [{ Text: "b", S: 2, E: 2, Index: 0 }] && some.Lines is [{ Text: "", Section: null, S: 2, E: 2 }], "what can be read of a line is, and a word never ends before it starts");
        TimelineMelody notes = TimelineMelody.Parse(JsonNode.Parse("""{"hop": 0, "tracks": [{"part": "x", "notes": [{"s": 1, "e": 2, "pitch": 200}, {"s": 2, "e": 1, "pitch": 60}, {"s": 1, "e": 2, "pitch": 61}], "contour": "no"}]}"""));
        Check(notes.Hop == 0.01 && notes.Tracks is [{ Part: "x", Name: "x", Notes: [{ Pitch: 61 }], Contour: [] }], "a note that cannot be is left out");
    }

    /// <summary>The files every app reads the same (contract/fixtures).</summary>
    private static void ContractFixtures()
    {
        TimelineLyrics lyrics = TimelineLyrics.Parse(ContractFile("fixtures", "lyrics.json"));
        Check(lyrics.Lines.Length == 5 && lyrics.Words.Length == 16 && lyrics.WordAt(12.5) == 0 && lyrics.Words[3].Est && lyrics.LineAt(91) == 3, "contract lyrics.json");
        Check(lyrics.Sections(130).SequenceEqual([new("1절", 12.4, 42.0), new("후렴", 42.0, 120.5), new("마지막 후렴", 120.5, 130)]), "its three sections");
        TimelineTempo tempo = TimelineTempo.Parse(ContractFile("fixtures", "tempo.json"));
        Check(tempo.Bars.Length == 4 && Near(tempo.BarSeconds, 2), "contract tempo.json");
        TimelineMelody melody = TimelineMelody.Parse(ContractFile("fixtures", "melody.json"));
        Check(melody.Tracks.Select(t => (t.Part, t.Notes.Length, t.Contour.Length)).SequenceEqual([("vocals", 3, 8), ("keyboard", 3, 0), ("guitar", 0, 0)]), "contract melody.json");
    }
}
