// StemTimeEstimator.cs: advisory pre-separation duration estimates and live ETA smoothing for Windows.
// Cache filenames match engine/src/aftertake_engine/models.py. No WinUI types, so Core.Tests runs it directly.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace AfterTake.Core;

public enum StemEstimateKind
{
    LocalVocals,
    LocalFour,
    LocalSix,
    DeformerM,
    DeformerS,
    DemucsCli,
    AudioSeparator,
    StemFissionSmall,
    StemFissionLargeVocals,
    CustomGeneric,
}

public sealed record StemEstimateTarget(StemEstimateKind Kind, string? Model = null)
{
    public static readonly StemEstimateTarget LocalVocals = new(StemEstimateKind.LocalVocals);
    public static StemEstimateTarget LocalFour(string? model) => new(StemEstimateKind.LocalFour, string.IsNullOrWhiteSpace(model) ? "subroformer" : model.Trim().ToLowerInvariant());
    public static readonly StemEstimateTarget LocalSix = new(StemEstimateKind.LocalSix);
    public static readonly StemEstimateTarget DeformerM = new(StemEstimateKind.DeformerM);
    public static readonly StemEstimateTarget DeformerS = new(StemEstimateKind.DeformerS);
    public static readonly StemEstimateTarget DemucsCli = new(StemEstimateKind.DemucsCli);
    public static readonly StemEstimateTarget AudioSeparator = new(StemEstimateKind.AudioSeparator);
    public static readonly StemEstimateTarget StemFissionSmall = new(StemEstimateKind.StemFissionSmall);
    public static readonly StemEstimateTarget StemFissionLargeVocals = new(StemEstimateKind.StemFissionLargeVocals);
    public static readonly StemEstimateTarget CustomGeneric = new(StemEstimateKind.CustomGeneric);

    private static readonly Regex DeformerSRegex = new(@"(?<![a-z0-9])deformer[_-]s(?![a-z0-9])", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex DeformerMRegex = new(@"(?<![a-z0-9])deformer[_-]m(?![a-z0-9])", RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public static StemEstimateTarget FromCustomRunner(string id, string name, string executable, IEnumerable<string> args)
    {
        string argsText = string.Join(" ", args);
        if (DeformerSRegex.IsMatch(argsText)) return DeformerS;
        if (DeformerMRegex.IsMatch(argsText)) return DeformerM;
        string idAndName = $"{id} {name}";
        if (DeformerSRegex.IsMatch(idAndName)) return DeformerS;
        if (DeformerMRegex.IsMatch(idAndName)) return DeformerM;
        string all = $"{id} {name} {executable} {argsText}".ToLowerInvariant();
        if (all.Contains("stem-fission", StringComparison.Ordinal) || all.Contains("stem_fission", StringComparison.Ordinal)
            || all.Contains("stem fission", StringComparison.Ordinal))
        {
            // `--model` decides; a runner without it goes by its id and name
            if (argsText.Contains("v1-large", StringComparison.OrdinalIgnoreCase)) return StemFissionLargeVocals;
            if (argsText.Contains("v1-small", StringComparison.OrdinalIgnoreCase)) return StemFissionSmall;
            return idAndName.Contains("large", StringComparison.OrdinalIgnoreCase) ? StemFissionLargeVocals : StemFissionSmall;
        }
        if (all.Contains("deformer", StringComparison.Ordinal)) return DeformerM;
        if (all.Contains("demucs", StringComparison.Ordinal)) return DemucsCli;
        if (all.Contains("audio-separator", StringComparison.Ordinal) || all.Contains("audio_separator", StringComparison.Ordinal))
            return AudioSeparator;
        return CustomGeneric;
    }
}

public sealed record StemTimeEstimate(
    int MinSeconds,
    int MaxSeconds,
    bool WeightsCached,
    bool UsesReferenceSongDuration,
    string RangeText)
{
    public string CompactBadgeText => RangeText;
    public string HudInitialHintText => Strings.T("예상 %@", RangeText);

    public string FormSummaryText
    {
        get
        {
            if (!WeightsCached) return Strings.T("예상 소요 시간 %@ · 최초 다운로드 별도", RangeText);
            return UsesReferenceSongDuration
                ? Strings.T("예상 소요 시간 %@ (3분 곡 기준)", RangeText)
                : Strings.T("예상 소요 시간 %@", RangeText);
        }
    }

    public string ConsentPrimaryText => UsesReferenceSongDuration
        ? Strings.T("예상 소요 시간 %@ (3분 곡 기준)", RangeText)
        : RangeText;

    public string RunnerCardText => UsesReferenceSongDuration
        ? Strings.T("3분 곡 기준 예상 소요 시간: %@", RangeText)
        : Strings.T("현재 곡 예상 소요 시간: %@", RangeText);

    public string? ExceedsTimeoutWarning(int timeoutSeconds)
    {
        if (timeoutSeconds <= 0 || MaxSeconds <= timeoutSeconds) return null;
        int mins = Math.Max(1, (timeoutSeconds + 30) / 60);
        return Strings.T("제한 시간(%lld분)을 넘길 수 있어요 · 설정에서 제한 시간을 늘려 주세요", mins);
    }
}

public static class StemTimeEstimator
{
    public const double ReferenceSongDuration = 180.0;

    public static string ModelCacheRoot(Func<string, string?>? getEnv = null)
    {
        getEnv ??= Environment.GetEnvironmentVariable;
        string? raw = getEnv("AFTERTAKE_MODEL_CACHE");
        if (!string.IsNullOrWhiteSpace(raw)) return ExpandHome(raw.Trim());
        return Path.Combine(UserFolders.Local, "AfterTake", "models");
    }

    public static string DisplayModelCacheRoot(Func<string, string?>? getEnv = null)
    {
        getEnv ??= Environment.GetEnvironmentVariable;
        string? raw = getEnv("AFTERTAKE_MODEL_CACHE");
        if (string.IsNullOrWhiteSpace(raw)) return @"%LOCALAPPDATA%\AfterTake\models\";
        string root = ExpandHome(raw.Trim());
        char sep = Path.DirectorySeparatorChar;
        return root.EndsWith('/') || root.EndsWith('\\') ? root : root + sep;
    }

    public static bool IsManagedDeFormerExecutable(string? executable, Func<string, string?>? getEnv = null) =>
        IsInManagedVenv(executable, "deformer", getEnv);

    public static bool IsManagedStemFissionExecutable(string? executable, Func<string, string?>? getEnv = null) =>
        IsInManagedVenv(executable, "stem-fission", getEnv);

    // A managed install whose arguments and device AfterTake knows (DeFormer, Stem Fission).
    public static bool IsManagedRunnerExecutable(string? executable, Func<string, string?>? getEnv = null) =>
        IsManagedDeFormerExecutable(executable, getEnv) || IsManagedStemFissionExecutable(executable, getEnv);

    private static bool IsInManagedVenv(string? executable, string venvGroup, Func<string, string?>? getEnv)
    {
        if (string.IsNullOrWhiteSpace(executable)) return false;
        try
        {
            string venvDir = Path.GetFullPath(Path.Combine(ManagedRunnerLogic.RunnersRoot(getEnv), "_venvs", venvGroup));
            string fullExe = Path.GetFullPath(executable.Trim());
            string prefix = venvDir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
                + Path.DirectorySeparatorChar;
            return fullExe.StartsWith(prefix, OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);
        }
        catch (ArgumentException) { return false; }
        catch (NotSupportedException) { return false; }
        catch (PathTooLongException) { return false; }
    }

    private static string ExpandHome(string path)
    {
        if (path == "~")
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return string.IsNullOrWhiteSpace(home) ? path : home;
        }
        if (path.StartsWith("~/", StringComparison.Ordinal) || path.StartsWith("~\\", StringComparison.Ordinal))
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrWhiteSpace(home))
                return Path.Combine(home, path[2..]);
        }
        return path;
    }

    // Exact relative paths matching engine/src/aftertake_engine/models.py (_local_candidate + extra_files).
    public static string[] RequiredCacheRelativePaths(StemEstimateTarget target) => target.Kind switch
    {
        StemEstimateKind.LocalVocals =>
        [
            "kim-melband-roformer-onnx/mel-roformer.fp16.onnx",
            "kim-melband-roformer-onnx/LICENSE",
        ],
        StemEstimateKind.LocalFour => target.Model switch
        {
            "subroformer" =>
            [
                "subroformer/subroformer_base_4stem_1400000_ema_perceptual_finetuned_200000_fp16.safetensors",
                "subroformer/LICENSE",
            ],
            "scnet" =>
            [
                "scnet-onnx/scnet.int8.onnx",
                "scnet-onnx/LICENSE",
            ],
            "hybrid" =>
            [
                "kim-melband-roformer-onnx/mel-roformer.fp16.onnx",
                "kim-melband-roformer-onnx/LICENSE",
                "scnet-large-onnx/scnet-large.int8.onnx",
                "scnet-large-onnx/LICENSE",
            ],
            _ => [],
        },
        _ => [],
    };

    public static bool AreWeightsCached(
        StemEstimateTarget target,
        string? cacheRoot = null,
        Func<string, bool>? fileExists = null)
    {
        string[] required = RequiredCacheRelativePaths(target);
        if (required.Length == 0) return true;
        string root = string.IsNullOrWhiteSpace(cacheRoot) ? ModelCacheRoot() : cacheRoot;
        fileExists ??= File.Exists;
        return required.All(rel => fileExists(Path.Combine(root, rel.Replace('/', Path.DirectorySeparatorChar))));
    }

    public static bool IsCudaManagedRunner(
        string? executable,
        IReadOnlyList<ManagedStemRunnerStatus>? runners = null,
        Func<string, string?>? getEnv = null)
    {
        if (string.IsNullOrWhiteSpace(executable)) return false;
        var cmp = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        string target = NormalizePathForCompare(executable);
        if (runners is { Count: > 0 })
        {
            foreach (ManagedStemRunnerStatus r in runners)
            {
                if (!string.IsNullOrWhiteSpace(r.Executable)
                    && string.Equals(NormalizePathForCompare(r.Executable), target, cmp))
                    return r.UsesCuda;
            }
        }
        string receiptsDir;
        try
        {
            string runnersRoot = ManagedRunnerLogic.RunnersRoot(getEnv);
            if (!Directory.Exists(runnersRoot)) return false;
            if ((File.GetAttributes(runnersRoot) & FileAttributes.ReparsePoint) != 0) return false;
            receiptsDir = Path.Combine(runnersRoot, "receipts");
            if (!Directory.Exists(receiptsDir)) return false;
            if ((File.GetAttributes(receiptsDir) & FileAttributes.ReparsePoint) != 0) return false;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }
        IEnumerable<string> files;
        try
        {
            files = Directory.EnumerateFiles(receiptsDir, "*.json").ToArray();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }
        foreach (string file in files)
        {
            try
            {
                if ((File.GetAttributes(file) & FileAttributes.ReparsePoint) != 0) continue;
                if (JsonNode.Parse(File.ReadAllText(file)) is not JsonObject obj) continue;
                string? recExe = obj["executable"] is JsonValue ev && ev.TryGetValue(out string? es) ? es : null;
                if (string.IsNullOrWhiteSpace(recExe)) continue;
                if (!string.Equals(NormalizePathForCompare(recExe), target, cmp)) continue;
                string? accel = obj["accelerator"] is JsonValue av && av.TryGetValue(out string? ac) ? ac : null;
                return string.Equals(accel, "cuda", StringComparison.OrdinalIgnoreCase);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or ArgumentException or NotSupportedException or PathTooLongException)
            {
                continue;
            }
        }
        return false;
    }

    public static bool ExplicitCpuDeviceArg(IReadOnlyList<string>? args) =>
        DeviceArgs(args).Any(v => string.Equals(v, "cpu", StringComparison.OrdinalIgnoreCase));

    /// <summary>Whether the runner is kept off the GPU: by its own `--device cpu`, or by AFTERTAKE_RUNNER_DEVICE=cpu
    /// where it picks the device itself (no `--device`, or `auto`). A device named there is used as named.</summary>
    public static bool RunsOnCpu(IReadOnlyList<string>? args, Func<string, string?>? getEnv = null)
    {
        if (ExplicitCpuDeviceArg(args)) return true;
        getEnv ??= Environment.GetEnvironmentVariable;
        return string.Equals(getEnv("AFTERTAKE_RUNNER_DEVICE")?.Trim(), "cpu", StringComparison.OrdinalIgnoreCase)
            && DeviceArgs(args).All(v => string.Equals(v, "auto", StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>Every value `--device` (or an abbreviation of it) is given, in order.</summary>
    private static IEnumerable<string> DeviceArgs(IReadOnlyList<string>? args)
    {
        if (args is null) yield break;
        for (int i = 0; i < args.Count; i++)
        {
            string tok = args[i].Trim();
            if (tok == "--") break;
            if (tok.StartsWith("--", StringComparison.Ordinal) && tok.Length > 2)
            {
                int eq = tok.IndexOf('=');
                string name = eq >= 0 ? tok[..eq] : tok;
                if ("--device".StartsWith(name, StringComparison.OrdinalIgnoreCase) && name.Length >= 5)
                {
                    string? val = eq >= 0 ? tok[(eq + 1)..].Trim() : (i + 1 < args.Count ? args[i + 1].Trim() : null);
                    if (!string.IsNullOrEmpty(val)) yield return val;
                }
                if (eq < 0 && i + 1 < args.Count && !"--help".StartsWith(name, StringComparison.OrdinalIgnoreCase))
                    i++;
            }
        }
    }

    public static bool EffectiveCudaGpu(
        string? executable,
        IReadOnlyList<string>? runnerArgs,
        IReadOnlyList<ManagedStemRunnerStatus>? runners = null,
        Func<string, string?>? getEnv = null)
    {
        if (RunsOnCpu(runnerArgs, getEnv)) return false;
        return IsCudaManagedRunner(executable, runners, getEnv);
    }

    private static string NormalizePathForCompare(string path)
    {
        string trimmed = path.Trim();
        try { return Path.GetFullPath(trimmed); }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException) { return trimmed; }
    }

    public static StemTimeEstimate Estimate(
        StemEstimateTarget target,
        double? songDuration,
        string quality,
        IReadOnlyList<string>? runnerArgs = null,
        bool isManagedRunner = false,
        string? cacheRoot = null,
        Func<string, bool>? fileExists = null,
        bool useCudaGpu = false)
    {
        bool usesRef = songDuration is null or <= 0 || !double.IsFinite(songDuration.Value);
        double dur = usesRef ? ReferenceSongDuration : Math.Max(15.0, songDuration!.Value);
        double qMult = string.Equals(quality, "precise", StringComparison.OrdinalIgnoreCase) ? 1.95 : 1.0;

        double? overlapOverride = ParseDeFormerOverlap(runnerArgs);
        const double seg = 176_400.0;
        double defaultOverlap = isManagedRunner ? 0.25 : 0.5;
        double overlap = Math.Clamp(overlapOverride ?? defaultOverlap, 0.0, 0.9999999);
        double overlapScale = (seg * (1.0 - 0.25)) / Math.Max(1.0, Math.Round(seg * (1.0 - overlap)));

        var (lowRate, highRate, lowFixed, highFixed, appliesQuality) = target.Kind switch
        {
            StemEstimateKind.LocalVocals => (0.75, 1.15, 5.0, 9.0, true),
            StemEstimateKind.LocalFour => target.Model switch
            {
                "subroformer" => (0.90, 1.45, 6.0, 10.0, true),
                "scnet" => (0.45, 0.75, 5.0, 8.0, true),
                "hybrid" => (1.50, 2.20, 8.0, 12.0, true),
                _ => (0.90, 1.45, 6.0, 10.0, true),
            },
            StemEstimateKind.LocalSix => (0.08, 0.16, 5.0, 8.0, true),
            StemEstimateKind.DeformerM => useCudaGpu
                ? (0.50 * overlapScale, 1.10 * overlapScale, 12.0, 22.0, false)
                : (14.0 * overlapScale, 24.0 * overlapScale, 15.0, 30.0, false),
            StemEstimateKind.DeformerS => useCudaGpu
                ? (0.22 * overlapScale, 0.50 * overlapScale, 8.0, 15.0, false)
                : (4.5 * overlapScale, 8.0 * overlapScale, 10.0, 20.0, false),
            StemEstimateKind.DemucsCli => useCudaGpu
                ? (0.06, 0.14, 5.0, 9.0, false)
                : (0.40, 0.80, 5.0, 9.0, false),
            StemEstimateKind.AudioSeparator => useCudaGpu
                ? (0.12, 0.30, 6.0, 11.0, false)
                : (0.55, 1.30, 6.0, 10.0, false),
            // the CUDA rates are estimates, not measured
            StemEstimateKind.StemFissionSmall => useCudaGpu
                ? (0.05, 0.12, 8.0, 20.0, false)
                : (1.0, 1.8, 10.0, 25.0, false),
            StemEstimateKind.StemFissionLargeVocals => useCudaGpu
                ? (0.30, 0.70, 15.0, 35.0, false)
                : (6.0, 10.0, 20.0, 45.0, false),
            _ => (0.45, 1.35, 5.0, 10.0, false),
        };

        double mult = appliesQuality ? qMult : 1.0;
        const double maxSeconds = 86_400.0 * 365.0;
        double rawLow = Math.Min(maxSeconds, dur * lowRate * mult + lowFixed);
        double rawHigh = Math.Min(maxSeconds, Math.Max(rawLow + 10.0, dur * highRate * mult + highFixed));
        int low = RoundEstimateSeconds(rawLow);
        int high = Math.Max(low, RoundEstimateSeconds(rawHigh));
        bool cached = AreWeightsCached(target, cacheRoot, fileExists);
        return new StemTimeEstimate(low, high, cached, usesRef, FormatRange(low, high));
    }

    private static double? ParseDeFormerOverlap(IReadOnlyList<string>? args)
    {
        if (args is null || args.Count == 0) return null;
        for (int i = 0; i < args.Count; i++)
        {
            string tok = args[i].Trim();
            if (tok == "--") break;
            if (tok.StartsWith("--overlap=", StringComparison.OrdinalIgnoreCase))
            {
                string val = tok["--overlap=".Length..].Trim();
                if (double.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out double parsed) && parsed is >= 0.0 and < 1.0)
                    return parsed;
            }
            else if (string.Equals(tok, "--overlap", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                string val = args[i + 1].Trim();
                if (double.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out double parsed) && parsed is >= 0.0 and < 1.0)
                    return parsed;
                i++;
            }
        }
        return null;
    }

    public static int RoundEstimateSeconds(double seconds)
    {
        if (seconds < 60.0) return Math.Max(10, (int)Math.Round(seconds / 5.0) * 5);
        if (seconds < 180.0) return (int)Math.Round(seconds / 30.0) * 30;
        return (int)Math.Round(seconds / 60.0) * 60;
    }

    public static string FormatToken(int seconds)
    {
        if (seconds < 60) return Strings.T("%lld초", seconds);
        int m = seconds / 60;
        int rem = seconds % 60;
        return rem == 0 ? Strings.T("%lld분", m) : Strings.T("%lld분 %lld초", m, rem);
    }

    public static string FormatRange(int low, int high)
    {
        if (low == high)
        {
            if (low < 60) return Strings.T("약 %lld초", low);
            int m = low / 60;
            int rem = low % 60;
            return rem == 0 ? Strings.T("약 %lld분", m) : Strings.T("약 %lld분 %lld초", m, rem);
        }
        if (low < 60 && high < 60) return Strings.T("약 %lld~%lld초", low, high);
        if (low >= 60 && low % 60 == 0 && high % 60 == 0) return Strings.T("약 %lld~%lld분", low / 60, high / 60);
        return Strings.T("약 %@~%@", FormatToken(low), FormatToken(high));
    }
}

public sealed class StemProgressTracker
{
    private static readonly Regex PercentRegex = new(@"(?<![0-9A-Za-z_,./\\-])(?<value>\d{1,3}(?:\.\d+)?)\s*%(?![0-9A-Za-z_/\\-]|,[0-9]|\.[0-9A-Za-z_])", RegexOptions.Compiled);

    private DateTimeOffset _baselineAt;
    private double _baselineFraction;
    private double _lastFraction;
    private DateTimeOffset _lastSampleAt;
    private bool _started;

    public double? SmoothedRemainingSeconds { get; private set; }
    public bool EnteredPostProgressPhase { get; private set; }
    public double? LastPercent { get; private set; }

    public static double? ParsePercent(string? line)
    {
        if (string.IsNullOrEmpty(line)) return null;
        MatchCollection matches = PercentRegex.Matches(line);
        for (int i = matches.Count - 1; i >= 0; i--)
        {
            if (double.TryParse(matches[i].Groups["value"].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out double value)
                && double.IsFinite(value)
                && value >= 0.0
                && value <= 100.0)
                return value;
        }
        return null;
    }

    public static string ResolveDisplayTimeHint(
        bool cancelling,
        string? liveRemainingHint,
        bool enteredPostProgressPhase,
        string? initialEstimateHint)
    {
        if (cancelling) return "";
        if (!string.IsNullOrEmpty(liveRemainingHint)) return liveRemainingHint;
        if (enteredPostProgressPhase) return "";
        return initialEstimateHint ?? "";
    }

    public void Reset(DateTimeOffset now)
    {
        _baselineAt = now;
        _baselineFraction = 0.0;
        _lastFraction = 0.0;
        _lastSampleAt = now;
        _started = true;
        SmoothedRemainingSeconds = null;
        EnteredPostProgressPhase = false;
        LastPercent = null;
    }

    public void ObservePercent(double? percent, DateTimeOffset now)
    {
        if (!_started) Reset(now);
        if (percent is null)
        {
            if (_lastFraction >= 0.90)
            {
                SmoothedRemainingSeconds = null;
                EnteredPostProgressPhase = true;
            }
            return;
        }
        double clamped = Math.Clamp(percent.Value / 100.0, 0.0, 1.0);
        LastPercent = clamped * 100.0;
        EnteredPostProgressPhase = false;
        if (clamped <= 0.005 || clamped < _lastFraction - 0.04)
        {
            _baselineAt = now;
            _baselineFraction = clamped;
            _lastFraction = clamped;
            _lastSampleAt = now;
            SmoothedRemainingSeconds = null;
            return;
        }
        if (clamped >= 0.995)
        {
            _lastFraction = clamped;
            _lastSampleAt = now;
            SmoothedRemainingSeconds = 0.0;
            return;
        }
        double elapsed = (now - _baselineAt).TotalSeconds;
        double delta = clamped - _baselineFraction;
        if (elapsed >= 2.0 && delta >= 0.02)
        {
            double raw = Math.Clamp(elapsed * (1.0 - clamped) / delta, 0.0, 7200.0);
            if (SmoothedRemainingSeconds is double prev)
            {
                double dt = Math.Max(0.0, (now - _lastSampleAt).TotalSeconds);
                double aged = Math.Max(0.0, prev - dt);
                SmoothedRemainingSeconds = 0.65 * aged + 0.35 * raw;
            }
            else
            {
                SmoothedRemainingSeconds = raw;
            }
        }
        _lastFraction = Math.Max(_lastFraction, clamped);
        _lastSampleAt = now;
    }

    public string? RemainingHint => SmoothedRemainingSeconds is double s ? FormatRemaining(s) : null;

    public static string FormatRemaining(double seconds)
    {
        if (seconds < 6.0) return Strings.T("곧 완료");
        if (seconds < 57.5)
        {
            int s = Math.Max(5, (int)Math.Round(seconds / 5.0) * 5);
            return Strings.T("약 %lld초 남음", s);
        }
        if (seconds < 180.0)
        {
            int total = Math.Max(60, (int)Math.Round(seconds / 15.0) * 15);
            int m = total / 60;
            int rem = total % 60;
            return rem == 0 ? Strings.T("약 %lld분 남음", m) : Strings.T("약 %lld분 %lld초 남음", m, rem);
        }
        int mins = Math.Max(3, (int)Math.Round(seconds / 60.0));
        return Strings.T("약 %lld분 남음", mins);
    }
}
