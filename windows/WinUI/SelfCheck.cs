using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using AfterTake.Core;

namespace AfterTake;

internal static class SelfCheck
{
    public static int Run()
    {
        string resourceRoot = Path.Combine(AppContext.BaseDirectory, "Strings");
        var loader = new ReswStringLoader(resourceRoot);
        foreach (string locale in new[] { "ko-KR", "en-US", "ja-JP", "zh-Hans" })
        {
            loader.Use(locale);
            string formatted = Strings.T("%lld번 수정본을 읽는 중이에요", 3L);
            if (string.IsNullOrWhiteSpace(formatted) || formatted.Contains("{0", StringComparison.Ordinal))
                throw new InvalidOperationException($"String formatting did not resolve for {locale}.");
            string fallback = Strings.T("__AfterTake_missing_resource__");
            if (fallback != "__AfterTake_missing_resource__") throw new InvalidOperationException("Missing string fallback changed.");
            if (Strings.Render(JsonNode.Parse("{\"text\":\"self-check\"}")) != "self-check")
                throw new InvalidOperationException($"String object rendering failed for {locale}.");
        }
        loader.Use("ko-KR");

        string temp = Path.Combine(Path.GetTempPath(), $"aftertake-winui-selfcheck-{Environment.ProcessId}-{Guid.NewGuid():N}");
        string project = Path.Combine(temp, "Synthetic Song");
        Directory.CreateDirectory(project);
        string tokenStore = Path.Combine(temp, "link-tokens.json");
        try
        {
            WriteProject(project);
            using var core = new AfterTakeCoreClient(new { output = "headless", poll_ms = 1, lang = "ko", projects_dir = temp });
            core.Command(new { type = "OpenProject", dir = project });
            core.Command(new { type = "LoadAudioSlot", slot = 0, path = "audio.wav" });
            if (core.GetAppState()["open"]?.GetValue<bool>() != true) throw new InvalidOperationException("OpenProject did not open the synthetic project.");
            var peakInfo = core.Command(new { type = "ComputePeaks", slot = 0 });
            int count = peakInfo["blocks"]!.GetValue<int>();
            var mins = new float[count]; var maxs = new float[count];
            if (count == 0 || core.CopyPeaks(0, 0, mins, maxs) != count) throw new InvalidOperationException("Waveform peak copy failed.");
            var spectrum = core.Command(new { type = "ComputeSpectrogram", slot = 0 });
            if (spectrum["tiles"]!.GetValue<int>() <= 0) throw new InvalidOperationException("Spectrogram produced no tiles.");
            using (var tile = core.CopySpectrogramTile(0, 0, dark: false))
                if (tile.Width <= 0 || tile.Height <= 0 || tile.Pixels.Length != tile.ByteCount) throw new InvalidOperationException("Spectrogram tile copy failed.");
            string id = core.MarkRange(0.4, 0.8) ?? throw new InvalidOperationException("MarkRange did not create a marker.");
            core.SetEasyLevel(id, "normal");
            core.Choose(null, id);
            core.Undo();
            JsonObject checklist = core.ReleaseChecklist();
            if (checklist["rows"]?.AsArray().Count != 6) throw new InvalidOperationException("Release checklist did not return six rows.");
            JsonObject started = core.StartLink(bindHost: "127.0.0.1", allowLan: true, port: 0, tokenStorePath: tokenStore,
                pairingSeconds: 60, cacheDir: Path.Combine(temp, "cache"));
            JsonObject status = core.GetLinkStatus();
            string uri = status["pairing_uri"]?.GetValue<string>() ?? throw new InvalidOperationException("Link status has no pairing URI.");
            if (started["running"]?.GetValue<bool>() != true || NativeQrEncoder.Encode(uri).Length < 21)
                throw new InvalidOperationException("Link server or QR matrix generation failed.");
            core.StopLink();
            Console.WriteLine("AfterTake WinUI self-check passed: localization, synthetic WAV core, waveform, spectrogram, editing, checklist, Link, QR.");
            return 0;
        }
        finally
        {
            try { Directory.Delete(temp, recursive: true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Console.Error.WriteLine($"Temporary self-check cleanup failed: {e.Message}"); }
        }
    }

    private static void WriteProject(string root)
    {
        const int rate = 48000, channels = 2, frames = 96000;
        using (var w = new BinaryWriter(File.Create(Path.Combine(root, "audio.wav"))))
        {
            int bytes = frames * channels * 2;
            w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write(36 + bytes); w.Write(Encoding.ASCII.GetBytes("WAVEfmt "));
            w.Write(16); w.Write((short)1); w.Write((short)channels); w.Write(rate); w.Write(rate * channels * 2);
            w.Write((short)(channels * 2)); w.Write((short)16); w.Write(Encoding.ASCII.GetBytes("data")); w.Write(bytes);
            for (int i = 0; i < frames; i++) { short v = (short)(0.5 * Math.Sin(2 * Math.PI * 440 * i / rate) * short.MaxValue); w.Write(v); w.Write(v); }
        }
        File.WriteAllText(Path.Combine(root, "project.json"), "{\"schema_version\":1,\"title\":\"Synthetic Song\",\"slug\":\"synthetic-song\",\"audio\":\"audio.wav\",\"sample_rate\":48000,\"channels\":2,\"duration\":2.0}", new UTF8Encoding(false));
        File.WriteAllText(Path.Combine(root, "marks.json"), "{\"schema_version\":1,\"marks\":[]}", new UTF8Encoding(false));
    }
}
