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
// same files compile in a plain test project (Core.Tests lists each of them).
//
// The class is in parts, by what the commands are about:
//   AfterTakeCoreClient.cs          the handle, Command / CommandAsync, the snapshot, the events, the two states
//   AfterTakeCoreClient.Song.cs     the song screen: markers, fixes, stems, the finished song, peaks and tiles
//   AfterTakeCoreClient.Beat.cs     the beat screen
//   AfterTakeCoreClient.Link.cs     AfterTake Link (the iPhone app)
//   AfterTakeCoreClient.Retake.cs   Vocal Retake (직접 다시 부르기)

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
    public int[] Marks { get; init; } = [];

    // Handled commands still show the user why they were refused. Unexpected codes stay diagnostic.
    internal bool IsExpectedRefusal => Code is
        "mac_beat_audio" or "unsupported_format" or "unsupported_schema_version" or
        "invalid_argument" or "invalid_state" or "invalid_audio" or "invalid_name" or
        "no_project" or "missing_fixes" or "stale_fixes" or "engine_cancelled";

    /// <summary>A project was not left because its marks.json could not be written: the edits are still in memory.</summary>
    public bool IsUnsavedMarks => Code == "io" && Message.Contains("marks.json", StringComparison.OrdinalIgnoreCase);

    /// <summary>A project export was refused because an unresolved marks.json conflict draft exists.</summary>
    public bool IsMarksConflict => IsUnsavedMarks && Message.TrimEnd().EndsWith("marks.json conflict", StringComparison.OrdinalIgnoreCase);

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
public sealed partial class AfterTakeCoreClient : IDisposable
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = null };
    private readonly CoreSafeHandle _handle;

    /// <summary>Raised whenever a core command reply reports one or more newly launched engine job IDs.</summary>
    public event Action<long>? JobStarted;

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
            long? primaryJob = null;
            if (parsed["job"] is JsonValue single && single.TryGetValue(out long jobId))
            {
                primaryJob = jobId;
                JobStarted?.Invoke(jobId);
            }
            if (parsed["jobs"] is JsonArray many)
            {
                foreach (JsonNode? item in many)
                    if (item is JsonValue v && v.TryGetValue(out long id) && id != primaryJob)
                        JobStarted?.Invoke(id);
            }
            return parsed;
        }
        throw Failure(parsed["error"]?.ToJsonString(), "the command failed");
    }

    /// <summary>Returns true when the native core reports any active, retake, or pending-render jobs.
    /// Fails closed (returns true) when status cannot be determined so live work is never disposed.</summary>
    public bool HasLiveJobs()
    {
        try
        {
            JsonNode? node = Command(new { type = "GetState" })["live_jobs"];
            if (node is JsonValue v && v.TryGetValue(out int count))
                return count > 0;
            return true;
        }
        catch (CoreException)
        {
            return true;
        }
    }

    /// <summary>A command that takes time (OpenProject, LoadAudioSlot, ComputeSpectrogram…), off the UI thread.</summary>
    public Task<JsonObject> CommandAsync(object command, CancellationToken cancel = default)
    {
        string json = JsonSerializer.Serialize(command, Json);
        return Task.Run(() => CommandJson(json), cancel);
    }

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

    public void Dispose() => _handle.Dispose();

    // MARK: the two screens' states

    /// <summary>The whole song screen: markers, the open marker's fixes, folds, counts, the checkup, the easy
    /// side's places, undo, the finished song and its codec previews.</summary>
    public JsonObject GetAppState() => Command(new { type = "GetAppState" });

    public Task<JsonObject> GetAppStateAsync(CancellationToken cancel = default) => CommandAsync(new { type = "GetAppState" }, cancel);

    /// <summary>The whole beat screen: the document, its mixer, the transport of it, undo and the proposals.</summary>
    public JsonObject GetBeatState() => Command(new { type = "GetBeatState" });

    // MARK: what the parts share

    private static string? MarkId(JsonObject reply) => reply["mark_id"]?.GetValue<string>();

    private static double[]? Range(double? start, double? end) => start is double a && end is double b ? new[] { a, b } : null;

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
            return new CoreException(error["code"]?.GetValue<string>() ?? "internal", error["message"]?.GetValue<string>() ?? fallback)
            { Marks = error["marks"]?.Deserialize<int[]>() ?? [] };
        }
        return new CoreException("internal", fallback);
    }
}
