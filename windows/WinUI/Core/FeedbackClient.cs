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
    PayloadTooLarge,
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
    public const string UserAgent = "AfterTake-Feedback";
    public const string AcceptLanguage = "*";
    public const int MinMessageLength = 5;
    public const int MaxMessageLength = 4000;
    public const int MaxContactLength = 200;
    public const int MaxPayloadBytes = 24576;
    private const int MaxResponseBytes = 8192;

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
        if (message.Contains('\0') || (contact is not null && (contact.Contains('\0') || contact.Contains('\r') || contact.Contains('\n'))))
            return false;
        string trimmedMessage = message.Trim();
        int msgLen = CountRunes(trimmedMessage);
        if (msgLen < MinMessageLength || msgLen > MaxMessageLength) return false;
        string trimmedContact = (contact ?? "").Trim();
        return CountRunes(trimmedContact) <= MaxContactLength;
    }

    private static void WriteJsonString(StringBuilder sb, string value)
    {
        sb.Append('"');
        foreach (Rune rune in value.EnumerateRunes())
        {
            switch (rune.Value)
            {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\b': sb.Append("\\b"); break;
                case '\f': sb.Append("\\f"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                case < 0x20:
                    sb.Append("\\u");
                    sb.Append(rune.Value.ToString("x4", System.Globalization.CultureInfo.InvariantCulture));
                    break;
                default:
                    sb.Append(rune.ToString());
                    break;
            }
        }
        sb.Append('"');
    }

    private static void WriteOptionalJsonProperty(StringBuilder sb, string name, string? value)
    {
        if (value is null) return;
        sb.Append(",\"").Append(name).Append("\":");
        WriteJsonString(sb, value);
    }

    // Emits RFC 8259 UTF-8 directly so astral-plane characters (emoji) stay 4 bytes instead of 12-byte \uXXXX\uXXXX pairs.
    public static byte[] SerializeUtf8(FeedbackPayload payload)
    {
        var sb = new StringBuilder();
        sb.Append("{\"schema_version\":").Append(payload.SchemaVersion.ToString(System.Globalization.CultureInfo.InvariantCulture));
        sb.Append(",\"category\":");
        WriteJsonString(sb, payload.Category);
        sb.Append(",\"message\":");
        WriteJsonString(sb, payload.Message);
        WriteOptionalJsonProperty(sb, "contact", payload.Contact);
        WriteOptionalJsonProperty(sb, "app_version", payload.AppVersion);
        WriteOptionalJsonProperty(sb, "app_build", payload.AppBuild);
        WriteOptionalJsonProperty(sb, "platform", payload.Platform);
        WriteOptionalJsonProperty(sb, "os_version", payload.OsVersion);
        WriteOptionalJsonProperty(sb, "locale", payload.Locale);
        sb.Append('}');
        return new UTF8Encoding(false, true).GetBytes(sb.ToString());
    }

    public static bool FitsPayloadBudget(FeedbackPayload payload) =>
        SerializeUtf8(payload).Length <= MaxPayloadBytes;

    /// <summary>Formats a GitHub-safe copy of the draft that intentionally excludes any private reply contact.</summary>
    public static string PublicCopyText(string categoryLabel, string message, bool includeDiagnostics, string diagnostics)
    {
        string trimmedMsg = (message ?? "").Trim();
        var sb = new StringBuilder();
        sb.Append('[').Append(categoryLabel).Append("]\n").Append(trimmedMsg);
        if (includeDiagnostics && !string.IsNullOrEmpty(diagnostics))
            sb.Append("\n\n").Append(diagnostics);
        return sb.ToString();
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

        byte[] jsonBytes = SerializeUtf8(payload);
        if (jsonBytes.Length > MaxPayloadBytes)
            return new FeedbackSubmitResult(FeedbackSubmitStatus.PayloadTooLarge);

        bool ownsClient = httpClient is null;
        HttpClient client = httpClient ?? new HttpClient(new HttpClientHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
        })
        {
            Timeout = Timeout.InfiniteTimeSpan,
        };
        try
        {
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(15));
            using var req = new HttpRequestMessage(HttpMethod.Post, target)
            {
                Content = new ByteArrayContent(jsonBytes),
            };
            req.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json") { CharSet = "utf-8" };
            req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            req.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
            req.Headers.TryAddWithoutValidation("Accept-Language", AcceptLanguage);
            using HttpResponseMessage res = await client.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, timeoutCts.Token).ConfigureAwait(false);
            int statusCode = (int)res.StatusCode;
            if (statusCode is >= 200 and < 300)
            {
                string body = await ReadBoundedUtf8Async(res.Content, MaxResponseBytes, timeoutCts.Token).ConfigureAwait(false);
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
            if (statusCode == 413)
                return new FeedbackSubmitResult(FeedbackSubmitStatus.PayloadTooLarge, HttpStatus: 413);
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
