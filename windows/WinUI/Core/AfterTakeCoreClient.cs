// AfterTakeCoreClient.cs: what the WinUI 3 app uses of aftertake_core.dll.
//
//   using var core = new AfterTakeCoreClient();                  // the default output device
//   core.Command(new { type = "OpenProject", dir });               // JSON in, JSON out; throws CoreException
//   core.Command(new { type = "Play" });
//   core.TrySnapshot(out var now);                                 // every frame: no JSON, no allocation
//   foreach (var e in core.PollEvents()) { ... }                   // files_changed, engine_progress, engine_done, playing_changed
//   var screen = core.GetAppState();                               // the song screen (markers, fixes, folds, undo)
//   core.MarkRange(12.0, 12.4); core.PressDigit(1); core.Undo();   // its commands, one method each
//   label.Text = Strings.Render(screen["status"]);                 // its texts: catalogue keys with arguments
//
// The core never calls back: a DispatcherQueueTimer (or CompositionTarget.Rendering) on the UI thread takes
// the snapshot and drains the events. Commands that decode audio or compute a spectrogram take as long as
// that takes: send them with CommandAsync.
//
// Needs .NET 8 or later and <AllowUnsafeBlocks>true</AllowUnsafeBlocks>. No WinUI type is used here, so the
// same file compiles in a plain test project.

using System;
using System.Buffers;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace AfterTake.Core;

/// <summary>A failure the core reported: a stable <see cref="Code"/> (io, decode, engine_failed,
/// invalid_argument, no_project, internal, …) and a message for a developer. What the user reads is the
/// UI's to say, from the code.</summary>
public sealed class CoreException : Exception
{
    public string Code { get; }

    public CoreException(string code, string message) : base(message)
    {
        Code = code;
    }
}

/// <summary>Owns the native handle: released once, also when the app forgets to.</summary>
internal sealed class CoreSafeHandle : SafeHandle
{
    public CoreSafeHandle(nint handle) : base(0, ownsHandle: true)
    {
        SetHandle(handle);
    }

    public override bool IsInvalid => handle == 0;

    protected override bool ReleaseHandle()
    {
        NativeCore.aftertake_core_destroy(handle);
        return true;
    }
}

/// <summary>Column coordinates are measured from the left edge of FFT window zero.</summary>
internal sealed record SpectrogramLayout(int Columns, int TileColumns, double SecondsPerColumn, double Offset)
{
    public static SpectrogramLayout From(JsonObject result) => new(
        result["columns"]!.GetValue<int>(), result["tile_columns"]!.GetValue<int>(),
        result["hop"]!.GetValue<double>() / result["sample_rate"]!.GetValue<double>(),
        result["time_offset"]!.GetValue<double>());

    public (int First, int End) VisibleTiles(double duration, double pan, double zoom)
    {
        double first = Math.Clamp((duration * pan - Offset) / SecondsPerColumn, 0, Columns);
        double last = Math.Clamp((duration * (pan + 1 / zoom) - Offset) / SecondsPerColumn, 0, Columns);
        if (last <= first) return (0, 0);
        return ((int)(first / TileColumns), (int)Math.Ceiling(last / TileColumns));
    }

    public double Edge(int index) => Offset + Math.Min((long)index * TileColumns, Columns) * SecondsPerColumn;
}

/// <summary>One tile of a spectrogram as BGRA pixels (B8G8R8A8, premultiplied or not is the same: every
/// pixel is opaque), ready for <c>CanvasBitmap.CreateFromBytes</c>. The buffer is rented: dispose the tile
/// when the bitmap has been made.</summary>
public sealed class SpectrogramTilePixels : IDisposable
{
    private byte[]? _rented;

    /// <summary>Pixels across (time) and down (frequency, the highest at the top).</summary>
    public int Width { get; }
    public int Height { get; }
    /// <summary>Bytes in use: <c>Width * Height * 4</c> (the rented array may be longer).</summary>
    public int ByteCount => Width * Height * 4;
    /// <summary>The pixels, row by row from the top.</summary>
    public ReadOnlySpan<byte> Pixels => _rented is null ? throw new ObjectDisposedException(nameof(SpectrogramTilePixels)) : _rented.AsSpan(0, ByteCount);
    /// <summary>The rented array itself, for APIs that take <c>byte[]</c> (use the first <see cref="ByteCount"/> bytes).</summary>
    public byte[] Buffer => _rented ?? throw new ObjectDisposedException(nameof(SpectrogramTilePixels));

    internal SpectrogramTilePixels(byte[] rented, int width, int height)
    {
        _rented = rented;
        Width = width;
        Height = height;
    }

    public void Dispose()
    {
        byte[]? rented = Interlocked.Exchange(ref _rented, null);
        if (rented is not null)
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }
}

/// <summary>The core, for the app: commands, the transport snapshot, events, peaks and spectrogram tiles.
/// Safe to use from the UI thread and worker threads at once.</summary>
// `unsafe` is on the members that touch pointers, not on the class: an unsafe class makes every member an
// unsafe context, and an `await` there (SelectMarkAsync, ListenToAsync) does not compile: CS4004 "Cannot await
// in an unsafe context" (.NET 8 and 10 SDKs), CS8652 asking for the preview memory-safety rules on newer ones.
public sealed class AfterTakeCoreClient : IDisposable
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = null };
    private readonly CoreSafeHandle _handle;

    /// <param name="config">An object serialised to the configuration JSON (see aftertake_core.h), or null for
    /// the defaults: <c>new { output = "device", lang = "ko", playhead_offset_ms = 0 }</c>.</param>
    public unsafe AfterTakeCoreClient(object? config = null)
    {
        NativeCore.CheckLayout();
        byte[] utf8 = config is null ? new byte[] { 0 } : Utf8Z(JsonSerializer.Serialize(config, Json));
        byte* error = null;
        nint handle;
        fixed (byte* text = utf8)
        {
            handle = NativeCore.aftertake_core_create(text, &error);
        }
        if (handle == 0)
        {
            throw Failure(Take(error), "the core could not be made");
        }
        _handle = new CoreSafeHandle(handle);
    }

    /// <summary>Sends one command and returns its reply. Throws <see cref="CoreException"/> when the core
    /// says no.</summary>
    /// <param name="command">An object with a <c>type</c>: <c>new { type = "Seek", time = 12.5 }</c>.</param>
    public JsonObject Command(object command) => CommandJson(JsonSerializer.Serialize(command, Json));

    /// <summary>The same with the command already as JSON text.</summary>
    public unsafe JsonObject CommandJson(string commandJson)
    {
        byte[] utf8 = Utf8Z(commandJson);
        string? reply = Call(handle =>
        {
            fixed (byte* text = utf8)
            {
                return (nint)NativeCore.aftertake_core_command(handle, text);
            }
        });
        JsonObject parsed = reply is null ? throw new CoreException("internal", "the core gave no reply")
            : JsonNode.Parse(reply) as JsonObject ?? throw new CoreException("internal", "the core's reply is not an object");
        if (parsed["ok"]?.GetValue<bool>() == true)
        {
            return parsed;
        }
        throw Failure(parsed["error"]?.ToJsonString(), "the command failed");
    }

    /// <summary>A command that takes time (OpenProject, LoadAudioSlot, ComputeSpectrogram…), off the UI thread.</summary>
    public Task<JsonObject> CommandAsync(object command, CancellationToken cancel = default)
    {
        string json = JsonSerializer.Serialize(command, Json);
        return Task.Run(() => CommandJson(json), cancel);
    }

    // Beat screen: the Rust core owns the typed beat document, history, scheduler and mixer. These helpers
    // keep JSON command names and field shapes in one place for WinUI and the synthetic Core.Tests.
    public JsonObject CreateBeat(string title, string? template = null, string? dir = null) =>
        Command(new { type = "CreateBeat", title, template, dir });

    public JsonObject GetBeatState() => Command(new { type = "GetBeatState" });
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
    public JsonObject BeatSetMidiNote(string? clipId, string trackId, string noteId, int pitch, double step, double length, double? velocity = null) =>
        Command(new { type = "BeatSetMidiNote", clip_id = clipId, track_id = trackId, note_id = noteId, pitch, step, len = length, vel = velocity });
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

    /// <summary>The transport as it is now. Call it every frame. False when the handle is gone.</summary>
    public unsafe bool TrySnapshot(out TransportSnapshot snapshot)
    {
        TransportSnapshot value = default;
        bool taken = false;
        bool ok = false;
        try
        {
            _handle.DangerousAddRef(ref taken);
            ok = NativeCore.aftertake_core_transport_snapshot(_handle.DangerousGetHandle(), &value) == 0;
        }
        catch (ObjectDisposedException)
        {
        }
        finally
        {
            if (taken)
            {
                _handle.DangerousRelease();
            }
        }
        snapshot = value;
        return ok;
    }

    /// <summary>What happened since the last call, oldest first. Each has a <c>type</c>: files_changed,
    /// engine_progress, engine_done, playing_changed.</summary>
    public unsafe IReadOnlyList<JsonObject> PollEvents()
    {
        string? text = Call(handle => (nint)NativeCore.aftertake_core_poll_events(handle));
        var events = new List<JsonObject>();
        if (text is null || text == "[]")
        {
            return events;
        }
        if (JsonNode.Parse(text) is JsonArray array)
        {
            foreach (JsonNode? item in array)
            {
                if (item is JsonObject e)
                {
                    events.Add((JsonObject)e.DeepClone());
                }
            }
        }
        return events;
    }

    /// <summary>Waveform peaks of a slot (after a <c>ComputePeaks</c> command), from block
    /// <paramref name="first"/>. Returns how many blocks were written to both spans.</summary>
    public unsafe int CopyPeaks(int slot, long first, Span<float> min, Span<float> max)
    {
        int count = Math.Min(min.Length, max.Length);
        int copied;
        bool taken = false;
        try
        {
            _handle.DangerousAddRef(ref taken);
            fixed (float* lo = min)
            fixed (float* hi = max)
            {
                copied = NativeCore.aftertake_core_copy_peaks(_handle.DangerousGetHandle(), (uint)slot, (ulong)Math.Max(0, first), (uint)count, lo, hi);
            }
        }
        finally
        {
            if (taken)
            {
                _handle.DangerousRelease();
            }
        }
        return copied >= 0 ? copied : throw LastError("the peaks could not be copied");
    }

    /// <summary>One tile of a slot's spectrogram (after a <c>ComputeSpectrogram</c> command) as BGRA pixels
    /// for a Win2D CanvasBitmap, in the light or the dark colour ramp.</summary>
    public SpectrogramTilePixels CopySpectrogramTile(int slot, int tile, bool dark) => CopyTile(slot, tile, dark, NativeCore.PixelBgra8);

    /// <summary>The same as RGBA (for a WriteableBitmap-free path or a test).</summary>
    public SpectrogramTilePixels CopySpectrogramTileRgba(int slot, int tile, bool dark) => CopyTile(slot, tile, dark, NativeCore.PixelRgba8);

    private unsafe SpectrogramTilePixels CopyTile(int slot, int tile, bool dark, int format)
    {
        bool taken = false;
        try
        {
            _handle.DangerousAddRef(ref taken);
            nint handle = _handle.DangerousGetHandle();
            uint width = 0, height = 0;
            int bytes = NativeCore.aftertake_core_copy_spectrogram_tile(handle, (uint)slot, (uint)tile, format, dark ? 1 : 0, null, 0, &width, &height);
            if (bytes < 0)
            {
                throw LastError("the spectrogram tile could not be sized");
            }
            byte[] rented = ArrayPool<byte>.Shared.Rent(Math.Max(bytes, 4));
            try
            {
                fixed (byte* output = rented)
                {
                    int written = NativeCore.aftertake_core_copy_spectrogram_tile(handle, (uint)slot, (uint)tile, format, dark ? 1 : 0, output, (nuint)rented.Length, &width, &height);
                    if (written != bytes)
                    {
                        // the spectrogram was computed again between the two calls: the caller asks again
                        throw written < 0 ? LastError("the spectrogram tile could not be copied") : new CoreException("invalid_argument", "the spectrogram changed while its tile was read");
                    }
                }
                return new SpectrogramTilePixels(rented, (int)width, (int)height);
            }
            catch
            {
                ArrayPool<byte>.Shared.Return(rented);
                throw;
            }
        }
        finally
        {
            if (taken)
            {
                _handle.DangerousRelease();
            }
        }
    }

    public void Dispose() => _handle.Dispose();

    // MARK: the song screen
    //
    // AppModel's work, done in the core (aftertake_core.h lists the commands). The screen draws GetAppState;
    // a command changes it, then the screen reads GetAppState again (and after files_changed or engine_done
    // events). Texts in the state are {"key","args","ko"} objects: Strings.Render turns one into the app's
    // language. A command that opens a marker or a fix reads its audio before it answers: from the UI
    // thread, send those with CommandAsync (or the Async wrappers).

    /// <summary>The whole song screen: markers, the open marker's fixes, folds, counts, the checkup, the easy
    /// side's places, undo, the finished song and its codec previews.</summary>
    public JsonObject GetAppState() => Command(new { type = "GetAppState" });

    public Task<JsonObject> GetAppStateAsync(CancellationToken cancel = default) => CommandAsync(new { type = "GetAppState" }, cancel);

    private static string? MarkId(JsonObject reply) => reply["mark_id"]?.GetValue<string>();

    private static double[]? Range(double? start, double? end) => start is double a && end is double b ? new[] { a, b } : null;

    // markers

    /// <summary>M: a marker at the selection or the playhead. Returns the open marker's id.</summary>
    public string? AddMark() => MarkId(Command(new { type = "AddMark" }));

    /// <summary>The easy side: a stretch dragged on the waveform becomes a marker.</summary>
    public string? MarkRange(double start, double end) => MarkId(Command(new { type = "MarkRange", start, end }));

    /// <summary>Opens a marker (null: back to the list); its fixes are read before the reply.</summary>
    public string? SelectMark(string? id, bool seek = true) => MarkId(Command(new { type = "SelectMark", id, seek }));

    public async Task<string?> SelectMarkAsync(string? id, bool seek = true, CancellationToken cancel = default) => MarkId(await CommandAsync(new { type = "SelectMark", id, seek }, cancel).ConfigureAwait(false));

    public void CloseMark() => Command(new { type = "CloseMark" });

    /// <summary>← (-1) or → (1).</summary>
    public string? OpenAdjacentMark(int direction) => MarkId(Command(new { type = "OpenAdjacentMark", direction }));

    public string? OpenNextToChoose() => MarkId(Command(new { type = "OpenNextToChoose" }));

    /// <summary>Deletes a marker; the reply's <c>deleted</c> has its id, number and the panel's token.</summary>
    public JsonObject DeleteMark(string id) => Command(new { type = "DeleteMark", id });

    public void UndoDelete() => Command(new { type = "UndoDelete" });

    public void DismissDeleted(ulong token) => Command(new { type = "DismissDeleted", token });

    public void MoveMark(string id, double start) => Command(new { type = "MoveMark", id, start });

    public void BeginMarkDrag(string id) => Command(new { type = "BeginMarkDrag", id });

    public void EndMarkDrag(string id) => Command(new { type = "EndMarkDrag", id });

    public void SetMarkTiming(string id, double start, double end) => Command(new { type = "SetMarkTiming", id, start, end });

    /// <summary>The open marker by <paramref name="delta"/> seconds; <paramref name="edge"/> "start" or "end"
    /// moves only that edge.</summary>
    public void NudgeMark(double delta, string? edge = null) => Command(new { type = "NudgeMark", delta, edge });

    /// <summary><paramref name="kind"/>: noise, beat, melody, ending, other.</summary>
    public void SetKind(string id, string kind) => Command(new { type = "SetKind", id, kind });

    public void SetNote(string id, string note) => Command(new { type = "SetNote", id, note });

    /// <summary><paramref name="amount"/>: soft, normal, hard.</summary>
    public void SetAmount(string id, string amount) => Command(new { type = "SetAmount", id, amount });

    public void SetKeep(string id, IEnumerable<string> keep) => Command(new { type = "SetKeep", id, keep = new List<string>(keep) });

    public void ClearBand(string id) => Command(new { type = "ClearBand", id });

    /// <summary>AI에게 요청: returns the text to copy (a text object for <see cref="Strings.Render"/>).</summary>
    public JsonNode? Request(string id) => Command(new { type = "Request", id })["text"]?.DeepClone();

    public void CancelRequest(string id) => Command(new { type = "CancelRequest", id });

    public JsonNode? RequestText(string id) => Command(new { type = "RequestText", id })["text"]?.DeepClone();

    public void RequestCopied() => Command(new { type = "RequestCopied" });

    public void RemoveAiMarks(IEnumerable<string> ids) => Command(new { type = "RemoveAiMarks", ids = new List<string>(ids) });

    // choosing

    /// <summary>A fix for a marker; a null <paramref name="candidate"/> keeps the original.</summary>
    public void Choose(string? candidate, string? mark) => Command(new { type = "Choose", candidate, mark });

    public void KeepOriginal(string? mark) => Command(new { type = "KeepOriginal", mark });

    public void ClearChoice(string mark) => Command(new { type = "ClearChoice", mark });

    public void Archive(IEnumerable<string> ids) => Command(new { type = "Archive", ids = new List<string>(ids) });

    public void Unarchive(IEnumerable<string> ids) => Command(new { type = "Unarchive", ids = new List<string>(ids) });

    /// <summary>Ctrl+Z: false when there was nothing to undo.</summary>
    public bool Undo() => Command(new { type = "Undo" })["done"]?.GetValue<bool>() == true;

    public bool Redo() => Command(new { type = "Redo" })["done"]?.GetValue<bool>() == true;

    // listening

    private static int ActiveSlot(JsonObject reply) => reply["active_slot"]?.GetValue<int>() ?? 0;

    /// <summary>0 to 9. Returns the slot heard.</summary>
    public int PressDigit(int digit) => ActiveSlot(Command(new { type = "PressDigit", digit }));

    /// <summary>`: the original and the fix compared.</summary>
    public int ToggleAB() => ActiveSlot(Command(new { type = "ToggleAB" }));

    /// <summary>R: what the fix took out.</summary>
    public int ToggleRemoved() => ActiveSlot(Command(new { type = "ToggleRemoved" }));

    public int ListenTo(string? candidate, string? mark = null, bool? removed = null, bool focus = true) => ActiveSlot(Command(new { type = "ListenTo", candidate, mark, removed, focus }));

    public async Task<int> ListenToAsync(string? candidate, string? mark = null, bool? removed = null, bool focus = true, CancellationToken cancel = default) => ActiveSlot(await CommandAsync(new { type = "ListenTo", candidate, mark, removed, focus }, cancel).ConfigureAwait(false));

    public int SetActiveSlot(int slot) => ActiveSlot(Command(new { type = "SetActiveSlot", slot }));

    public int ListenMaster() => ActiveSlot(Command(new { type = "ListenMaster" }));

    public int MasterRowTapped() => ActiveSlot(Command(new { type = "MasterRowTapped" }));

    /// <summary><paramref name="preset"/>: apple, youtube, spotify; around a place when one is given.</summary>
    public int ListenCodec(string preset, double? aroundStart = null, double? aroundEnd = null) => ActiveSlot(Command(new { type = "ListenCodec", preset, around = Range(aroundStart, aroundEnd) }));

    public void SongSeek(double time) => Command(new { type = "SongSeek", time });

    /// <summary>A plain click on the timeline: the selection and the marker's keys let go, the cursor moves.</summary>
    public void SongClickTo(double time) => Command(new { type = "SongClickTo", time });

    public bool SongTogglePlay() => Command(new { type = "SongTogglePlay" })["playing"]?.GetValue<bool>() == true;

    public void SongStop() => Command(new { type = "SongStop" });

    /// <summary>The selection (seconds), or none when either end is null.</summary>
    public void SongSetSelection(double? start, double? end) => Command(new { type = "SongSetSelection", range = Range(start, end) });

    /// <summary>A box on the spectrogram: the selection's band in Hz, or none.</summary>
    public void SongSetSelectionBand(double? low, double? high) => Command(new { type = "SongSetSelectionBand", band = Range(low, high) });

    public void SongSetLooping(bool on) => Command(new { type = "SongSetLooping", on });

    public void ToggleBandSolo() => Command(new { type = "ToggleBandSolo" });

    // folds

    public void ToggleTakesFold() => Command(new { type = "ToggleTakesFold" });

    public void SetTakesFolded(bool folded) => Command(new { type = "SetTakesFolded", folded });

    public void SetShowSpectrum(bool on) => Command(new { type = "SetShowSpectrum", on });

    public void SetShowStems(bool on) => Command(new { type = "SetShowStems", on });

    public void SetNotesShown(bool shown) => Command(new { type = "SetNotesShown", shown });

    public void SetNotePart(string? part) => Command(new { type = "SetNotePart", part });

    public string? PickNote(string part, long pitch, double start, double end, bool mark = false) => MarkId(Command(new { type = "PickNote", part, pitch, start, end, mark }));

    // the easy side (쉽게 다듬기)

    public void SetSongEasy(bool on) => Command(new { type = "SetSongEasy", on });

    /// <summary>A marker's sound named: <paramref name="sound"/> is one of the state's <c>easy_sounds</c> raws
    /// (hiss, click, tone, …).</summary>
    public void EasyFix(string mark, string sound) => Command(new { type = "EasyFix", mark, sound });

    /// <summary>약하게 / 보통 / 강하게: soft, normal, hard.</summary>
    public void SetEasyLevel(string mark, string level) => Command(new { type = "SetEasyLevel", mark, level });

    /// <summary>A found place taken: returns the new marker's id.</summary>
    public string? EasyAccept(string finding) => MarkId(Command(new { type = "EasyAccept", finding }));

    public void EasyNudge(string mark, bool earlier) => Command(new { type = "EasyNudge", mark, earlier });

    public void EasyOpen(string mark) => Command(new { type = "EasyOpen", mark });

    public void EasyOpened() => Command(new { type = "EasyOpened" });

    /// <summary>The notes' words in the app's language, by the state's <c>note_keys</c>.</summary>
    public void SetNoteWords(IReadOnlyDictionary<string, string> words) => Command(new { type = "SetNoteWords", words = new Dictionary<string, string>(words) });

    // the checkup (곡 점검)

    /// <summary>Starts the engine's checkup; its end is an engine_done event with "app": "checkup".</summary>
    /// <summary>Save the open song's marks and start its guarded master job.</summary>
    public JsonObject StartMaster() => Command(new { type = "StartMaster" });

    public void RunCheckup() => Command(new { type = "RunCheckup" });

    public string? AcceptFinding(string id, string? note = null) => MarkId(Command(new { type = "AcceptFinding", id, note }));

    public void DismissFinding(string id) => Command(new { type = "DismissFinding", id });

    public void ShowFindingAgain(string id) => Command(new { type = "ShowFindingAgain", id });

    public void ResetDismissedFindings() => Command(new { type = "ResetDismissedFindings" });

    // similar & donors

    /// <summary>Starts the engine's <c>similar</c> search for one marker; its end is an <c>engine_done</c> event with <c>"app": "similar"</c>.</summary>
    public bool FindSimilar(string mark) => Command(new { type = "FindSimilar", mark })["started"]?.GetValue<bool>() == true;

    public string? AcceptSuggestion(string mark, string id) => MarkId(Command(new { type = "AcceptSuggestion", mark, id }));

    public JsonArray AcceptAllSuggestions(string mark) => Command(new { type = "AcceptAllSuggestions", mark })["mark_ids"] as JsonArray ?? new JsonArray();

    public bool UndoAcceptAll() => Command(new { type = "UndoAcceptAll" })["undone"]?.GetValue<bool>() == true;

    public bool DismissSuggestion(string id) => Command(new { type = "DismissSuggestion", id })["dismissed"]?.GetValue<bool>() == true;

    /// <summary>Starts the engine's <c>donors</c> search for one marker; its end is an <c>engine_done</c> event with <c>"app": "donors"</c>.</summary>
    public bool FindDonors(string mark) => Command(new { type = "FindDonors", mark })["started"]?.GetValue<bool>() == true;

    public bool UseDonor(string mark, string id) => Command(new { type = "UseDonor", mark, id })["used"]?.GetValue<bool>() == true;

    public void SetCardReference(string mark, string reference) => Command(new { type = "SetCardReference", mark, @ref = reference });

    public void SetHarmonics(string mark, string? mode = null) => Command(new { type = "SetHarmonics", mark, mode });

    public void ListenAt(double start, double end, double padding = 0.2) => Command(new { type = "ListenAt", start, end, padding });

    // stems (로컬 스템 분리)

    /// <summary>Splits the song on this computer (engine <c>stems-local</c>): <paramref name="mode"/> vocals,
    /// 4stems or 6stems; <paramref name="quality"/> fast or precise; optional <paramref name="model"/> for 4stems
    /// (<c>subroformer</c>, <c>scnet</c>, <c>hybrid</c>, <c>htdemucs</c>). All local split modes need
    /// <paramref name="acceptResearchWeights"/> true, after the person agreed to the weights/dataset notice.
    /// Its progress comes as engine_progress lines, its end as an engine_done event with "app": "stems".</summary>
    public void SeparateLocalStems(
        string mode = "vocals",
        string quality = "fast",
        bool acceptResearchWeights = false,
        string? model = null)
    {
        if (string.IsNullOrWhiteSpace(model))
            Command(new { type = "SeparateLocalStems", mode, quality, accept_research_weights = acceptResearchWeights });
        else
            Command(new { type = "SeparateLocalStems", mode, quality, model, accept_research_weights = acceptResearchWeights });
    }

    /// <summary>Brings back the stems a local split kept (the state's <c>stems.can_restore_backup</c>); its end is
    /// an engine_done event with "app": "stems_restore".</summary>
    public void RestoreStemsBackup() => Command(new { type = "RestoreStemsBackup" });

    /// <summary>Imports external stem files, folders, or Suno ZIPs onto the open song (engine
    /// <c>import --attach-to --stems-only</c>); its end is an <c>engine_done</c> event with
    /// <c>"app": "stems_import"</c>.</summary>
    public void ImportStems(
        IReadOnlyList<string> paths,
        string? provider = null,
        string? tool = null,
        string? termsUrl = null,
        bool commercialCleared = false,
        bool sampleLocked = false) =>
        Command(new
        {
            type = "ImportStems",
            paths = new List<string>(paths),
            provider,
            tool,
            terms_url = termsUrl,
            commercial_cleared = commercialCleared,
            sample_locked = sampleLocked,
        });

    // cards

    /// <summary>One card of a marker (<paramref name="kind"/>: declick, denoise, deess, deshimmer, eq, …);
    /// null leaves that part as it is. <paramref name="render"/> false waits for more changes.</summary>
    public void SetCard(string mark, string kind, bool? on = null, double? amount = null, double? cents = null, double? shiftMs = null, bool? formant = null, bool render = true) =>
        Command(new { type = "SetCard", mark, kind, on, amount, cents, shift_ms = shiftMs, formant, render });

    public void ResetCards(string mark) => Command(new { type = "ResetCards", mark });

    // the finished song, lyrics, the release checklist, the AI

    /// <summary>app.json's <c>master</c> (denoise, soften, loudness, target, ceiling…). Returns whether the
    /// finished song is out of date now.</summary>
    public bool SetMasterSettings(JsonObject settings) => Command(new { type = "SetMasterSettings", settings })["out_of_date"]?.GetValue<bool>() == true;

    public double NudgeLyrics(double delta) => Command(new { type = "NudgeLyrics", delta })["offset"]?.GetValue<double>() ?? 0;

    public void ResetLyricsOffset() => Command(new { type = "ResetLyricsOffset" });

    /// <summary>발매 전 점검표: <c>rows</c> (six, each with title, state, state_label, detail, caution) and the
    /// warning counts; compared with a slot's audio when one is given.</summary>
    public JsonObject ReleaseChecklist(int? comparison = null) => Command(new { type = "ReleaseChecklist", comparison });

    /// <summary>Whether an AI read the requests lately: <c>mcp</c> is not_connected, connected or seen_before.</summary>
    public JsonObject RefreshMcp() => Command(new { type = "RefreshMcp" });

    // retake (직접 다시 부르기)

    public JsonObject StartRetakeSession(string mark) => Command(new { type = "StartRetakeSession", mark });

    public JsonObject RetakeGetState() => Command(new { type = "RetakeGetState" });

    public JsonObject RetakeRecordStart(double? latencyMs = null) => Command(new { type = "RetakeRecordStart", latency_ms = latencyMs });

    public JsonObject RetakeRecordStop() => Command(new { type = "RetakeRecordStop" });

    public JsonObject RetakeImportTake(string path) => Command(new { type = "RetakeImportTake", path });

    public JsonObject RetakeUpdate(
        string? activeTakeId = null,
        double? gainDb = null,
        double? latencyCompMs = null,
        double? tailFadeMs = null,
        double? roomBlend = null) =>
        Command(new
        {
            type = "RetakeUpdate",
            active_take_id = activeTakeId,
            gain_db = gainDb,
            latency_comp_ms = latencyCompMs,
            tail_fade_ms = tailFadeMs,
            room_blend = roomBlend,
        });

    public JsonObject RetakeDeleteTake(string id) => Command(new { type = "RetakeDeleteTake", id });

    public JsonObject RetakePreview(bool solo = false) => Command(new { type = "RetakePreview", solo });

    public JsonObject RetakeCommit() => Command(new { type = "RetakeCommit" });

    public JsonObject RetakeClose() => Command(new { type = "RetakeClose" });

    // MARK: AfterTake Link (the iPhone app, over Tailscale)

    /// <summary>Starts the Link server; answers its status (as <see cref="GetLinkStatus"/>). Already running,
    /// answers the status of the one running. Defaults to Tailscale or loopback on port 48120.
    /// Set <paramref name="allowLan"/> to true to permit plaintext private LAN clients. Defaults include
    /// the paired phones in %APPDATA%\AfterTake\link.json, the pairing window open for 300 s. Tests pass
    /// <c>bindHost: "127.0.0.1", port: 0</c> and their own <paramref name="tokenStorePath"/>.</summary>
    public JsonObject StartLink(string? bindHost = null, int? port = null, string? tokenStorePath = null, double? pairingSeconds = null, string? serverName = null, string? cacheDir = null, string? transcoder = null, bool? allowLan = null) =>
        Command(new { type = "StartLink", bind_host = bindHost, allow_lan = allowLan, port, token_store_path = tokenStorePath, pairing_seconds = pairingSeconds, server_name = serverName, cache_dir = cacheDir, transcoder });

    /// <summary>Stops it: every connection closes. Returns whether one was running.</summary>
    public bool StopLink() => Command(new { type = "StopLink" })["stopped"]?.GetValue<bool>() == true;

    /// <summary><c>running</c>, <c>port</c>, <c>pin</c>, <c>pairing_open</c> (and <c>pairing_seconds_left</c>),
    /// <c>connected</c> (phones with the event stream open), <c>devices</c>, <c>tailscale_addresses</c> and
    /// <c>local_addresses</c> (<c>{name, ip}</c>), <c>tailscale_connected</c>, <c>pairing_uri</c>
    /// (<c>aftertake-link://pair?…</c>, for the QR code) and <c>pairing_host_is_tailscale</c>.</summary>
    public JsonObject GetLinkStatus() => Command(new { type = "GetLinkStatus" });

    /// <summary>A new PIN, and the pairing window open again; returns the status with the new <c>pin</c>.</summary>
    public JsonObject RotateLinkPin(double? pairingSeconds = null) => Command(new { type = "RotateLinkPin", pairing_seconds = pairingSeconds });

    public JsonObject OpenLinkPairing(double? seconds = null) => Command(new { type = "OpenLinkPairing", seconds });

    public JsonObject CloseLinkPairing() => Command(new { type = "CloseLinkPairing" });

    /// <summary>One phone's pairing ends (<paramref name="deviceId"/>), or every phone's (null); every open
    /// session ends with it.</summary>
    public JsonObject RevokeLinkDevices(string? deviceId = null) => Command(new { type = "RevokeLinkDevices", device_id = deviceId });

    // MARK: strings across the boundary

    /// <summary>Runs a native call that returns a string of the core's, and gives the string back to it.</summary>
    private unsafe string? Call(Func<nint, nint> native)
    {
        bool taken = false;
        try
        {
            _handle.DangerousAddRef(ref taken);
            return Take((byte*)native(_handle.DangerousGetHandle()));
        }
        finally
        {
            if (taken)
            {
                _handle.DangerousRelease();
            }
        }
    }

    /// <summary>Copies a string the core returned, then frees it there.</summary>
    private static unsafe string? Take(byte* text)
    {
        if (text is null)
        {
            return null;
        }
        try
        {
            return Marshal.PtrToStringUTF8((nint)text);
        }
        finally
        {
            NativeCore.aftertake_core_free_string(text);
        }
    }

    private static byte[] Utf8Z(string text)
    {
        byte[] bytes = new byte[Encoding.UTF8.GetByteCount(text) + 1];
        Encoding.UTF8.GetBytes(text, bytes);
        return bytes;
    }

    private static unsafe CoreException LastError(string fallback) => Failure(Take(NativeCore.aftertake_core_last_error()), fallback);

    private static CoreException Failure(string? errorJson, string fallback)
    {
        if (errorJson is not null && JsonNode.Parse(errorJson) is JsonObject error)
        {
            return new CoreException(error["code"]?.GetValue<string>() ?? "internal", error["message"]?.GetValue<string>() ?? fallback);
        }
        return new CoreException("internal", fallback);
    }
}
