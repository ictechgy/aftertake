// AfterTakeCoreClient.cs: what the WinUI 3 app uses of aftertake_core.dll.
//
//   using var core = new AfterTakeCoreClient();                  // the default output device
//   core.Command(new { type = "OpenProject", dir });               // JSON in, JSON out; throws CoreException
//   core.Command(new { type = "Play" });
//   core.TrySnapshot(out var now);                                 // every frame: no JSON, no allocation
//   foreach (var e in core.PollEvents()) { ... }                   // files_changed, engine_progress, engine_done, playing_changed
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
public sealed unsafe class AfterTakeCoreClient : IDisposable
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = null };
    private readonly CoreSafeHandle _handle;

    /// <param name="config">An object serialised to the configuration JSON (see aftertake_core.h), or null for
    /// the defaults: <c>new { output = "device", lang = "ko", playhead_offset_ms = 0 }</c>.</param>
    public AfterTakeCoreClient(object? config = null)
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
    public JsonObject CommandJson(string commandJson)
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

    /// <summary>The transport as it is now. Call it every frame. False when the handle is gone.</summary>
    public bool TrySnapshot(out TransportSnapshot snapshot)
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
    public IReadOnlyList<JsonObject> PollEvents()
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
    public int CopyPeaks(int slot, long first, Span<float> min, Span<float> max)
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

    private SpectrogramTilePixels CopyTile(int slot, int tile, bool dark, int format)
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

    // MARK: strings across the boundary

    /// <summary>Runs a native call that returns a string of the core's, and gives the string back to it.</summary>
    private string? Call(Func<nint, nint> native)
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
    private static string? Take(byte* text)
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

    private static CoreException LastError(string fallback) => Failure(Take(NativeCore.aftertake_core_last_error()), fallback);

    private static CoreException Failure(string? errorJson, string fallback)
    {
        if (errorJson is not null && JsonNode.Parse(errorJson) is JsonObject error)
        {
            return new CoreException(error["code"]?.GetValue<string>() ?? "internal", error["message"]?.GetValue<string>() ?? fallback);
        }
        return new CoreException("internal", fallback);
    }
}
