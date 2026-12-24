// Execution always requires the embedded update key. A signed app additionally pins its trusted publisher.
using System;
using System.Diagnostics;
using System.Formats.Asn1;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32;

namespace AfterTake.Core;

public enum UpdateInstallContext { InstalledCurrentUser, InstalledAllUsers, Portable }
public sealed record UpdateInstallPlan(UpdateInstallContext Context, string Arguments);
public sealed record UpdateDownloadProgress(long BytesReceived, long TotalBytes, bool Verifying = false);

public interface IAuthenticodeVerifier
{
    // null means unsigned. Inconclusive trust or a bad signature must throw.
    string? TrustedSignerSubject(string path);
}

public sealed class UpdateInstaller
{
    public const long MaxInstallerBytes = 512L * 1024 * 1024;
    public const string SignatureAlgorithm = "ecdsa-p256-sha256";
    private const string UninstallKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{7E8E6A52-4D9C-4E8D-9C64-2B8D8F7F3A19}_is1";
    private static readonly HttpClient Client = UpdateChecker.CreateDefaultClient(UpdateChecker.ReadAssemblyVersion().Version);
    private static readonly Regex DownloadName = new(@"^AfterTake-[0-9]+\.[0-9]+\.[0-9]+-b[0-9]+-[0-9a-f]{32}\.exe(\.tmp)?\z");
    private static string DownloadFolder => Path.Combine(UserFolders.Local, "AfterTake", "Updates");

    private readonly string? _updatePublicKey;
    private readonly IAuthenticodeVerifier _authenticode;
    private readonly Lazy<string?> _publisher;
    private readonly Action<string, Exception>? _diagnostic;
    private readonly HttpClient _http;
    private readonly string _folder;
    private readonly bool _allowLoopbackHttp;

    public UpdateInstaller() : this(ReadEmbeddedUpdatePublicKey(), new WindowsAuthenticodeVerifier(),
        Environment.ProcessPath ?? throw new InvalidOperationException("Unknown app path"), DownloadFolder,
        diagnostic: (stage, error) => LogFailure(stage, error)) { }

    internal UpdateInstaller(string? updatePublicKey, IAuthenticodeVerifier authenticode, string appPath,
        string folder, HttpClient? http = null, bool allowLoopbackHttp = false, Action<string, Exception>? diagnostic = null)
    {
        _updatePublicKey = updatePublicKey;
        _authenticode = authenticode;
        // Cache a successful lookup only. A revocation service outage must be retryable.
        _publisher = new(() => authenticode.TrustedSignerSubject(appPath), LazyThreadSafetyMode.PublicationOnly);
        _diagnostic = diagnostic;
        _http = http ?? Client;
        _folder = folder;
        _allowLoopbackHttp = allowLoopbackHttp;
    }

    internal static void LogFailure(string stage, Exception error, string? local = null)
    {
        try
        {
            string folder = Path.Combine(local ?? UserFolders.Local, "AfterTake");
            Directory.CreateDirectory(folder);
            // Never copy signed URLs, request headers or a user's file paths from arbitrary exceptions.
            string detail = error switch
            {
                InvalidDataException or TimeoutException => error.Message,
                HttpRequestException http => $"HTTP {(int?)http.StatusCode} {http.HttpRequestError}",
                System.ComponentModel.Win32Exception native => $"Win32 {native.NativeErrorCode}",
                _ => "",
            };
            File.AppendAllText(Path.Combine(folder, "update.log"),
                $"{DateTimeOffset.UtcNow:O} {stage} {error.GetType().Name} 0x{error.HResult:X8} {detail}\n");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException
            or System.Security.SecurityException or NotSupportedException) { }
    }

    public static byte[] CanonicalSigningPayload(UpdateInfo info) =>
        Encoding.UTF8.GetBytes(FormattableString.Invariant(
            $"aftertake-win-update-v1\nversion={info.Version}\nbuild={info.Build}\nmin_windows_build={info.MinWindowsBuild}\ninstaller_size={info.InstallerSize}\ninstaller_sha256={info.InstallerSha256}\n"));

    public static string? ReadEmbeddedUpdatePublicKey(Assembly? assembly = null) =>
        (assembly ?? Assembly.GetEntryAssembly() ?? typeof(UpdateInstaller).Assembly)
            .GetCustomAttributes<AssemblyMetadataAttribute>().SingleOrDefault(a => a.Key == "AfterTakeUpdatePublicKey")?.Value;

    internal static bool IsSignatureEncoding(string? signature)
    {
        if (signature is not { Length: > 0 and <= 96 }) return false;
        Span<byte> der = stackalloc byte[72];
        return Convert.TryFromBase64String(signature, der, out int n) && n >= 8 && der[0] == 0x30 && der[1] == n - 2
            && Convert.ToBase64String(der[..n]) == signature;
    }

    // Same SPKI form emitted and accepted by the signing CLI. Check the encoded curve before
    // handing it to a platform provider, which may not support other 256-bit curves at all.
    internal static bool IsP256Spki(ReadOnlyMemory<byte> spki)
    {
        try
        {
            var algorithm = new AsnReader(spki, AsnEncodingRules.DER).ReadSequence().ReadSequence();
            return algorithm.ReadObjectIdentifier() == "1.2.840.10045.2.1" // id-ecPublicKey
                && algorithm.ReadObjectIdentifier() == ECCurve.NamedCurves.nistP256.Oid.Value && !algorithm.HasData;
        }
        catch (AsnContentException) { return false; }
    }

    public static bool VerifyEcdsaSignature(UpdateInfo info, string spkiPublicKeyBase64)
    {
        if (info.InstallerSigAlg != SignatureAlgorithm || !IsSignatureEncoding(info.InstallerSignature)
            || string.IsNullOrWhiteSpace(spkiPublicKeyBase64)) return false;
        try
        {
            byte[] spki = Convert.FromBase64String(spkiPublicKeyBase64);
            if (!IsP256Spki(spki)) return false;
            using ECDsa key = ECDsa.Create();
            key.ImportSubjectPublicKeyInfo(spki, out int consumed);
            return consumed == spki.Length && key.ExportParameters(false).Curve.Oid.Value == ECCurve.NamedCurves.nistP256.Oid.Value
                && key.VerifyData(CanonicalSigningPayload(info), Convert.FromBase64String(info.InstallerSignature!),
                    HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
        }
        catch (Exception e) when (e is CryptographicException or ArgumentException or FormatException or NotSupportedException)
        {
            return false;
        }
    }

    private bool HasValidSignature(UpdateInfo info) =>
        _updatePublicKey is not null && VerifyEcdsaSignature(info, _updatePublicKey);

    internal (string? Notes, string Url) ReleaseDetails(UpdateInfo info)
    {
        if (!HasValidSignature(info))
        {
            if (_updatePublicKey is not null)
                _diagnostic?.Invoke("manifest", new InvalidDataException("Missing or invalid ECDSA signature"));
            return (null, UpdateChecker.DefaultReleasesUrl);
        }
        return (info.ReleaseNotes, UpdateChecker.IsAllowedUpdateUrl(info.ReleaseNotesUrl)
            ? info.ReleaseNotesUrl : UpdateChecker.DefaultReleasesUrl);
    }

    public bool CanAutoInstall(UpdateInfo info)
    {
        if (info.InstallerSize is <= 0 or > MaxInstallerBytes || !HasValidSignature(info)) return false;
        try
        {
            string? subject = _publisher.Value;
            return subject is null || !string.IsNullOrWhiteSpace(subject);
        }
        catch (Exception e) when (e is CryptographicException or IOException or UnauthorizedAccessException
            or ExternalException or DllNotFoundException or EntryPointNotFoundException)
        {
            _diagnostic?.Invoke("app publisher", e);
            return false;
        }
    }

    public void VerifyForAutoInstall(string path, UpdateInfo info)
    {
        if (!CanAutoInstall(info)) throw new InvalidDataException("Update trust requirements not met");
        using var file = File.OpenRead(path);
        CheckDigest(file, info);
        if (_publisher.Value is string publisher &&
            !string.Equals(publisher, _authenticode.TrustedSignerSubject(path), StringComparison.Ordinal))
            throw new InvalidDataException("Installer publisher mismatch");
    }

    private static void CheckDigest(FileStream file, UpdateInfo info)
    {
        if (info.InstallerSize is <= 0 or > MaxInstallerBytes || file.Length != info.InstallerSize)
            throw new InvalidDataException("Unexpected installer size");
        if (!Convert.ToHexString(SHA256.HashData(file)).Equals(info.InstallerSha256, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Installer SHA-256 mismatch");
    }

    // After the rename, bind the file to the digest just verified and deny writes/deletes through
    // ShellExecute, including while the user decides whether to close their project.
    internal static FileStream LockVerifiedInstaller(string path, UpdateInfo info)
    {
        var file = File.OpenRead(path);
        try { CheckDigest(file, info); return file; }
        catch { file.Dispose(); throw; }
    }

    public async Task<string> DownloadAndVerifyInstallerAsync(UpdateInfo info,
        IProgress<UpdateDownloadProgress>? progress = null, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        if (!UpdateChecker.TryCompareVersions(info.Version, info.Build, info.Version, info.Build, out _)
            || !CanAutoInstall(info)) throw new InvalidDataException("Invalid or untrusted update");
        DirectoryInfo directory = Directory.CreateDirectory(_folder);
        if (directory.Attributes.HasFlag(FileAttributes.ReparsePoint))
            throw new IOException("Unsafe updates directory");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromMinutes(30));
        string? cached = await Task.Run(() => FindVerifiedDownload(directory, info, progress, timeout.Token), timeout.Token)
            .ConfigureAwait(false);
        timeout.Token.ThrowIfCancellationRequested();
        if (cached is not null) return cached;
        string exe = Path.Combine(directory.FullName, $"AfterTake-{info.Version}-b{info.Build}-{Guid.NewGuid():N}.exe");
        string temp = exe + ".tmp";
        try
        {
            await DownloadInstallerAsync(info, temp, progress, timeout.Token).ConfigureAwait(false);
            progress?.Report(new(info.InstallerSize, info.InstallerSize, Verifying: true));
            await Task.Run(() => VerifyForAutoInstall(temp, info), timeout.Token).ConfigureAwait(false);
            timeout.Token.ThrowIfCancellationRequested();
            File.Move(temp, exe);
            return exe;
        }
        catch
        {
            TryDelete(temp);
            throw;
        }
    }

    // A declined prompt or a timeout leaves the verified installer behind, and trying again need not fetch it again.
    // Its name only says where to look: the file passes every check a new download passes, or is not used.
    private string? FindVerifiedDownload(DirectoryInfo directory, UpdateInfo info, IProgress<UpdateDownloadProgress>? progress,
        CancellationToken ct)
    {
        foreach (var file in directory.GetFiles($"AfterTake-{info.Version}-b{info.Build}-*.exe"))
        {
            ct.ThrowIfCancellationRequested();
            if (!DownloadName.IsMatch(file.Name) || file.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            progress?.Report(new(info.InstallerSize, info.InstallerSize, Verifying: true));
            try
            {
                VerifyForAutoInstall(file.FullName, info);
                return file.FullName;
            }
            // The wrong size, bytes or publisher. An inconclusive trust lookup is thrown on instead: these are the
            // signed bytes, a download would bring the same ones, and the lookup can be tried again.
            catch (InvalidDataException e)
            {
                _diagnostic?.Invoke("cached installer", e);
                TryDelete(file.FullName);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                _diagnostic?.Invoke("cached installer", e);
            }
        }
        return null;
    }

    private async Task DownloadInstallerAsync(UpdateInfo info, string temp, IProgress<UpdateDownloadProgress>? progress,
        CancellationToken ct)
    {
        bool Allowed(Uri uri) => UpdateChecker.IsAllowedUpdateUrl(uri.OriginalString)
            || (_allowLoopbackHttp && uri.Scheme == Uri.UriSchemeHttp && uri.IsLoopback && uri.UserInfo == "");
        using var response = await UpdateChecker.GetWithRedirectsAsync(_http, new Uri(info.InstallerUrl, UriKind.Absolute),
            Allowed, "application/octet-stream", ct).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        if (response.Content.Headers.ContentLength is long length && length != info.InstallerSize)
            throw new InvalidDataException("Unexpected installer Content-Length");
        await using Stream input = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        await using FileStream output = new(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, useAsync: true);
        byte[] buffer = new byte[81920];
        long total = 0;
        var elapsed = Stopwatch.StartNew();
        while (true)
        {
            int count = await input.ReadAsync(buffer.AsMemory(), ct).ConfigureAwait(false);
            if (count == 0) break;
            total += count;
            if (total > info.InstallerSize) throw new InvalidDataException("Installer too large");
            await output.WriteAsync(buffer.AsMemory(0, count), ct).ConfigureAwait(false);
            if (total == count || total == info.InstallerSize || elapsed.ElapsedMilliseconds >= 100)
            {
                progress?.Report(new(total, info.InstallerSize));
                elapsed.Restart();
            }
        }
        if (total != info.InstallerSize) throw new InvalidDataException("Incomplete download");
    }

    public static UpdateInstallContext DetectInstallContext(string installDirectory,
        Func<string, bool>? fileExists = null, Func<bool, string?>? readInstallLocation = null)
    {
        fileExists ??= File.Exists;
        readInstallLocation ??= ReadInstallLocation;
        if (!fileExists(Path.Combine(installDirectory, "unins000.exe"))) return UpdateInstallContext.Portable;
        bool Matches(string? path) => !string.IsNullOrEmpty(path) && string.Equals(
            path.TrimEnd('\\', '/'), installDirectory.TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase);
        try
        {
            bool perUser = Matches(readInstallLocation(false));
            bool allUsers = Matches(readInstallLocation(true));
            if (perUser != allUsers)
                return perUser ? UpdateInstallContext.InstalledCurrentUser : UpdateInstallContext.InstalledAllUsers;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { }
        return UpdateInstallContext.Portable;
    }

    private static string? ReadInstallLocation(bool machine)
    {
        if (!OperatingSystem.IsWindows()) return null;
        using var key = (machine ? Registry.LocalMachine : Registry.CurrentUser).OpenSubKey(UninstallKey);
        return key?.GetValue("InstallLocation") as string;
    }

    public static UpdateInstallPlan BuildInstallPlan(UpdateInstallContext context, string installDirectory, int processId)
    {
        if (processId <= 0) throw new ArgumentOutOfRangeException(nameof(processId));
        if (context == UpdateInstallContext.Portable) return new(context, $"/SP- /WAITPID={processId}");
        string directory = installDirectory.TrimEnd('\\', '/');
        if (string.IsNullOrWhiteSpace(directory) || directory.Contains('"') || directory.Any(char.IsControl)
            || !(Path.IsPathFullyQualified(directory) || Regex.IsMatch(directory, @"^[A-Za-z]:\\")))
            throw new ArgumentException("Invalid install directory", nameof(installDirectory));
        string scope = context switch
        {
            UpdateInstallContext.InstalledCurrentUser => "/CURRENTUSER",
            UpdateInstallContext.InstalledAllUsers => "/ALLUSERS",
            _ => throw new ArgumentOutOfRangeException(nameof(context)),
        };
        return new(context, $"/SP- /SILENT /SUPPRESSMSGBOXES /CLOSEAPPLICATIONS /NORESTART {scope} /DIR=\"{directory}\" /AFTERTAKE_RELAUNCH=1 /WAITPID={processId}");
    }

    public static void CleanupStaleDownloads(string? folder = null)
    {
        try
        {
            var directory = new DirectoryInfo(folder ?? DownloadFolder);
            if (!directory.Exists || directory.Attributes.HasFlag(FileAttributes.ReparsePoint)) return;
            DateTime cutoff = DateTime.UtcNow.AddDays(-1);
            foreach (var file in directory.EnumerateFiles("AfterTake-*"))
            {
                if (DownloadName.IsMatch(file.Name) && !file.Attributes.HasFlag(FileAttributes.ReparsePoint)
                    && file.LastWriteTimeUtc < cutoff) TryDelete(file.FullName);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}

// Use the leaf from the chain that WinVerifyTrust actually verified (not another certificate
// embedded in the same PE). Keep provider state alive until the subject has been copied out.
internal sealed class WindowsAuthenticodeVerifier : IAuthenticodeVerifier
{
    [StructLayout(LayoutKind.Sequential)]
    private struct FileInfoNative
    {
        public uint Size;
        public nint Path, Handle, KnownSubject;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TrustData
    {
        public uint Size;
        public nint PolicyCallbackData, SipClientData;
        public uint UiChoice, RevocationChecks, UnionChoice;
        public nint File;
        public uint StateAction;
        public nint StateData, UrlReference;
        public uint ProviderFlags, UiContext;
        public nint SignatureSettings;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProviderCertHeader
    {
        public uint Size;
        public nint Certificate;
    }

    [DllImport("wintrust.dll", ExactSpelling = true, SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int WinVerifyTrust(nint window, ref Guid action, ref TrustData data);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern nint WTHelperProvDataFromStateData(nint state);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern nint WTHelperGetProvSignerFromChain(nint data, uint signer, int counterSigner, uint index);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern nint WTHelperGetProvCertFromChain(nint signer, uint index);

    internal static bool IsUnsigned(int result, int lastError)
    {
        const int noSignature = unchecked((int)0x800B0100);
        if (result == 0) return false;
        if (result == noSignature && (uint)lastError is 0x800B0100 or 0x800B0003 or 0x800B0001)
            return true;
        throw new CryptographicException(result == noSignature && lastError != 0 ? lastError : result);
    }

    public unsafe string? TrustedSignerSubject(string path)
    {
        if (!OperatingSystem.IsWindows()) return null;
        Guid verifyV2 = new("00AAC56B-CD44-11D0-8CC2-00C04FC295EE");
        fixed (char* name = path)
        {
            FileInfoNative file = new() { Size = (uint)sizeof(FileInfoNative), Path = (nint)name };
            TrustData data = new()
            {
                Size = (uint)sizeof(TrustData),
                UiChoice = 2, // WTD_UI_NONE
                RevocationChecks = 1, // WTD_REVOKE_WHOLECHAIN
                UnionChoice = 1, // WTD_CHOICE_FILE
                File = (nint)(&file),
                StateAction = 1, // WTD_STATEACTION_VERIFY
            };
            try
            {
                int result = WinVerifyTrust(-1, ref verifyV2, ref data);
                if (IsUnsigned(result, Marshal.GetLastWin32Error())) return null;
                nint provider = data.StateData == 0 ? 0 : WTHelperProvDataFromStateData(data.StateData);
                nint signer = provider == 0 ? 0 : WTHelperGetProvSignerFromChain(provider, 0, 0, 0);
                nint leaf = signer == 0 ? 0 : WTHelperGetProvCertFromChain(signer, 0);
                if (leaf == 0) throw new CryptographicException("No verified Authenticode signer");
                using var cert = new X509Certificate2(Marshal.PtrToStructure<ProviderCertHeader>(leaf).Certificate);
                if (string.IsNullOrWhiteSpace(cert.Subject)) throw new CryptographicException("Empty signer subject");
                return cert.Subject;
            }
            finally
            {
                data.StateAction = 2; // WTD_STATEACTION_CLOSE
                WinVerifyTrust(-1, ref verifyV2, ref data);
            }
        }
    }
}
