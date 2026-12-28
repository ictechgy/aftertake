using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;

namespace AfterTake.Core.Tests;

// The window's decisions that need no window: Core/UiLogic.cs, BeatProposal.cs, DialogQueue.cs, RetakeState.cs, and the rules of the
// library and the tour that a screen once got wrong.
internal static partial class Program
{
    private static void UiLogicTests()
    {
        Console.WriteLine("the window's decisions");
        Languages();
        TourBeforeGuides();
        LooseFixes();
        Drops();
        EngineStdoutTests();
        ZoomAndPeaks();
        MarkEdgeMath();
        BeatBars();
        Proposals();
        Dialogs().GetAwaiter().GetResult();
        RetakeStarts().GetAwaiter().GetResult();
    }

    private static void Languages()
    {
        foreach (var (system, language) in new[]
                 {
                     ("ko-KR", "ko"), ("en-GB", "en"), ("ja", "ja"), ("fr-FR", "en"), ("zh-CN", "zh-Hans"), ("zh-Hans-SG", "zh-Hans"), ("zh", "zh-Hans"),
                     ("zh-TW", "en"), ("zh-Hant-HK", "en"), ("zh_HK", "en"), ("", "ko"),
                 })
            Check(AppLanguages.OfSystem(system) == language, $"system language '{system}' is {language}");
        LanguageContract();
        Check(AppLanguages.OfSystem(null) == "ko" && AppLanguages.Resolve("system", "ja-JP") == "ja" && AppLanguages.Resolve("ko", "ja-JP") == "ko",
            "a choice wins over the system's language");
        Check(AppLanguages.FirstChoice("ko", "ko-KR") == "system" && AppLanguages.FirstChoice("en", "zh-TW") == "system",
            "first launch: the system's own language keeps following the system");
        Check(AppLanguages.FirstChoice("ja", "ko-KR") == "ja" && AppLanguages.FirstChoice("zh-Hans", "zh-TW") == "zh-Hans", "first launch: another language is kept");

        string file = Path.Combine(Directory.CreateTempSubdirectory("aftertake-language-").FullName, "preferences.json");
        try
        {
            var preferences = AppPreferences.Load(file);
            preferences.Language = AppLanguages.FirstChoice("ko", "ko-KR");
            preferences.Save(file);
            Check(AppPreferences.Load(file).Language == "system", "the saved preference still says system");
        }
        finally { Directory.Delete(Path.GetDirectoryName(file)!, true); }
    }

    // contract/cases/language-resolution.json: the Mac app runs the same cases (LanguageTests.swift), so a system
    // language gives the same app language on both. Windows names one display language, so of the lists of preferred
    // languages only those with a single one apply here.
    private static void LanguageContract()
    {
        var contract = ContractFile("cases", "language-resolution.json");
        var supported = contract["supported"]!.AsArray().Select(n => (string)n!).ToArray();
        string unsupported = (string)contract["fallback"]!["unsupported"]!, none = (string)contract["fallback"]!["none"]!;
        var wrong = contract["identifiers"]!.AsArray()
            .Select(c => (Id: (string)c!["id"]!, Want: (string?)c["language"] ?? unsupported))
            .Concat(contract["preferred_lists"]!.AsArray().Where(c => c!["languages"]!.AsArray().Count == 1)
                .Select(c => (Id: (string)c!["languages"]![0]!, Want: (string)c["language"]!)))
            .Where(c => AppLanguages.OfSystem(c.Id) != c.Want)
            .Select(c => $"'{c.Id}' is {AppLanguages.OfSystem(c.Id)}, not {c.Want}").ToArray();
        Check(contract["identifiers"]!.AsArray().Count > 20 && wrong.Length == 0,
            "every system language means what the contract says" + (wrong.Length == 0 ? "" : ": " + string.Join("; ", wrong)));
        Check(AppLanguages.OfSystem("") == none && AppLanguages.OfSystem(null) == none, "no system language at all is the contract's");
        Check(supported.SequenceEqual(AppLanguages.Supported), "the contract's languages are the ones the app has texts for");
    }

    /// <summary>A file of the contract folder, found from the checkout this program was built in.</summary>
    private static JsonNode ContractFile(string kind, string name)
    {
        for (var folder = new DirectoryInfo(AppContext.BaseDirectory); folder is not null; folder = folder.Parent)
        {
            string file = Path.Combine(folder.FullName, "contract", kind, name);
            if (File.Exists(file)) return JsonNode.Parse(File.ReadAllText(file))!;
        }
        throw new FileNotFoundException($"contract/{kind}/{name}");
    }

    private static void TourBeforeGuides()
    {
        var seen = new AppPreferences();
        var tour = new OnboardingLogic(seen, false);
        Check(!tour.Trigger(ContextualGuide.MarkerDetail) && !tour.Trigger(ContextualGuide.CheckupTab), "no guide takes the place of a song tour that is still to come");
        Check(tour.Start(false), "the song tour starts");
        tour.GoTo(2);
        Check(tour.Index == 2, "a dot goes to its step");
        tour.GoTo(99);
        Check(tour.Index == tour.Count - 1, "past the last step is the last one");
        tour.GoTo(-1);
        Check(tour.Index == 0, "before the first step is the first one");
        tour.Skip();
        Check(tour.Trigger(ContextualGuide.MarkerDetail), "guides come once the tour has been seen");
    }

    private static void LooseFixes()
    {
        string song = Directory.CreateTempSubdirectory("aftertake-loose-").FullName;
        try
        {
            File.WriteAllText(Path.Combine(song, "project.json"), """{"title":"Loose","kind":"song"}""");
            File.WriteAllText(Path.Combine(song, "marks.json"), """{"marks":[{"id":"m","status":"open"}]}""");
            string fixes = Path.Combine(song, "candidates.json");
            File.WriteAllText(fixes, """{"candidates":[{"id":"a","mark_id":null},{"id":"b","mark_id":""},{"id":"c"}]}""");
            Check(LibraryCatalog.Read(song) is { Status: LibraryStatus.InProgress, Waiting: 0 }, "fixes of no marker leave a healthy project healthy");
            File.WriteAllText(fixes, """{"candidates":[{"id":"a","mark_id":null},{"id":"d","mark_id":"m"}]}""");
            Check(LibraryCatalog.Read(song).Waiting == 1, "a marker's own fix still waits beside a loose one");
        }
        finally { Directory.Delete(song, true); }
    }

    private static void Drops()
    {
        DropPlan Plan(params string[] items) => DropPlan.Of(items.Select(i => (i.TrimEnd('/'), i.EndsWith('/'))).ToArray(), path => path.EndsWith("project"));
        Check(Plan().Action == DropAction.Nothing, "nothing dropped");
        Check(Plan("a/project/").Action == DropAction.OpenProject, "one project folder opens");
        Check(Plan("a/project/", "song.wav") is { Action: DropAction.OnlyOneProject, Paths.Count: 0 }, "a project beside a file is refused");
        Check(Plan("a/project/", "b/project/").Action == DropAction.OnlyOneProject, "two projects are refused");
        Check(Plan("Song.WAV") is { Action: DropAction.Import, Paths.Count: 1 }, "a song is taken in");
        Check(Plan("song.wav", "song vocals.wav", "song (Drums).mp3", "song.mid", "song.lrc") is { Action: DropAction.Import, Paths.Count: 5 }, "a song with all of its parts is taken in whole");
        Check(Plan("one.wav", "two.mp3") is { Action: DropAction.SeveralSongs, Rejected.Count: 2 }, "two songs are refused, and named");
        Check(Plan("a.zip", "folder/").Action == DropAction.SeveralBundles && Plan("a.zip").Action == DropAction.Import && Plan("folder/").Action == DropAction.Import, "one ZIP or folder at a time");
        Check(Plan("song.aftertake").Action == DropAction.Import && Plan("a.aftertake", "b.aftertake").Action == DropAction.SeveralBundles, "one .aftertake archive at a time");
        Check(Plan("song.wav", "lyrics.json") is { Action: DropAction.Import, Paths.Count: 2 } && Plan("song.wav", "song.srt") is { Action: DropAction.Import, Paths.Count: 2 }, "lyrics.json or .srt beside a mix is taken in");
        Check(Plan("lyrics.json").Action == DropAction.Unsupported && Plan("song.srt").Action == DropAction.Unsupported, "lyrics.json or .srt alone is not a song");
        Check(DropPlan.IsArchiveFile("a.AFTERTAKE") && !DropPlan.IsArchiveFile("a.zip"), "IsArchiveFile checks .aftertake");
        Check(DropPlan.IsLyricsFile("a.lrc") && DropPlan.IsLyricsFile("a.SRT") && DropPlan.IsLyricsFile("lyrics.json") && !DropPlan.IsLyricsFile("song.wav"), "IsLyricsFile checks supported lyric formats");
        Check(Plan("song.wav", "cover.png") is { Action: DropAction.Unsupported } mixed && mixed.Rejected.SequenceEqual(["cover.png"]), "one file of another kind stops the drop, and is named");
        Check(Plan("lyrics.txt").Action == DropAction.Unsupported && Plan("notes.mid").Action == DropAction.Unsupported, "lyrics or notes alone are no song");
    }

    private static void ZoomAndPeaks()
    {
        TimeView view = TimeView.Whole;
        foreach (double factor in new[] { 2.0, 2.0, 1.5 })
        {
            double before = (0.3 - view.Pan) * view.Zoom;
            view = view.ZoomedAt(factor, 0.3);
            Check(Math.Abs((0.3 - view.Pan) * view.Zoom - before) < 1e-9, $"what is under the pointer stays there at {view.Zoom}x");
        }
        var centred = new TimeView(8, 0).ZoomedAt(2, 0.75);
        Check(Math.Abs((0.75 - centred.Pan) * centred.Zoom - 0.5) < 1e-9, "a playhead out of view comes to the middle");
        Check(TimeView.Whole.ZoomedAt(0.5, 0.9) == TimeView.Whole && TimeView.Whole.ZoomedAt(1000, 0).Zoom == TimeView.MaxZoom, "zoom keeps to its limits");
        Check(new TimeView(4, 0).Panned(2) is { Pan: 0.75, End: 1 } && new TimeView(4, 0).Panned(-1).Pan == 0, "the view stays on the song");

        var low = new float[1000];
        var high = new float[1000];
        high[501] = 0.9f;
        low[503] = -0.8f;
        Check(TimelineMath.Peak(low, high, 0.5, 0.51) == (-0.8f, 0.9f), "one pixel shows the highest and the lowest of all it covers");
        Check(TimelineMath.Peak(low, high, 0.4, 0.5) == (0f, 0f) && TimelineMath.Peak(low, high, 0.5011, 0.5012).Max == 0.9f, "zoomed in, a pixel shows the block it is in");
        Check(TimelineMath.Peak([], [], 0, 1) == (0f, 0f) && TimelineMath.Peak(low, high, 1, 1.1) == (0f, 0f), "nothing where there is no song");

        double[] ticks = TimelineMath.Ticks(61.3, 64.2, 600, 80);
        Check(ticks.Length > 2 && ticks[0] >= 61.3 && ticks[^1] <= 64.2 && (ticks[1] - ticks[0]) / 2.9 * 600 >= 80 - 1e-6, "ruler labels are round, inside the view and apart");
        Check(TimelineMath.Ticks(5, 5, 600, 80).Length == 0 && TimelineMath.Ticks(0, 5, 0, 80).Length == 0, "no ruler without a stretch");

        (string, double, double)[] marks = [("long", 1, 9), ("short", 4, 5), ("far", 12, 13)];
        Check(TimelineMath.MarkAt(marks, 4.5, 0.1) == "short" && TimelineMath.MarkAt(marks, 2, 0.1) == "long", "a click means the shortest marker it is in");
        Check(UiText.Lines("a\rb\r\nc\nd") == "a\nb\nc\nd", "a memo keeps one kind of line end, whatever the text box gives back");
        Check(TimelineMath.MarkAt(marks, 11.95, 0.1) == "far" && TimelineMath.MarkAt(marks, 10.5, 0.1) is null, "or one whose edge is close, else none");
    }

    private static void MarkEdgeMath()
    {
        static double X(double t) => t * 100;
        var marks = new[]
        {
            new TimelineMath.MarkHitBox("pt", 1.0, 1.0, 100, 124, true),
            new TimelineMath.MarkHitBox("shortPt", 1.5, 1.5003, 150, 174, true),
            new TimelineMath.MarkHitBox("range", 2.0, 4.0, 200, 230, false),
            new TimelineMath.MarkHitBox("narrow", 5.0, 5.08, 500, 524, false),
        };
        Check(TimelineMath.HitMarkEdge(marks, 118, true, false, X) == ("pt", 0), "point flag hits body");
        Check(TimelineMath.HitMarkEdge(marks, 150, true, false, X) == ("shortPt", 0), "0.0003s point marker flag start hits body");
        Check(TimelineMath.HitMarkEdge(marks, 152, false, true, X) == ("shortPt", 0), "0.0003s point marker scrolled body hits body");
        Check(TimelineMath.HitMarkEdge(marks, 201, true, false, X) == ("range", -1), "range start edge hits -1");
        Check(TimelineMath.HitMarkEdge(marks, 399, true, false, X) == ("range", 1), "range end edge hits +1");
        Check(TimelineMath.HitMarkEdge(marks, 300, true, false, X) == ("range", 0), "range interior hits body");
        Check(TimelineMath.HitMarkEdge(marks, 509, true, false, X) == ("narrow", 0), "narrow flag covering end edge drags body");
        Check(TimelineMath.HitMarkEdge(marks, 102, false, true, X) == ("pt", 0), "scrolled body hits point mark");
        Check(TimelineMath.HitMarkEdge(marks, 300, false, true, X) is null, "scrolled body ignores range body");

        var overlap = new[]
        {
            new TimelineMath.MarkHitBox("back", 2.0, 4.0, 200, 230, false),
            new TimelineMath.MarkHitBox("front", 2.0, 4.0, 200, 230, false),
        };
        Check(TimelineMath.HitMarkEdge(overlap, 399, true, false, X) == ("front", 1), "selected mark last in draw order wins");

        Check(TimelineMath.ComputeMarkDrag(2, 4, 0, 0.5, 9.5, 10) == (8, 10), "body move clamps to duration");
        Check(TimelineMath.ComputeMarkDrag(2, 4, 0, 0.5, -3, 10) == (0, 2), "body move clamps to 0");
        Check(TimelineMath.ComputeMarkDrag(2, 4, -1, 0, 5, 10) == (4, 4), "start edge clamps <= origEnd");
        Check(TimelineMath.ComputeMarkDrag(2, 4, 1, 0, 1, 10) == (2, 2), "end edge clamps >= origStart");
        Check(TimelineMath.ComputeMarkDrag(2, 4, 1, 0, 15, 10) == (2, 10), "end edge clamps <= duration");
        Check(TimelineMath.ComputeMarkDrag(2, 4, 1, 0, double.NaN, 10) == (2, 4), "non-finite drag leaves mark intact");
    }

    private static void BeatBars()
    {
        (string Id, int Bars)[] sections = [("intro", 4), ("verse", 16), ("chorus", 8)];
        Check(BeatGrid.SectionStart(sections, "intro") == 0 && BeatGrid.SectionStart(sections, "chorus") == 20 && BeatGrid.SectionStart(sections, "gone") is null, "a section starts after those before it");
        Check(BeatGrid.SectionAt(sections, 0) == ("intro", 0) && BeatGrid.SectionAt(sections, 21) == ("chorus", 1) && BeatGrid.SectionAt(sections, 28) is null && BeatGrid.SectionAt(sections, -1) is null,
            "a song bar is a bar of one section");
        Check(BeatGrid.ClipStep(21, 3, 20, 4) == 19 && BeatGrid.ClipStep(20, 0, 20, 4) == 0, "a clip's steps count from its own bar");
        Check(BeatGrid.ClipStep(19, 15, 20, 4) is null && BeatGrid.ClipStep(24, 0, 20, 4) is null, "outside the clip there is no step");
        Check(BeatGrid.ClipStep(23, 2, 20, 4, 2) == 18 && BeatGrid.ClipStep(23, 2, 20, 4, 0) == 50, "a repeating clip shows its first round");
        Check(BeatGrid.NewClipStart(4, 0) == 4 && BeatGrid.NewClipStart(4, 3) == 4 && BeatGrid.NewClipStart(4, 6) == 8, "a new clip holds the bar it is made in");
    }

    private static void Proposals()
    {
        static JsonObject Json(string text) => JsonNode.Parse(text)!.AsObject();
        JsonObject beat = Json("""
            {"updated":"t1","tempo":92.0,"swing":0.5,"key":{"root":0,"mode":"minor"},"room":0,"tracks":[{"id":"kick","gain_db":0.0}],
             "sections":[{"id":"a","name":"1절","bars":4,"fills":null},{"id":"b","name":"Chorus","bars":8}],"keys":{"sound":"ep"},"bass":{"sound":"808"}}
            """);
        JsonObject fresh = Json("""{"id":"p","label":" ","title":"Faster","base_updated":"t1","changes":{"tempo":104}}""");
        Check(!BeatProposal.IsStale(fresh, beat) && BeatProposal.Title(fresh) == "Faster", "a proposal for the beat as it is");
        Check(BeatProposal.IsStale(Json("""{"base_updated":"t0"}"""), beat) && !BeatProposal.IsStale(Json("{}"), beat), "one made before the last edit is stale; one that does not say is not");
        Check(BeatProposal.Changes(fresh, beat).SequenceEqual([Strings.T("빠르기 %lld→%lld BPM", 92, 104)]) && beat["tempo"]!.ToJsonString() == "92.0", "a patch is told by what it changes, and the beat is left alone");
        JsonObject same = Json("""{"beat":{"tempo":92,"swing":0.50,"key":{"root":0.0,"mode":"minor"},"clips":[],"tracks":[{"id":"kick","gain_db":0}],"sections":[{"id":"a","name":"1절","bars":4.0},{"id":"b","name":"Chorus","bars":8,"fills":[]}],"keys":{"sound":"ep"},"bass":{"sound":"808"}}}""");
        Check(BeatProposal.Changes(same, beat).Count == 0, "4 and 4.0, or an empty list and none, are no change");
        JsonObject next = Json("""
            {"beat":{"tempo":92,"swing":0.6,"key":{"root":3,"mode":"major"},"tracks":[{"id":"kick","gain_db":-3}],"clips":[{"id":"c"}],
             "sections":[{"id":"b","name":"Chorus","bars":4},{"id":"n","name":"New","bars":8}],"keys":{"sound":"ep"},"bass":{"sound":"808"}}}
            """);
        Check(BeatProposal.Changes(next, beat).SequenceEqual([Strings.T("키 %@→%@", "Cm", "E♭"), Strings.T("구간 추가: %@", "New"), Strings.T("구간 삭제: %@", Strings.T("1절")),
            Strings.T("구간 바뀜: %@", "Chorus"), Strings.T("연주 스타일 바뀜"), Strings.T("MIDI 클립 바뀜"), Strings.T("믹서 설정 바뀜")]), "every kind of change is told");
        Check(BeatProposal.Changes(Json("""{"changes":{"sections":[{"id":"b","name":"Chorus","bars":8},{"id":"a","name":"1절","bars":4}]}}"""), beat).SequenceEqual([Strings.T("구간 순서 바뀜")]), "a new order of the same sections");
        Check(BeatProposal.Changes(Json("{}"), beat).Count == 0, "a proposal with nothing in it");
        Check(BeatProposal.NoteName(10, false) == "B♭" && BeatProposal.NoteName(9, true) == "A" && BeatProposal.NoteName(6, true) == "F♯", "a key's note is written as the key writes it");
    }

    private static async Task Dialogs()
    {
        var queue = new DialogQueue();
        int open = 0, most = 0;
        async Task<int> Show(int answer)
        {
            most = Math.Max(most, ++open);
            await Task.Delay(5);
            open--;
            return answer;
        }
        Task<int>[] all = [.. Enumerable.Range(1, 4).Select(n => queue.RunAsync(() => Show(n)))];
        Check(queue.Busy, "a dialog is open or waiting");
        Check((await Task.WhenAll(all)).SequenceEqual([1, 2, 3, 4]) && most == 1, "dialogs come one after another, each with its own answer");
        bool thrown = false;
        try { await queue.RunAsync<int>(() => throw new InvalidOperationException("no root")); }
        catch (InvalidOperationException) { thrown = true; }
        Check(thrown && !queue.Busy, "a failure reaches the one who asked");
        Check(await queue.RunAsync(() => Show(7), () => false) == 0 && await queue.RunAsync(() => Show(8)) == 8, "one no longer wanted is not shown, and the next still is");
    }

    // The states are the core's (retake_tests.rs: a_recording_that_is_over_as_it_starts_leaves_the_next_one_free).
    private static async Task RetakeStarts()
    {
        const string Lost = "input samples were lost";
        static JsonObject State(bool recording, string? error = null, bool limit = false, int takes = 1) => new()
        {
            ["recording"] = recording, ["capture_error"] = error, ["capture_limit_reached"] = limit,
            ["takes"] = new JsonArray([.. Enumerable.Range(1, takes).Select(n => new JsonObject { ["id"] = $"t{n}" })]),
        };
        Check(!RetakeState.NeedsImmediateStop(State(true)) && !RetakeState.NeedsImmediateStop(State(true, Lost, limit: true))
            && !RetakeState.NeedsImmediateStop(State(false)) && !RetakeState.NeedsImmediateStop([]), "a recording under way, or none, needs no stop");
        Check(RetakeState.NeedsImmediateStop(State(false, Lost)) && RetakeState.NeedsImmediateStop(State(false, limit: true)), "one that failed or came to its limit does");

        // The dialog as far as this goes: what it shows, what it says is wrong, and a core that holds the device until it is stopped.
        bool held = false;
        int stops = 0;
        var shown = new List<JsonObject>();
        var errors = new List<string>();
        async Task Record(JsonObject started, Func<JsonObject> stopped)
        {
            (stops, shown, errors) = (0, [], []);
            try
            {
                await RetakeState.RecordAsync(
                    async () =>
                    {
                        await Task.Yield();
                        if (held) throw new CoreException("invalid_argument", "already recording");
                        held = true;
                        return started;
                    },
                    shown.Add,
                    async () =>
                    {
                        await Task.Yield();
                        stops++;
                        held = false;
                        shown.Add(stopped());
                    });
            }
            catch (CoreException e) { errors.Add(e.Message); }
        }
        static int Takes(JsonObject state) => state["takes"]!.AsArray().Count;

        await Record(State(false, Lost, takes: 2), () => throw new CoreException("invalid_audio", Lost));
        Check(stops == 1 && errors.SequenceEqual([Lost]) && !held, "a recording that failed as it started is stopped once, and its error said once");
        Check(shown.Count == 1 && Takes(shown[0]) == 2, "the takes there were stay");
        await Record(State(true, takes: 2), () => throw new InvalidOperationException());
        Check(stops == 0 && errors.Count == 0 && held && shown.Count == 1 && shown[0]["recording"]!.GetValue<bool>(), "the next one starts right away, and is left to go on");
        held = false;
        await Record(State(false, limit: true, takes: 2), () => State(false, limit: true, takes: 3));
        Check(stops == 1 && errors.Count == 0 && !held && shown.Count == 2 && Takes(shown[1]) == 3, "one that came to its limit is stopped, and kept");
        held = true;
        await Record(State(true), () => throw new InvalidOperationException());
        Check(stops == 0 && shown.Count == 0 && errors.SequenceEqual(["already recording"]), "a start that is refused stops nothing");
    }

    private static void EngineStdoutTests()
    {
        Check(EngineStdout.LastInt("""{"lines":3,"source":"srt"}""", "lines") == 3, "clean JSON int");
        Check(EngineStdout.LastInt("uv warning line\n  {\"lines\":7,\"source\":\"lrc\"}  \r\n{\"log\":\"ignore\"}\n", "lines") == 7, "leading warning, whitespace, trailing unrelated JSON");
        Check(EngineStdout.LastInt("not json\n{\"lines\":\"oops\"}\n", "lines") is null, "wrong type returns null");
        Check(EngineStdout.LastString("warn\n{\"folder\":\"/tmp/song\"}\n", "folder") == "/tmp/song", "warning before folder JSON");
        Check(EngineStdout.LastString("{\"broken\n", "folder") is null, "invalid JSON returns null");
        var conflict = new CoreException("io", @"C:\Music\Conflict\marks.json: marks.json conflict");
        var writeFail = new CoreException("io", @"C:\Music\Conflict\marks.json: marks.json write failed");
        Check(conflict.IsUnsavedMarks && conflict.IsMarksConflict, "marks conflict detected");
        Check(writeFail.IsUnsavedMarks && !writeFail.IsMarksConflict, "plain write fail with Conflict in path is not conflict");
    }
}
