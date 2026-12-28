// AfterTakeCoreClient.Song.cs: the song screen's commands, and a slot's peaks and spectrogram tiles.
//
// A part of AfterTakeCoreClient (AfterTakeCoreClient.cs has the handle, Command and the shared helpers).
// No WinUI type is used here: the file compiles in the plain test project too (Core.Tests).

using System;
using System.Buffers;
using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace AfterTake.Core;

public sealed partial class AfterTakeCoreClient
{
    // MARK: the song screen
    //
    // AppModel's work, done in the core (aftertake_core.h lists the commands). The screen draws GetAppState;
    // a command changes it, then the screen reads GetAppState again (and after files_changed or engine_done
    // events). Texts in the state are {"key","args","ko"} objects: Strings.Render turns one into the app's
    // language. A command that opens a marker or a fix reads its audio before it answers: from the UI
    // thread, send those with CommandAsync (or the Async wrappers).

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

    /// <summary>Deletes one or more markers atomically as a single undo step.</summary>
    public JsonObject DeleteMarks(IEnumerable<string> ids, IReadOnlyDictionary<string, string>? expectedRevisions = null) =>
        Command(new
        {
            type = "DeleteMarks",
            ids = new List<string>(ids),
            expected_revisions = expectedRevisions is null ? null : new Dictionary<string, string>(expectedRevisions),
        });

    public void UndoDelete() => Command(new { type = "UndoDelete" });

    public void DismissDeleted(ulong token) => Command(new { type = "DismissDeleted", token });

    public void MoveMark(string id, double start) => Command(new { type = "MoveMark", id, start });

    public bool BeginMarkDrag(string id, double? expectedStart = null, double? expectedEnd = null) =>
        Command(new { type = "BeginMarkDrag", id, expected_start = expectedStart, expected_end = expectedEnd })["started"]?.GetValue<bool>() == true;

    public void EndMarkDrag(string id, bool cancel = false) => Command(new { type = "EndMarkDrag", id, cancel });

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

    /// <summary>marks.json as it would be written now, as text for a copy kept elsewhere. Nothing is written here.</summary>
    public string MarksRecovery() => Command(new { type = "MarksRecovery" })["file"]!.ToJsonString(RecoveryJson) + "\n";

    private static readonly JsonSerializerOptions RecoveryJson = new()
    {
        WriteIndented = true,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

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

    public int ListenMaster(double? aroundStart = null, double? aroundEnd = null) => ActiveSlot(Command(new { type = "ListenMaster", around = Range(aroundStart, aroundEnd) }));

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

    public void SetStemMix(IEnumerable<int> solo, IEnumerable<int> mute) =>
        Command(new { type = "SetStemMix", solo = new List<int>(solo), mute = new List<int>(mute) });

    public Waveform LoadStem(int index, string? path)
    {
        JsonObject reply = Command(new { type = "LoadStem", index, path });
        if (path is null || reply["min"] is not JsonArray minArr || reply["max"] is not JsonArray maxArr)
            return Waveform.None;
        int count = Math.Min(minArr.Count, maxArr.Count);
        if (count == 0) return Waveform.None;
        var min = new float[count];
        var max = new float[count];
        for (int i = 0; i < count; i++)
        {
            min[i] = (float)(minArr[i]?.GetValue<double>() ?? 0);
            max[i] = (float)(maxArr[i]?.GetValue<double>() ?? 0);
        }
        return new Waveform(min, max, reply["seconds"]?.GetValue<double>() ?? 0);
    }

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

    /// <summary>Save the open song's marks and start a master job that refuses stale fixes.</summary>
    public JsonObject StartMaster() => StartMaster(allowStale: false);

    public JsonObject StartMaster(
        bool allowStale,
        string? exportFolder = null,
        JsonObject? expectedSettings = null,
        IReadOnlyList<JsonObject>? allowedStaleMarks = null,
        IReadOnlyList<JsonObject>? expectedChoices = null) =>
        Command(new
        {
            type = "StartMaster",
            allow_stale = allowStale,
            export_folder = exportFolder,
            expected_settings = expectedSettings,
            allowed_stale_marks = allowedStaleMarks,
            expected_choices = expectedChoices,
        });

    // the checkup (곡 점검)

    /// <summary>Starts the engine's checkup. Its end is an engine_done event with "app": "checkup".</summary>
    public JsonObject RunCheckup() => Command(new { type = "RunCheckup" });

    /// <summary>Starts the engine's beat/bar analysis (<c>tempo.json</c>). Its end is an <c>engine_done</c> event with <c>"app": "beats"</c>.</summary>
    public JsonObject AnalyzeBeats(bool force = false) => Command(new { type = "AnalyzeBeats", force });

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
    public JsonObject SeparateLocalStems(
        string mode = "vocals",
        string quality = "fast",
        bool acceptResearchWeights = false,
        string? model = null)
    {
        if (string.IsNullOrWhiteSpace(model))
            return Command(new { type = "SeparateLocalStems", mode, quality, accept_research_weights = acceptResearchWeights });
        return Command(new { type = "SeparateLocalStems", mode, quality, model, accept_research_weights = acceptResearchWeights });
    }

    /// <summary>Brings back the stems a local split kept (the state's <c>stems.can_restore_backup</c>); its end is
    /// an engine_done event with "app": "stems_restore".</summary>
    public JsonObject RestoreStemsBackup() => Command(new { type = "RestoreStemsBackup" });

    /// <summary>Imports external stem files, folders, or Suno ZIPs onto the open song (engine
    /// <c>import --attach-to --stems-only</c>); its end is an <c>engine_done</c> event with
    /// <c>"app": "stems_import"</c>.</summary>
    public JsonObject ImportStems(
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

    public JsonObject ListStemRunners() => Command(new { type = "ListStemRunners" });

    public JsonObject SaveStemRunner(JsonObject runner) => Command(new { type = "SaveStemRunner", runner });

    public bool DeleteStemRunner(string id) => Command(new { type = "DeleteStemRunner", id })["removed"]?.GetValue<bool>() == true;

    public JsonObject ResetStemRunners(string? expectedSha256 = null) =>
        Command(new { type = "ResetStemRunners", expected_sha256 = expectedSha256 });

    public JsonObject RunCustomStemRunner(string runnerId, string? sampleLocked = null) =>
        Command(new { type = "RunCustomStemRunner", runner_id = runnerId, sample_locked = sampleLocked });

    // cards

    /// <summary>One card of a marker (<paramref name="kind"/>: declick, denoise, deess, deshimmer, eq, …);
    /// null leaves that part as it is. <paramref name="render"/> false waits for more changes.</summary>
    public void SetCard(string mark, string kind, bool? on = null, double? amount = null, double? cents = null, double? shiftMs = null, bool? formant = null, bool render = true) =>
        Command(new { type = "SetCard", mark, kind, on, amount, cents, shift_ms = shiftMs, formant, render });

    public void ResetCards(string mark) => Command(new { type = "ResetCards", mark });

    // the finished song, lyrics, the release checklist, the AI

    /// <summary>app.json's <c>master</c> (denoise, soften, loudness, target, ceiling…). Returns whether the
    /// finished song is out of date now.</summary>
    public bool SetMasterSettings(JsonObject settings, JsonObject? expectedSettings = null) =>
        Command(new { type = "SetMasterSettings", settings, expected_settings = expectedSettings })["out_of_date"]?.GetValue<bool>() == true;

    public double NudgeLyrics(double delta) => Command(new { type = "NudgeLyrics", delta })["offset"]?.GetValue<double>() ?? 0;

    public void ResetLyricsOffset() => Command(new { type = "ResetLyricsOffset" });

    /// <summary>발매 전 점검표: <c>rows</c> (six, each with title, state, state_label, detail, caution) and the
    /// warning counts; compared with a slot's audio when one is given.</summary>
    public JsonObject ReleaseChecklist() => Command(new { type = "ReleaseChecklist" });

    /// <summary>Whether an AI read the requests lately: <c>mcp</c> is not_connected, connected or seen_before.</summary>
    public JsonObject RefreshMcp() => Command(new { type = "RefreshMcp" });

    // MARK: what the timeline draws

    /// <summary>A JSON file of the open project as it is on disk (lyrics.json, tempo.json, melody.json); null for one that
    /// is not there. One that cannot be read is a <see cref="CoreException"/>.</summary>
    public JsonNode? ReadJson(string name)
    {
        JsonObject reply = Command(new { type = "ReadJson", name });
        JsonNode? value = reply["value"];
        reply.Remove("value");    // the caller's own, without a copy: the notes of a song are a large file
        return value;
    }

    /// <summary>A slot's whole waveform (<c>ComputePeaks</c> and <see cref="CopyPeaks"/>), with the length it covers.</summary>
    public Waveform ReadWaveform(int slot)
    {
        JsonObject peaks = Command(new { type = "ComputePeaks", slot });
        int blocks = peaks["blocks"].Number() is { } count ? (int)count : 0;
        var min = new float[blocks];
        var max = new float[blocks];
        return blocks > 0 && CopyPeaks(slot, 0, min, max) == blocks ? new Waveform(min, max, peaks["seconds"].Number() ?? 0) : Waveform.None;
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
}
