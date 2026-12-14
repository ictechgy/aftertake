// NativeCore.cs: the raw P/Invoke surface of aftertake_core.dll (windows/core/include/aftertake_core.h).
//
// One declaration per exported function, nothing more: AfterTakeCoreClient is what the app uses.
// A test in windows/core/src/ffi/mod.rs reads this file and fails when a function exported by the core is
// missing here, when TransportSnapshot's fields are in another order than the Rust struct's, or when
// AbiVersion / TransportSnapshotSize differ from the core's.
//
// Needs .NET 8 or later (LibraryImport, source-generated marshalling) and <AllowUnsafeBlocks>true</AllowUnsafeBlocks>.

using System;
using System.Runtime.InteropServices;

namespace AfterTake.Core;

/// <summary>The transport as the UI reads it every frame. Mirrors <c>AfterTakeTransportSnapshot</c>:
/// 96 bytes, sequential, 8-byte packing; every field blittable.</summary>
/// <remarks>
/// Offsets, as the core's own test pins them:
/// SnapshotSeq 0, Time 8, Duration 16, LoopStart 24, LoopEnd 32, Speed 40, LevelL 48, LevelR 56,
/// OutputLatency 64, LoadedSlotsMask 72, ActiveSlot 76, Playing 80, HearingRemoved 81, Looping 82,
/// LoudnessMatch 83, ProjectOpen 84, Reserved 85..87, SampleRate 88, DeviceChanges 92.
/// </remarks>
[StructLayout(LayoutKind.Sequential, Pack = 8, Size = NativeCore.TransportSnapshotSize)]
public unsafe struct TransportSnapshot
{
    /// <summary>Counts the snapshots taken of this handle.</summary>
    public ulong SnapshotSeq;
    /// <summary>Seconds: the cursor (while playing, what is leaving the speakers now).</summary>
    public double Time;
    public double Duration;
    /// <summary>The range that repeats, in seconds; both 0 while nothing repeats.</summary>
    public double LoopStart;
    public double LoopEnd;
    /// <summary>Playback speed, 0.25 to 1.</summary>
    public double Speed;
    /// <summary>The meter, 0 to 1 over −48 to 0 dBFS; 0 while stopped.</summary>
    public double LevelL;
    public double LevelR;
    /// <summary>Seconds from a buffer being filled to its sound, the playhead offset included.</summary>
    public double OutputLatency;
    /// <summary>Bit <c>slot</c> set: that slot has audio.</summary>
    public uint LoadedSlotsMask;
    /// <summary>0 original, 1–9 fixes, 10 spare, 11 the finished song, 12–14 codec versions.</summary>
    public int ActiveSlot;
    public byte Playing;
    /// <summary>차이 듣기: what the active slot's version took out is heard.</summary>
    public byte HearingRemoved;
    public byte Looping;
    public byte LoudnessMatch;
    /// <summary>0: no project is open, and every other field but SnapshotSeq is 0.</summary>
    public byte ProjectOpen;
    private fixed byte Reserved[3];
    /// <summary>The song's sample rate (Hz).</summary>
    public uint SampleRate;
    /// <summary>How many times the output device changed under the stream.</summary>
    public uint DeviceChanges;

    public readonly bool IsPlaying => Playing != 0;
    public readonly bool IsHearingRemoved => HearingRemoved != 0;
    public readonly bool IsLooping => Looping != 0;
    public readonly bool IsLoudnessMatched => LoudnessMatch != 0;
    public readonly bool IsProjectOpen => ProjectOpen != 0;
    public readonly bool HasSlot(int slot) => slot is >= 0 and < 32 && (LoadedSlotsMask & (1u << slot)) != 0;
}

/// <summary>The functions aftertake_core.dll exports. Strings are UTF-8; a returned <c>byte*</c> string is
/// given back with <see cref="aftertake_core_free_string"/>.</summary>
internal static unsafe partial class NativeCore
{
    /// <summary>The library's name: aftertake_core.dll beside the app (libaftertake_core.dylib on a Mac).</summary>
    public const string Library = "aftertake_core";

    /// <summary>The ABI this binding was written against (<c>AFTERTAKE_CORE_ABI_VERSION</c>).</summary>
    public const uint AbiVersion = 1;

    /// <summary><c>sizeof(AfterTakeTransportSnapshot)</c>.</summary>
    public const int TransportSnapshotSize = 96;

    public const int PixelRgba8 = 0;
    /// <summary><c>DirectXPixelFormat.B8G8R8A8UIntNormalized</c>, for a Win2D CanvasBitmap.</summary>
    public const int PixelBgra8 = 1;

    [LibraryImport(Library)]
    public static partial uint aftertake_core_abi_version();

    [LibraryImport(Library)]
    public static partial uint aftertake_core_transport_snapshot_size();

    [LibraryImport(Library)]
    public static partial nint aftertake_core_create(byte* configJson, byte** errOut);

    [LibraryImport(Library)]
    public static partial void aftertake_core_destroy(nint handle);

    [LibraryImport(Library)]
    public static partial byte* aftertake_core_command(nint handle, byte* cmdJson);

    [LibraryImport(Library)]
    public static partial int aftertake_core_transport_snapshot(nint handle, TransportSnapshot* snapshot);

    [LibraryImport(Library)]
    public static partial byte* aftertake_core_poll_events(nint handle);

    [LibraryImport(Library)]
    public static partial int aftertake_core_copy_peaks(nint handle, uint slot, ulong first, uint count, float* outMin, float* outMax);

    [LibraryImport(Library)]
    public static partial int aftertake_core_copy_spectrogram_tile(
        nint handle, uint slot, uint tile, int pixelFormat, int dark, byte* output, nuint capacity, uint* outWidth, uint* outHeight);

    [LibraryImport(Library)]
    public static partial byte* aftertake_core_last_error();

    [LibraryImport(Library)]
    public static partial void aftertake_core_free_string(byte* text);

    /// <summary>Checks, once, that the DLL beside the app is the one this binding was written for: the same
    /// ABI version, and a snapshot struct of the same size as ours. Throws otherwise, before any other call
    /// can read memory laid out differently.</summary>
    public static void CheckLayout()
    {
        uint abi = aftertake_core_abi_version();
        if (abi != AbiVersion)
        {
            throw new InvalidOperationException($"aftertake_core speaks ABI {abi}; this app was built for {AbiVersion}.");
        }
        uint theirs = aftertake_core_transport_snapshot_size();
        int ours = sizeof(TransportSnapshot);
        if (theirs != TransportSnapshotSize || ours != TransportSnapshotSize)
        {
            throw new InvalidOperationException(
                $"TransportSnapshot is {ours} bytes here and {theirs} in aftertake_core; both must be {TransportSnapshotSize}.");
        }
        // field offsets, as windows/core/src/ffi/mod.rs pins them
        Check(nameof(TransportSnapshot.Time), 8);
        Check(nameof(TransportSnapshot.OutputLatency), 64);
        Check(nameof(TransportSnapshot.LoadedSlotsMask), 72);
        Check(nameof(TransportSnapshot.ActiveSlot), 76);
        Check(nameof(TransportSnapshot.Playing), 80);
        Check(nameof(TransportSnapshot.ProjectOpen), 84);
        Check(nameof(TransportSnapshot.SampleRate), 88);
        Check(nameof(TransportSnapshot.DeviceChanges), 92);

        static void Check(string field, int expected)
        {
            int at = (int)Marshal.OffsetOf<TransportSnapshot>(field);
            if (at != expected)
            {
                throw new InvalidOperationException($"TransportSnapshot.{field} is at {at}, the core has it at {expected}.");
            }
        }
    }
}
