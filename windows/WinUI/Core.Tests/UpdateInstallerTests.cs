using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using AfterTake.Core;

[assembly: AssemblyMetadata("AfterTakeUpdatePublicKey", "test-metadata")]

namespace AfterTake.Core.Tests;

internal static partial class Program
{
    private sealed class Publisher(string? app, string? setup) : IAuthenticodeVerifier
    {
        public string? TrustedSignerSubject(string path) => (path == "AfterTake.exe" ? app : setup) switch
        {
            "invalid" => throw new CryptographicException("untrusted"),
            var subject => subject,
        };
    }

    private sealed class InlineProgress(Action<UpdateDownloadProgress> report) : IProgress<UpdateDownloadProgress>
    {
        public void Report(UpdateDownloadProgress value) => report(value);
    }

    private sealed class TransientPublisher : IAuthenticodeVerifier
    {
        public int Calls;
        public string? TrustedSignerSubject(string path) =>
            ++Calls == 1 ? throw new CryptographicException("revocation unavailable") : "CN=OK";
    }

    private static async Task UpdateInstallerChecksAsync()
    {
        Console.WriteLine("update installer");
        var root = Directory.CreateTempSubdirectory("aftertake-upgrade-");
        try
        {
            byte[] contents = new byte[256 * 1024 + 13];
            RandomNumberGenerator.Fill(contents);
            string sha = Convert.ToHexString(SHA256.HashData(contents)).ToLowerInvariant();
            var manifest = new JsonObject
            {
                ["schema_version"] = 1, ["version"] = "1.2.3", ["build"] = 42, ["min_windows_build"] = 19041,
                ["published_at"] = "2026-12-23T00:00:00Z", ["installer_url"] = UpdateChecker.DefaultReleasesUrl + "/download/v1.2.3/setup.exe",
                ["installer_size"] = contents.Length, ["installer_sha256"] = sha, ["release_notes_url"] = UpdateChecker.DefaultReleasesUrl,
            };
            UpdateCheckResult Parse() => UpdateChecker.ParseManifest(manifest.ToJsonString(), "1.0.0", 1, 22631);
            var unsigned = Parse().Update!;
            Check(unsigned.InstallerSignature is null && unsigned.ReleaseNotes is null, "unsigned schema 1 still readable");
            Check(UpdateInstaller.ReadEmbeddedUpdatePublicKey() == "test-metadata", "public key read from entry assembly");
            Check(UpdateInstaller.ReadEmbeddedUpdatePublicKey(typeof(string).Assembly) is null, "no key when metadata absent");
            var payload = UpdateInstaller.CanonicalSigningPayload(unsigned);
            Check(Encoding.UTF8.GetString(payload) == "aftertake-win-update-v1\nversion=1.2.3\nbuild=42\nmin_windows_build=19041\n" +
                $"installer_size=262157\ninstaller_sha256={sha}\n", "canonical bytes, field order and final LF");

            using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
            string pub = Convert.ToBase64String(key.ExportSubjectPublicKeyInfo());
            string Sign(ECDsa k) => Convert.ToBase64String(k.SignData(payload, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence));
            string signature = Sign(key);
            manifest["installer_sig_alg"] = UpdateInstaller.SignatureAlgorithm;
            Check(Parse().Status == UpdateCheckStatus.Failed, "missing installer_signature");
            manifest.Remove("installer_sig_alg");
            manifest["installer_signature"] = signature;
            Check(Parse().Status == UpdateCheckStatus.Failed, "missing installer_sig_alg");
            manifest["installer_sig_alg"] = "wrong";
            Check(Parse().Status == UpdateCheckStatus.Failed, "unknown algorithm");
            manifest["installer_sig_alg"] = UpdateInstaller.SignatureAlgorithm;
            foreach (var invalid in new JsonNode?[] { null, 4, "", "!!", "ABA=", signature + "\n" })
            {
                manifest["installer_signature"] = invalid;
                Check(Parse().Status == UpdateCheckStatus.Failed, "invalid Base64/DER or signature type");
            }
            manifest["installer_signature"] = signature;
            string notes = new string('가', 8191) + "🎵";
            foreach (var invalid in new JsonNode?[] { null, 4, notes + "!" })
            {
                manifest["release_notes"] = invalid;
                Check(Parse().Status == UpdateCheckStatus.Failed, "invalid notes type or length");
            }
            manifest["release_notes"] = notes;
            var signed = Parse().Update!;
            Check(signed.ReleaseNotes == notes && signed.InstallerSignature == signature, "8192 Unicode characters and signed fields");
            manifest["installer_size"] = UpdateInstaller.MaxInstallerBytes + 1;
            Check(Parse().Status == UpdateCheckStatus.Failed, "manifest size limit");
            manifest["installer_size"] = contents.Length;
            Check(UpdateInstaller.VerifyEcdsaSignature(signed, pub), "real P-256 DER signature");
            // Generated by make-win-update-manifest.py for v1.2.3 build 42, minimum 19041, and the nine bytes below.
            const string cliKey = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEx57huWtG9GC+FkgIv+t9ufaz84d2IsYUPcZh/up67CySwtnQbiE7tLjcLLwwS5TBtuplysr6qiibRJR8TwFvTQ==";
            var fixture = signed with
            {
                InstallerSize = 9,
                InstallerSha256 = Convert.ToHexString(SHA256.HashData("MZfixture"u8)).ToLowerInvariant(),
                InstallerSignature = "MEQCIEC0hUWeGexdR9HQwCdvIxw873uAm7XosxzT0oY8rjnEAiBudXZh38Sh0OKAUYOnyjiaXfTtK2eiZipy8keDG5WEbQ==",
            };
            Check(UpdateInstaller.VerifyEcdsaSignature(fixture, cliKey), "OpenSSL CLI to .NET interoperability");
            // OpenSSL secp256k1 signature over the same fixture. Its 256-bit DER signature
            // fits the encoding limit, even on platforms unable to import secp256k1.
            const string k1 = "MFYwEAYHKoZIzj0CAQYFK4EEAAoDQgAETuTVl3wB0ba2uwUrmsihggYKM+5tOjWyhQUpxpMb60HZzz6aJUii0vRESzYP669sbVzNrg1BhsFqnsM2K8bUnA==";
            const string k1Sig = "MEQCIAnJYe/scowXANvbIVX35RAAqk7vf0hWAkwvlGfiwKtIAiBgsJbx9Yle5lm6KwXd897KSyEBSV5ZNNYC+pYSvnYb2A==";
            Check(UpdateInstaller.IsSignatureEncoding(k1Sig) && !UpdateInstaller.IsP256Spki(Convert.FromBase64String(k1))
                && !UpdateInstaller.VerifyEcdsaSignature(fixture with { InstallerSignature = k1Sig }, k1),
                "reject secp256k1 by named curve despite valid DER size");
            using var other = ECDsa.Create(ECCurve.NamedCurves.nistP256);
            using var p384 = ECDsa.Create(ECCurve.NamedCurves.nistP384);
            Check(!UpdateInstaller.VerifyEcdsaSignature(signed, Convert.ToBase64String(other.ExportSubjectPublicKeyInfo())), "wrong P-256 key");
            Check(!UpdateInstaller.VerifyEcdsaSignature(signed with { InstallerSignature = Sign(p384) },
                Convert.ToBase64String(p384.ExportSubjectPublicKeyInfo())), "wrong curve");
            Check(!UpdateInstaller.VerifyEcdsaSignature(signed, "!!") &&
                !UpdateInstaller.VerifyEcdsaSignature(signed, Convert.ToBase64String([.. key.ExportSubjectPublicKeyInfo(), 0])), "bad or trailing SPKI");
            foreach (var bad in new[] {
                signed with { Version = "1.2.4" }, signed with { Build = 43 }, signed with { MinWindowsBuild = 19042 },
                signed with { InstallerSize = 123 }, signed with { InstallerSha256 = new string('0', 64) },
                signed with { InstallerSignature = Sign(other) }, unsigned,
            })
                Check(!UpdateInstaller.VerifyEcdsaSignature(bad, pub), "reject altered signed field, wrong or missing signature");

            string path = Path.Combine(root.FullName, "fixture.exe");
            File.WriteAllBytes(path, contents);
            const string subject = "CN=Example, O=AfterTake";
            UpdateInfo Resign(UpdateInfo i) => i with { InstallerSignature = Convert.ToBase64String(
                key.SignData(UpdateInstaller.CanonicalSigningPayload(i), HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence)) };
            foreach (var (publicKey, app, setup, info, can, valid) in new (string?, string?, string?, UpdateInfo, bool, bool)[] {
                (null, null, null, unsigned, false, false), (null, null, subject, signed, false, false),
                (pub, null, null, signed, true, true), (pub, null, null, unsigned, false, false),
                ("invalid", subject, subject, signed, false, false), (pub, "invalid", subject, signed, false, false),
                (null, subject, subject, unsigned, false, false), (null, subject, subject, signed, false, false),
                ("", subject, subject, signed, false, false), (pub, subject, "invalid", signed, true, false),
                (pub, subject, subject, signed, true, true), (pub, subject, subject, unsigned, false, false),
                (pub, subject, null, signed, true, false), (pub, subject, "CN=Other", signed, true, false),
                (pub, subject, subject, signed with { Build = 43 }, false, false),
                (pub, subject, subject, Resign(signed with { InstallerSize = UpdateInstaller.MaxInstallerBytes + 1 }), false, false),
                (pub, subject, subject, Resign(signed with { InstallerSize = 1 }), true, false),
                (pub, subject, subject, Resign(signed with { InstallerSha256 = new string('0', 64) }), true, false),
            })
            {
                var verifier = new UpdateInstaller(publicKey, new Publisher(app, setup), "AfterTake.exe", root.FullName);
                bool accepted;
                try { verifier.VerifyForAutoInstall(path, info); accepted = true; }
                catch (Exception e) when (e is InvalidDataException or CryptographicException) { accepted = false; }
                Check(verifier.CanAutoInstall(info) == can && accepted == valid,
                    $"policy key={publicKey != null} app={app} installer={setup} offered={can} verified={valid}");
            }
            CheckPublisherAndReleaseDetails(root.FullName, signed, pub);
            CheckSetupHandshake(root.FullName);
            CheckBlocker(root.FullName);
            CheckToolRunning();
            CheckInstallPlan();
            await CheckUpdateRedirectsAsync(root.FullName, manifest.ToJsonString(), signed, contents, pub);
            await CheckDownloadsAsync(Path.Combine(root.FullName, "Updates"), signed, contents, pub);
            await CheckKeptInstallersAsync(Path.Combine(root.FullName, "Kept"), signed, contents, pub);
            await CheckBlockedDownloadsAsync(Path.Combine(root.FullName, "Blocked"), signed, contents, pub);
        }
        finally { root.Delete(recursive: true); }
    }

    private static void CheckPublisherAndReleaseDetails(string root, UpdateInfo info, string pub)
    {
        var transient = new TransientPublisher();
        var installer = new UpdateInstaller(pub, transient, "AfterTake.exe", root,
            diagnostic: (stage, error) => UpdateInstaller.LogFailure(stage, error, root));
        Check(!installer.CanAutoInstall(info) && installer.CanAutoInstall(info) && installer.CanAutoInstall(info)
            && transient.Calls == 2, "transient publisher failure retries, then caches success");
        string url = UpdateChecker.DefaultReleasesUrl + "/tag/v1.2.3";
        var linked = info with { ReleaseNotesUrl = url };
        Check(installer.ReleaseDetails(linked) == (info.ReleaseNotes, url), "verified release details");
        foreach (var bad in new[] { linked with { InstallerSignature = null }, linked with { Build = 43 } })
        {
            var details = installer.ReleaseDetails(bad);
            Check(details.Notes is null && details.Url == UpdateChecker.DefaultReleasesUrl, "unverified notes and link suppressed");
        }
        UpdateInstaller.LogFailure("download", new HttpRequestException("sensitive-url"), root);
        string log = File.ReadAllText(Path.Combine(root, "AfterTake", "update.log"));
        Check(log.Contains("app publisher") && log.Contains("manifest") && log.Contains("download")
            && !log.Contains("sensitive-url") && !File.Exists(Path.Combine(root, "AfterTake", "crash.log")),
            "dedicated diagnostics without raw HTTP messages or crash records");

        const int absent = unchecked((int)0x800B0100);
        foreach (int error in new[] { absent, unchecked((int)0x800B0003), unchecked((int)0x800B0001) })
            Check(WindowsAuthenticodeVerifier.IsUnsigned(absent, error), "documented unsigned status");
        foreach (var (result, error) in new[] { (absent, 0), (absent, 5), (absent, unchecked((int)0x80096010)), (5, absent) })
        {
            try { WindowsAuthenticodeVerifier.IsUnsigned(result, error); Check(false, "ambiguous signature trusted"); }
            catch (CryptographicException) { Check(true, "inconclusive or corrupted signature rejected"); }
        }
        if (!OperatingSystem.IsWindows()) return;
        var verifier = new WindowsAuthenticodeVerifier();
        Check(verifier.TrustedSignerSubject(typeof(Program).Assembly.Location) is null, "WinVerifyTrust recognizes unsigned test assembly");
        string dotnet = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(typeof(object).Assembly.Location)!, "..", "..", "..", "dotnet.exe"));
        string? subject = verifier.TrustedSignerSubject(dotnet);
        Check(subject?.Contains("Microsoft", StringComparison.OrdinalIgnoreCase) == true, "WinVerifyTrust and WTHelper return Microsoft signer for dotnet.exe");
    }

    private static void CheckSetupHandshake(string root)
    {
        string tool = Path.Combine(root, "engine", "python.exe");
        Check(UpdateLaunch.UsesInstallFolder(root, -1, tool) && !UpdateLaunch.UsesInstallFolder(root, Environment.ProcessId, tool)
            && !UpdateLaunch.UsesInstallFolder(root, -1, Path.Combine(root + "-other", "python.exe")),
            "tool in install tree blocks launch, current PID and sibling directory do not");
        using var ready = new ManualResetEvent(false);
        using var exited = new ManualResetEvent(false);
        Check(UpdateLaunch.WaitForReady(ready, exited, TimeSpan.Zero) == UpdateLaunchResult.TimedOut, "no signal leaves app open");
        exited.Set();
        Check(UpdateLaunch.WaitForReady(ready, exited, TimeSpan.Zero) == UpdateLaunchResult.Cancelled, "declined UAC leaves app open");
        ready.Set();
        Check(UpdateLaunch.WaitForReady(ready, exited, TimeSpan.Zero) == UpdateLaunchResult.Ready, "only setup ready authorizes shutdown");
        if (!OperatingSystem.IsWindows()) return;
        string mutex = @"Local\AfterTakeTest-" + Guid.NewGuid().ToString("N");
        using (var another = new Mutex(false, mutex))
            Check(UpdateLaunch.AnotherWindow(mutex), "another window holds the mutex");
        Check(!UpdateLaunch.AnotherWindow(mutex), "test mutex released");
        using var named = UpdateLaunch.CreateReadyEvent(out string name);
        using var fromSetup = EventWaitHandle.OpenExisting(name);
        exited.Reset();
        Check(name.StartsWith(UpdateLaunch.EventPrefix, StringComparison.Ordinal) && fromSetup.Set()
            && UpdateLaunch.WaitForReady(named, exited, TimeSpan.Zero) == UpdateLaunchResult.Ready, "named ACL event accepts Setup signal");
    }

    private const string OtherWindowText = "다른 AfterTake 창을 닫고 다시 업데이트해 주세요.";
    private const string ToolRunningText = "AfterTake에 연결된 AI 도구를 종료한 뒤 다시 업데이트해 주세요.";

    private static void CheckLaunchMessages(string locale)
    {
        string window = UpdateLaunch.Message(UpdateLaunchResult.OtherWindow), tool = UpdateLaunch.Message(UpdateLaunchResult.ToolRunning);
        Check(Strings.Has(OtherWindowText) && Strings.Has(ToolRunningText) && window == Strings.T(OtherWindowText) && tool == Strings.T(ToolRunningText)
            && window != tool && HasHangul(window + tool) == (locale == "ko-KR"), $"{locale}: another window and a tool are told apart: {window} / {tool}");
        Check(new[] { window, tool, UpdateLaunch.Message(UpdateLaunchResult.TimedOut), UpdateLaunch.Message(UpdateLaunchResult.Cancelled) }.Distinct().Count() == 4,
            $"{locale}: every reason has words of its own");
    }

    // Another process of the same program is a window of this app; any other one in its folder is a tool.
    private static void CheckBlocker(string root)
    {
        string install = Path.Combine(root, "AfterTake"), app = Path.Combine(install, "AfterTake.exe");
        string python = Path.Combine(install, "engine", "python", "python.exe");
        (int, string?) window = (-1, app), tool = (-2, python);
        (int, string?)[] unrelated = [(Environment.ProcessId, app), (Environment.ProcessId, python), (-3, null), (-4, ""),
            (-5, Path.Combine(install + "-old", "AfterTake.exe")), (-6, Path.Combine(root, "python.exe"))];
        UpdateLaunchResult? Of(string? running, params (int, string?)[] programs) => UpdateLaunch.Blocker(install, running, programs);

        Check(Of(app) is null && Of(app, unrelated) is null, "this process, a neighbour folder and an unreadable process block nothing");
        Check(Of(app, [.. unrelated, window]) == UpdateLaunchResult.OtherWindow, "a second AfterTake.exe is another window, not an AI tool");
        Check(Of(app, (-1, app.ToUpperInvariant())) == UpdateLaunchResult.OtherWindow
            && Of(app, (-1, Path.Combine(install, "engine", "..", "AfterTake.exe"))) == UpdateLaunchResult.OtherWindow
            && Of(Path.Combine(install, ".", "AfterTake.exe"), window) == UpdateLaunchResult.OtherWindow, "however its path is written");
        Check(Of(app, [.. unrelated, tool]) == UpdateLaunchResult.ToolRunning, "a program under the install folder is a tool");
        Check(Of(app, (-1, Path.Combine(install, "engine", "AfterTake.exe"))) == UpdateLaunchResult.ToolRunning, "the same name elsewhere in the folder is no window");
        Check(Of(app, tool, window) == UpdateLaunchResult.OtherWindow && Of(app, window, tool) == UpdateLaunchResult.OtherWindow,
            "with both, the window is said first, whichever is found first");
        Check(Of(null, window) == UpdateLaunchResult.ToolRunning, "a program that cannot name itself still sees its folder in use");
    }

    // The gate the dialog downloads through, with the real installer behind it and a count of what is asked of the server.
    private static async Task CheckBlockedDownloadsAsync(string folder, UpdateInfo info, byte[] contents, string pub)
    {
        string install = Path.Combine(folder, "AfterTake"), app = Path.Combine(install, "AfterTake.exe");
        (int, string?) window = (-1, app), tool = (-2, Path.Combine(install, "engine", "python", "python.exe"));
        string updates = Path.Combine(folder, "Updates");
        var feed = new Hops("", 0, contents);
        using var http = new HttpClient(feed);
        var installer = new UpdateInstaller(pub, new Publisher(null, null), "AfterTake.exe", updates, http);
        foreach (var (what, programs, text) in new (string, (int, string?)[], string?)[] {
            ("another window", [window], OtherWindowText), ("another window and a tool", [tool, window], OtherWindowText),
            ("a tool", [tool], ToolRunningText), ("neither", [(Environment.ProcessId, app)], null) })
        {
            var said = new List<string>();
            string? path = null;
            await UpdateLaunch.DownloadUnlessBlockedAsync(() => UpdateLaunch.Blocker(install, app, programs),
                blocked => said.Add(UpdateLaunch.Message(blocked)),
                async () => path = await installer.DownloadAndVerifyInstallerAsync(info));
            if (text is null) Check(said.Count == 0 && feed.Count == 1 && File.Exists(path), $"{what}: downloaded, and nothing said");
            else Check(said.SequenceEqual([Strings.T(text)]) && feed.Count == 0 && path is null && !Directory.Exists(updates),
                $"{what}: said once, with 0 download requests: {said.FirstOrDefault()}");
        }
    }

    private const string SecondWindow = "--second-window";

    // This program once more: what a second window of AfterTake is to the first.
    private static Process OpenSecondWindow()
    {
        var process = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, SecondWindow)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true,
        })!;
        Check(process.StandardOutput.ReadLine() == "open", "a second process of this program runs");
        return process;
    }

    private static void Quit(Process process)
    {
        process.StandardInput.Close(); // it reads its input to the end
        if (!process.WaitForExit(10_000)) process.Kill();
        process.WaitForExit();
    }

    // The dialog asks this before it downloads and Start asks it again: a real program, in a folder that stands in for {app}.
    private static void CheckToolRunning()
    {
        // Not the temp folder: its path may be a short name or a link, and a process reports its own path in full.
        string app = Path.Combine(AppContext.BaseDirectory, "installed-" + Guid.NewGuid().ToString("N"));
        string tool = Path.Combine(app, "engine", "python", "python.exe");
        Directory.CreateDirectory(Path.GetDirectoryName(tool)!);
        try
        {
            Check(!UpdateLaunch.ToolRunning(app) && UpdateLaunch.PreDownloadBlocker(app) is null,
                "nothing runs from the install folder: the download may start");
            using (var second = OpenSecondWindow())
            {
                try { Check(UpdateLaunch.PreDownloadBlocker(app) == UpdateLaunchResult.OtherWindow, "a running second window is found before the download"); }
                finally { Quit(second); }
            }
            Check(UpdateLaunch.PreDownloadBlocker(app) is null, "the update may go on once the second window was closed");
            if (!OperatingSystem.IsWindows()) return; // macOS does not run a copy of a system program
            File.Copy(Path.Combine(Environment.SystemDirectory, "cmd.exe"), tool);
            using var process = Process.Start(new ProcessStartInfo(tool, "/d /q /k")
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true,
            })!;
            try
            {
                Check(UpdateLaunch.ToolRunning(app) && UpdateLaunch.ToolRunning(app + Path.DirectorySeparatorChar)
                    && UpdateLaunch.PreDownloadBlocker(app) == UpdateLaunchResult.ToolRunning, "a running tool is found before the download");
                Check(!UpdateLaunch.ToolRunning(Path.Combine(app, "engine", "py")), "a folder whose name only begins the same is not held");
                using var second = OpenSecondWindow();
                try { Check(UpdateLaunch.PreDownloadBlocker(app) == UpdateLaunchResult.OtherWindow, "with a running tool too, the second window is said first"); }
                finally { Quit(second); }
            }
            finally { Quit(process); }
            Check(!UpdateLaunch.ToolRunning(app) && UpdateLaunch.PreDownloadBlocker(app) is null, "the update may go on once the tool was quit");
        }
        finally
        {
            try { Directory.Delete(app, recursive: true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // a scanner may still hold the copy
        }
    }

    private static void CheckInstallPlan()
    {
        const string folder = @"C:\Program Files\음악 !\AfterTake";
        UpdateInstallContext Detect(bool marker, string? user, string? machine) =>
            UpdateInstaller.DetectInstallContext(folder, p => marker && Path.GetFileName(p) == "unins000.exe", all => all ? machine : user);
        Check(Detect(true, folder.ToLowerInvariant() + "\\", null) == UpdateInstallContext.InstalledCurrentUser, "HKCU directory and marker");
        Check(Detect(true, "other", folder) == UpdateInstallContext.InstalledAllUsers, "HKLM directory and marker");
        Check(Detect(false, folder, null) == UpdateInstallContext.Portable && Detect(true, "other", null) == UpdateInstallContext.Portable
            && Detect(true, null, null) == UpdateInstallContext.Portable && Detect(true, folder, folder) == UpdateInstallContext.Portable,
            "missing, mismatched or ambiguous registration never silent");
        foreach (var context in new[] { UpdateInstallContext.InstalledCurrentUser, UpdateInstallContext.InstalledAllUsers })
        {
            string scope = context == UpdateInstallContext.InstalledCurrentUser ? "/CURRENTUSER" : "/ALLUSERS";
            Check(UpdateInstaller.BuildInstallPlan(context, folder + "\\", 123).Arguments ==
                $"/SP- /SILENT /SUPPRESSMSGBOXES /CLOSEAPPLICATIONS /NORESTART {scope} /DIR=\"{folder}\" /AFTERTAKE_RELAUNCH=1 /WAITPID=123",
                "silent arguments preserve directory and scope");
        }
        Check(UpdateInstaller.BuildInstallPlan(UpdateInstallContext.Portable, folder, 456).Arguments == "/SP- /WAITPID=456", "portable interactive only");
        foreach (var (value, pid) in new[] { ("relative", 1), ("", 1), (folder + "\" /SILENT", 1), (folder + "\t", 1), (folder, 0) })
        {
            try { UpdateInstaller.BuildInstallPlan(UpdateInstallContext.InstalledAllUsers, value, pid); Check(false, "invalid plan accepted"); }
            catch (ArgumentException) { Check(true, "unsafe install arguments rejected"); }
        }
    }

    private sealed class Hops(string location, int redirects, byte[] body) : HttpMessageHandler
    {
        internal int Count;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var response = new HttpResponseMessage { RequestMessage = request };
            if (++Count <= redirects)
            {
                response.StatusCode = HttpStatusCode.TemporaryRedirect;
                response.Headers.Location = new Uri(Count == 1 ? "relative" : location, UriKind.RelativeOrAbsolute);
            }
            else response.Content = new ByteArrayContent(body);
            return Task.FromResult(response);
        }
    }

    private static async Task CheckUpdateRedirectsAsync(string folder, string manifest, UpdateInfo info, byte[] contents, string pub)
    {
        const string allowed = "https://release-assets.githubusercontent.com/file";
        Check(UpdateChecker.IsAllowedUpdateUrl("https://github.com/IcTechGy/AfterTake/releases"), "case-insensitive project path");
        foreach (string url in new[] { allowed, "https://objects.githubusercontent.com/file", "https://github.com/other/aftertake/file",
            "https://github.com/ictechgy/aftertake-old/file", "https://github.com/ictechgy/aftertake/../other/file",
            "https://github.com/ictechgy/aftertake/a/%2e%2E/file", "https://github.com/ictechgy/aftertake/%252e%252e/file",
            "https://github.com/ictechgy/aftertake/a%2F..%2Ffile" })
            Check(!UpdateChecker.IsAllowedUpdateUrl(url), $"unsafe direct update URL {url}");
        foreach (var (location, hops, expected, requests) in new[] {
            ("http://github.com/file", 2, false, 2), ("https://evil.example/file", 2, false, 2),
            ("https://github.com:8443/file", 2, false, 2), ("https://user@github.com/file", 2, false, 2),
            ("/other/aftertake/file", 2, false, 2), ("../file", 2, false, 2), ("%2e%2e/file", 2, false, 2),
            ("https://objects.githubusercontent.com/file", 2, true, 3), (allowed, 5, true, 6), (allowed, 6, false, 6),
        })
        {
            var feed = new Hops(location, hops, Encoding.UTF8.GetBytes(manifest));
            using var http = new HttpClient(feed);
            var checker = new UpdateChecker(Path.Combine(folder, "prefs.json"), currentVersion: "1.0.0", httpClient: http);
            var result = await checker.CheckAsync();
            Check(feed.Count == requests && result.Status == (expected ? UpdateCheckStatus.Available : UpdateCheckStatus.Failed),
                $"feed stops before rejected hop {location} ({hops})");

            var download = new Hops(location, hops, contents);
            using var client = new HttpClient(download);
            var installer = new UpdateInstaller(pub, new Publisher("CN=OK", "CN=OK"), "AfterTake.exe", folder, client);
            bool accepted;
            try { File.Delete(await installer.DownloadAndVerifyInstallerAsync(info)); accepted = true; }
            catch (InvalidDataException) { accepted = false; }
            Check(accepted == expected && download.Count == requests, $"installer stops before rejected hop {location} ({hops})");
        }
    }

    // Trying again after a declined prompt or a timeout: the installer is not fetched again, and is not trusted for being there.
    private static async Task CheckKeptInstallersAsync(string folder, UpdateInfo info, byte[] contents, string pub)
    {
        var feed = new Hops("", 0, contents); // counts what is asked of the server
        using var http = new HttpClient(feed);
        var events = new List<UpdateDownloadProgress>();
        UpdateInstaller Installer(string? app = null, string? setup = null) => new(pub, new Publisher(app, setup), "AfterTake.exe", folder, http);
        Task<string> Get(UpdateInstaller installer, UpdateInfo? update = null, CancellationToken ct = default)
        {
            events.Clear();
            return installer.DownloadAndVerifyInstallerAsync(update ?? info, new InlineProgress(events.Add), ct);
        }
        string Named(string version = "1.2.3", int build = 42) => Path.Combine(folder, $"AfterTake-{version}-b{build}-{Guid.NewGuid():N}.exe");
        async Task<bool> Refused<T>(Func<Task<string>> get) where T : Exception
        {
            try { await get(); return false; }
            catch (T) { return true; }
        }

        string kept = await Get(Installer());
        Check(feed.Count == 1 && events.Count > 1, "nothing kept: downloaded");
        Check(await Get(Installer()) == kept && feed.Count == 1 && Directory.GetFiles(folder).Length == 1,
            "the verified installer is used again without a request");
        Check(events.Count == 1 && events[0].Verifying && events[0].BytesReceived == contents.Length,
            "using it again shows the verification and no download");
        using (UpdateInstaller.LockVerifiedInstaller(kept, info))
            Check(await Get(Installer()) == kept && feed.Count == 1, "used again while a Setup that timed out still holds it open");

        foreach (var (what, bytes) in new (string, byte[])[] {
            ("changed", [(byte)~contents[0], .. contents[1..]]), ("changed at its end", [.. contents[..^1], (byte)~contents[^1]]),
            ("shortened", contents[..^1]), ("lengthened", [.. contents, 0]), ("emptied", []) })
        {
            File.WriteAllBytes(kept, bytes);
            int asked = feed.Count;
            string fresh = await Get(Installer());
            Check(feed.Count == asked + 1 && fresh != kept && !File.Exists(kept) && Directory.GetFiles(folder).SequenceEqual([fresh])
                && File.ReadAllBytes(fresh).SequenceEqual(contents), $"a kept installer that was {what} is deleted and downloaded again");
            Check(events[0].Verifying && !events[1].Verifying && events[^1].Verifying, "verified, downloaded, verified");
            kept = fresh;
        }

        int count = feed.Count;
        Check(await Refused<InvalidDataException>(() => Get(Installer(), info with { InstallerSignature = null }))
            && await Refused<InvalidDataException>(() => Get(Installer(), info with { Build = 43 }))
            && await Refused<OperationCanceledException>(() => Get(Installer(), ct: new CancellationToken(true)))
            && feed.Count == count && File.Exists(kept), "an unsigned or altered manifest and a cancelled try never reach the kept file");

        // The running app is signed: a kept installer needs the same publisher, as a downloaded one does.
        Check(await Get(Installer("CN=OK", "CN=OK")) == kept && feed.Count == count, "a kept installer of the same publisher is used again");
        Check(await Refused<CryptographicException>(() => Get(Installer("CN=OK", "invalid"))) && feed.Count == count && File.Exists(kept),
            "an inconclusive trust lookup starts nothing, and keeps the signed bytes for another try");
        foreach (string? publisher in new[] { null, "CN=Other" })
        {
            Check(await Refused<InvalidDataException>(() => Get(Installer("CN=OK", publisher))) && feed.Count == ++count
                && !Directory.EnumerateFileSystemEntries(folder).Any(), "a kept installer of no or another publisher is deleted, and so is the same one downloaded");
            File.WriteAllBytes(kept, contents);
        }

        // The same bytes under names that are not this update's, and behind a link.
        string[] others = [Named("1.2.4"), Named(build: 43), Named(build: 4), kept + ".tmp", Path.Combine(folder, "AfterTake-1.2.3-b42-setup.exe")];
        File.Move(kept, others[0]);
        foreach (string name in others[1..]) File.Copy(others[0], name);
        string found = await Get(Installer());
        Check(feed.Count == ++count && !others.Contains(found) && others.All(File.Exists), "other updates, unfinished downloads and other names are left alone");
        File.Delete(found);
        string link = Named();
        try { File.CreateSymbolicLink(link, others[0]); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Console.WriteLine("  skip a link in the updates folder (no right to make one here)");
            return;
        }
        found = await Get(Installer());
        Check(feed.Count == ++count && found != link && new FileInfo(link).LinkTarget is not null && File.Exists(others[0]),
            "a link is not followed, even to the right bytes");
    }

    private static async Task CheckDownloadsAsync(string folder, UpdateInfo signed, byte[] contents, string publicKey)
    {
        using var listener = new HttpListener();
        string url = $"http://127.0.0.1:{GetFreeLoopbackPort()}/";
        listener.Prefixes.Add(url);
        listener.Start();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var info = signed with { InstallerUrl = url + "setup.exe" };
        var installer = new UpdateInstaller(publicKey, new Publisher(null, null), "AfterTake.exe", folder, allowLoopbackHttp: true);

        async Task Serve(byte[] data)
        {
            var ctx = await listener.GetContextAsync().WaitAsync(deadline.Token);
            try
            {
                using var response = ctx.Response;
                response.SendChunked = true; // no Content-Length: the streaming limit itself must hold
                await response.OutputStream.WriteAsync(data.AsMemory(0, 1024), deadline.Token);
                await response.OutputStream.WriteAsync(data.AsMemory(1024), deadline.Token);
            }
            catch (Exception e) when (e is HttpListenerException or IOException) { } // cancelled client
        }

        var events = new List<UpdateDownloadProgress>();
        bool tmpOnly = true;
        Task serving = Serve(contents);
        string path = await installer.DownloadAndVerifyInstallerAsync(info, new InlineProgress(p =>
        {
            events.Add(p);
            tmpOnly &= Directory.GetFiles(folder).Single().EndsWith(".exe.tmp", StringComparison.Ordinal);
        }), deadline.Token);
        await serving;
        Check(tmpOnly && Path.GetFileName(path).StartsWith("AfterTake-1.2.3-b42-", StringComparison.Ordinal)
            && path.EndsWith(".exe", StringComparison.Ordinal) && File.ReadAllBytes(path).SequenceEqual(contents)
            && Directory.GetFiles(folder).Length == 1, "only temp until verified, then one exact executable");
        Check(events.Count >= 3 && events[0].BytesReceived < contents.Length && events[^1].Verifying
            && events[^1].BytesReceived == contents.Length && events.All(p => p.TotalBytes == contents.Length),
            "determinate download and verification progress");
        using (var file = UpdateInstaller.LockVerifiedInstaller(path, info))
        {
            Check(file.Length == contents.Length, "lock verified bytes across launch");
            if (OperatingSystem.IsWindows())
            {
                try { using var writer = File.OpenWrite(path); Check(false, "verified setup remained writable"); }
                catch (IOException) { Check(true, "verified setup cannot be replaced during handoff"); }
            }
        }
        File.WriteAllText(path, "changed");
        try { using var file = UpdateInstaller.LockVerifiedInstaller(path, info); Check(false, "replaced file allowed"); }
        catch (InvalidDataException) { Check(true, "replaced installer rejected before launch"); }
        File.Delete(path);

        foreach (string mode in new[] { "cancel", "cancel-verify", "oversize", "short", "sha256", "publisher" })
        {
            byte[] data = mode switch
            {
                "oversize" => [.. contents, 0],
                "short" => contents[..^1],
                "sha256" => new byte[contents.Length],
                _ => contents,
            };
            using var token = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token);
            var client = mode == "publisher"
                ? new UpdateInstaller(publicKey, new Publisher("CN=OK", null), "AfterTake.exe", folder, allowLoopbackHttp: true)
                : installer;
            serving = Serve(data);
            bool refused = false;
            try
            {
                await client.DownloadAndVerifyInstallerAsync(info, new InlineProgress(p =>
                {
                    if (mode == "cancel" || (mode == "cancel-verify" && p.Verifying)) token.Cancel();
                }), token.Token);
            }
            catch (InvalidDataException) { refused = !mode.StartsWith("cancel", StringComparison.Ordinal); }
            catch (OperationCanceledException) { refused = mode.StartsWith("cancel", StringComparison.Ordinal) && !deadline.IsCancellationRequested; }
            await serving;
            Check(refused && !Directory.EnumerateFileSystemEntries(folder).Any(), $"{mode} leaves no temporary or published installer");
        }

        string temp = path + ".tmp", other = Path.Combine(folder, "keep.exe");
        string recent = Path.Combine(folder, $"AfterTake-1.2.4-b43-{Guid.NewGuid():N}.exe");
        foreach (string name in new[] { path, temp, other, recent })
        {
            File.WriteAllText(name, "fixture");
            if (name != recent) File.SetLastWriteTimeUtc(name, DateTime.UtcNow.AddDays(-3));
        }
        UpdateInstaller.CleanupStaleDownloads(folder);
        Check(!File.Exists(path) && !File.Exists(temp) && File.Exists(recent) && File.Exists(other),
            "cleanup removes only stale updater-owned files");
    }
}
