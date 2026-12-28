// AfterTakeCoreClient.Beat.cs: the beat screen's commands.
//
// A part of AfterTakeCoreClient (AfterTakeCoreClient.cs has the handle, Command and the shared helpers).
// No WinUI type is used here: the file compiles in the plain test project too (Core.Tests).

using System;
using System.Collections.Generic;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

public sealed partial class AfterTakeCoreClient
{
    // Beat screen: the Rust core owns the typed beat document, history, scheduler and mixer. These helpers
    // keep JSON command names and field shapes in one place for WinUI and the synthetic Core.Tests.
    public JsonObject CreateBeat(string title, string? template = null, string? dir = null) =>
        Command(new { type = "CreateBeat", title, template, dir });

    public JsonObject BeatPlay() => Command(new { type = "BeatPlay" });
    public JsonObject BeatPause() => Command(new { type = "BeatPause" });
    public JsonObject BeatTogglePlay() => Command(new { type = "BeatTogglePlay" });
    public JsonObject BeatSeek(double time) => Command(new { type = "BeatSeek", time });
    public JsonObject BeatSetLoop(double? start = null, double? end = null, bool? looping = null) =>
        Command(new { type = "BeatSetLoop", range = Range(start, end), looping });
    public JsonObject BeatSetMetronome(bool on) => Command(new { type = "BeatSetMetronome", on });
    public JsonObject BeatSetTempo(double tempo) => Command(new { type = "BeatSetTempo", tempo });
    public JsonObject BeatSetSwing(double swing) => Command(new { type = "BeatSetSwing", swing });
    public JsonObject BeatSetKey(long root, string mode) => Command(new { type = "BeatSetKey", root, mode });
    public JsonObject BeatSetHumanize(bool on) => Command(new { type = "BeatSetHumanize", on });
    public JsonObject BeatSetRoom(double amount) => Command(new { type = "BeatSetRoom", amount });
    public JsonObject BeatToggleHit(string sectionId, string trackId, int step) =>
        Command(new { type = "BeatToggleHit", section_id = sectionId, track_id = trackId, step });
    public JsonObject BeatSetHitVelocity(string sectionId, string trackId, int step, double? velocity) =>
        Command(new { type = "BeatSetHitVelocity", section_id = sectionId, track_id = trackId, step, vel = velocity });
    public JsonObject BeatSetTrackMix(string rowId, double? gainDb = null, double? pan = null, bool? mute = null,
        bool? solo = null, double? roomSend = null) =>
        Command(new { type = "BeatSetTrackMix", row_id = rowId, gain_db = gainDb, pan, mute, solo, room_send = roomSend });
    public JsonObject BeatSetTrackSound(string rowId, string sound) => Command(new { type = "BeatSetTrackSound", row_id = rowId, sound });
    public JsonObject BeatSetKeys(string? sound = null, string? rhythm = null, double? gainDb = null, double? pan = null,
        double? roomSend = null, bool? muted = null) =>
        Command(new { type = "BeatSetKeys", sound, rhythm, gain_db = gainDb, pan, room_send = roomSend, muted });
    public JsonObject BeatSetBass(string? sound = null, string? rhythm = null, double? gainDb = null, double? pan = null,
        double? roomSend = null, bool? muted = null) =>
        Command(new { type = "BeatSetBass", sound, rhythm, gain_db = gainDb, pan, room_send = roomSend, muted });
    public JsonObject BeatAddSection(string? name = null, long? bars = null, string? preset = null) =>
        Command(new { type = "BeatAddSection", name, bars, preset });
    public JsonObject BeatRemoveSection(string id) => Command(new { type = "BeatRemoveSection", id });
    public JsonObject BeatDuplicateSection(string id) => Command(new { type = "BeatDuplicateSection", id });
    public JsonObject BeatMoveSection(string id, int delta) => Command(new { type = "BeatMoveSection", id, delta });
    internal static string?[] WithChord(string?[] chords, int bar, string value)
    {
        var result = new string?[Math.Max(chords.Length, bar + 1)];
        for (int i = 0; i < result.Length && chords.Length > 0; i++) result[i] = chords[i % chords.Length];
        result[bar] = string.IsNullOrWhiteSpace(value) ? null : value;
        return result;
    }

    public JsonObject BeatSetSection(string id, string? name = null, long? bars = null, long? patternBars = null,
        IEnumerable<string?>? chords = null) =>
        Command(new { type = "BeatSetSection", id, name, bars, pattern_bars = patternBars, chords = chords is null ? null : new List<string?>(chords) });
    public JsonObject BeatApplyDrumPreset(string sectionId, string preset) =>
        Command(new { type = "BeatApplyDrumPreset", section_id = sectionId, preset });
    public JsonObject BeatAddInstrument(string name, string? sound = null) => Command(new { type = "BeatAddInstrument", name, sound });
    /// <summary><paramref name="startBar"/>: where a clip that is not there yet begins (song bars from 0); one that is there stays put.</summary>
    public JsonObject BeatSetMidiNote(string? clipId, string trackId, string noteId, int pitch, double step, double length, double? velocity = null, int? startBar = null) =>
        Command(new { type = "BeatSetMidiNote", clip_id = clipId, track_id = trackId, note_id = noteId, pitch, step, len = length, vel = velocity, start_bar = startBar });
    public JsonObject BeatRemoveMidiNote(string clipId, string noteId) => Command(new { type = "BeatRemoveMidiNote", clip_id = clipId, note_id = noteId });
    public JsonObject BeatAuditionRow(string rowId) => Command(new { type = "BeatAuditionRow", row_id = rowId });
    public bool BeatUndo() => Command(new { type = "BeatUndo" })["changed"]?.GetValue<bool>() == true;
    public bool BeatRedo() => Command(new { type = "BeatRedo" })["changed"]?.GetValue<bool>() == true;
    public JsonObject BeatApplyProposal(string id) => Command(new { type = "BeatApplyProposal", id });
    public JsonObject BeatDismissProposal(string id) => Command(new { type = "BeatDismissProposal", id });
    public JsonObject BeatBounceWav() => Command(new { type = "BeatBounceWav" });
    public JsonObject BeatExportToSong(string? title = null, string? openDir = null) =>
        Command(new { type = "BeatExportToSong", title, open_dir = openDir });
    public JsonObject BeatImportMidi(IEnumerable<string> paths) => Command(new { type = "BeatImportMidi", paths = new List<string>(paths) });
    public JsonObject BeatExportMidi() => Command(new { type = "BeatExportMidi" });
}
