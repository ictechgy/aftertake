// FeedbackClient.cs: pure .NET 8 client for POST https://justd2veloper.com/api/aftertake/feedback.
// No WinUI types, so AfterTake.Core.Tests compiles and verifies it directly.

using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace AfterTake.Core;

public enum FeedbackCategory
{
    Bug,
    Feature,
    Question,
}

public enum FeedbackSubmitStatus
{
    Sent,
    RateLimited,
    ServerError,
    NetworkError,
    InvalidInput,
    RejectedEndpoint,
}

public sealed record FeedbackSubmitResult(FeedbackSubmitStatus Status, string? Id = null, int? HttpStatus = null);

public sealed record FeedbackPayload(
    [property: JsonPropertyName("schema_version")] int SchemaVersion,
    [property: JsonPropertyName("category")] string Category,
    [property: JsonPropertyName("message")] string Message,
    [property: JsonPropertyName("contact")] string? Contact,
    [property: JsonPropertyName("app_version")] string? AppVersion,
    [property: JsonPropertyName("app_build")] string? AppBuild,
    [property: JsonPropertyName("platform")] string? Platform,
    [property: JsonPropertyName("os_version")] string? OsVersion,
    [property: JsonPropertyName("locale")] string? Locale);

public static class FeedbackClient
{
    public const string DefaultEndpointUrl = "https://justd2veloper.com/api/aftertake/feedback";
    public const string DefaultIssuesUrl = "https://github.com/ictechgy/aftertake/issues";
    public const int MinMessageLength = 5;
    public const int MaxMessageLength = 4000;
    public const int MaxContactLength = 200;
    private const int MaxResponseBytes = 8192;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
    };

    public static string CategoryWireValue(FeedbackCategory category) => category switch
    {
        FeedbackCategory.Bug => "bug",
        FeedbackCategory.Feature => "feature",
        FeedbackCategory.Question => "question",
        _ => "question",
    };

    public static int CountRunes(string? text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        return text.EnumerateRunes().Count();
    }

    private static string TruncateRunes(string text, int maxRunes)
    {
        var sb = new StringBuilder();
        int count = 0;
        foreach (Rune rune in text.EnumerateRunes())
        {
            if (count >= maxRunes) break;
            sb.Append(rune.ToString());
            count++;
        }
        return sb.ToString();
    }

    public static bool IsAllowedEndpoint(string? url, bool allowLoopbackHttp = false)
    {
        if (string.IsNullOrWhiteSpace(url) || url.Any(c => c <= ' ')) return false;
        if (!Uri.TryCreate(url, UriKind.Absolute, out Uri? uri)) return false;
        if (!string.IsNullOrEmpty(uri.UserInfo)) return false;
        if (allowLoopbackHttp && string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase) && uri.IsLoopback)
            return true;
        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return false;
        if (!uri.IsDefaultPort) return false;
        return string.Equals(uri.Host, "justd2veloper.com", StringComparison.OrdinalIgnoreCase)
            && uri.AbsolutePath == "/api/aftertake/feedback"
            && string.IsNullOrEmpty(uri.Query)
            && string.IsNullOrEmpty(uri.Fragment);
    }

    public static bool Validate(string? message, string? contact)
    {
        if (message is null) return false;
        if (message.Contains('\0') || (contact?.Contains('\0') ?? false)) return false;
        string trimmedMessage = message.Trim();
        int msgLen = CountRunes(trimmedMessage);
        if (msgLen < MinMessageLength || msgLen > MaxMessageLength) return false;
        string trimmedContact = (contact ?? "").Trim();
        return CountRunes(trimmedContact) <= MaxContactLength;
    }

    public static string SanitizeSingleLine(string? raw, int maxRunes = 64)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "";
        string cleaned = raw.Replace("\r", " ", StringComparison.Ordinal)
            .Replace("\n", " ", StringComparison.Ordinal)
            .Replace("\0", "", StringComparison.Ordinal)
            .Trim();
        return TruncateRunes(cleaned, maxRunes);
    }

    public static string DefaultOsVersion()
    {
        Version v = Environment.OSVersion.Version;
        return $"Windows {v.Major}.{v.Minor}.{v.Build}";
    }

    public static string DiagnosticsPreview(
        string? appVersion = null,
        int? appBuild = null,
        string? osVersion = null,
        string? locale = null)
    {
        var (detectedVer, detectedBuild) = UpdateChecker.ReadAssemblyVersion();
        string ver = SanitizeSingleLine(string.IsNullOrWhiteSpace(appVersion) ? detectedVer : appVersion);
        int build = appBuild is > 0 ? appBuild.Value : detectedBuild;
        string os = SanitizeSingleLine(string.IsNullOrWhiteSpace(osVersion) ? DefaultOsVersion() : osVersion);
        string loc = SanitizeSingleLine(locale);
        return string.IsNullOrEmpty(loc)
            ? $"AfterTake v{ver} (build {build}) · {os}"
            : $"AfterTake v{ver} (build {build}) · {os} · {loc}";
    }

    public static FeedbackPayload? CreatePayload(
        FeedbackCategory category,
        string message,
        string? contact,
        bool includeDiagnostics,
        string? appVersion = null,
        int? appBuild = null,
        string? osVersion = null,
        string? locale = null)
    {
        if (!Validate(message, contact)) return null;
        string trimmedMessage = message.Trim();
        string trimmedContact = (contact ?? "").Trim();
        var (detectedVer, detectedBuild) = UpdateChecker.ReadAssemblyVersion();
        string ver = SanitizeSingleLine(string.IsNullOrWhiteSpace(appVersion) ? detectedVer : appVersion);
        int build = appBuild is > 0 ? appBuild.Value : detectedBuild;
        string os = SanitizeSingleLine(string.IsNullOrWhiteSpace(osVersion) ? DefaultOsVersion() : osVersion);
        string loc = SanitizeSingleLine(locale);
        return new FeedbackPayload(
            SchemaVersion: 1,
            Category: CategoryWireValue(category),
            Message: trimmedMessage,
            Contact: trimmedContact.Length == 0 ? null : trimmedContact,
            AppVersion: includeDiagnostics ? ver : null,
            AppBuild: includeDiagnostics ? build.ToString(System.Globalization.CultureInfo.InvariantCulture) : null,
            Platform: includeDiagnostics ? "windows" : null,
            OsVersion: includeDiagnostics ? os : null,
            Locale: includeDiagnostics && loc.Length > 0 ? loc : null);
    }

    public static async Task<FeedbackSubmitResult> SubmitAsync(
        FeedbackPayload payload,
        string? endpointUrl = null,
        HttpClient? httpClient = null,
        bool allowLoopbackHttp = false,
        CancellationToken ct = default)
    {
        string target = string.IsNullOrWhiteSpace(endpointUrl) ? DefaultEndpointUrl : endpointUrl;
        if (!IsAllowedEndpoint(target, allowLoopbackHttp))
            return new FeedbackSubmitResult(FeedbackSubmitStatus.RejectedEndpoint);
        if (!Validate(payload.Message, payload.Contact))
            return new FeedbackSubmitResult(FeedbackSubmitStatus.InvalidInput);

        string json = JsonSerializer.Serialize(payload, JsonOptions);
        bool ownsClient = httpClient is null;
        HttpClient client = httpClient ?? new HttpClient(new HttpClientHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
        })
        {
            Timeout = TimeSpan.FromSeconds(15),
        };
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Post, target)
            {
                Content = new StringContent(json, new UTF8Encoding(false), "application/json"),
            };
            req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            using HttpResponseMessage res = await client.SendAsync(req, HttpCompletionOption.ResponseContentRead, ct).ConfigureAwait(false);
            int statusCode = (int)res.StatusCode;
            if (statusCode is >= 200 and < 300)
            {
                string body = await ReadBoundedUtf8Async(res.Content, MaxResponseBytes, ct).ConfigureAwait(false);
                try
                {
                    using JsonDocument doc = JsonDocument.Parse(body);
                    JsonElement root = doc.RootElement;
                    if (root.ValueKind == JsonValueKind.Object
                        && root.TryGetProperty("ok", out JsonElement okEl)
                        && okEl.ValueKind == JsonValueKind.True)
                    {
                        string? id = root.TryGetProperty("id", out JsonElement idEl) && idEl.ValueKind == JsonValueKind.String
                            ? idEl.GetString() : null;
                        return new FeedbackSubmitResult(FeedbackSubmitStatus.Sent, id, statusCode);
                    }
                }
                catch (JsonException) { }
                return new FeedbackSubmitResult(FeedbackSubmitStatus.ServerError, HttpStatus: statusCode);
            }
            if (statusCode == 429)
                return new FeedbackSubmitResult(FeedbackSubmitStatus.RateLimited, HttpStatus: 429);
            return new FeedbackSubmitResult(FeedbackSubmitStatus.ServerError, HttpStatus: statusCode);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            return new FeedbackSubmitResult(FeedbackSubmitStatus.NetworkError);
        }
        finally
        {
            if (ownsClient) client.Dispose();
        }
    }

    private static async Task<string> ReadBoundedUtf8Async(HttpContent content, int limit, CancellationToken ct)
    {
        await using Stream stream = await content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var ms = new MemoryStream();
        byte[] buf = new byte[2048];
        int total = 0;
        while (true)
        {
            int n = await stream.ReadAsync(buf.AsMemory(0, buf.Length), ct).ConfigureAwait(false);
            if (n == 0) break;
            total += n;
            if (total > limit) throw new InvalidDataException("response exceeds size limit");
            ms.Write(buf, 0, n);
        }
        return new UTF8Encoding(false, true).GetString(ms.ToArray());
    }
}
