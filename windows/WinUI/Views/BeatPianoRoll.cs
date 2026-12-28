// BeatPianoRoll.cs: the notes of one MIDI clip in the bar the editor shows.
//
// A part of MainWindow. A clip starts at a bar of the song and its notes count from there, so the bar shown is
// first a bar of the song (the section's start and the bar in it) and then a bar of the clip. A bar the clip is
// not in has no cells to press.

using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

public sealed partial class MainWindow
{
    /// <summary>The clip open in the roll, or the instrument a new one is to be made for (its first note makes it).</summary>
    private string? _beatClipId, _beatNewClipTrack;
    private string? _beatNoteId;
    private bool _beatClipUnselected;
    private int _beatOctave = 4, _beatNoteLength = 2;

    private static JsonObject[] Clips(JsonObject beat) => (beat["clips"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];

    private static (int Start, int Bars, int? Loop) Span(JsonObject clip) => (Math.Max(0, (int)(clip["start_bar"]?.GetValue<double>() ?? 0)),
        Math.Max(1, (int)(clip["bars"]?.GetValue<double>() ?? 4)), (int?)clip["loop_bars"]?.GetValue<double>());

    private static bool Covers(JsonObject clip, int songBar) => BeatGrid.ClipStep(songBar, 0, Span(clip).Start, Span(clip).Bars) is not null;

    private static string TrackName(JsonObject beat, string? id) => id switch
    {
        "keys" => T("건반"),
        "bass" => T("베이스"),
        _ => Instruments(beat).Concat((beat["tracks"] as JsonArray)?.OfType<JsonObject>() ?? [])
            .FirstOrDefault(t => t["id"]?.GetValue<string>() == id)?["name"]?.GetValue<string>() is { } name ? BeatProposal.RowName(name) : id ?? "",
    };

    /// <summary>An instrument's 피아노 롤: its clip at the bar shown, else its first one, else a new one.</summary>
    private void ChooseTrack(JsonObject beat, string track)
    {
        var clips = Clips(beat).Where(c => c["track_id"]?.GetValue<string>() == track).ToArray();
        int here = (BeatGrid.SectionStart(SectionBars(beat), _beatSectionId) ?? 0) + _beatBar;
        if ((clips.FirstOrDefault(c => Covers(c, here)) ?? clips.FirstOrDefault()) is { } clip) ChooseClip(beat, clip);
        else (_beatClipId, _beatNoteId, _beatNewClipTrack, _beatClipUnselected) = (null, null, track, false);
    }

    /// <summary>The clip in the roll, with the bar and the octave moved to where it has something to show.</summary>
    private void ChooseClip(JsonObject beat, JsonObject clip)
    {
        var sections = SectionBars(beat);
        int here = (BeatGrid.SectionStart(sections, _beatSectionId) ?? 0) + _beatBar;
        if (!Covers(clip, here) && BeatGrid.SectionAt(sections, Span(clip).Start) is { } place) ChooseSection(place.Id, place.Bar);
        (_beatClipId, _beatNoteId, _beatNewClipTrack, _beatClipUnselected) = (clip["id"]?.GetValue<string>(), null, null, false);
        if ((clip["notes"] as JsonArray)?.OfType<JsonObject>().MinBy(n => n["step"]?.GetValue<double>() ?? 0) is { } first)
            _beatOctave = Math.Clamp((int)(first["pitch"]?.GetValue<double>() ?? 60) / 12 - 1, 0, 7);
    }

    private void AddPianoRoll(StackPanel panel, JsonObject beat)
    {
        var instruments = Instruments(beat);
        var clips = Clips(beat);
        if (instruments.Length == 0 && clips.Length == 0) return;
        int sectionStart = BeatGrid.SectionStart(SectionBars(beat), _beatSectionId) ?? 0, songBar = sectionStart + _beatBar;

        if (_beatNewClipTrack is not null && instruments.All(t => t["id"]?.GetValue<string>() != _beatNewClipTrack)) _beatNewClipTrack = null;
        var clip = !_beatClipUnselected && _beatNewClipTrack is null ? clips.FirstOrDefault(c => c["id"]?.GetValue<string>() == _beatClipId)
            ?? clips.FirstOrDefault(c => Span(c).Start == songBar) ?? clips.FirstOrDefault(c => Covers(c, songBar)) ?? clips.FirstOrDefault() : null;
        if (!_beatClipUnselected && clip is null) _beatNewClipTrack ??= instruments.FirstOrDefault()?["id"]?.GetValue<string>();
        if (!_beatClipUnselected && clip is null && _beatNewClipTrack is null) return;
        _beatClipId = clip?["id"]?.GetValue<string>();
        string? track = clip?["track_id"]?.GetValue<string>() ?? _beatNewClipTrack;

        // Which clip: every one there is, and a new one for each instrument.
        string About(JsonObject c) => $"{(c["name"]?.GetValue<string>() is { Length: > 0 } own ? own : TrackName(beat, c["track_id"]?.GetValue<string>()))} · "
            + T("%lld–%lld마디 · 음표 %lld개", Span(c).Start + 1, Span(c).Start + Span(c).Bars, (c["notes"] as JsonArray)?.Count ?? 0);
        string New(string? id) => T("+ %@ 새 클립", TrackName(beat, id));
        string[] choices = [.. clips.Select(About), .. instruments.Select(t => New(t["id"]?.GetValue<string>()))];
        int chosen = clip is not null ? Array.IndexOf(clips, clip)
            : _beatNewClipTrack is not null ? clips.Length + Array.FindIndex(instruments, t => t["id"]?.GetValue<string>() == _beatNewClipTrack)
            : -1;
        var clipBox = Choice(T("클립"), choices, chosen, n => _ = Safe(() => ShowBeatAsync(() =>
        {
            if (n < clips.Length) ChooseClip(beat, clips[n]);
            else (_beatClipId, _beatNoteId, _beatNewClipTrack, _beatClipUnselected) = (null, null, instruments[n - clips.Length]["id"]?.GetValue<string>(), false);
        })));
        clipBox.MaxWidth = 340;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(clipBox, "Beat.Clip");

        var notes = (clip?["notes"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        if (notes.All(n => n["id"]?.GetValue<string>() != _beatNoteId)) _beatNoteId = null;
        int newStart = BeatGrid.NewClipStart(sectionStart, _beatBar);
        var span = clip is null ? (Start: newStart, Bars: 4, Loop: null) : Span(clip);
        bool canEditRoll = !_beatClipUnselected && (clip is not null || (track is not null && clips.Length < 128));
        int? first = canEditRoll ? BeatGrid.ClipStep(songBar, 0, span.Start, span.Bars, span.Loop) : null;

        var lengths = new (int Steps, string Name)[] { (1, "1/16"), (2, "1/8"), (4, "1/4"), (8, "1/2"), (16, "1/1") };
        var length = Choice(T("음표 길이"), lengths.Select(l => l.Name).ToArray(), Math.Max(0, Array.FindIndex(lengths, l => l.Steps == _beatNoteLength)),
            n => _beatNoteLength = lengths[n].Steps);
        var octave = Choice(T("옥타브 바꾸기"), Enumerable.Range(0, 8).Select(n => $"C{n}").ToArray(), Math.Clamp(_beatOctave, 0, 7), n => _ = Safe(() => ShowBeatAsync(() => _beatOctave = Math.Clamp(n, 0, 7))));
        string? selected = _beatNoteId, clipId = _beatClipId;
        var delete = OutlineButton(T("음표 지우기"), () => _ = BeatEditAsync(() =>
        {
            _core.BeatRemoveMidiNote(clipId!, selected!);
            _beatNoteId = null;
        }));
        delete.IsEnabled = selected is not null && clipId is not null;
        panel.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") });
        panel.Children.Add(Row(10, Label(T("피아노 롤"), 14, true), clipBox));
        panel.Children.Add(Row(14, Field(T("옥타브"), octave), Field(T("음표 길이"), length), delete));
        if (clip is not null && first is null)
            panel.Children.Add(Row(10, Label(T("이 마디는 고른 클립 밖이에요. 클립은 %lld–%lld마디에 있어요.", span.Start + 1, span.Start + span.Bars), 12, color: "AfterTakeAccentTextBrush"),
                OutlineButton(T("클립으로 가기"), () => _ = Safe(() => ShowBeatAsync(() => ChooseClip(beat, clip))))));

        panel.Children.Add(Roll(notes, first, (pitch, step, room) =>
        {
            if (track is null || (clipId is null && clips.Length >= 128)) return;
            string id = clipId ?? "clip-" + Guid.NewGuid().ToString("N");
            _core.BeatSetMidiNote(id, track, "note-" + Guid.NewGuid().ToString("N"), pitch, step, Math.Min(_beatNoteLength, room), 0.85, span.Start);
            (_beatClipId, _beatNoteId, _beatNewClipTrack, _beatClipUnselected) = (id, null, null, false);
        }, span));
        panel.Children.Add(Label(T("빈 칸을 누르면 음표를 넣고, 음표의 첫 칸을 누르면 지워요. 이어진 칸을 누르면 음표를 골라요."), 12, color: "AfterTakeSubBrush"));
    }

    private ScrollViewer Roll(JsonObject[] notes, int? first, Action<int, int, double> put, (int Start, int Bars, int? Loop) span)
    {
        int lowest = (_beatOctave + 1) * 12;
        double end = (span.Loop is int loop && loop > 0 ? Math.Min(loop, span.Bars) : span.Bars) * BeatGrid.StepsPerBar;
        static double Step(JsonObject note) => note["step"]?.GetValue<double>() ?? 0;
        var cells = new Dictionary<(int Pitch, int Column), (JsonObject Note, bool Head)>();
        if (first is int bar)
            foreach (var note in notes)
            {
                int pitch = (int)(note["pitch"]?.GetValue<double>() ?? -1);
                // A note a little early or late (played in, or swung) is in the column it sounds like.
                int from = (int)Math.Floor(Step(note) + 0.05) - bar;
                int to = Math.Max(from, (int)Math.Ceiling(Step(note) + Math.Max(0.25, note["len"]?.GetValue<double>() ?? 1) - 0.05) - 1 - bar);
                for (int column = Math.Max(0, from); column <= Math.Min(BeatGrid.StepsPerBar - 1, to); column++)
                    if (!cells.TryGetValue((pitch, column), out var there) || !there.Head) cells[(pitch, column)] = (note, column == from);
            }

        var grid = StepGrid(44);
        for (int row = 0; row <= 12; row++)
        {
            int pitch = lowest + 12 - row;
            string name = BeatProposal.NoteName(pitch, false) + (pitch / 12 - 1);
            bool black = pitch % 12 is 1 or 3 or 6 or 8 or 10;
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            PlaceInGrid(grid, Label(name, 11, color: "AfterTakeSubBrush"), 0, row + 1);
            for (int column = 0; column < BeatGrid.StepsPerBar; column++)
            {
                bool on = cells.TryGetValue((pitch, column), out var hit);
                string? id = on ? hit.Note["id"]?.GetValue<string>() : null;
                bool picked = id is not null && id == _beatNoteId;
                string mark = !on ? "·" : hit.Head ? "●" : "─";
                var cell = GridCell(mark, $"{name} {column + 1}{(on ? " " + mark : "")}", 23,
                    picked ? "AfterTakeSelectionBrush" : on ? "AfterTakeWaveNowBrush" : black ? "AfterTakeRailBrush" : "AfterTakeWellBrush",
                    picked ? "AfterTakeInkBrush" : on ? "AfterTakePrimaryInkBrush" : "AfterTakeSoftBrush");
                cell.IsEnabled = first is not null && pitch is >= 21 and <= 108;
                int step = (first ?? 0) + column;
                if (id is null)
                {
                    // As long as chosen, but not into the next note of this pitch nor past the clip.
                    double room = Math.Min(end, notes.Where(n => (int)(n["pitch"]?.GetValue<double>() ?? -1) == pitch && Step(n) > step).Select(Step).DefaultIfEmpty(end).Min()) - step;
                    cell.Click += (_, _) => _ = BeatEditAsync(() => put(pitch, step, Math.Max(0.25, room)));
                }
                else if (hit.Head) cell.Click += (_, _) => _ = BeatEditAsync(() => _core.BeatRemoveMidiNote(_beatClipId!, id));
                else cell.Click += (_, _) => _ = Safe(() => ShowBeatAsync(() => _beatNoteId = id));
                PlaceInGrid(grid, cell, column + 1, row + 1);
            }
        }
        return Horizontal(grid);
    }
}
