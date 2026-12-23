// UpdateChecker.cs: gentle HTTPS update checks for AfterTake for Windows.
//
// No external NuGet packages and no WinUI types, so Core.Tests compiles and verifies it directly.
// Checks windows-update.json on GitHub Releases (or a custom allowlisted HTTPS feed) at most once a day
// without sending any system profile or telemetry. UpdateInstaller handles user-approved downloads.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace AfterTake.Core;

public enum UpdateCheckStatus
{
    Available,
    UpToDate,
    NotPublished,
    Failed,
}

public sealed record UpdateInfo(
    string Version,
    int Build,
    string PublishedAt,
    int MinWindowsBuild,
    string InstallerUrl,
    string InstallerSha256,
    long InstallerSize,
    string? ZipUrl,
    string? ZipSha256,
    long? ZipSize,
    string ReleaseNotesUrl,
    string? ReleaseNotes = null,
    string? InstallerSigAlg = null,
    string? InstallerSignature = null);

public sealed record UpdateCheckResult(UpdateCheckStatus Status, UpdateInfo? Update, string? ErrorDetail = null);

public sealed class UpdatePreferences
{
    [JsonPropertyName("auto_check")]
    public bool AutoCheck { get; set; } = true;

    [JsonPropertyName("last_checked_utc")]
    public DateTimeOffset? LastCheckedUtc { get; set; }

    [JsonPropertyName("dismissed_version")]
    public string? DismissedVersion { get; set; }

    [JsonPropertyName("dismissed_build")]
    public int? DismissedBuild { get; set; }
}

public sealed class UpdateChecker
{
    public const string DefaultFeedUrl = "https://github.com/ictechgy/aftertake/releases/latest/download/windows-update.json";
    public const string DefaultReleasesUrl = "https://github.com/ictechgy/aftertake/releases";
    public const int SchemaVersion = 1;
    public const int MaxManifestBytes = 64 * 1024;
    public static readonly TimeSpan ScheduledInterval = TimeSpan.FromHours(24);
    private static readonly Regex SemverRegex = new(@"^([0-9]+)\.([0-9]+)\.([0-9]+)\z", RegexOptions.Compiled);
    private static readonly Regex Sha256Regex = new(@"^[0-9a-f]{64}\z", RegexOptions.Compiled);
    private static readonly HashSet<string> AssetHosts = new(StringComparer.OrdinalIgnoreCase)
    {
        "release-assets.githubusercontent.com",
        "objects.githubusercontent.com",
    };

    private static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true };

    private readonly string _prefsPath;
    private readonly string _feedUrl;
    private readonly bool _allowLoopbackHttp;
    private readonly HttpClient _http;
    private readonly Func<DateTimeOffset> _clock;
    private readonly int _osBuild;
    private readonly object _lock = new();
    private UpdatePreferences _prefs;

    public string CurrentVersion { get; }
    public int CurrentBuild { get; }

    public UpdateChecker(
        string? prefsPath = null,
        string? feedUrl = null,
        string? currentVersion = null,
        int? currentBuild = null,
        int? currentOsBuild = null,
        HttpClient? httpClient = null,
        Func<DateTimeOffset>? clock = null,
        bool allowLoopbackHttp = false)
    {
        var (detectedVer, detectedBuild) = ReadAssemblyVersion();
        CurrentVersion = string.IsNullOrWhiteSpace(currentVersion) ? detectedVer : currentVersion;
        CurrentBuild = currentBuild is > 0 ? currentBuild.Value : detectedBuild;
        _osBuild = currentOsBuild ?? (OperatingSystem.IsWindows() ? Environment.OSVersion.Version.Build : 19041);
        _prefsPath = prefsPath ?? DefaultPreferencesPath();
        _feedUrl = string.IsNullOrWhiteSpace(feedUrl) ? DefaultFeedUrl : feedUrl;
        _allowLoopbackHttp = allowLoopbackHttp;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _http = httpClient ?? CreateDefaultClient(CurrentVersion);
        _prefs = LoadPreferences(_prefsPath);
    }

    public static string DefaultPreferencesPath() =>
        Path.Combine(UserFolders.Roaming, "AfterTake", "update.json");

    public static (string Version, int Build) ReadAssemblyVersion(Assembly? assembly = null)
    {
        assembly ??= Assembly.GetEntryAssembly() ?? typeof(UpdateChecker).Assembly;
        string? info = assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        if (!string.IsNullOrWhiteSpace(info))
        {
            var match = Regex.Match(info, @"^(\d+\.\d+\.\d+)(?:\+build\.(\d+))?");
            if (match.Success)
            {
                int build = match.Groups[2].Success && int.TryParse(match.Groups[2].Value, out int b) && b > 0 ? b : 1;
                return (match.Groups[1].Value, build);
            }
        }
        Version? v = assembly.GetName().Version;
        if (v is not null)
        {
            string ver = $"{Math.Max(0, v.Major)}.{Math.Max(0, v.Minor)}.{Math.Max(0, v.Build)}";
            return (ver, v.Revision > 0 ? v.Revision : 1);
        }
        return ("0.1.0", 1);
    }

    public bool AutoCheck
    {
        get { lock (_lock) return _prefs.AutoCheck; }
        set
        {
            lock (_lock)
            {
                if (_prefs.AutoCheck == value) return;
                _prefs.AutoCheck = value;
                SavePreferences(_prefsPath, _prefs);
            }
        }
    }

    public DateTimeOffset? LastCheckedUtc
    {
        get { lock (_lock) return _prefs.LastCheckedUtc; }
    }

    public bool IsBadgeVisible(UpdateInfo? info)
    {
        if (info is null) return false;
        lock (_lock)
        {
            return !(_prefs.DismissedVersion == info.Version && _prefs.DismissedBuild == info.Build);
        }
    }

    public void DismissBadge(UpdateInfo info)
    {
        lock (_lock)
        {
            _prefs.DismissedVersion = info.Version;
            _prefs.DismissedBuild = info.Build;
            SavePreferences(_prefsPath, _prefs);
        }
    }

    public static bool IsAllowedUpdateUrl(string? url)
    {
        if (string.IsNullOrWhiteSpace(url) || url.Any(c => c <= ' ')) return false;
        if (!Uri.TryCreate(url, UriKind.Absolute, out Uri? uri)) return false;
        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return false;
        if (!string.IsNullOrEmpty(uri.UserInfo)) return false;
        if (!uri.IsDefaultPort) return false;
        if (uri.Host == "justd2veloper.com") return true;
        return uri.Host == "github.com" && SafeGitHubPath(url)
            && uri.AbsolutePath.StartsWith("/ictechgy/aftertake/", StringComparison.OrdinalIgnoreCase);
    }

    // Check the spelling before System.Uri collapses dot segments, including relative redirects.
    private static bool SafeGitHubPath(string raw)
    {
        string path = raw.Split('?', '#')[0];
        return !path.Contains('\\') && !Regex.IsMatch(path, @"%(25|2[fF]|5[cC])")
            && !Uri.UnescapeDataString(path).Split('/').Any(part => part is "." or "..");
    }

    private bool IsAllowedFeedUri(Uri? uri)
    {
        if (uri is null) return false;
        if (_allowLoopbackHttp && uri.Scheme == Uri.UriSchemeHttp && uri.IsLoopback && uri.UserInfo == "")
            return true;
        return IsAllowedUpdateUrl(uri.OriginalString);
    }

    public static bool TryCompareVersions(string aVersion, int aBuild, string bVersion, int bBuild, out int comparison)
    {
        comparison = 0;
        var a = SemverRegex.Match(aVersion ?? "");
        var b = SemverRegex.Match(bVersion ?? "");
        if (!a.Success || !b.Success || aBuild < 1 || bBuild < 1) return false;
        for (int i = 1; i <= 3; i++)
        {
            if (!int.TryParse(a.Groups[i].Value, out int ai) || !int.TryParse(b.Groups[i].Value, out int bi))
                return false;
            if (ai != bi)
            {
                comparison = ai.CompareTo(bi);
                return true;
            }
        }
        comparison = aBuild.CompareTo(bBuild);
        return true;
    }

    public bool ShouldRunScheduledCheck(bool isSelfCheck, Func<string, string?>? getEnv = null)
    {
        if (isSelfCheck) return false;
        getEnv ??= Environment.GetEnvironmentVariable;
        if (getEnv("AFTERTAKE_DISABLE_UPDATES") == "1" || getEnv("AFTERTAKE_TEST") == "1")
            return false;
        lock (_lock)
        {
            if (!_prefs.AutoCheck) return false;
            if (_prefs.LastCheckedUtc is DateTimeOffset last && _clock() - last < ScheduledInterval)
                return false;
            return true;
        }
    }

    public static UpdateCheckResult ParseManifest(string json, string currentVersion, int currentBuild, int currentOsBuild)
    {
        try
        {
            using JsonDocument doc = JsonDocument.Parse(json);
            JsonElement root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
                return new(UpdateCheckStatus.Failed, null, "manifest is not an object");
            if (!root.TryGetProperty("schema_version", out var sv) || sv.ValueKind != JsonValueKind.Number || !sv.TryGetInt32(out int schema) || schema != SchemaVersion)
                return new(UpdateCheckStatus.Failed, null, "unsupported schema_version");

            string? version = ReadString(root, "version");
            int? build = ReadInt(root, "build");
            string? publishedAt = ReadString(root, "published_at");
            int? minOs = ReadInt(root, "min_windows_build");
            string? installerUrl = ReadString(root, "installer_url");
            string? installerSha = ReadString(root, "installer_sha256");
            long? installerSize = ReadLong(root, "installer_size");
            string? notesUrl = ReadString(root, "release_notes_url");

            if (version is null || !SemverRegex.IsMatch(version) || build is null or < 1)
                return new(UpdateCheckStatus.Failed, null, "invalid version or build");
            if (string.IsNullOrWhiteSpace(publishedAt) || minOs is null or < 19041)
                return new(UpdateCheckStatus.Failed, null, "invalid published_at or min_windows_build");
            if (!IsAllowedUpdateUrl(installerUrl) || installerSha is null || !Sha256Regex.IsMatch(installerSha)
                || installerSize is null or <= 0 or > UpdateInstaller.MaxInstallerBytes)
                return new(UpdateCheckStatus.Failed, null, "invalid installer fields");
            if (!IsAllowedUpdateUrl(notesUrl))
                return new(UpdateCheckStatus.Failed, null, "invalid release_notes_url");
            string? notes = ReadString(root, "release_notes");
            if (root.TryGetProperty("release_notes", out _) && (notes is null || notes.EnumerateRunes().Count() > 8192))
                return new(UpdateCheckStatus.Failed, null, "invalid release_notes");
            string? alg = ReadString(root, "installer_sig_alg");
            string? signature = ReadString(root, "installer_signature");
            if ((root.TryGetProperty("installer_sig_alg", out _) || root.TryGetProperty("installer_signature", out _))
                && (alg != UpdateInstaller.SignatureAlgorithm || !UpdateInstaller.IsSignatureEncoding(signature)))
                return new(UpdateCheckStatus.Failed, null, "invalid installer signature fields");

            string? zipUrl = ReadString(root, "zip_url");
            string? zipSha = ReadString(root, "zip_sha256");
            long? zipSize = ReadLong(root, "zip_size");
            bool hasAnyZip = zipUrl is not null || zipSha is not null || zipSize is not null;
            if (hasAnyZip && (!IsAllowedUpdateUrl(zipUrl) || zipSha is null || !Sha256Regex.IsMatch(zipSha) || zipSize is null or <= 0))
                return new(UpdateCheckStatus.Failed, null, "invalid zip fields");

            if (currentOsBuild < minOs.Value)
                return new(UpdateCheckStatus.UpToDate, null);

            if (!TryCompareVersions(version, build.Value, currentVersion, currentBuild, out int cmp))
                return new(UpdateCheckStatus.Failed, null, "version comparison failed");
            if (cmp <= 0)
                return new(UpdateCheckStatus.UpToDate, null);

            return new(UpdateCheckStatus.Available, new UpdateInfo(
                version, build.Value, publishedAt, minOs.Value,
                installerUrl!, installerSha, installerSize.Value,
                zipUrl, zipSha, zipSize, notesUrl!, notes, alg, signature));
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException)
        {
            return new(UpdateCheckStatus.Failed, null, ex.Message);
        }
    }

    public async Task<UpdateCheckResult> CheckAsync(bool manual = false, CancellationToken ct = default)
    {
        if (!Uri.TryCreate(_feedUrl, UriKind.Absolute, out Uri? feedUri) || !IsAllowedFeedUri(feedUri))
            return new(UpdateCheckStatus.Failed, null, "feed URL rejected");

        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeout.CancelAfter(TimeSpan.FromSeconds(30));
            using var res = await GetWithRedirectsAsync(_http, feedUri, IsAllowedFeedUri, "application/json", timeout.Token).ConfigureAwait(false);

            if (res.StatusCode == HttpStatusCode.NotFound)
            {
                RecordCheckTime();
                return new(UpdateCheckStatus.NotPublished, null);
            }
            if (!res.IsSuccessStatusCode)
                return new(UpdateCheckStatus.Failed, null, $"HTTP {(int)res.StatusCode}");

            if (res.Content.Headers.ContentLength is > MaxManifestBytes)
                return new(UpdateCheckStatus.Failed, null, "manifest too large");

            string body = await ReadBoundedUtf8Async(res.Content, MaxManifestBytes, timeout.Token).ConfigureAwait(false);
            RecordCheckTime();
            return ParseManifest(body, CurrentVersion, CurrentBuild, _osBuild);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            return new(UpdateCheckStatus.Failed, null, manual ? ex.Message : ex.GetType().Name);
        }
    }

    private void RecordCheckTime()
    {
        lock (_lock)
        {
            _prefs.LastCheckedUtc = _clock();
            SavePreferences(_prefsPath, _prefs);
        }
    }

    internal static HttpClient CreateDefaultClient(string version)
    {
        var handler = new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false };
        var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(30) };
        client.DefaultRequestHeaders.UserAgent.ParseAdd($"AfterTake/{version} (Windows x64)");
        return client;
    }

    // Validate before sending each GET, including relative Location values. Never delegate hops to the transport.
    internal static async Task<HttpResponseMessage> GetWithRedirectsAsync(HttpClient client, Uri uri,
        Func<Uri, bool> allowed, string accept, CancellationToken ct)
    {
        if (!allowed(uri)) throw new InvalidDataException("Update URL rejected");
        for (int hops = 0; hops <= 5; hops++)
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue(accept));
            var response = await client.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            if (response.RequestMessage?.RequestUri is Uri actual && actual != uri)
            {
                response.Dispose();
                throw new InvalidDataException("Unexpected automatic redirect");
            }
            if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308)) return response;
            using (response)
            {
                if (response.Headers.Location is not Uri location || !Uri.TryCreate(uri, location, out Uri? next)
                    || (uri.Scheme == Uri.UriSchemeHttps && next.Scheme != Uri.UriSchemeHttps))
                    throw new InvalidDataException("Invalid update redirect");
                bool asset = (uri.Host == "github.com" || AssetHosts.Contains(uri.Host))
                    && AssetHosts.Contains(next.Host) && next.Scheme == Uri.UriSchemeHttps
                    && next.IsDefaultPort && next.UserInfo == "";
                if ((!asset && !allowed(next)) || (next.Host == "github.com" && !SafeGitHubPath(location.OriginalString)))
                    throw new InvalidDataException("Update redirect rejected");
                uri = next;
            }
        }
        throw new InvalidDataException("Too many update redirects");
    }

    private static async Task<string> ReadBoundedUtf8Async(HttpContent content, int limit, CancellationToken ct)
    {
        await using Stream stream = await content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var ms = new MemoryStream();
        byte[] buf = new byte[4096];
        int total = 0;
        while (true)
        {
            int n = await stream.ReadAsync(buf.AsMemory(0, buf.Length), ct).ConfigureAwait(false);
            if (n == 0) break;
            total += n;
            if (total > limit) throw new InvalidDataException("manifest exceeds size limit");
            ms.Write(buf, 0, n);
        }
        return new UTF8Encoding(false, true).GetString(ms.ToArray());
    }

    private static UpdatePreferences LoadPreferences(string path)
    {
        try
        {
            if (!File.Exists(path)) return new UpdatePreferences();
            string json = File.ReadAllText(path, Encoding.UTF8);
            return JsonSerializer.Deserialize<UpdatePreferences>(json) ?? new UpdatePreferences();
        }
        catch
        {
            return new UpdatePreferences();
        }
    }

    private static void SavePreferences(string path, UpdatePreferences prefs)
    {
        try
        {
            string? dir = Path.GetDirectoryName(Path.GetFullPath(path));
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            string tmp = path + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(prefs, JsonOptions) + "\n", new UTF8Encoding(false));
            File.Move(tmp, path, overwrite: true);
        }
        catch { }
    }

    private static string? ReadString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out var p) && p.ValueKind == JsonValueKind.String ? p.GetString() : null;

    private static int? ReadInt(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out var p) && p.ValueKind == JsonValueKind.Number && p.TryGetInt32(out int v) ? v : null;

    private static long? ReadLong(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out var p) && p.ValueKind == JsonValueKind.Number && p.TryGetInt64(out long v) ? v : null;
}
