// ManagedStemRunners.cs: pure model and policy helpers for managed external stem runner installs.
// No WinUI types, so AfterTake.Core.Tests compiles and checks this file directly.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

public enum SystemRunnerRoute
{
    Advanced,
    Consent,
    Register,
}

public sealed record ManagedStemRunnerStatus(
    string Id,
    string Name,
    string StemsLabel,
    string CodeLicense,
    string WeightsLicense,
    string LicenseTier,
    bool NonCommercialOnly,
    int ApproxSizeMb,
    string VenvGroup,
    string Entrypoint,
    string TermsUrl,
    string SourceUrl,
    string Summary,
    string SampleLocked,
    bool Installed,
    bool Partial,
    bool Registered,
    string? RegisteredId,
    string? Executable,
    string? CheckpointPath,
    IReadOnlyList<string> DefaultArgs,
    long InstalledBytes,
    string? InstalledAt,
    string? SystemExecutable,
    string? Accelerator = null,
    string? AvailableAccelerator = null,
    string? GpuName = null)
{
    public bool IsRestricted =>
        NonCommercialOnly || string.Equals(LicenseTier, "author_restricted", StringComparison.OrdinalIgnoreCase);

    public bool KindIsDeFormer =>
        string.Equals(VenvGroup, "deformer", StringComparison.OrdinalIgnoreCase)
        || string.Equals(Entrypoint, "deformer-separate", StringComparison.OrdinalIgnoreCase);

    public long InstalledSizeMb => InstalledBytes / (1024 * 1024);

    public bool UsesCuda => string.Equals(Accelerator, "cuda", StringComparison.OrdinalIgnoreCase);

    public bool CanUpgradeToCuda =>
        Installed
        && !UsesCuda
        && string.Equals(AvailableAccelerator, "cuda", StringComparison.OrdinalIgnoreCase);
}

public static class ManagedRunnerLogic
{
    public static bool AllowNonCommercialInstall(Func<string, string?>? getEnv = null)
    {
        getEnv ??= Environment.GetEnvironmentVariable;
        return !string.Equals(getEnv("AFTERTAKE_DISABLE_NC_RUNNER_INSTALL")?.Trim(), "1", StringComparison.Ordinal);
    }

    public static string RunnersRoot(Func<string, string?>? getEnv = null)
    {
        getEnv ??= Environment.GetEnvironmentVariable;
        string? raw = getEnv("AFTERTAKE_RUNNER_ROOT");
        if (!string.IsNullOrWhiteSpace(raw))
        {
            string trimmed = raw.Trim();
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (trimmed == "~" && !string.IsNullOrWhiteSpace(home)) return home;
            if ((trimmed.StartsWith("~/", StringComparison.Ordinal) || trimmed.StartsWith(@"~\", StringComparison.Ordinal))
                && !string.IsNullOrWhiteSpace(home))
                return Path.Combine(home, trimmed[2..]);
            return trimmed;
        }
        return Path.Combine(UserFolders.Roaming, "AfterTake", "runners");
    }

    public static string DisplayRunnersRoot(Func<string, string?>? getEnv = null)
    {
        getEnv ??= Environment.GetEnvironmentVariable;
        string? raw = getEnv("AFTERTAKE_RUNNER_ROOT");
        if (string.IsNullOrWhiteSpace(raw))
            return @"%APPDATA%\AfterTake\runners\";
        string root = RunnersRoot(getEnv);
        return root.EndsWith('/') || root.EndsWith('\\') ? root : root + '\\';
    }

    public static IReadOnlyList<ManagedStemRunnerStatus> ParseRunnerList(string json)
    {
        if (string.IsNullOrWhiteSpace(json))
            return Array.Empty<ManagedStemRunnerStatus>();
        JsonObject? doc = JsonNode.Parse(json) as JsonObject;
        if (doc?["runners"] is not JsonArray arr)
            return Array.Empty<ManagedStemRunnerStatus>();
        var list = new List<ManagedStemRunnerStatus>(arr.Count);
        foreach (JsonNode? node in arr)
        {
            if (node is not JsonObject obj) continue;
            string id = Str(obj, "id");
            if (string.IsNullOrEmpty(id)) continue;
            var args = (obj["default_args"] as JsonArray)?
                .Select(a => a?.GetValue<string>() ?? "")
                .Where(s => s.Length > 0)
                .ToArray() ?? Array.Empty<string>();
            list.Add(new ManagedStemRunnerStatus(
                Id: id,
                Name: Str(obj, "name"),
                StemsLabel: Str(obj, "stems_label"),
                CodeLicense: Str(obj, "code_license"),
                WeightsLicense: Str(obj, "weights_license"),
                LicenseTier: Str(obj, "license_tier"),
                NonCommercialOnly: Bool(obj, "non_commercial_only"),
                ApproxSizeMb: Int(obj, "approx_size_mb"),
                VenvGroup: Str(obj, "venv_group"),
                Entrypoint: Str(obj, "entrypoint"),
                TermsUrl: Str(obj, "terms_url"),
                SourceUrl: Str(obj, "source_url"),
                Summary: Str(obj, "summary"),
                SampleLocked: Str(obj, "sample_locked", "auto"),
                Installed: Bool(obj, "installed"),
                Partial: Bool(obj, "partial"),
                Registered: Bool(obj, "registered"),
                RegisteredId: OptStr(obj, "registered_id"),
                Executable: OptStr(obj, "executable"),
                CheckpointPath: OptStr(obj, "checkpoint_path"),
                DefaultArgs: args,
                InstalledBytes: Long(obj, "installed_bytes"),
                InstalledAt: OptStr(obj, "installed_at"),
                SystemExecutable: OptStr(obj, "system_executable"),
                Accelerator: OptStr(obj, "accelerator"),
                AvailableAccelerator: OptStr(obj, "available_accelerator"),
                GpuName: OptStr(obj, "gpu_name")));
        }
        return list;
    }

    public static string[] BuildListArgs() => ["stems-runner-list", "--json"];

    /// <summary>Builds args for <c>stems-runner-install</c> without <c>--json</c> so core streams live progress lines.</summary>
    public static string[] BuildInstallArgs(
        ManagedStemRunnerStatus runner,
        bool acceptNonCommercial,
        Func<string, string?>? getEnv = null)
    {
        if (runner.NonCommercialOnly && (!AllowNonCommercialInstall(getEnv) || !acceptNonCommercial))
            throw new InvalidOperationException(Strings.T("비상업·연구 전용 조건에 동의해야 설치할 수 있어요."));
        var args = new List<string> { "stems-runner-install", runner.Id, "--accept-terms" };
        if (runner.NonCommercialOnly && acceptNonCommercial)
            args.Add("--accept-noncommercial");
        return args.ToArray();
    }

    public static string[] BuildUninstallArgs(string runnerId) => ["stems-runner-uninstall", runnerId, "--json"];

    public static SystemRunnerRoute RouteForSystemRunner(ManagedStemRunnerStatus runner)
    {
        if (runner.KindIsDeFormer) return SystemRunnerRoute.Advanced;
        return runner.IsRestricted ? SystemRunnerRoute.Consent : SystemRunnerRoute.Register;
    }

    public static string SystemRunnerButtonTitle(ManagedStemRunnerStatus runner) => RouteForSystemRunner(runner) switch
    {
        SystemRunnerRoute.Advanced => Strings.T("시스템 경로로 직접 설정…"),
        SystemRunnerRoute.Consent => Strings.T("이미 설치된 경로로 등록…"),
        _ => Strings.T("이미 설치된 경로로 바로 등록"),
    };

    public static string InstallButtonTitle(ManagedStemRunnerStatus runner)
    {
        if (runner.Partial && !runner.Installed)
            return Strings.T(runner.NonCommercialOnly ? "비상업 조건 동의하고 다시 설치" : "동의하고 다시 설치");
        return Strings.T(runner.NonCommercialOnly ? "비상업 조건 동의하고 설치" : "동의하고 설치");
    }

    /// <summary>Returns the registry entry owned by this managed install only when its executable matches.</summary>
    public static JsonObject? ManagedRegistration(
        ManagedStemRunnerStatus runner,
        IReadOnlyList<JsonObject> customRunners)
    {
        if (!runner.Installed || string.IsNullOrEmpty(runner.RegisteredId))
            return null;
        JsonObject? entry = customRunners.FirstOrDefault(r =>
            string.Equals(r["id"]?.GetValue<string>(), runner.RegisteredId, StringComparison.Ordinal));
        if (entry is null) return null;
        if (!string.IsNullOrEmpty(runner.Executable))
        {
            string? entryExe = entry["executable"]?.GetValue<string>();
            if (!string.Equals(entryExe, runner.Executable, StringComparison.Ordinal))
                return null;
        }
        return entry;
    }

    /// <summary>Builds a SaveStemRunner payload without <c>id</c> so the core allocates a unique ID under lock.</summary>
    public static JsonObject BuildSystemRunnerPayload(ManagedStemRunnerStatus runner, bool consented)
    {
        if (string.IsNullOrWhiteSpace(runner.SystemExecutable))
            throw new InvalidOperationException(Strings.T("실행 파일 경로 또는 명령을 입력해 주세요."));
        if (runner.IsRestricted && !consented)
            throw new InvalidOperationException(Strings.T("연구·비상업 전용 가중치를 쓰는 러너예요. 안내에 동의한 뒤 등록할 수 있어요."));
        if (runner.KindIsDeFormer && string.IsNullOrWhiteSpace(runner.CheckpointPath))
            throw new InvalidOperationException(Strings.T("체크포인트 파일 경로를 ‘고급 · 직접 설정’ 탭에서 지정해 주세요."));

        var args = new JsonArray();
        foreach (string arg in runner.DefaultArgs)
            args.Add(arg);
        return new JsonObject
        {
            ["name"] = runner.Name,
            ["executable"] = runner.SystemExecutable,
            ["args"] = args,
            ["sample_locked"] = runner.SampleLocked,
            ["terms_url"] = runner.TermsUrl,
            ["commercial_cleared"] = false,
            ["timeout_seconds"] = runner.KindIsDeFormer ? 7200 : 1800,
        };
    }

    public static bool IsLibraryWarningLine(string line)
    {
        if (string.IsNullOrWhiteSpace(line)) return true;
        string trimmed = line.Trim();
        return trimmed.Contains("UserWarning:", StringComparison.Ordinal)
            || trimmed.Contains("FutureWarning:", StringComparison.Ordinal)
            || trimmed.Contains("DeprecationWarning:", StringComparison.Ordinal)
            || trimmed.Contains("warnings.warn(", StringComparison.Ordinal);
    }

    private static string Str(JsonObject obj, string key, string fallback = "") =>
        obj[key] is JsonValue v && v.TryGetValue(out string? s) && s is not null ? s : fallback;

    private static string? OptStr(JsonObject obj, string key) =>
        obj[key] is JsonValue v && v.TryGetValue(out string? s) && !string.IsNullOrEmpty(s) ? s : null;

    private static bool Bool(JsonObject obj, string key) =>
        obj[key] is JsonValue v && v.TryGetValue(out bool b) && b;

    private static int Int(JsonObject obj, string key) =>
        obj[key] is JsonValue v && v.TryGetValue(out int i) ? i
        : obj[key] is JsonValue vl && vl.TryGetValue(out long l) ? (int)Math.Clamp(l, int.MinValue, int.MaxValue)
        : 0;

    private static long Long(JsonObject obj, string key) =>
        obj[key] is JsonValue v && v.TryGetValue(out long l) ? l : 0;
}
