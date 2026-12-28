import AVFoundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

@MainActor
final class ModelStateTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() async throws {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
    }

    private func makeProject(_ name: String) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("ss-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: d.appendingPathComponent("audio.wav"), settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        b.frameLength = 48000
        try f.write(from: b)
        f.close()
        let meta = #"{"schema_version":1,"title":"\#(name)","slug":"\#(name)","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":1.0}"#
        try meta.write(to: d.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        try #"{"schema_version":1,"marks":[]}"#.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        return d
    }

    private func marks(_ d: URL) throws -> [Mark] {
        try JSONDecoder().decode(MarksFile.self, from: Data(contentsOf: d.appendingPathComponent("marks.json"))).marks
    }

    /// Fixed versions copied from the project's audio: (id, old project-wide key or nil, mark id or nil), with a
    /// stored fix number for the ids in `numbers` (the others are numbered per marker by the backfill rule).
    private func writeCandidates(_ d: URL, _ items: [(id: String, slot: Int?, mark: String?)], numbers: [String: Int] = [:]) throws {
        let dir = d.appendingPathComponent("candidates")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var rows: [String] = []
        for it in items {
            let file = dir.appendingPathComponent("\(it.id).wav")
            if !FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: file)
            }
            let slot = it.slot.map(String.init) ?? "null"
            let mark = it.mark.map { "\"\($0)\"" } ?? "null"
            let number = numbers[it.id].map { #","number":\#($0)"# } ?? ""
            rows.append(#"{"id":"\#(it.id)","slot":\#(slot)\#(number),"label":"\#(it.id)","file":"candidates/\#(it.id).wav","mark_id":\#(mark),"created":"2026-11-16T10:00:00.000+09:00"}"#)
        }
        try #"{"schema_version":1,"candidates":[\#(rows.joined(separator: ","))]}"#
            .write(to: d.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
    }

    private func wait(_ timeout: Double = 3, until done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testDropLoadsEveryProviderBeforeAttachingStemsAndMIDI() throws {
        let dir = try makeProject("drop-mixed")
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine")
        let app = AppModel(engineDirectory: engine)
        app.open(dir)
        defer { app.closeProject() }
        let stem = dir.appendingPathComponent("Title - Drums.wav")
        try FileManager.default.copyItem(at: dir.appendingPathComponent("audio.wav"), to: stem)
        let midi = dir.appendingPathComponent("keyboard.midi")
        try Data([77, 84, 104, 100, 0, 0, 0, 6, 0, 0, 0, 1, 1, 224, 77, 84, 114, 107, 0, 0, 0, 13,
                  0, 0x90, 64, 100, 0x83, 0x60, 0x80, 64, 0, 0, 0xff, 0x2f, 0]).write(to: midi)
        let providers = [midi, stem].map { NSItemProvider(item: $0 as NSURL, typeIdentifier: "public.file-url") }
        XCTAssertTrue(app.resolveDrop(providers))
        wait(15) { app.activeError != nil || (app.melody != nil && !app.isImportingOrCreating) }
        XCTAssertNil(app.activeError, app.activeError?.summary ?? "")
        XCTAssertEqual(app.root, dir)
        XCTAssertEqual(app.stems?.parts.map(\.part), ["drums"])
        XCTAssertEqual(app.melody?.track("keyboard")?.notes.first?.pitch, 64)
    }

    func testMultipleFileDropRoutesByOpenProject() throws {
        let song = try makeProject("drop-song")
        let beat = try makeProject("drop-beat")
        try #"{"kind":"beat","title":"Beat"}"#.write(to: beat.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        let folder = song.appendingPathComponent("MIDI")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let midi = [folder.appendingPathComponent("vocals.mid"), folder.appendingPathComponent("keys.MIDI")]
        let stems = [song.appendingPathComponent("Title - Drums.wav"), song.appendingPathComponent("Title_Vocals.wav")]
        let model = AppModel()
        defer { model.closeProject() }
        XCTAssertEqual(model.dropAction(for: stems + midi), .bundle)
        XCTAssertEqual(model.dropAction(for: midi), .bundle)
        XCTAssertEqual(model.dropAction(for: [song]), .openProject)
        model.open(song)
        XCTAssertEqual(model.dropAction(for: midi), .songMIDI)
        XCTAssertEqual(model.dropAction(for: stems), .attach)
        XCTAssertEqual(model.dropAction(for: midi + stems), .attach)
        XCTAssertEqual(model.dropAction(for: [song.appendingPathComponent("stems.zip")]), .attach)
        let archive = song.appendingPathComponent("project.aftertake")
        XCTAssertEqual(model.dropAction(for: [archive]), .bundle)
        for ext in ["lrc", "srt", "txt", "md", "json"] {
            let lyr = song.appendingPathComponent("lyrics.\(ext)")
            XCTAssertEqual(model.dropAction(for: [lyr]), .songLyrics, ext)
        }
        model.open(beat)
        model.beat?.player.headless = true
        XCTAssertEqual(model.dropAction(for: [archive]), .bundle)
        XCTAssertEqual(model.dropAction(for: midi), .beatMIDI)
        XCTAssertEqual(model.dropAction(for: [folder]), .beatMIDI)
        XCTAssertEqual(model.dropAction(for: [midi[1]]), .beatMIDI)
        model.closeProject()
        XCTAssertEqual(model.dropAction(for: [archive]), .bundle)
        for ext in ["lrc", "srt", "txt", "md", "json"] {
            let lyr = song.appendingPathComponent("lyrics.\(ext)")
            XCTAssertEqual(model.dropAction(for: [lyr]), .unsupported, ext)
        }
        XCTAssertEqual(model.dropAction(for: [song.appendingPathComponent("song.wav"), song.appendingPathComponent("lyrics.json")]), .bundle)
    }

    func testFlushForExportKeepsSessionOpenAndParsesArchiveDuplicateURL() throws {
        let song = try makeProject("export-session-open")
        let model = AppModel()
        model.open(song)
        defer { model.closeProject() }
        XCTAssertTrue(model.flush(closingSession: false))
        let sessData = try Data(contentsOf: song.appendingPathComponent("session.json"))
        let sess = try JSONSerialization.jsonObject(with: sessData) as? [String: Any]
        XCTAssertEqual(sess?["open"] as? Bool, true)

        let msg = "✗ 이미 있는 프로젝트예요: /tmp/demo-song (새 이름으로 가져오려면 --slug를 지정하세요. 기존 프로젝트를 통째로 교체하려면 import-project --replace-existing을 쓰세요; 기존 마커·수정본·녹음이 모두 덮어써져요)"
        XCTAssertEqual(AppModel.extractDuplicateProjectURL(from: msg)?.path, "/tmp/demo-song")
        let enMsg = "✗ The project already exists: /tmp/en-song (use --slug to import under a new name; use import-project --replace-existing to replace)"
        XCTAssertEqual(AppModel.extractDuplicateProjectURL(from: enMsg)?.path, "/tmp/en-song")

        // Corrupt marks.json on disk while clean in memory must fail export flush and mark unreadable.
        try "{broken".write(to: song.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        XCTAssertFalse(model.flush(closingSession: false))
        XCTAssertTrue(model.marksUnreadable)
    }

    func testGoingToAFixedVersionTurnsSoloAndMuteOff() throws {
        let d = try makeProject("solofix")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/vocals.wav"))
        try #"{"schema_version":1,"parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"mag_r":0.8,"gain":1.0,"take":1}],"leftover_db":-30}"#
            .write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        try writeMarks(d, [("m1", 0.2, 0.4, "open", nil)])
        try writeCandidates(d, [("fix1", 1, "m1")])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")                   // its fixes take the number keys
        // the original too (slot 0): the mute below goes to it, and its WAV can come in after the fix (it did on the
        // macos-15 runner, run 51215408467: the fix stayed on)
        wait { [0, 1].allSatisfy { model.loadedSlots.contains($0) } }
        XCTAssertTrue(model.loadedSlots.isSuperset(of: [0, 1]))
        model.toggleSolo("vocals")
        model.setActive(1)                       // under a solo only stems play: a fixed version means hearing all
        XCTAssertEqual(model.activeSlot, 1)
        XCTAssertTrue(model.soloStems.isEmpty && model.mutedStems.isEmpty)
        XCTAssertEqual(model.status, "수정본을 들으려고 솔로·뮤트를 풀었어요")
        model.toggleMute("vocals")               // and a solo or mute while a fix plays goes to the original
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.mutedStems, ["vocals"])
        model.setActive(0)                       // the original keeps them
        XCTAssertEqual(model.mutedStems, ["vocals"])
    }

    func testPuttingFixesAwayFoldsThemAndRemembersIt() throws {
        let d = try makeProject("shelf")
        try #"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.4,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]}"#
            .write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        try writeCandidates(d, [("a", 1, "m1"), ("b", 2, "m1"), ("loose", 3, nil)])
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.state(of: model.marks[0]), .fixes(2))
        let a = try XCTUnwrap(model.candidates.first { $0.id == "a" })
        let b = try XCTUnwrap(model.candidates.first { $0.id == "b" })
        model.archive([a])
        XCTAssertEqual(model.shownCandidates(for: "m1").map(\.id), ["b"])
        XCTAssertEqual(model.archivedCandidates(for: "m1").map(\.id), ["a"])
        XCTAssertEqual(model.state(of: model.marks[0]), .fixes(1))
        model.choose(b, for: "m1")
        model.archive([b])                       // the chosen one stays in the list
        XCTAssertEqual(model.shownCandidates(for: "m1").map(\.id), ["b"])
        let settings = try JSONDecoder().decode(AppSettingsFile.self, from: Data(contentsOf: d.appendingPathComponent("app.json")))
        XCTAssertEqual(settings.archived_candidates ?? [], ["a"])     // the engine reads this to hand keys on
        let again = AppModel()
        again.open(d)
        XCTAssertEqual(again.archivedCandidates(for: "m1").map(\.id), ["a"])
        again.unarchive([a])
        XCTAssertTrue(again.archivedCandidates(for: "m1").isEmpty)
        let cleared = try JSONDecoder().decode(AppSettingsFile.self, from: Data(contentsOf: d.appendingPathComponent("app.json")))
        XCTAssertNil(cleared.archived_candidates)
    }

    func testTheFinishedSongPlaysInItsOwnSlotAndKnowsWhenItIsOutOfDate() throws {
        let d = try makeProject("master")
        try writeCandidates(d, [("fix1", 1, "m1")])
        let now = "2026-11-16T10:00:00.000+09:00"
        try #"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.4,"kind":"noise","note":"","amount":"normal","keep":[],"status":"resolved","chosen_candidate_id":"fix1","created":"\#(now)","updated":"\#(now)"}]}"#
            .write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-ab12.wav"))
        // as the engine writes it
        try #"{"schema_version":1,"created":"\#(now)","file":"master-ab12.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[{"mark_id":"m1","candidate_id":"fix1","file":"candidates/fix1.wav"}],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"fixes":[],"members":["fix1"],"changed":[[0.2,0.4]],"checks":null,"song_pass":{"filters":[],"delay_samples":0},"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":-20.0,"tp":-6.0},"gain_db":5.0,"after":{"i":-15.0,"tp":-1.0},"stopped_by_peak":true},"warnings":[{"key":"overlap","marks":[1,2],"at":[0.2,0.3]}]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")                   // its fix takes number key 1
        wait { [0, 1, Player.masterSlot].allSatisfy { model.loadedSlots.contains($0) } }
        XCTAssertNotNil(model.master)
        XCTAssertFalse(model.masterOutOfDate)
        XCTAssertEqual(model.changedRanges(slot: Player.masterSlot), [[0.2, 0.4]])
        model.listenMaster()
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        XCTAssertEqual(model.activeLabel, "완성본")
        XCTAssertEqual(model.fixedLabel, "완성본")
        model.toggleRemoved()                    // a level change makes the difference the whole song
        XCTAssertFalse(model.hearingRemoved)
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, 0)
        model.toggleAB()                         // ` goes back to the 완성본, the last one heard
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        model.setActive(1)
        XCTAssertEqual(model.activeSlot, 1)
        model.setMaster { $0.soften = true }     // a setting changed: out of date, and saved for the engine
        XCTAssertTrue(model.masterOutOfDate)
        let settings = try JSONDecoder().decode(AppSettingsFile.self, from: Data(contentsOf: d.appendingPathComponent("app.json")))
        XCTAssertEqual(settings.master?.soften, true)
        XCTAssertEqual(settings.master?.loudness, true)
        model.setMaster { $0.soften = false }
        XCTAssertFalse(model.masterOutOfDate)
        model.reopen("m1")                       // the choice went: out of date again
        XCTAssertTrue(model.masterOutOfDate)
        try FileManager.default.removeItem(at: d.appendingPathComponent("master.json"))
        model.open(d)
        model.selectMark("m1")
        wait { model.loadedSlots.contains(1) }
        XCTAssertNil(model.master)
        XCTAssertFalse(model.loadedSlots.contains(Player.masterSlot))
    }

    func testWithoutFixesTheTopSwitchGoesToTheFinishedSong() throws {
        let d = try makeProject("masteronly")
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-cd34.wav"))
        try #"{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"master-cd34.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":true,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":null,"tp":null},"gain_db":0.0,"after":{"i":null,"tp":null},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(Player.masterSlot) }
        XCTAssertTrue(model.masterOutOfDate, "the settings say no song pass, the 완성본 had one")
        XCTAssertEqual(model.fixedLabel, "완성본")
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
    }

    /// One second of a constant level, as a WAV.
    private func writeLevel(_ url: URL, _ v: Float) throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        b.frameLength = 48000
        for c in 0..<2 { for i in 0..<48000 { b.floatChannelData![c][i] = v } }
        try f.write(from: b)
        f.close()
    }

    func testCodecVersionsPairWithTheFinishedSong() throws {
        let d = try makeProject("codec")
        try writeLevel(d.appendingPathComponent("audio.wav"), 0.5)          // the original, louder
        try writeLevel(d.appendingPathComponent("master-cd34.wav"), 0.1)
        try #"{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"master-cd34.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[[0.2,0.4]],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":-20.0,"tp":-6.0},"gain_db":5.0,"after":{"i":-15.0,"tp":-1.0},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        // as the engine writes them: raw interleaved float, a level of its own per version (and one over in AAC)
        func raw(_ v: Float, over: Bool = false) -> Data {
            var samples = [Float](repeating: v, count: 48000 * 2)
            if over { samples[10] = 1.5 }
            return samples.withUnsafeBufferPointer { Data(buffer: $0) }
        }
        let presets = [("apple", "Apple Music", "AAC", 256, Float(0.25)), ("youtube", "YouTube", "Opus", 128, 0.35),
                       ("spotify", "Spotify", "Vorbis", 96, 0.45)]
        func row(_ p: String, _ service: String, _ codec: String, _ kbps: Int, _ file: String) -> String {
            #"{"preset":"\#(p)","service":"\#(service)","codec":"\#(codec)","kbps":\#(kbps),"encoder":"afconvert","rate":48000,"file":"\#(file)","delay_measured":0,"delay_applied":0,"tail_trimmed":0,"peak_db":3.5,"tp":3.6,"i":-15.0,"overs":{"samples":1,"count":1,"places":[[0.0,0.001]]},"size_bytes":10}"#
        }
        for (p, _, _, _, level) in presets {
            try raw(level, over: p == "apple").write(to: d.appendingPathComponent("codec-\(p)-x1.f32"))
        }
        func writeCodec(_ rows: [String], master: String = "master-cd34.wav") throws {
            try #"{"schema_version":1,"recipe":\#(CodecFile.currentRecipe),"created":"2026-11-22T10:00:00.000+09:00","master_file":"\#(master)","master_tp":-1.0,"sample_rate":48000,"channels":2,"frames":48000,"format":"f32le","versions":[\#(rows.joined(separator: ","))],"skipped":[]}"#
                .write(to: d.appendingPathComponent("codec.json"), atomically: true, encoding: .utf8)
        }
        let allRows = presets.map { row($0.0, $0.1, $0.2, $0.3, "codec-\($0.0)-x1.f32") }
        try writeCodec(allRows)
        let model = AppModel()
        model.open(d)
        // the original too (slot 0): the loudness match, ` and 0 below need it, and its WAV decode can come in after
        // the mapped codec versions (it did on the macos-15 runner: gains all 1, ` stayed on the 완성본)
        wait { [0, 11, 12, 13, 14].allSatisfy { model.loadedSlots.contains($0) } }
        XCTAssertEqual(model.codec?.versions.map(\.preset), ["apple", "youtube", "spotify"])
        // each name on its own audio
        for (slot, (p, _, _, _, level)) in zip(12...14, presets) {
            XCTAssertEqual(model.codecVersion(slot: slot)?.preset, p)
            XCTAssertEqual(model.player?.source(slot)?.sample(100, 0), level)
        }
        XCTAssertEqual(model.player?.source(12)?.sample(5, 0), 1.5, "mapped as written: the over is kept")
        XCTAssertEqual(model.changedRanges(slot: 13), [[0.2, 0.4]], "the timeline keeps the 완성본's places, not the whole song")
        let yt = try XCTUnwrap(model.codec?.versions[1])
        model.listenCodec(yt)
        XCTAssertEqual(model.activeSlot, 13)
        XCTAssertEqual(model.activeLabel, "YouTube · Opus 128")
        XCTAssertEqual(model.codecPair, 13)
        model.toggleAB()                                   // ` : the 완성본, still paired with the codec version
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        XCTAssertEqual(model.codecPair, 13)
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, 13)
        model.toggleRemoved()                              // R: what the codec changed in the 완성본
        XCTAssertTrue(model.hearingRemoved)
        XCTAssertEqual(model.player?.active, Player.removed(13))
        XCTAssertEqual(model.activeLabel, "차이: YouTube · Opus 128")
        model.listenCodec(yt)                              // its row (or a place) is the version itself
        XCTAssertFalse(model.hearingRemoved)
        XCTAssertEqual(model.player?.active, 13)
        model.toggleRemoved()
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        XCTAssertFalse(model.hearingRemoved)
        model.toggleRemoved()                              // from the paired 완성본, R opens that codec's difference
        XCTAssertEqual(model.activeSlot, 13)
        XCTAssertTrue(model.hearingRemoved)
        model.loudnessMatch = true                         // the pair shares the 완성본's gain (not matched alone: 2)
        XCTAssertEqual(model.appliedGains[Player.masterSlot], 4, accuracy: 1e-3)
        XCTAssertEqual(model.appliedGains[13], model.appliedGains[Player.masterSlot])
        XCTAssertEqual(model.appliedGains[12], model.appliedGains[Player.masterSlot])
        model.flush()
        let session = try JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: d.appendingPathComponent("session.json")))
        XCTAssertEqual(session.active_source, "codec:youtube")
        XCTAssertEqual(session.residual, true, "hearing the 완성본 − codec difference")
        model.listenMaster()                               // the 완성본's own row: ` goes to the original again
        XCTAssertNil(model.codecPair)
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, 0)
        model.listenCodec(yt)
        model.toggleAB()                                   // on the paired 완성본, its row (pause/play) leaves the pair
        model.masterRowTapped()
        XCTAssertNil(model.codecPair)
        model.listenCodec(yt)
        model.setActive(0)                                 // 0 leaves the pair
        XCTAssertNil(model.codecPartner)
        // made again without AAC: YouTube keeps its slot and its name stays on its own audio
        model.listenCodec(yt)
        try writeCodec(Array(allRows.dropFirst()))
        wait { !model.loadedSlots.contains(12) }
        XCTAssertNil(model.codecVersion(slot: 12))
        XCTAssertEqual(model.activeSlot, 13)
        XCTAssertEqual(model.activeLabel, "YouTube · Opus 128")
        XCTAssertEqual(model.player?.source(13)?.sample(100, 0), 0.35)
        // new audio for the version playing: off it to the 완성본 at once, back on it once it is in
        try raw(0.55).write(to: d.appendingPathComponent("codec-youtube-x2.f32"))
        try writeCodec([row("youtube", "YouTube", "Opus", 128, "codec-youtube-x2.f32"), allRows[2]])
        wait { model.player?.source(13)?.sample(100, 0) == 0.55 }
        XCTAssertEqual(model.activeSlot, Player.masterSlot, "never the new name on the old sound")
        XCTAssertNil(model.codecPair)
        model.listenCodec(try XCTUnwrap(model.codec?.versions.first))
        XCTAssertEqual(model.activeSlot, 13)
        // a preview of another 완성본 file is not this one's sound: gone from the player
        try writeCodec(Array(allRows.dropFirst()), master: "master-old.wav")
        wait { model.codec == nil && !model.loadedSlots.contains(13) }
        XCTAssertNil(model.codec)
        XCTAssertFalse(model.loadedSlots.contains(14))
        XCTAssertEqual(model.activeSlot, Player.masterSlot, "its 완성본 keeps playing")
    }

    func testACodecVersionWaitsForItsOwnFinishedSong() throws {
        let d = try makeProject("codecwait")
        try writeLevel(d.appendingPathComponent("master-aa.wav"), 0.1)
        func master(_ file: String) -> String {
            #"{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"\#(file)","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":-20.0,"tp":-6.0},"gain_db":5.0,"after":{"i":-15.0,"tp":-1.0},"stopped_by_peak":false},"warnings":[]}"#
        }
        try master("master-aa.wav").write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(Player.masterSlot) }
        // a new 완성본 whose audio never comes in (unreadable here), with a preview made from it
        try Data("not audio".utf8).write(to: d.appendingPathComponent("master-bb.wav"))
        try master("master-bb.wav").write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        try [Float](repeating: 0.2, count: 96000).withUnsafeBufferPointer { Data(buffer: $0) }
            .write(to: d.appendingPathComponent("codec-apple-x1.f32"))
        try #"{"schema_version":1,"recipe":\#(CodecFile.currentRecipe),"created":"2026-11-22T10:00:00.000+09:00","master_file":"master-bb.wav","master_tp":-1.0,"sample_rate":48000,"channels":2,"frames":48000,"format":"f32le","versions":[{"preset":"apple","service":"Apple Music","codec":"AAC","kbps":256,"encoder":"afconvert","rate":48000,"file":"codec-apple-x1.f32","peak_db":-1.0,"tp":-1.0,"i":-15.0,"overs":{"samples":0,"count":0,"places":[]}}],"skipped":[]}"#
            .write(to: d.appendingPathComponent("codec.json"), atomically: true, encoding: .utf8)
        wait { model.loadedSlots.contains(12) }
        XCTAssertEqual(model.codec?.master_file, "master-bb.wav")
        XCTAssertFalse(model.codecReady(12), "the 완성본 slot still holds the old file")
        model.listenCodec(try XCTUnwrap(model.codec?.versions.first))
        XCTAssertNotEqual(model.activeSlot, 12, "not paired with another 완성본's sound")
        XCTAssertEqual(model.status, "완성본을 읽는 중이에요")
        model.setActive(12)                                  // nor by going to its slot directly
        XCTAssertNotEqual(model.activeSlot, 12)
    }

    func testAPreviewByAnOlderRecipeIsNotPlayed() throws {
        let d = try makeProject("coderecipe")
        try writeLevel(d.appendingPathComponent("master-aa.wav"), 0.1)
        try #"{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"master-aa.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":-20.0,"tp":-6.0},"gain_db":5.0,"after":{"i":-15.0,"tp":-1.0},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        try [Float](repeating: 0.2, count: 96000).withUnsafeBufferPointer { Data(buffer: $0) }
            .write(to: d.appendingPathComponent("codec-apple-x1.f32"))
        func codec(_ recipe: Int) throws {
            try #"{"schema_version":1,"recipe":\#(recipe),"created":"2026-11-22T10:00:00.000+09:00","master_file":"master-aa.wav","master_tp":-1.0,"sample_rate":48000,"channels":2,"frames":48000,"format":"f32le","versions":[{"preset":"apple","service":"Apple Music","codec":"AAC","kbps":256,"encoder":"afconvert","rate":48000,"file":"codec-apple-x1.f32","peak_db":-1.0,"tp":-1.0,"i":-15.0,"overs":{"samples":0,"count":0,"places":[]}}],"skipped":[{"preset":"youtube","why":"short"},{"preset":"spotify","why":"misaligned"}]}"#
                .write(to: d.appendingPathComponent("codec.json"), atomically: true, encoding: .utf8)
        }
        try codec(CodecFile.currentRecipe - 1)
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(Player.masterSlot) }
        XCTAssertNil(model.codec, "an older recipe is made again, not played")
        XCTAssertFalse(model.loadedSlots.contains(12))
        try codec(CodecFile.currentRecipe)
        wait { model.loadedSlots.contains(12) }
        XCTAssertEqual(model.codec?.skippedLines, ["소리가 짧게 돌아와 뺀 것: YouTube", "시간을 맞출 수 없어 뺀 것: Spotify"])
    }

    func testSeekingStaysWithinWhatIsHeard() throws {
        let d = try makeProject("seekend")                       // a one-second original
        let dir = d.appendingPathComponent("candidates")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: dir.appendingPathComponent("long.wav"), settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 3 * 48000)!
        b.frameLength = 3 * 48000                                 // an ending fix three seconds long
        try f.write(from: b)
        f.close()
        try #"{"schema_version":1,"candidates":[{"id":"long","slot":1,"label":"long","file":"candidates/long.wav","mark_id":"m1","created":"2026-11-16T10:00:00.000+09:00"}]}"#
            .write(to: d.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
        try writeMarks(d, [("m1", 0.8, 0.9, "open", nil)])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")                                    // its fix takes number key 1
        wait { model.loadedSlots.contains(0) && model.loadedSlots.contains(1) }
        model.seek(1.9)
        XCTAssertEqual(model.cursor, 1.0, accuracy: 1e-6, "hearing the original: not past its end")
        model.setActive(1)
        model.seek(1.9)
        XCTAssertEqual(model.cursor, 1.9, accuracy: 1e-6, "hearing the longer fix: its own end")
    }

    func testPartialMasterSettingsKeepTheirDefaults() throws {
        let s = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"soften":true}"#.utf8))
        XCTAssertEqual(s.soften, true); XCTAssertEqual(s.loudness, true); XCTAssertEqual(s.target, -14)
    }

    func testAFixWithoutANumberKeyPlaysFromItsRow() throws {
        let d = try makeProject("spare")
        // "tenth" was made for an AI mark the app has not taken yet: a fix without a marker for now
        try writeCandidates(d, [("keyed", 1, nil), ("tenth", nil, "m1a2b3c4d")])
        let model = AppModel()
        model.open(d)
        let tenth = try XCTUnwrap(model.candidates.first { $0.id == "tenth" })
        XCTAssertNil(model.playSlot(of: tenth))
        XCTAssertNil(model.rowKey(tenth, at: nil))                   // fixes without a marker have no number key
        model.listen(to: tenth, at: nil)
        wait { model.activeSlot == Player.spareSlot }
        model.stop()
        XCTAssertEqual(model.activeSlot, Player.spareSlot)
        XCTAssertEqual(model.playSlot(of: tenth), Player.spareSlot)
        XCTAssertEqual(model.candidate(slot: Player.spareSlot)?.id, "tenth")
        XCTAssertEqual(model.activeLabel, "tenth")                   // no number to show
        XCTAssertNil(model.spareLoadingID)
        // its marker arrives and opens: the fix is that marker's 1 now, and its audio moves from the spare slot to
        // key 1, which goes on playing it (not the original until key 1 had read the file again)
        try #"{"schema_version":1,"marks":[{"id":"m1a2b3c4d","start":0.2,"end":0.4,"kind":"noise","note":"칙","amount":"normal","keep":["melody","timing"],"created":"2026-11-23T10:00:00.000+09:00"}]}"#
            .write(to: d.appendingPathComponent("ai_marks.json"), atomically: true, encoding: .utf8)
        wait { model.marks.contains { $0.id == "m1a2b3c4d" } }
        var seen: [Int] = []
        let sub = model.$activeSlot.dropFirst().sink { seen.append($0) }
        defer { sub.cancel() }
        model.selectMark("m1a2b3c4d")
        XCTAssertEqual(model.key(of: tenth), 1)
        XCTAssertEqual(model.activeSlot, 1)
        XCTAssertEqual(seen, [1])
        XCTAssertEqual(model.candidate(slot: 1)?.id, "tenth")
        XCTAssertNil(model.candidate(slot: Player.spareSlot))
    }

    func testLineSpansFollowWordsAndAnchorsFollowTiming() throws {
        let d = try makeProject("lyrics")
        let lyrics = #"{"source":"suno","lines":[{"text":"a b","start":0.0,"end":0.9,"section":"1절","words":[{"w":"a","s":0.2,"e":0.4,"est":false},{"w":"b","s":0.5,"e":0.7,"est":false}]}]}"#
        try lyrics.write(to: d.appendingPathComponent("lyrics.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        let line = try XCTUnwrap(model.lineSpans.first)
        XCTAssertEqual(line.s, 0.2)                 // where it is sung, not the line's own (earlier) start
        XCTAssertEqual(line.e, 0.7)
        XCTAssertEqual(line.section, "1절")
        XCTAssertEqual(model.lineSpan(at: 0.6)?.text, "a b")
        model.cursor = 0.55
        model.addMark()
        XCTAssertEqual(model.marks.first?.anchor?.text, "b")
        XCTAssertEqual(model.marks.first?.anchor?.offset ?? 0, 0.05, accuracy: 1e-9)
        model.nudgeLyrics(0.1)                      // the words move; the mark stays and its description follows
        XCTAssertEqual(model.marks.first?.start, 0.55)
        XCTAssertEqual(model.marks.first?.anchor?.offset ?? 0, -0.05, accuracy: 1e-9)
        model.resetLyricsOffset()
    }

    func testOpeningAnotherProjectWithLyricsDoesNotTakeTheOldMarks() throws {
        let a = try makeProject("la"), b = try makeProject("lb")
        let lyrics = { (w: String) in #"{"lines":[{"text":"\#(w)","start":0.1,"end":0.9,"words":[{"w":"\#(w)","s":0.1,"e":0.9,"est":false}]}]}"# }
        try lyrics("x").write(to: a.appendingPathComponent("lyrics.json"), atomically: true, encoding: .utf8)
        try lyrics("y").write(to: b.appendingPathComponent("lyrics.json"), atomically: true, encoding: .utf8)
        let mark = #"{"schema_version":1,"marks":[{"id":"ma","start":0.5,"end":0.5,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]}"#
        try mark.write(to: a.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(a)                    // the stored mark has no anchor yet: opening fills it in and saves
        model.open(b)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(try marks(b).map(\.id), [])
        XCTAssertEqual(try marks(a).first?.anchor?.text, "x")
    }

    func testCheckupFindingsAreSuggestionsUntilAccepted() throws {
        let d = try makeProject("checkup")
        let json = #"""
        {"schema_version":1,"algorithm":"checkup-v1","at":"","checks":[{"check":"sibilance","name":"ㅅ·ㅈ·ㅊ 소리","found":2,"ran":true}],
         "findings":[
          {"id":"sibilance-0.2","check":"sibilance","scope":"place","start":0.2,"end":0.38,"fmin":5000,"fmax":10000,"score":12,"kind":"noise",
           "title":"'스' 소리가 날카로운 것 같아요","detail":"12dB","chain":[{"kind":"deess","on":true,"amount":0.5}]},
          {"id":"sibilance-0.7","check":"sibilance","scope":"place","start":0.7,"end":0.88,"fmin":5000,"fmax":10000,"score":11,"kind":"noise",
           "title":"'진' 소리","detail":"11dB","chain":[{"kind":"deess","on":true,"amount":0.5}]},
          {"id":"top","check":"top","scope":"song","score":2,"kind":"other","title":"고음이 없어요","detail":"보고만"},
          {"id":"stereo-0.5","check":"stereo","scope":"place","start":0.5,"end":0.6,"fmin":20,"fmax":120,"score":1,"kind":"other",
           "title":"낮은 소리","detail":""}]}
        """#
        try json.write(to: d.appendingPathComponent("checkup.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.shownFindings.map(\.id), ["sibilance-0.2", "sibilance-0.7", "top", "stereo-0.5"])
        XCTAssertTrue(model.marks.isEmpty)                                 // nothing becomes a mark by itself
        let f = try XCTUnwrap(model.shownFindings.first)
        let id = try XCTUnwrap(model.acceptFinding(f))
        let m = try XCTUnwrap(model.marks.first { $0.id == id })
        XCTAssertEqual(m.band, 5000...10000)
        XCTAssertEqual(m.note, f.title)
        XCTAssertEqual(model.cards(for: m).filter(\.on).map(\.kind), ["deess"])
        XCTAssertEqual(model.cards(for: m).map(\.kind), CardKind.allCases.map(\.rawValue))
        XCTAssertEqual(model.shownFindings.map(\.id), ["sibilance-0.7", "top", "stereo-0.5"])   // marked now: off the list
        XCTAssertNil(model.acceptFinding(model.shownFindings[1]))          // a note about the song can't be a mark
        model.dismissFinding(model.shownFindings[0])
        XCTAssertEqual(model.shownFindings.map(\.id), ["top", "stereo-0.5"])
        // no cards proposed: all off, not the usual defaults (which would put EQ on the band)
        let sid = try XCTUnwrap(model.acceptFinding(model.shownFindings[1]))
        let low = try XCTUnwrap(model.marks.first { $0.id == sid })
        XCTAssertTrue(model.cards(for: low).allSatisfy { !$0.on })
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let saved = try JSONDecoder().decode(AppSettingsFile.self, from: Data(contentsOf: d.appendingPathComponent("app.json")))
        XCTAssertEqual(saved.dismissed_findings, ["sibilance-0.7"])
    }

    func testStemsListenAndAMarkCanBeFixedOnOneInstrument() throws {
        let d = try makeProject("stems")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        for part in ["vocals", "instrumental"] {
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/\(part).wav"))
        }
        let json = #"""
        {"schema_version":1,"parts":[
          {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"mag_r":0.74,"gain":1.0,"take":2},
          {"part":"instrumental","name":"반주","file":"stems/instrumental.wav","fix":false,"mag_r":0.5,"gain":1.0,"take":1},
          {"part":"brass","name":"금관","silent":true,"fix":false,"take":1}],"leftover_db":-30}
        """#
        try json.write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.stems?.present.map(\.part), ["vocals", "instrumental"])     // a silent part has no lane
        XCTAssertEqual(model.stemIndex("instrumental"), 1)
        XCTAssertEqual(model.fixableStems.map(\.part), ["vocals"])                      // only parts that line up
        XCTAssertNil(model.stemListening)
        model.toggleSolo("vocals")
        XCTAssertEqual(model.stemListening, "스템 솔로: 보컬")
        model.toggleMute("instrumental")                                                 // solo and mute stay apart, like a DAW
        XCTAssertEqual(model.soloStems, ["vocals"])
        XCTAssertEqual(model.stemListening, "스템 솔로: 보컬 · 스템 뮤트: 반주")
        XCTAssertTrue(model.stemHeard("vocals"))
        XCTAssertFalse(model.stemHeard("instrumental"))
        model.toggleMute("vocals")                                                       // a muted solo is silent
        XCTAssertFalse(model.stemHeard("vocals"))
        model.hearAllStems()
        model.toggleMute("instrumental")
        XCTAssertEqual(model.stemListening, "스템 뮤트: 반주")
        XCTAssertTrue(model.stemHeard("vocals"))                                         // no solo: the rest plays
        model.toggleSolo("vocals"); model.toggleSolo("instrumental")                  // solo adds up, like a DAW
        XCTAssertEqual(model.soloStems, ["vocals", "instrumental"])
        model.toggleSolo("vocals", only: true)                                           // ⌥-click: this one alone
        XCTAssertEqual(model.soloStems, ["vocals"])
        model.toggleSolo("vocals", only: true)                                           // again: off
        XCTAssertEqual(model.soloStems, [])
        model.hearAllStems()
        XCTAssertNil(model.stemListening)
        model.selection = 0.2...0.3
        model.addMark()
        let id = try XCTUnwrap(model.marks.first?.id)
        model.setKind(id, .beat)                     // no cards on: choosing the instrument renders nothing
        model.setMarkStem(id, "vocals")
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(try marks(d).first?.stem, "vocals")
        model.setMarkStem(id, nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertNil(try marks(d).first?.stem)
    }

    func testNotesShowTheVocalFirstAndFollowTheFile() throws {
        let d = try makeProject("notes")
        let json = #"""
        {"schema_version":1,"hop":0.01,"tracks":[
          {"part":"bass","name":"베이스","source":"pitch","notes":[{"s":0.1,"e":0.4,"pitch":40,"cents":-3}]},
          {"part":"vocals","name":"보컬","source":"suno","notes":[{"s":0.1,"e":0.3,"pitch":64,"vel":90},
            {"s":0.3,"e":0.5,"pitch":67,"vel":80}],"contour":[null,64.1,64.0,null]}]}
        """#
        try json.write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.notePart, "vocals")                         // the sung line, even when not first
        XCTAssertEqual(model.noteTrack?.contour?.count, 4)
        XCTAssertEqual(model.noteTrack?.range, 63...76)                  // at least an octave, a row of room
        XCTAssertEqual(MelodyTrack.name(60), "C4")
        model.toggleNotes("bass")
        XCTAssertEqual(model.noteTrack?.name, "베이스")
        model.toggleNotes("bass")                                        // pressing it again hides the lane
        XCTAssertNil(model.noteTrack)
        model.toggleNotes("bass")
        // the engine drops the bass: the lane goes with it
        try #"{"schema_version":1,"hop":0.01,"tracks":[{"part":"vocals","name":"보컬","source":"pitch","notes":[]}]}"#
            .write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(model.notePart, "vocals")                         // the shown part lost its notes
        model.toggleNotes("vocals")                                      // hidden by the user: stays hidden
        try #"{"schema_version":1,"hop":0.01,"tracks":[{"part":"vocals","name":"보컬","source":"suno","notes":[]}]}"#
            .write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertNil(model.notePart)
    }

    func testPickingANoteMarksThatNoteOnItsInstrument() throws {
        let d = try makeProject("picknote")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        for part in ["vocals", "keyboard"] {
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/\(part).wav"))
        }
        try #"""
        {"schema_version":1,"parts":[
          {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"gain":1.0,"take":1},
          {"part":"keyboard","name":"건반","file":"stems/keyboard.wav","fix":false,"gain":1.0,"take":1}]}
        """#.write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        try #"""
        {"schema_version":1,"hop":0.01,"tracks":[
          {"part":"vocals","name":"보컬","source":"suno","notes":[{"s":0.2,"e":0.4,"pitch":63}]},
          {"part":"keyboard","name":"건반","source":"suno","notes":[{"s":0.1,"e":0.6,"pitch":51}]}]}
        """#.write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        let sung = try XCTUnwrap(model.noteTrack?.notes.first)
        model.pickNote(sung, part: "vocals")
        XCTAssertEqual(model.selection, 0.19...0.44)            // a little after: Suno's notes start early
        XCTAssertEqual(model.cursor, 0.19, accuracy: 1e-9)
        XCTAssertNil(model.selectedMarkID)                        // picking only selects
        model.addMark()                                           // M
        var m = try XCTUnwrap(model.marks.first)
        XCTAssertEqual(m.pitch, 63)
        XCTAssertEqual(m.pitch_part, "vocals")
        XCTAssertEqual(m.stem, "vocals")                          // fixed on the voice alone
        XCTAssertTrue(model.describe(m).hasSuffix("D#4"))
        XCTAssertTrue(model.requestText(for: m).contains("음: 보컬의 D#4 한 음"))
        XCTAssertEqual(model.mark(on: sung, part: "vocals")?.id, m.id)         // clicking it again opens this mark
        XCTAssertNil(model.mark(on: sung, part: "keyboard"))
        // a part that does not line up with the song: the note is kept, the fix is on the whole song
        let chord = try XCTUnwrap(model.melody?.track("keyboard")?.notes.first)
        model.pickNote(chord, part: "keyboard", mark: true)       // a double click
        m = try XCTUnwrap(model.marks.first { $0.pitch_part == "keyboard" })
        XCTAssertEqual(m.pitch, 51)
        XCTAssertNil(m.stem)
        XCTAssertNil(model.activePickedNote)
        // a pick no longer counts once the selection moved on
        model.pickNote(sung, part: "vocals")
        model.selection = 1.0...1.5
        model.addMark()
        XCTAssertNil(model.marks.first { $0.start == 1.0 }?.pitch)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(try marks(d).compactMap(\.pitch).sorted(), [51, 63])
        // a note Suno's MIDI runs past the end of the song: a valid span, not a crash
        let past = MelodyTrack.Note(s: model.duration + 0.5, e: model.duration + 0.8, pitch: 60)
        model.pickNote(past, part: "vocals")
        XCTAssertEqual(model.selection?.lowerBound, model.selection?.upperBound)
        // a picked note the new notes no longer have is let go
        model.pickNote(sung, part: "vocals")
        try #"{"schema_version":1,"hop":0.01,"tracks":[{"part":"vocals","name":"보컬","source":"suno","notes":[{"s":0.2,"e":0.4,"pitch":65}]}]}"#
            .write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertNil(model.activePickedNote)
        // 곡 점검 음정: accepting a finding marks its note, on the voice
        try #"""
        {"schema_version":1,"checks":[{"check":"pitch","name":"음정","found":1,"ran":true}],"findings":[
          {"id":"pitch-0.7","check":"pitch","scope":"place","start":0.7,"end":0.9,"score":48,"kind":"melody",
           "pitch":65,"pitch_part":"vocals","title":"음이 조금 낮은 것 같아요","detail":"F4보다 48센트 낮게 머물러요"}]}
        """#.write(to: d.appendingPathComponent("checkup.json"), atomically: true, encoding: .utf8)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        let f = try XCTUnwrap(model.shownFindings.first)
        let fid = try XCTUnwrap(model.acceptFinding(f))
        let fm = try XCTUnwrap(model.marks.first { $0.id == fid })
        XCTAssertEqual(fm.pitch, 65)
        XCTAssertEqual(fm.stem, "vocals")
        XCTAssertEqual(fm.kind, .melody)
    }

    func testTheTopBarSpellsOutTheRangeAndSpeedSteps() throws {
        let d = try makeProject("range")
        let model = AppModel()
        model.open(d)
        XCTAssertNil(model.shownRange)
        model.selection = 0.25...0.75                                                    // while dragging, too
        XCTAssertNil(model.shownRange?.marker)
        XCTAssertEqual(model.shownRange?.range, 0.25...0.75)
        XCTAssertEqual(Fmt.cs(0.25), "0:00.25")
        XCTAssertEqual(Fmt.cs(75.5), "1:15.50")
        model.addMark()                                                                  // the open marker, by its number
        XCTAssertEqual(model.shownRange?.marker, 1)
        XCTAssertEqual(model.shownRange?.range, 0.25...0.75)
        model.selection = 0.1...0.2                                                      // a new selection wins
        XCTAssertNil(model.shownRange?.marker)
        model.selection = nil
        model.updateMark(model.marks[0].id) { $0.end = $0.start }                       // a point marker
        model.looping = true                                                             // shows what repeats: ±0.2 s
        XCTAssertEqual(model.readoutRange?.marker, 1)
        XCTAssertEqual(model.readoutRange?.range.lowerBound ?? 0, 0.05, accuracy: 1e-9)
        XCTAssertEqual(model.readoutRange?.range.upperBound ?? 0, 0.45, accuracy: 1e-9)
        model.looping = false
        XCTAssertEqual(model.speed, 1)
        model.stepSpeed(-1); XCTAssertEqual(model.speed, 0.75)
        model.stepSpeed(-1); model.stepSpeed(-1); model.stepSpeed(-1)
        XCTAssertEqual(model.speed, 0.25)                                                // stops at the slowest
        model.stepSpeed(1); XCTAssertEqual(model.speed, 0.5)
        XCTAssertEqual(Fmt.speed(0.5), "0.5×")
        XCTAssertEqual(Fmt.speed(1), "1×")
    }

    func testSwitchingProjectsKeepsMarksInTheirOwnProject() throws {
        let a = try makeProject("a"), b = try makeProject("b")
        let model = AppModel()
        model.open(a)
        model.cursor = 0.5
        model.addMark()                 // debounced write still pending
        model.open(b)                   // must finish A's write, not move it to B
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(try marks(a).count, 1)
        XCTAssertEqual(try marks(b).count, 0)
    }

    func testAddingAMarkClearsTheSessionSelection() throws {
        let a = try makeProject("c")
        let model = AppModel()
        model.open(a)
        model.selection = 0.2...0.4
        model.selectionChanged()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        model.addMark()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let s = try JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: a.appendingPathComponent("session.json")))
        XCTAssertNil(s.selection)
        XCTAssertEqual(try marks(a).first?.start ?? -1, 0.2, accuracy: 1e-6)
    }

    func testAskingChoosingAndUndoing() throws {
        let a = try makeProject("d")
        let model = AppModel()
        model.open(a)
        model.cursor = 0.5
        model.addMark()
        let id = try XCTUnwrap(model.selectedMarkID)
        XCTAssertEqual(model.state(of: model.marks[0]), .fresh)

        model.request(id)
        XCTAssertEqual(model.state(of: model.marks[0]), .requested)
        XCTAssertTrue(model.requestText(for: model.marks[0]).contains(id))

        model.clickTo(0.9)              // moving the playhead keeps the spot open, but keys no longer act on it
        XCTAssertEqual(model.selectedMarkID, id)
        XCTAssertFalse(model.markFocused)
        model.selectMark(id)
        XCTAssertTrue(model.markFocused)

        model.choose(nil, for: id)      // keep the original
        XCTAssertEqual(model.state(of: model.marks[0]), .keptOriginal)
        model.reopen(id)
        XCTAssertEqual(model.state(of: model.marks[0]), .requested)

        model.flush()
        let saved = try XCTUnwrap(try marks(a).first)
        XCTAssertNotNil(saved.requested)
        XCTAssertEqual(saved.status, "open")
    }

    /// Two marks written straight into marks.json: (id, start, end, status, chosen).
    private func writeMarks(_ d: URL, _ items: [(id: String, start: Double, end: Double, status: String, chosen: String?)]) throws {
        let rows = items.map { m in
            let chosen = m.chosen.map { "\"\($0)\"" } ?? "null"
            return #"{"id":"\#(m.id)","start":\#(m.start),"end":\#(m.end),"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"\#(m.status)","chosen_candidate_id":\#(chosen),"created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"}"#
        }
        try #"{"schema_version":1,"marks":[\#(rows.joined(separator: ","))]}"#
            .write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
    }

    func testArrowKeysStepThroughMarkersInListOrder() throws {
        let d = try makeProject("arrows")
        try writeMarks(d, [("m1", 0.1, 0.2, "open", nil), ("m2", 0.5, 0.5, "open", nil), ("m3", 0.8, 0.9, "open", nil)])
        let model = AppModel()
        model.open(d)
        model.seek(0.45)
        model.openAdjacentMark(1)                                    // none open: the first at or after the playhead
        XCTAssertEqual(model.selectedMarkID, "m2")
        XCTAssertTrue(model.markFocused)                             // Delete and ← → act on the marker opened
        model.openAdjacentMark(1)
        XCTAssertEqual(model.selectedMarkID, "m3")
        model.openAdjacentMark(1)                                    // the last one stays
        XCTAssertEqual(model.selectedMarkID, "m3")
        model.openAdjacentMark(-1); model.openAdjacentMark(-1); model.openAdjacentMark(-1)
        XCTAssertEqual(model.selectedMarkID, "m1")
        model.selectMark(nil)
        model.seek(0.95)
        model.openAdjacentMark(1)                                    // nothing after the playhead: nothing opens
        XCTAssertNil(model.selectedMarkID)
        model.openAdjacentMark(-1)                                   // none open: the last one before the playhead
        XCTAssertEqual(model.selectedMarkID, "m3")
        model.closeMark()
        model.seek(0.6)
        model.openAdjacentMark(-1)
        XCTAssertEqual(model.selectedMarkID, "m2")
        model.selectMark("m3")
        model.closeMark()                                            // the playhead is at m3's start
        model.openAdjacentMark(1)
        XCTAssertEqual(model.selectedMarkID, "m3")

        // through the keys: ↑ ↓ on the timeline, Esc back to the list with the loop and selection off
        let timeline = TimelineContentView(model: model)
        func key(_ code: UInt16) {
            timeline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                                                    keyCode: code)!)
        }
        key(126)                                                     // ↑
        XCTAssertEqual(model.selectedMarkID, "m2")
        key(125)                                                     // ↓
        XCTAssertEqual(model.selectedMarkID, "m3")
        model.looping = true
        key(53)                                                      // Esc
        XCTAssertNil(model.selectedMarkID)
        XCTAssertFalse(model.looping)
        XCTAssertFalse(model.markFocused)
    }

    func testADeletedMarkerComesBackWithEverythingItHad() throws {
        let d = try makeProject("undo")
        let model = AppModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.open(d)
        model.cursor = 0.05
        model.addMark()
        let earlier = try XCTUnwrap(model.selectedMarkID)
        model.selection = 0.2...0.4
        model.selectionBand = 2000...6000
        model.addMark()
        let id = try XCTUnwrap(model.selectedMarkID)
        model.updateMark(id) { $0.note = "칙 소리\n둘째 줄"; $0.requested = ISO.now(); $0.amount = .hard
                               $0.chosen_candidate_id = "original"; $0.status = "resolved" }
        model.cursor = 0.8
        model.addMark()
        let before = try XCTUnwrap(model.marks.first { $0.id == id })
        XCTAssertEqual(model.markName(before), "칙 소리")             // the memo's first line names it

        model.selectMark(id)
        undo.beginUndoGrouping(); model.deleteMark(id); undo.endUndoGrouping()
        XCTAssertNil(model.marks.first { $0.id == id })
        XCTAssertNil(model.selectedMarkID)
        XCTAssertEqual(model.deletedMark?.number, 2)
        XCTAssertEqual(model.deletedMark?.title, "칙 소리")
        XCTAssertEqual(undo.undoActionName, "마커 삭제")

        undo.undo()                                                   // ⌘Z
        XCTAssertEqual(model.marks.first { $0.id == id }, before)     // memo, band, request, strength: all of it
        XCTAssertEqual(model.marks.map(\.id)[0...1], [earlier, id])   // back in its place, between the others
        XCTAssertEqual(model.selectedMarkID, id)                      // it was open, so it opens again
        XCTAssertNil(model.deletedMark)
        undo.redo()
        XCTAssertNil(model.marks.first { $0.id == id })

        model.undoDelete()                                            // 되돌리기 on the panel
        XCTAssertEqual(model.marks.first { $0.id == id }, before)
        XCTAssertTrue(undo.canRedo)                                    // it went through ⌘Z: redo deletes it again
        // after typing elsewhere the delete is not the last step: the panel puts it back directly, and ⌘Z then
        // has nothing left that would delete it again
        undo.beginUndoGrouping(); model.deleteMark(id); undo.endUndoGrouping()
        let typing = NSObject()
        undo.beginUndoGrouping(); undo.registerUndo(withTarget: typing) { _ in }; undo.setActionName("Typing"); undo.endUndoGrouping()
        model.undoDelete()
        XCTAssertEqual(model.marks.first { $0.id == id }, before)
        XCTAssertNotEqual(undo.undoActionName, "마커 삭제")
        undo.undo()                                                   // the typing
        XCTAssertFalse(undo.canUndo)                                  // no stale marker step left in ⌘Z
        XCTAssertEqual(model.marks.first { $0.id == id }, before)
        model.flush()
        XCTAssertEqual(try marks(d).first { $0.id == id }?.note, "칙 소리\n둘째 줄")

        // the open marker's loop ends with it
        model.selectMark(id)
        model.looping = true
        undo.beginUndoGrouping(); model.deleteMark(id); undo.endUndoGrouping()
        XCTAssertFalse(model.looping)
        undo.undo()

        // two markers on the same start: the first one comes back first (its number and ↑/↓ place)
        model.selection = 0.2...0.4
        model.selectionBand = 500...900
        model.addMark()
        let twin = try XCTUnwrap(model.selectedMarkID)
        let order = model.marks.map(\.id)
        XCTAssertEqual(order.firstIndex(of: id)! + 1, order.firstIndex(of: twin)!)
        undo.beginUndoGrouping(); model.deleteMark(id); undo.endUndoGrouping()
        undo.undo()
        XCTAssertEqual(model.marks.map(\.id), order)
        XCTAssertEqual(model.selectedMarkID, twin)                    // it was not open: the open one stays

        // reopening the same song keeps ⌘Z; another song does not get this song's marker back
        undo.beginUndoGrouping(); model.deleteMark(id); undo.endUndoGrouping()
        model.open(d)
        XCTAssertNotNil(model.deletedMark)
        XCTAssertTrue(undo.canUndo)
        model.open(try makeProject("other"))
        XCTAssertNil(model.deletedMark)
        XCTAssertFalse(undo.canUndo)
    }

    func testTheListCountsWhatWaitsAndOpensTheNextToChoose() throws {
        let d = try makeProject("counts")
        try writeMarks(d, [("m1", 0.1, 0.1, "open", nil), ("m2", 0.2, 0.2, "open", nil), ("m3", 0.3, 0.3, "resolved", "original"),
                           ("m4", 0.4, 0.4, "resolved", "gone"), ("m5", 0.5, 0.5, "open", nil), ("m6", 0.6, 0.6, "resolved", "c6")])
        try writeCandidates(d, [("c2", 1, "m2"), ("c5", 2, "m5"), ("c6", 3, "m6")])
        let model = AppModel()
        model.open(d)
        wait { model.candidates.count == 3 }
        model.request("m1")
        XCTAssertEqual(model.state(of: model.marks[3]), .chosenMissing)   // its chosen fix was removed: choose again
        XCTAssertEqual(model.markCounts, AppModel.MarkCounts(toChoose: 3, waiting: 1, done: 2))
        XCTAssertEqual(model.nextToChoose(after: nil)?.id, "m2")
        model.openNextToChoose()
        XCTAssertEqual(model.selectedMarkID, "m2")
        model.openNextToChoose()
        XCTAssertEqual(model.selectedMarkID, "m4")
        model.openNextToChoose()
        XCTAssertEqual(model.selectedMarkID, "m5")
        model.openNextToChoose()                                          // wraps around
        XCTAssertEqual(model.selectedMarkID, "m2")
        model.choose(model.candidates.first { $0.id == "c2" }, for: "m2")
        XCTAssertEqual(model.markCounts, AppModel.MarkCounts(toChoose: 2, waiting: 1, done: 3))
        XCTAssertEqual(model.nextToChoose(after: nil)?.id, "m4")
        XCTAssertEqual(model.nextToChoose(after: "m5")?.id, "m4")          // wraps around, past the one chosen
        XCTAssertFalse(model.isFinished(model.marks[3]))                  // a removed choice waits again
        XCTAssertTrue(model.isFinished(model.marks[2]))
        model.choose(nil, for: "m4")
        XCTAssertNil(model.nextToChoose(after: "m5"))                     // the open one itself is not "next"
        XCTAssertEqual(model.nextToChoose(after: nil)?.id, "m5")
    }

    func testMarkingTheSameSpotAgainOpensTheMarkerThere() throws {
        let d = try makeProject("dupe")
        let model = AppModel()
        model.open(d)
        model.selection = 0.2...0.4
        model.addMark()
        let first = try XCTUnwrap(model.selectedMarkID)
        model.selectMark(nil)
        model.selection = 0.2...0.4
        model.addMark()
        XCTAssertEqual(model.marks.count, 1)
        XCTAssertEqual(model.selectedMarkID, first)
        XCTAssertNil(model.selection)
        model.selectMark(nil)
        model.seek(0.7)
        model.addMark()                                                   // a point
        let point = try XCTUnwrap(model.selectedMarkID)
        model.addMark()                                                   // again: it opens, the playhead stays
        XCTAssertEqual(model.selectedMarkID, point)
        XCTAssertEqual(model.cursor, 0.7, accuracy: 1e-6)
        model.addMark()
        XCTAssertEqual(model.marks.count, 2)
        model.selection = 0.2...0.4                                       // the same range with a band is another spot
        model.selectionBand = 1000...3000
        model.addMark()
        XCTAssertEqual(model.marks.count, 3)
        model.selectMark(nil)
        model.selection = 0.205...0.405                                   // within 10 ms on both ends: the same spot
        model.addMark()
        XCTAssertEqual(model.marks.count, 3)
        XCTAssertEqual(model.selectedMarkID, first)
        model.selection = 0.2...0.6                                       // another end: another spot
        model.addMark()
        model.selection = 0.25...0.4                                      // another start
        model.addMark()
        XCTAssertEqual(model.marks.count, 5)
    }

    func testOpeningAMarkerLeavesAnotherMarkersFix() throws {
        let d = try makeProject("follow")
        try writeMarks(d, [("mA", 0.1, 0.2, "open", nil), ("mB", 0.6, 0.7, "open", nil)])
        try writeCandidates(d, [("a1", 1, "mA"), ("b1", 2, "mB"), ("loose", 3, nil)])
        let model = AppModel()
        model.open(d)
        let heard = { model.candidate(slot: model.activeSlot)?.id }
        /// Open a marker and wait until its fix 1 is in key 1, and the original it goes back to is in.
        func open(_ id: String, fix: String) {
            model.selectMark(id)
            wait { model.candidate(slot: 1)?.id == fix && [0, 1].allSatisfy { model.loadedSlots.contains($0) } }
        }
        open("mA", fix: "a1")
        model.pressDigit(1)
        XCTAssertEqual(heard(), "a1")
        model.selectMark("mB")                     // A's fix sounds like the original here: hear the original
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.fixedLabel, "b1")     // ` goes to B's fix
        XCTAssertEqual(model.lastCandidateID, "a1") // still the fix really heard (nothing of B played)
        XCTAssertEqual(model.candidate(slot: 1)?.id, "b1")   // B's fix 1 has key 1 now (it was b1's key 2)
        model.choose(model.candidates.first { $0.id == "b1" }, for: "mB")
        open("mA", fix: "a1")
        model.pressDigit(1)
        model.selectMark("mB")                     // B has a choice: hear it, as soon as its audio is in
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "b1")
        let loose = try XCTUnwrap(model.candidates.first { $0.id == "loose" })
        model.listen(to: loose, at: nil)           // a fix without a marker plays from its row
        wait { model.activeSlot == Player.spareSlot }
        model.selectMark("mA")                     // a fix without a marker is left alone
        XCTAssertEqual(heard(), "loose")
        XCTAssertEqual(model.lastCandidateID, "loose")

        wait { model.candidate(slot: 1)?.id == "a1" && model.loadedSlots.contains(1) }
        model.pressDigit(1)
        model.toggleRemoved()                      // hearing what A's fix took out
        XCTAssertTrue(model.hearingRemoved)
        model.selectMark("mB")                     // B's chosen fix, not B's difference
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "b1")
        XCTAssertFalse(model.hearingRemoved)

        // from the original too (2026-12-13): a marker whose fix is chosen opens on that fix; one with nothing
        // chosen opens on what was playing
        model.selectMark(nil)
        model.setActive(0)
        XCTAssertEqual(model.activeSlot, 0)
        model.selectMark("mB")
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "b1")
        model.selectMark(nil)
        model.setActive(0)
        XCTAssertNil(model.marks.first { $0.id == "mA" }?.chosen_candidate_id)
        model.selectMark("mA")
        XCTAssertEqual(model.activeSlot, 0)

        // deleting a marker stops playing its hidden fix and returns to the original; if the user explicitly plays
        // the orphaned fix later (e.g. from the ⋯ submenu), opening another marker leaves it playing (it moves out of
        // key 1, which the other marker's fix takes)
        open("mA", fix: "a1")
        model.pressDigit(1)
        model.deleteMark("mA")                     // the page closes and playback returns to the original
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertNil(heard())
        let a1 = try XCTUnwrap(model.candidates.first { $0.id == "a1" })
        model.listen(to: a1, at: nil)
        model.stop()
        XCTAssertEqual(heard(), "a1")
        model.selectMark("mB")
        XCTAssertEqual(heard(), "a1")
        XCTAssertEqual(model.activeSlot, Player.spareSlot)
        XCTAssertEqual(model.player?.active, Player.spareSlot)
        XCTAssertEqual(model.candidate(slot: 1)?.id, "b1")
        model.seek(0.9)
        model.addMark()                            // M while it plays: still not another marker's fix
        XCTAssertEqual(heard(), "a1")
        XCTAssertEqual(model.loopRange?.lowerBound ?? -1, 0.7, accuracy: 1e-6)
        XCTAssertEqual(model.cursor, 0.9, accuracy: 1e-6)          // the playhead stays where M was pressed

        // M while a marker's own fix plays: the new marker opens on the original, and the loop moves to it (Grok)
        open("mB", fix: "b1")
        model.pressDigit(1)
        model.looping = true
        model.seek(0.95)
        model.addMark()
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.loopRange?.lowerBound ?? -1, 0.75, accuracy: 1e-6)
        XCTAssertEqual(model.cursor, 0.95, accuracy: 1e-6)
        model.looping = false
        model.stop()
    }

    func testACompareRowOffersTheChoiceOfTheSoundItShows() {
        // a group of three strengths with 보통 chosen
        let g = ["soft", "normal", "hard"]
        XCTAssertTrue(AppModel.rowChoice(members: g, shown: "normal", chosenID: "normal") == (true, true))   // ✓ 선택됨
        XCTAssertTrue(AppModel.rowChoice(members: g, shown: "hard", chosenID: "normal") == (true, false))    // 이걸로 선택
        XCTAssertTrue(AppModel.rowChoice(members: g, shown: "hard", chosenID: "other") == (false, false))
        XCTAssertTrue(AppModel.rowChoice(members: [], shown: nil, chosenID: "original") == (true, true))     // 원본 유지
        XCTAssertTrue(AppModel.rowChoice(members: [], shown: nil, chosenID: "normal") == (false, false))
        XCTAssertTrue(AppModel.rowChoice(members: g, shown: "soft", chosenID: nil) == (false, false))
    }

    func testTheTopSwitchWaitsForAFixStillLoading() throws {
        let d = try makeProject("abwait")
        try writeMarks(d, [("mB", 0.6, 0.7, "open", nil)])
        try writeCandidates(d, [("b1", 1, "mB")])
        let model = AppModel()
        model.open(d)                              // b1 is still being read
        model.selectMark("mB")
        XCTAssertFalse(model.loadedSlots.contains(1))
        model.toggleRemoved()                      // R before it is in: nothing starts, no difference left on
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertFalse(model.hearingRemoved)
        XCTAssertFalse(model.looping)
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.status.contains("1"))
        wait { model.activeSlot == 1 }             // once it is in, R's difference plays
        XCTAssertTrue(model.hearingRemoved)
        model.stop()
    }

    func testTheTopSwitchComparesAtTheOpenMarker() throws {
        let d = try makeProject("ab")
        try writeMarks(d, [("mA", 0.1, 0.2, "open", nil), ("mB", 0.6, 0.7, "open", nil), ("mC", 0.9, 0.95, "open", nil)])
        try writeCandidates(d, [("a1", 1, "mA"), ("bk", nil, "mB")], numbers: ["bk": 10])   // B's tenth: no number key
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-cd34.wav"))
        try #"{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"master-cd34.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":null,"tp":null},"gain_db":0.0,"after":{"i":null,"tp":null},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        model.selectMark("mA")
        wait { [0, 1, Player.masterSlot].allSatisfy { model.loadedSlots.contains($0) } }
        model.pressDigit(1)
        model.selectMark("mB")                     // B's only fix has no number key
        XCTAssertEqual(model.activeSlot, 0)
        model.toggleAB()                           // `: B's fix, loaded into the spare slot (not A's)
        wait { model.activeSlot == Player.spareSlot }
        model.stop()
        XCTAssertEqual(model.candidate(slot: Player.spareSlot)?.id, "bk")

        // a marker with no fix of its own: `, R and the top switch stay with the original (Grok)
        model.selectMark("mA")
        wait { model.candidate(slot: 1)?.id == "a1" && model.loadedSlots.contains(1) }
        model.pressDigit(1)
        model.selectMark("mC")
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.fixedSlot, 0)
        XCTAssertEqual(model.fixedLabel, "수정본")
        XCTAssertNil(model.fixedKey)
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, 0)
        model.toggleRemoved()
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertFalse(model.hearingRemoved)
        model.selectMark("mA")                     // at A, R hears what A's fix took out (once key 1 has it again)
        XCTAssertEqual(model.fixedKey, 1)
        model.toggleRemoved()
        wait { model.activeSlot != 0 }
        XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, "a1")
        XCTAssertTrue(model.hearingRemoved)
        model.setActive(0)

        // comparing the original with the 완성본: opening a marker keeps that pair
        model.selectMark(nil)
        model.listenMaster()
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, 0)
        model.selectMark("mA")
        model.toggleAB()
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        model.stop()
    }

    func testAFixStillLoadingDoesNotReopenTheMarkerLeft() throws {
        let d = try makeProject("late")
        try writeMarks(d, [("mA", 0.1, 0.2, "open", nil), ("mB", 0.6, 0.7, "open", nil)])
        try writeCandidates(d, [("keyed", 1, "mA"), ("tenth", nil, "mA")], numbers: ["keyed": 1, "tenth": 10])
        let model = AppModel()
        model.open(d)
        let tenth = try XCTUnwrap(model.candidates.first { $0.id == "tenth" })
        model.selectMark("mA")
        wait { model.loadedSlots.contains(1) }
        XCTAssertNil(model.key(of: tenth))         // the 10th fix of its marker has no number key
        model.listen(to: tenth, at: "mA")          // no number key: loads into the spare slot first
        model.selectMark("mB")                     // ↓ before it is in
        wait { model.spareLoadingID == nil }
        model.stop()
        XCTAssertTrue(model.loadedSlots.contains(Player.spareSlot))   // it did load; it just did not take over
        XCTAssertEqual(model.selectedMarkID, "mB")
        XCTAssertNotEqual(model.activeSlot, Player.spareSlot)

        // Esc (and a drag) set the open marker directly: a fix still loading must not reopen it either
        let other = try XCTUnwrap(model.candidates.first { $0.id == "tenth" })
        try writeCandidates(d, [("keyed", 1, "mA"), ("tenth", nil, "mA"), ("eleventh", nil, "mA")],
                            numbers: ["keyed": 1, "tenth": 10, "eleventh": 11])
        wait { model.candidates.count == 3 }
        let eleventh = try XCTUnwrap(model.candidates.first { $0.id == "eleventh" })
        XCTAssertNotEqual(other.id, eleventh.id)
        model.selectMark("mA")
        model.listen(to: eleventh, at: "mA")
        model.selectedMarkID = nil                 // Esc
        wait { model.spareLoadingID == nil }
        model.stop()
        XCTAssertNil(model.selectedMarkID)
        XCTAssertNotEqual(model.activeSlot, Player.spareSlot)
    }

    func testClickInsidePausedLoopStaysWhereClicked() throws {
        let a = try makeProject("e")
        let model = AppModel()
        model.open(a)
        model.selection = 0.2...0.8
        model.looping = true            // paused: jumps to the loop start
        XCTAssertEqual(model.cursor, 0.2, accuracy: 1e-9)
        model.seek(0.5)                 // a click inside the loop must not snap back to 0.2
        model.selectionChanged()
        XCTAssertEqual(model.cursor, 0.5, accuracy: 1e-9)
    }

    func testISOKeepsMilliseconds() {
        let a = ISO.now()
        XCTAssertTrue(a.contains("."), a)
        XCTAssertNotNil(ISO.parse("2026-11-12T10:00:00.123+09:00"))
        XCTAssertLessThan(ISO.parse("2026-11-12T10:00:00.100+09:00")!, ISO.parse("2026-11-12T10:00:00.900+09:00")!)
    }

    func testISOParsesAppAndEngineOffsets() {
        XCTAssertEqual(ISO.parse("2026-11-12T10:00:00+09:00"), ISO.parse("2026-11-12T10:00:00+0900"))
        XCTAssertNotNil(ISO.parse("2026-11-12T10:00:00+0900"))
    }

    private func cand(_ id: String, mark: String? = "m1", group: String? = nil, strength: String? = nil) -> Candidate {
        Candidate(id: id, slot: nil, label: "칙 줄임", file: "candidates/\(id).wav", mark_id: mark, note: nil, base: nil,
                  region: nil, changed: nil, duration: nil, created: nil, group: group, strength: strength)
    }

    func testStrengthsFoldIntoOneRowInSoftNormalHardOrder() {
        let items = AppModel.listenItems([
            cand("a"),
            cand("h", group: "g", strength: "hard"),
            cand("s", group: "g", strength: "soft"),
            cand("n", group: "g", strength: "normal"),
            cand("n2", group: "g", strength: "normal"),          // made again: the newer 보통 wins
            cand("x", group: "lonely", strength: "soft"),       // a group of one is a plain row
            cand("o", mark: "m2", group: "g", strength: "soft"),  // same group name at another mark: separate
        ])
        XCTAssertEqual(items.map { $0.members.map(\.id) }, [["a"], ["s", "n2", "h"], ["n"], ["x"], ["o"]])
    }

    func testStrengthIsPartOfTheTitleOnlyOutsideItsGroupRow() {
        let m = AppModel()
        XCTAssertEqual(m.title(of: cand("s", group: "g", strength: "soft")), "칙 줄임 · 약하게")
        XCTAssertEqual(m.title(of: cand("a")), "칙 줄임")
        XCTAssertEqual(m.title(of: cand("q", strength: "soft")), "칙 줄임", "no group: the engine would have refused it")
    }

    func testSuggestionsHideDismissedAndMarkedPlacesInTimeOrder() {
        let list = [Suggestion(id: "a", start: 5.0, end: 5.0, score: 0.9),
                    Suggestion(id: "b", start: 2.0, end: 2.0, score: 0.7),
                    Suggestion(id: "c", start: 3.03, end: 3.03, score: 0.8),   // 30 ms from a mark: that mark
                    Suggestion(id: "d", start: 4.0, end: 4.0, score: 0.6)]
        var m = Mark(id: "m", start: 3.0, end: 3.0, kind: .noise, note: "", amount: .normal, keep: [], anchor: nil,
                     status: "open", chosen_candidate_id: nil, created: "", updated: "")
        XCTAssertEqual(AppModel.visible(list, marks: [m], dismissed: ["d"]).map(\.id), ["b", "a"])
        m.start = 9; m.end = 9                                          // the mark moved away: c comes back
        XCTAssertEqual(AppModel.visible(list, marks: [m], dismissed: []).map(\.id), ["b", "c", "d", "a"])
    }

    func testFindAcceptDismissAndUndoAll() throws {
        let d = try makeProject("sim")
        let search = #"{"schema_version":1,"searches":[{"mark_id":"m1","template":[0.2,0.21],"suggestions":[{"id":"m1@500","start":0.5,"end":0.5,"score":0.9},{"id":"m1@700","start":0.7,"end":0.7,"score":0.8},{"id":"m1@900","start":0.9,"end":0.9,"score":0.7}]}]}"#
        try search.write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        model.cursor = 0.2
        model.addMark()
        let src = try XCTUnwrap(model.marks.first)
        // the search file names the mark m1; point it at the mark we just made
        let renamed = search.replacingOccurrences(of: "m1", with: src.id)
        try renamed.write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        model.open(d)
        model.updateMark(src.id) { $0.note = "칙"; $0.amount = .hard }
        XCTAssertEqual(model.suggestions(for: src.id).map(\.start), [0.5, 0.7, 0.9])
        model.acceptSuggestion(model.suggestions(for: src.id)[0], from: src.id)
        let made = try XCTUnwrap(model.marks.first { $0.start == 0.5 })
        XCTAssertEqual(made.note, "칙"); XCTAssertEqual(made.amount, .hard); XCTAssertNil(made.requested)
        model.dismissSuggestion(model.suggestions(for: src.id)[0])      // 0.7
        XCTAssertEqual(model.suggestions(for: src.id).map(\.start), [0.9])
        let settings = try JSONDecoder().decode(AppSettingsFile.self, from: Data(contentsOf: d.appendingPathComponent("app.json")))
        XCTAssertEqual(settings.dismissed_suggestions ?? [], ["\(src.id)@700"])
        model.acceptAllSuggestions(from: src.id)
        XCTAssertEqual(model.marks.count, 3)
        XCTAssertTrue(model.suggestions(for: src.id).isEmpty)
        model.undoAcceptAll()
        XCTAssertEqual(model.marks.map(\.start), [0.2, 0.5])
        model.selectMark(src.id)
        model.listenAt(0.9, 0.9)                                        // a preview elsewhere
        XCTAssertFalse(model.markFocused)                               // Delete must not hit the source mark
        XCTAssertTrue(model.isHearing(0.9, 0.9))
        model.listen(to: nil, at: src.id)                               // back to the mark: its loop, not 0.9's
        XCTAssertNil(model.selection)
        XCTAssertFalse(model.isHearing(0.9, 0.9))
        model.stop()
        model.deleteMark(src.id)                                        // no source, no suggestions
        XCTAssertTrue(model.allSuggestions.isEmpty)
    }

    func testBoxMarksKeepTheirBandAndSoloFollowsTheOpenMark() throws {
        let d = try makeProject("band")
        let model = AppModel()
        model.open(d)
        model.selection = 0.2...0.4
        model.selectionBand = 2000...6000
        model.addMark()
        let boxed = try XCTUnwrap(model.marks.first)
        XCTAssertEqual(boxed.band, 2000...6000)
        XCTAssertNil(model.selectionBand)                                  // the box went into the mark
        XCTAssertTrue(model.requestText(for: boxed).contains("2.0–6.0kHz"))
        model.toggleBandSolo()
        XCTAssertTrue(model.bandSolo)
        XCTAssertEqual(model.soloBand, 2000...6000)                         // what the top bar shows as "…만"
        model.cursor = 0.8
        model.selection = nil
        model.addMark()                                                    // a plain mark, now open: no band
        XCTAssertNil(model.marks.last?.band)
        XCTAssertFalse(model.bandSolo)                                     // solo turned itself off
        model.clearBand(boxed.id)
        XCTAssertNil(model.marks.first { $0.id == boxed.id }?.band)
        XCTAssertEqual(Fmt.band(300...1200), "300Hz–1.2kHz")
        let json = #"{"id":"m","start":1,"end":1,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":"","fmin":3000,"fmax":8000}"#
        XCTAssertEqual(try JSONDecoder().decode(Mark.self, from: Data(json.utf8)).band, 3000...8000)
    }

    func testTheReferenceCardKeepsItsRepetitionAndTheEngineOrder() throws {
        // the engine's CARDS order: a new kind sits between tonal and denoise; 음정/박자 comes last
        XCTAssertEqual(CardKind.allCases.map(\.rawValue), ["declick", "tonal", "attenuate", "denoise", "deess", "deshimmer", "eq", "dyneq", "warmth", "pitch"])
        let d = try makeProject("ref")
        let model = AppModel()
        model.open(d)
        model.cursor = 0.3
        model.addMark()
        let m = try XCTUnwrap(model.marks.first)
        XCTAssertEqual(model.cards(for: m).first { $0.kind == "attenuate" }?.on, false)   // off by default
        model.setCard(m.id, .attenuate, on: true, render: false)
        let donor = Donor(id: "\(m.id)@L3", line: 3, section: "후렴", text: "x", start: 62.6, end: 62.6, offset: 62.3)
        model.useDonor(m.id, donor)
        var att = try XCTUnwrap(model.marks[0].chain?.first { $0.kind == "attenuate" })
        XCTAssertEqual(att.ref, "repeat"); XCTAssertEqual(att.offset, 62.3)
        model.setCard(m.id, .attenuate, amount: 0.7, render: false)                  // a slider keeps the pick
        att = try XCTUnwrap(model.marks[0].chain?.first { $0.kind == "attenuate" })
        XCTAssertEqual(att.offset, 62.3); XCTAssertEqual(att.amount, 0.7)
        XCTAssertEqual(model.donorOffset(for: model.marks[0]), 62.3)
        model.setCardReference(m.id, "near")                                          // 앞뒤 drops the pick
        att = try XCTUnwrap(model.marks[0].chain?.first { $0.kind == "attenuate" })
        XCTAssertEqual(att.ref, "near"); XCTAssertNil(att.offset)
        model.flush()
        let saved = try String(contentsOf: d.appendingPathComponent("marks.json"), encoding: .utf8)
        XCTAssertTrue(saved.contains("\"ref\" : \"near\""))
        XCTAssertFalse(saved.contains("\"offset\""))
        // the engine's candidate says which repetition it used
        let json = #"{"id":"cards-m","slot":3,"label":"카드로 고친 소리","file":"c.wav","cards":true,"chain":[{"kind":"attenuate","on":true,"amount":0.5,"ref":"repeat","offset":62.29}],"donor":{"offset":62.29,"start":108.54,"end":109.19,"score":0.74,"auto":true,"line":15,"section":"후렴","flags":[]},"harmonics":"gaps","tones":{"cut":[5214.8],"left":[{"hz":4488.3,"why":"partial"}]}}"#
        let c = try JSONDecoder().decode(Candidate.self, from: Data(json.utf8))
        XCTAssertEqual(c.donor?.offset, 62.29); XCTAssertEqual(c.donor?.auto, true)
        XCTAssertEqual(c.chain?.first?.offset, 62.29); XCTAssertEqual(c.harmonics, "gaps")
        XCTAssertEqual(c.tones?.left.first?.why, "partial")
        XCTAssertTrue(c.shownNote?.contains("기준만큼 줄이기") ?? false)
    }

    func testDonorSearchesAreReadAndGoStaleWhenTheMarkMoves() throws {
        let d = try makeProject("donors")
        let model = AppModel()
        model.open(d)
        model.cursor = 0.3
        model.addMark()
        let m = try XCTUnwrap(model.marks.first)
        let file = #"{"schema_version":1,"searches":[{"mark_id":"\#(m.id)","mark":[0.3,0.3],"band":null,"lyrics_offset":0,"algorithm":"lyrics-env-v1","donors":[{"id":"\#(m.id)@L2","line":2,"section":"후렴","text":"x","start":0.8,"end":0.8,"offset":0.5,"score":0.74,"clean_db":5.1,"context_db":2.3,"flags":[]},{"id":"\#(m.id)@L3","line":3,"start":0.9,"end":0.9,"offset":0.6,"score":0.4,"flags":["key"]}]}]}"#
        try file.write(to: d.appendingPathComponent("donors.json"), atomically: true, encoding: .utf8)
        model.open(d)
        let s = try XCTUnwrap(model.donorSearch(for: model.marks[0]))
        XCTAssertEqual(s.donors.map(\.offset), [0.5, 0.6])
        XCTAssertTrue(s.donors[1].isFlagged); XCTAssertFalse(s.donors[0].isFlagged)
        model.updateMark(m.id) { $0.start = 0.4; $0.end = 0.4 }                        // moved: search again
        XCTAssertNil(model.donorSearch(for: model.marks[0]))
        model.updateMark(m.id) { $0.start = 0.3; $0.end = 0.3; $0.fmin = 3000; $0.fmax = 6000 }   // a band now
        XCTAssertNil(model.donorSearch(for: model.marks[0]))
        let other = try makeProject("donors2")
        model.open(other)
        XCTAssertTrue(model.donorSearches.isEmpty)                                    // nothing carried over
    }

    func testAcceptedSuggestionsCarryTheFixToTheNewPlace() throws {
        let d = try makeProject("carry")
        let model = AppModel()
        model.open(d)
        model.cursor = 0.2
        model.addMark()
        let src = try XCTUnwrap(model.marks.first)
        model.setCard(src.id, .tonal, on: true, render: false)
        model.setCard(src.id, .declick, on: false, render: false)
        model.useDonor(src.id, Donor(id: "x", start: 0.9, end: 0.9, offset: 0.7))
        model.setHarmonics(src.id, "gaps")
        let search = #"{"schema_version":1,"searches":[{"mark_id":"\#(src.id)","algorithm":"tone-v1","tone_hz":5214.8,"template":[0.2,0.2],"suggestions":[{"id":"\#(src.id)~5215@500","start":0.5,"end":0.6,"score":17.0},{"id":"\#(src.id)~5215@800","start":0.8,"end":0.85,"score":16.0}]}]}"#
        try search.write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        model.flush()
        model.open(d)
        XCTAssertTrue(model.search(for: src.id)?.isTone ?? false)
        model.acceptAllSuggestions(from: src.id)                    // copies the fix, does not make 2 renders
        let made = model.marks.filter { $0.id != src.id }
        XCTAssertEqual(made.count, 2)
        for m in made {
            XCTAssertEqual(m.fmin, 5195); XCTAssertEqual(m.fmax, 5235)                   // the tone's band
            XCTAssertEqual(m.harmonics, "gaps")
            let att = try XCTUnwrap(m.chain?.first { $0.kind == "attenuate" })
            XCTAssertEqual(att.ref, "near"); XCTAssertNil(att.offset)       // the source's repetition stays behind;
                                                                             // with the tone's band, 앞뒤 works here
            XCTAssertEqual(m.chain?.first { $0.kind == "tonal" }?.on, true)
            XCTAssertNil(m.pitch); XCTAssertNil(m.stem)
        }
        for m in made { XCTAssertNil(model.renderWork[m.id]) }             // 모두 마커 추가 makes nothing yet
        // a source the user never touched (default cards, no fix made) passes no fix on
        model.cursor = 0.95
        model.addMark()
        let plain = try XCTUnwrap(model.marks.first { $0.start == 0.95 })
        let s2 = #"{"schema_version":1,"searches":[{"mark_id":"\#(plain.id)","template":[0.95,0.95],"suggestions":[{"id":"\#(plain.id)@300","start":0.3,"end":0.3,"score":0.9}]}]}"#
        try s2.write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        model.flush()
        model.open(d)
        model.acceptAllSuggestions(from: plain.id)
        XCTAssertNil(model.marks.first { $0.start == 0.3 }?.chain)
        // one accepted place is made right away
        let s3 = #"{"schema_version":1,"searches":[{"mark_id":"\#(src.id)","algorithm":"tone-v1","tone_hz":5214.8,"template":[0.2,0.2],"suggestions":[{"id":"\#(src.id)~5215@700","start":0.7,"end":0.72,"score":15.0}]}]}"#
        try s3.write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        model.flush()
        model.open(d)
        let one = try XCTUnwrap(model.search(for: src.id)?.suggestions.first)
        model.acceptSuggestion(one, from: src.id)
        let fresh = try XCTUnwrap(model.marks.first { $0.start == 0.7 })
        XCTAssertNotNil(model.renderWork[fresh.id])
    }

    func testAcceptedSuggestionKeepsTheStemAndOnlyAVocalHarmonicLimit() throws {
        let d = try makeProject("carry-stem")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/vocals.wav"))
        try #"{"schema_version":1,"parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"mag_r":0.74,"gain":1.0,"take":1}],"leftover_db":-30}"#
            .write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        model.cursor = 0.2
        model.addMark()
        let src = try XCTUnwrap(model.marks.first)
        model.setCard(src.id, .deess, on: true, render: false)
        model.updateMark(src.id) { $0.stem = "vocals"; $0.harmonics = "gaps" }
        func accept(at t: Double) throws -> Mark {
            let json = #"{"schema_version":1,"searches":[{"mark_id":"\#(src.id)","template":[0.2,0.2],"suggestions":[{"id":"\#(src.id)@\#(Int(t * 1000))","start":\#(t),"end":\#(t),"score":0.9}]}]}"#
            try json.write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
            model.flush()
            model.open(d)
            model.acceptSuggestion(try XCTUnwrap(model.search(for: src.id)?.suggestions.first), from: src.id)
            return try XCTUnwrap(model.marks.first { $0.start == t })
        }
        let a = try accept(at: 0.5)
        XCTAssertEqual(a.stem, "vocals")                   // the same cards on the same instrument
        XCTAssertEqual(a.harmonics, "gaps")
        // a picked note of another part: its pitch does not come along, so neither does the limit
        model.updateMark(src.id) { $0.pitch = 70; $0.pitch_part = "keyboard" }
        let b = try accept(at: 0.7)
        XCTAssertNil(b.harmonics)
    }

    func testHarmonicsNeedAPitchForPartials() throws {
        let d = try makeProject("harm")
        let melody = #"{"schema_version":1,"hop":0.01,"tracks":[{"part":"vocals","name":"보컬","source":"pitch","notes":[{"s":0.2,"e":0.6,"pitch":64}],"contour":[null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,null,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0,64.0]}]}"#
        try melody.write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        model.selection = 0.25...0.4
        model.addMark()
        model.selection = 0.7...0.9
        model.addMark()
        let sung = try XCTUnwrap(model.marks.first { $0.start == 0.25 })
        let quiet = try XCTUnwrap(model.marks.first { $0.start == 0.7 })
        XCTAssertTrue(model.partialsAvailable(sung))
        XCTAssertFalse(model.partialsAvailable(quiet))
        // inside the contour the voiced share decides (frames 0-19 unvoiced, 20-40 sung)
        for (s, e, want) in [(0.0, 0.15, false), (0.04, 0.24, false), (0.1, 0.3, true)] {
            var m = sung
            m.start = s; m.end = e
            XCTAssertEqual(model.partialsAvailable(m), want, "\(s)-\(e)")
        }
        var picked = quiet
        picked.pitch = 70; picked.pitch_part = "keyboard"
        XCTAssertTrue(model.partialsAvailable(picked))                     // a picked note brings its own pitch
        model.setHarmonics(sung.id, "partials")
        XCTAssertEqual(model.marks.first { $0.id == sung.id }?.harmonics, "partials")
        XCTAssertTrue(model.requestText(for: model.marks.first { $0.id == sung.id }!).contains("배음만"))
        model.setHarmonics(sung.id, nil)
        XCTAssertNil(model.marks.first { $0.id == sung.id }?.harmonics)
    }

    func testCardsStartFromTheMarkAndKeepTheUsersChanges() throws {
        let d = try makeProject("cards")
        let model = AppModel()
        model.open(d)
        model.cursor = 0.3
        model.addMark()
        let m = try XCTUnwrap(model.marks.first)
        let on = { (cs: [ChainCard]) in cs.filter(\.on).map(\.kind) }
        XCTAssertEqual(on(model.cards(for: m)), ["declick"])                       // a point of noise
        XCTAssertEqual(model.cards(for: m).map(\.kind), CardKind.allCases.map(\.rawValue))
        model.updateMark(m.id) { $0.amount = .hard }
        XCTAssertEqual(model.cards(for: model.marks[0]).first?.amount, 0.8)
        model.setCard(m.id, .denoise, on: true, render: false)
        model.setCard(m.id, .declick, amount: 0.237, render: false)
        let mine = try XCTUnwrap(model.marks[0].chain)
        XCTAssertEqual(on(mine), ["declick", "denoise"])
        XCTAssertEqual(mine[0].amount, 0.24)
        model.updateMark(m.id) { $0.amount = .soft }                                // the user's cards stay
        XCTAssertEqual(model.cards(for: model.marks[0])[0].amount, 0.24)
        var draft = Candidate(id: "d", slot: 2, label: "AI 초안", file: "x.wav", mark_id: m.id)
        draft.chain = [ChainCard(kind: "eq", on: true, amount: 0.6)]
        draft.cards = false
        model.openCards(from: draft)
        XCTAssertEqual(on(model.cards(for: model.marks[0])), ["eq"])
        var ranged = m
        ranged.end = 2; ranged.fmin = 3000; ranged.fmax = 8000
        XCTAssertEqual(on(AppModel.defaultChain(for: ranged)), ["deshimmer", "eq"])
        ranged.kind = .melody
        XCTAssertEqual(on(AppModel.defaultChain(for: ranged)), [])
        let json = #"{"id":"cards-m","slot":3,"label":"카드로 고친 소리","file":"c.wav","cards":true,"chain":[{"kind":"declick","on":true,"amount":0.4}]}"#
        let c = try JSONDecoder().decode(Candidate.self, from: Data(json.utf8))
        XCTAssertEqual(c.chain?.first?.amount, 0.4); XCTAssertEqual(c.cards, true)
    }

    func testRefreshProjectListIgnoresUnreadyBeatAndDetectsOnceReady() throws {
        let rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let prevEnv = ProcessInfo.processInfo.environment["AFTERTAKE_PROJECTS"]
        setenv("AFTERTAKE_PROJECTS", rootDir.path, 1)
        defer {
            if let prevEnv { setenv("AFTERTAKE_PROJECTS", prevEnv, 1) } else { unsetenv("AFTERTAKE_PROJECTS") }
            try? FileManager.default.removeItem(at: rootDir)
        }

        let openDir = try makeProject("opened")
        let model = AppModel()
        model.open(openDir)

        // Simulate external beat with only project.json (beat.json not written yet)
        let b1 = rootDir.appendingPathComponent("ai-beat-1")
        try FileManager.default.createDirectory(at: b1, withIntermediateDirectories: true)
        try #"{"schema_version":1,"kind":"beat","title":"AI 1","slug":"ai-beat-1"}"#
            .write(to: b1.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        model.refreshProjectList()
        XCTAssertNil(model.incomingProject)

        // Once beat.json appears, next poll detects it (not swallowed by previous poll)
        ProjectFiles(root: b1).write(BeatDocument.template(.boomBap, seed: 1), "beat.json")
        let b2 = rootDir.appendingPathComponent("ai-beat-2")
        try FileManager.default.createDirectory(at: b2, withIntermediateDirectories: true)
        try #"{"schema_version":1,"kind":"beat","title":"AI 2","slug":"ai-beat-2"}"#
            .write(to: b2.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        ProjectFiles(root: b2).write(BeatDocument.template(.boomBap, seed: 2), "beat.json")

        model.refreshProjectList()
        let firstTitle = model.incomingProject?.title
        XCTAssertNotNil(firstTitle)
        model.dismissIncomingProject()
        let secondTitle = model.incomingProject?.title
        XCTAssertNotNil(secondTitle)
        XCTAssertNotEqual(firstTitle, secondTitle)
        model.dismissIncomingProject()
        XCTAssertNil(model.incomingProject)
    }

    func testMarksWriteFailureDoesNotPretendSaved() throws {
        let d = try makeProject("ro-marks")
        let model = AppModel()
        model.open(d)
        model.cursor = 0.3
        model.addMark()
        let markID = try XCTUnwrap(model.marks.first?.id)
        wait { (try? self.marks(d).count) == 1 }
        XCTAssertEqual(try marks(d).count, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path) }

        model.updateMark(markID) { $0.note = "실패해야 함" }
        model.findDonors(markID)
        XCTAssertTrue(model.status.contains("marks.json을 저장하지 못했어요"))
        XCTAssertEqual(try marks(d).first?.note, "")
    }

    func testMoveAndNudgeMarkPreserveSpanAtZeroAndReSort() throws {
        let d = try makeProject("bounds")
        let model = AppModel()
        model.open(d)
        model.selection = 0.1...0.3
        model.addMark()
        let m1 = try XCTUnwrap(model.selectedMarkID)
        model.selection = 0.5...0.6
        model.addMark()
        let m2 = try XCTUnwrap(model.selectedMarkID)

        model.moveMark(m1, to: -0.5)
        let atStart = try XCTUnwrap(model.marks.first { $0.id == m1 })
        XCTAssertEqual(atStart.start, 0.0, accuracy: 1e-6)
        XCTAssertEqual(atStart.end, 0.2, accuracy: 1e-6)

        model.selectMark(m1, seek: false)
        model.nudgeSelectedMark(-1.0)
        let afterNudge = try XCTUnwrap(model.marks.first { $0.id == m1 })
        XCTAssertEqual(afterNudge.start, 0.0, accuracy: 1e-6)
        XCTAssertEqual(afterNudge.end, 0.2, accuracy: 1e-6)

        model.moveMark(m1, to: 0.9)
        let atEnd = try XCTUnwrap(model.marks.first { $0.id == m1 })
        XCTAssertEqual(atEnd.start, 0.8, accuracy: 1e-6)
        XCTAssertEqual(atEnd.end, 1.0, accuracy: 1e-6)

        model.moveMark(m1, to: 0.7)
        XCTAssertEqual(model.marks.map(\.id), [m2, m1])
    }

    func testLoopingResetsWhenLoopRangeBecomesNil() throws {
        let d = try makeProject("loop-nil")
        let model = AppModel()
        model.open(d)
        model.selection = 0.2...0.5
        model.looping = true
        XCTAssertTrue(model.looping)

        model.clickTo(0.3)
        XCTAssertNil(model.selection)
        XCTAssertNil(model.loopRange)
        XCTAssertFalse(model.looping)
    }

    // MARK: Wave 3A: engine contracts (loudness mode, local stems, tempo, pitch card)

    func testMasterSettingsReadLenientlyAndOldMastersStayCurrent() throws {
        // an unknown mode or a number there does not fail app.json; the engine reads it as "gain"
        let odd = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"soften":true,"loudness_mode":"brickwall","lra":42}"#.utf8))
        XCTAssertEqual(odd.soften, true)
        XCTAssertEqual(odd.normalized().loudness_mode, "gain")
        XCTAssertEqual(odd.lra, 20)                                                     // kept in 1...20
        let wrongType = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"loudness_mode":3,"lra":"x"}"#.utf8))
        XCTAssertEqual(wrongType.loudness_mode, "gain"); XCTAssertEqual(wrongType.lra, 11)
        XCTAssertEqual(try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"lra":-3}"#.utf8)).lra, 1)
        let dyn = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"loudness_mode":"loudnorm_dynamic","lra":7.26}"#.utf8))
        XCTAssertEqual(dyn.loudness_mode, "loudnorm_dynamic")
        XCTAssertEqual(dyn.normalized().lra, 7.3)                                        // to 0.1 LU, as master.py
        var wide = MasterSettings()
        wide.target = -40; wide.ceiling = 2
        XCTAssertEqual(wide.normalized().target, -30); XCTAssertEqual(wide.normalized().ceiling, 0)

        // a master.json from before loudness_mode, lra and bases existed is not out of date against the defaults
        let d = try makeProject("oldmaster")
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-old1.wav"))
        let now = "2026-11-16T10:00:00.000+09:00"
        try #"{"schema_version":1,"created":"\#(now)","file":"master-old1.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":-20.0,"tp":-6.0},"gain_db":6.0,"after":{"i":-14.0,"tp":-1.5},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        XCTAssertNotNil(model.master)
        XCTAssertNil(model.master?.loudness.effective_mode)
        XCTAssertFalse(model.masterOutOfDate)
        model.setMaster { $0.loudness_mode = "loudnorm_dynamic" }
        XCTAssertTrue(model.masterOutOfDate)
        var saved = try JSONDecoder().decode(AppSettingsFile.self, from: Data(contentsOf: d.appendingPathComponent("app.json")))
        XCTAssertEqual(saved.master?.loudness_mode, "loudnorm_dynamic")
        model.setMaster { $0.loudness_mode = "gain"; $0.lra = 11.04 }                   // the same 완성본 as the defaults
        XCTAssertFalse(model.masterOutOfDate)
        saved = try JSONDecoder().decode(AppSettingsFile.self, from: Data(contentsOf: d.appendingPathComponent("app.json")))
        XCTAssertNil(saved.master)
        // the engine's newer loudness fields
        let l = try JSONDecoder().decode(MasterFile.Loudness.self, from: Data(#"{"on":true,"target":-14,"ceiling":-1,"before":{"i":-20,"tp":-6},"gain_db":6,"after":{"i":-14.2,"tp":-1.1},"stopped_by_peak":true,"mode":"loudnorm_dynamic","effective_mode":"loudnorm_dynamic","target_met":false,"lra_before":9.1,"lra_after":7.0}"#.utf8))
        XCTAssertEqual(l.effective_mode, "loudnorm_dynamic"); XCTAssertEqual(l.target_met, false); XCTAssertEqual(l.lra_after, 7.0)
        // codec.json's ceiling suggestion and per-version margin
        let codec = try JSONDecoder().decode(CodecFile.self, from: Data(#"{"recipe":2,"created":"","master_file":"m.wav","sample_rate":48000,"channels":2,"suggested_ceiling":-1.6,"versions":[{"preset":"apple","service":"Apple Music","codec":"AAC","kbps":256,"file":"c.f32","tp":-0.6,"overs":{"samples":0,"count":0,"places":[]},"peak_margin":-0.4}]}"#.utf8))
        XCTAssertEqual(codec.suggested_ceiling, -1.6); XCTAssertEqual(codec.versions.first?.peak_margin, -0.4)
    }

    func testStemsSourceReadsForOldSunoAndLocalSplits() throws {
        // an older stems.json wrote an empty source: it reads, and its stems are not for moving notes
        let legacy = try JSONDecoder().decode(StemsFile.self, from: Data(#"{"schema_version":1,"source":{},"parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true}]}"#.utf8))
        XCTAssertNotNil(legacy.source); XCTAssertNil(legacy.source?.provider)
        let suno = try JSONDecoder().decode(StemsFile.self, from: Data(#"{"source":{"clip_id":"abc","mode":"two"},"parts":[{"part":"vocals","name":"보컬","file":"v.wav","fix":true,"pitch_ok":false}]}"#.utf8))
        XCTAssertEqual(suno.source?.clip_id, "abc"); XCTAssertEqual(suno.parts.first?.pitch_ok, false)

        let d = try makeProject("localstems")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        for part in ["vocals", "other"] {
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/\(part).wav"))
        }
        try #"{"schema_version":1,"parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true}],"source":{}}"#
            .write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.fixableStems.map(\.part), ["vocals"])
        XCTAssertFalse(model.stemPitchable("vocals"))                                    // Suno's (or unknown): no
        // as stems_local.py writes it
        let local = #"""
        {"schema_version":1,"parts":[
          {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"pitch_ok":true,"mag_r":0.9,"drift_ms":0.0,"level_db":-3.1,"silent":false},
          {"part":"other","name":"기타 음원","file":"stems/other.wav","fix":true,"pitch_ok":true,"mag_r":0.8,"drift_ms":0.0,"level_db":-4.0,"silent":false}],
         "leftover_db":-120.0,"source":{"provider":"local-mlx","mode":"vocals","model":"kim-melband","model_sha":"ab","weights_license":"MIT (KimberleyJSN)",
          "sample_locked":true,"raw_residual_rms_db":-60.0,"residual_rms_db":-120.0}}
        """#
        try local.write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        model.flush()
        model.open(d)
        XCTAssertEqual(model.stems?.source?.provider, "local-mlx")
        XCTAssertEqual(model.stems?.source?.sample_locked, true)
        XCTAssertEqual(model.stems?.source?.weights_license, "MIT (KimberleyJSN)")
        XCTAssertEqual(model.stems?.present.map(\.shown), ["보컬", "기타 음원"])          // "other" has its own name
        XCTAssertEqual(model.stemIndex("other"), 1)
        XCTAssertTrue(model.stemPitchable("vocals"))
        XCTAssertFalse(model.stemPitchable("drums"))                                     // not there
        XCTAssertTrue(AppModel.stemCards.contains(.pitch))
        // the session says what is soloed and the open marker's cards
        model.cursor = 0.3
        model.addMark()
        let id = try XCTUnwrap(model.marks.first?.id)
        model.toggleSolo("vocals")
        model.toggleMute("other")
        model.flush()
        let session = try JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: d.appendingPathComponent("session.json")))
        XCTAssertEqual(session.open_mark, id)
        XCTAssertEqual(session.solo_stems, ["vocals"]); XCTAssertEqual(session.muted_stems, ["other"])
        XCTAssertEqual(session.open_mark_chain?.map(\.kind), CardKind.allCases.map(\.rawValue))
    }

    /// Wave A: a local split from either runtime counts as local, research or non-commercial weights are named as
    /// such, the split says how it ran, and stems.json's `backup` (the set kept in stems/.backup) reads back.
    func testLocalSplitResearchWeightsQualityAndBackupRead() throws {
        typealias Source = StemsFile.Source
        XCTAssertTrue(Source(provider: "local-mlx").isLocalSplit)
        XCTAssertTrue(Source(provider: "local-onnx").isLocalSplit)
        XCTAssertFalse(Source(provider: "aftertake-beat", sample_locked: true).isLocalSplit)
        XCTAssertFalse(Source(clip_id: "abc").isLocalSplit)
        for license in ["Research / MUSDB18 (#327)", "MUSDB18-HQ", "research only", "CC-BY-NC-SA-4.0", "Non-Commercial"] {
            XCTAssertTrue(Source(weights_license: license).isResearchWeights, license)
        }
        for license in [nil, "", "MIT", "MIT (KimberleyJSN)", "Apache-2.0"] {
            XCTAssertFalse(Source(weights_license: license).isResearchWeights, license ?? "nil")
        }
        let json = #"""
        {"schema_version":1,"parts":[{"part":"vocals","name":"보컬","file":"stems/vocals-abc123.wav","fix":true}],
         "source":{"provider":"local-onnx","mode":"vocals","weights_license":"MIT","sample_locked":true,
                   "execution_provider":"CPUExecutionProvider","cpu_fallback":true,
                   "quality":"precise","num_overlap":4,"resampler":"ffmpeg-swr"},
         "backup":{"provider":"suno","mode":"twelve","part_count":12,"at":"2026-12-14T10:00:00.000+09:00"}}
        """#
        let file = try JSONDecoder().decode(StemsFile.self, from: Data(json.utf8))
        XCTAssertEqual(file.source?.quality, "precise")
        XCTAssertEqual(file.source?.num_overlap, 4)
        XCTAssertNil(file.source?.shifts)
        XCTAssertEqual(file.source?.resampler, "ffmpeg-swr")
        XCTAssertEqual(file.source?.execution_provider, "CPUExecutionProvider")
        XCTAssertEqual(file.source?.cpu_fallback, true)
        // MLX: no ONNX graph ran; and a split made before the fields were written
        let mlx = try JSONDecoder().decode(Source.self, from: Data(
            #"{"provider":"local-mlx","execution_provider":null,"cpu_fallback":false}"#.utf8))
        XCTAssertNil(mlx.execution_provider)
        XCTAssertEqual(mlx.cpu_fallback, false)
        let old = try JSONDecoder().decode(Source.self, from: Data(#"{"provider":"local-onnx"}"#.utf8))
        XCTAssertNil(old.execution_provider)
        XCTAssertNil(old.cpu_fallback)
        XCTAssertEqual(file.backup, StemsFile.Backup(provider: "suno", mode: "twelve", part_count: 12,
                                                     at: "2026-12-14T10:00:00.000+09:00"))
        let back = try JSONDecoder().decode(StemsFile.self, from: JSONEncoder().encode(file))
        XCTAssertEqual(back, file)
        let none = try JSONDecoder().decode(StemsFile.self, from: Data(#"{"parts":[]}"#.utf8))
        XCTAssertNil(none.backup)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(none), as: UTF8.self).contains("backup"))

        // which runtime a failed split was missing, from the engine's own words
        XCTAssertNotNil(AppModel.missingStemRuntime("✗ 로컬 스템 분리(MLX)를 쓰려면 [ml-mlx] 선택 패키지가 필요합니다"))
        let onnx = try XCTUnwrap(AppModel.missingStemRuntime("✗ ... [ml-onnx] ... (Windows GPU: uv sync --extra ml-win)"))
        XCTAssertTrue(onnx.contains("ml-onnx"))
        XCTAssertNotNil(AppModel.missingStemRuntime("ModuleNotFoundError: No module named 'onnxruntime'"))
        XCTAssertNil(AppModel.missingStemRuntime("✗ 로컬 스템을 합한 결과가 원곡과 일치하지 않아요."))

        // a local split asks first when it would replace Suno's stems or more than two parts
        let d = try makeProject("wave-a-stems")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        for part in ["vocals", "drums", "bass"] {
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"),
                                             to: d.appendingPathComponent("stems/\(part).wav"))
        }
        func write(_ provider: String, _ parts: [String]) throws {
            let entries = parts.map { #"{"part":"\#($0)","name":"\#($0)","file":"stems/\#($0).wav","fix":true}"# }
            try #"{"schema_version":1,"parts":[\#(entries.joined(separator: ","))],"source":{"provider":"\#(provider)"}}"#
                .write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        }
        let model = AppModel()
        XCTAssertEqual(model.stemQuality, "fast")
        model.stemQuality = "best"
        XCTAssertEqual(model.stemQuality, "fast")                                    // only fast or precise
        try write("suno", ["vocals", "drums"])
        model.open(d)
        XCTAssertTrue(model.localSplitReplacesKeptStems)
        try write("local-onnx", ["vocals", "drums"])
        model.flush(); model.open(d)
        XCTAssertFalse(model.localSplitReplacesKeptStems)
        try write("local-mlx", ["vocals", "drums", "bass"])
        model.flush(); model.open(d)
        XCTAssertTrue(model.localSplitReplacesKeptStems)
        XCTAssertTrue(model.stemPitchable("vocals"))                                 // local-mlx, no pitch_ok said
        try write("local-onnx", ["vocals", "drums"])
        model.flush(); model.open(d)
        XCTAssertTrue(model.stemPitchable("vocals"))                                 // and local-onnx the same

        // 4-tier provenance classification & vocal consent gate
        XCTAssertEqual(Source(provider: "local-mlx", model: "kim-melband-roformer", weights_license: "MIT").licenseTier, .datasetNotice)
        XCTAssertEqual(Source(provider: "local-mlx", model: "subroformer", weights_license: "MIT").licenseTier, .datasetNotice)
        XCTAssertEqual(Source(provider: "local-onnx", model: "scnet", weights_license: "MIT").licenseTier, .datasetNotice)
        XCTAssertEqual(Source(provider: "local-onnx", model: "scnet-onnx").licenseTier, .datasetNotice)
        XCTAssertTrue(SongVocalRetake.Split.releasableWeights(Source(provider: "local-mlx", model: "subroformer", license_tier: "dataset_notice")))
        XCTAssertTrue(SongVocalRetake.Split.releasableWeights(Source(provider: "local-onnx", model: "scnet", license_tier: "dataset_notice")))
        XCTAssertEqual(Source(provider: "local-mlx", model: "htdemucs").licenseTier, .authorRestricted)
        XCTAssertEqual(Source(provider: "external", commercial_safe: true).licenseTier, .cleared)
        XCTAssertEqual(Source(provider: "external").licenseTier, .unverified)
        XCTAssertEqual(model.stemFourModel, "subroformer")
        model.stemFourModel = "bogus"
        XCTAssertEqual(model.stemFourModel, "subroformer")
        model.stemFourModel = "scnet"
        XCTAssertEqual(model.stemFourModel, "scnet")
        model.separateLocalStems(mode: "vocals", acceptResearchWeights: false)
        XCTAssertEqual(model.status, "로컬 스템 분리 안내에 동의해야 분리할 수 있어요")
        XCTAssertFalse(model.splittingStems)
    }

    func testTempoFileIsReadAndFollowsTheFile() throws {
        // as beats_map.py writes it (model_sha is not read)
        let json = #"""
        {"schema_version":1,"at":"2026-12-05T10:00:00.000+09:00","audio_sha256":"ff","algorithm":"beat-this","model_sha":null,
         "bpm":92.0,"time_signature":"4/4","key":{"root":9,"mode":"minor","name":"A minor","confidence":0.71},
         "beats":[0.1,0.75,1.4,2.05],"downbeats":[0.1,2.71],
         "bars":[{"bar":1,"start":0.1,"end":2.71,"bpm":92.0},{"bar":2,"start":2.71,"end":5.32,"bpm":null}]}
        """#
        let t = try JSONDecoder().decode(TempoFile.self, from: Data(json.utf8))
        XCTAssertEqual(t.key?.root, 9); XCTAssertEqual(t.key?.mode, "minor"); XCTAssertEqual(t.bars?.last?.bpm, nil)
        let d = try makeProject("tempo")
        try json.write(to: d.appendingPathComponent("tempo.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.tempo?.bpm, 92)
        XCTAssertEqual(model.tempo?.bars?.map(\.bar), [1, 2])
        XCTAssertEqual(model.tempo?.time_signature, "4/4")
        // a new analysis is picked up by the 0.5 s check
        try #"{"schema_version":1,"bpm":120.5,"bars":[{"bar":1,"start":0.0,"end":2.0}]}"#
            .write(to: d.appendingPathComponent("tempo.json"), atomically: true, encoding: .utf8)
        wait { model.tempo?.bpm == 120.5 }
        XCTAssertEqual(model.tempo?.bars?.count, 1)
        // bar numbers stay at least 28 points apart however far out the view is
        XCTAssertEqual(TimelineContentView.barStride(barWidth: 30), 1)
        XCTAssertEqual(TimelineContentView.barStride(barWidth: 10), 4)
        XCTAssertEqual(TimelineContentView.barStride(barWidth: 0), Int.max)
        // another project starts without the old bars
        let other = try makeProject("notempo")
        model.open(other)
        XCTAssertNil(model.tempo)
    }

    func testThePitchCardReadsLenientlyAndStaysWithItsNote() throws {
        // an odd cents / shift_ms is dropped, not a broken marks.json
        let odd = try JSONDecoder().decode(ChainCard.self, from: Data(#"{"kind":"pitch","on":true,"amount":0.75,"cents":"abc","shift_ms":[1]}"#.utf8))
        XCTAssertNil(odd.cents); XCTAssertNil(odd.shift_ms)
        let fine = try JSONDecoder().decode(ChainCard.self, from: Data(#"{"kind":"pitch","on":true,"amount":0.75,"cents":-38,"shift_ms":20}"#.utf8))
        XCTAssertEqual(fine.cents, -38); XCTAssertEqual(fine.shift_ms, 20)
        XCTAssertTrue(fine.isActive)
        XCTAssertFalse(ChainCard(kind: "pitch", on: true, amount: 0.75, cents: 0, shift_ms: 0).isActive)   // moves nothing
        XCTAssertFalse(ChainCard(kind: "pitch", on: true, amount: 0, cents: -38).isActive)
        XCTAssertTrue(ChainCard(kind: "eq", on: true, amount: 0.6).isActive)
        let plain = String(decoding: try JSONEncoder().encode(ChainCard(kind: "eq", on: true, amount: 0.6)), as: UTF8.self)
        XCTAssertFalse(plain.contains("cents")); XCTAssertFalse(plain.contains("shift_ms"))
        let marksJSON = #"{"schema_version":1,"marks":[{"id":"m","start":1,"end":1.2,"kind":"melody","note":"","amount":"normal","keep":["timing"],"status":"open","created":"","updated":"","chain":[{"kind":"pitch","on":true,"amount":0.75,"cents":null,"shift_ms":"x"}]}]}"#
        XCTAssertEqual(try JSONDecoder().decode(MarksFile.self, from: Data(marksJSON.utf8)).marks.first?.chain?.first?.kind, "pitch")
        var shown = Candidate(id: "cards-m", label: "이펙트 수정본", file: "c.wav")
        shown.chain = [fine]
        XCTAssertEqual(shown.shownNote, "음정/박자 -38¢ +20ms 75")

        let d = try makeProject("pitchcard")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/vocals.wav"))
        try #"{"schema_version":1,"parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"pitch_ok":true}],"source":{"provider":"local-mlx","sample_locked":true}}"#
            .write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        let checkup = #"""
        {"schema_version":1,"algorithm":"checkup-v1","at":"","checks":[{"check":"pitch","name":"음정","found":2,"ran":true}],
         "findings":[
          {"id":"pitch-0.2","check":"pitch","scope":"place","start":0.2,"end":0.35,"score":38,"kind":"melody","title":"「하」 음정이 조금 낮음",
           "detail":"A3보다 38센트 낮음","pitch":57,"pitch_part":"vocals","keep":["timing"],
           "chain":[{"kind":"pitch","on":true,"amount":0.75,"cents":38,"shift_ms":0}],
           "msg":{"key":"pitch.low","args":{"word":"하","note":"A3","cents":38,"tuning":0}}},
          {"id":"pitch-0.7","check":"pitch","scope":"place","start":0.7,"end":0.8,"score":40,"kind":"melody","title":"음정이 조금 높음",
           "detail":"B3보다 40센트 높음 (믹스에서 추정)","pitch":59,"pitch_part":"vocals","from_mix":true,
           "msg":{"key":"pitch.high","args":{"note":"B3","cents":40,"tuning":0}}}]}
        """#
        try checkup.write(to: d.appendingPathComponent("checkup.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        let local = try XCTUnwrap(model.shownFindings.first { $0.id == "pitch-0.2" })
        let mixed = try XCTUnwrap(model.shownFindings.first { $0.id == "pitch-0.7" })
        XCTAssertFalse(local.shownDetail.contains("믹스에서 추정"))
        XCTAssertTrue(mixed.shownDetail.hasSuffix(" (믹스에서 추정 — 스템을 나누면 더 정확해요)"))   // why there is no card
        let lid = try XCTUnwrap(model.acceptFinding(local))
        model.renderWork.values.forEach { $0.cancel() }                                   // no engine run in a test
        let lm = try XCTUnwrap(model.marks.first { $0.id == lid })
        XCTAssertEqual(lm.keep, ["timing"])                                               // its note may move
        XCTAssertEqual(lm.stem, "vocals")
        XCTAssertEqual(model.cards(for: lm).last?.kind, "pitch")
        XCTAssertEqual(model.cards(for: lm).last?.cents, 38)
        let mid = try XCTUnwrap(model.acceptFinding(mixed))
        let mm = try XCTUnwrap(model.marks.first { $0.id == mid })
        XCTAssertNil(mm.stem)                                                             // a guess from the mix: whole song
        XCTAssertEqual(mm.keep, ["melody", "timing"])
        XCTAssertEqual(model.cards(for: mm).last, ChainCard(kind: "pitch", on: false, amount: 0.75, cents: 0, shift_ms: 0))
        // the slider range is the engine's
        model.setCard(lid, .pitch, cents: 512, shiftMs: -999, render: false)
        var card = try XCTUnwrap(model.marks.first { $0.id == lid }?.chain?.last)
        XCTAssertEqual(card.cents, 200); XCTAssertEqual(card.shift_ms, -120)
        model.setCard(lid, .pitch, cents: -37.96, render: false)
        card = try XCTUnwrap(model.marks.first { $0.id == lid }?.chain?.last)
        XCTAssertEqual(card.cents, -38); XCTAssertEqual(card.shift_ms, -120)

        // a place found like this note does not take its move: same cards, nothing moved
        let search = #"{"schema_version":1,"searches":[{"mark_id":"\#(lid)","template":[0.2,0.35],"suggestions":[{"id":"\#(lid)@500","start":0.5,"end":0.62,"score":0.9}]},{"mark_id":"\#(lid)","algorithm":"clap-v1","query":"flat vocal","suggestions":[{"id":"\#(lid)@900","start":0.9,"end":0.95,"score":0.5}]}]}"#
        try search.write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        model.flush()
        model.open(d)
        XCTAssertEqual(model.searches.count, 2)
        XCTAssertEqual(model.allSuggestions.map(\.suggestion.id), ["\(lid)@500"])     // one mark, listed once
        let s = try XCTUnwrap(model.suggestions(for: lid).first)
        model.acceptSuggestion(s, from: lid)
        model.renderWork.values.forEach { $0.cancel() }
        let copied = try XCTUnwrap(model.marks.first { $0.start == 0.5 })
        let moved = try XCTUnwrap(copied.chain?.first { $0.kind == "pitch" })
        XCTAssertEqual(moved.on, true); XCTAssertEqual(moved.cents, 0); XCTAssertEqual(moved.shift_ms, 0)
        XCTAssertFalse(moved.isActive)
        XCTAssertEqual(copied.stem, "vocals")
    }

    func testWave4ParitySessionSchedulingAndStemlessNoteTrackSelection() throws {
        // 1. PitchFix decodes engine field names (expected_cents, within_tol, expected_shift_ms, measured_shift_ms)
        let pfJSON = #"{"start":2.0,"end":3.0,"expected_cents":-50.0,"measured_cents":-49.2,"expected_shift_ms":20.0,"measured_shift_ms":19.5,"orig_left_db":-12.3,"within_tol":true}"#
        let pf = try JSONDecoder().decode(PitchFix.self, from: Data(pfJSON.utf8))
        XCTAssertEqual(pf.start, 2.0)
        XCTAssertEqual(pf.end, 3.0)
        XCTAssertEqual(pf.asked_cents, -50.0)
        XCTAssertEqual(pf.measured_cents, -49.2)
        XCTAssertEqual(pf.shift_ms, 20.0)
        XCTAssertEqual(pf.measured_shift_ms, 19.5)
        XCTAssertEqual(pf.orig_left_db, -12.3)
        XCTAssertEqual(pf.kept, true)

        // 2. MasterSettings LRA parity: numeric strings, booleans ignored, half-up rounding matching Python
        let lra725 = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"lra":7.25}"#.utf8)).normalized().lra
        let lra735 = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"lra":7.35}"#.utf8)).normalized().lra
        let lraStr = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"lra":"3.48"}"#.utf8)).normalized().lra
        let lraBool = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"lra":true}"#.utf8)).normalized().lra
        XCTAssertEqual(lra725, 7.3)
        XCTAssertEqual(lra735, 7.4)
        XCTAssertEqual(lraStr, 3.5)
        XCTAssertEqual(lraBool, 11.0)

        // 3. Stemless song with multiple melody tracks can switch tracks via selectNoteTrack
        let d = try makeProject("stemless_midi")
        try #"{"schema_version":1,"hop":0.01,"tracks":[{"part":"keyboard","name":"건반","source":"midi","notes":[{"s":0.1,"e":0.4,"pitch":60}]},{"part":"bass","name":"베이스","source":"midi","notes":[{"s":0.2,"e":0.5,"pitch":40}]}]}"#
            .write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.notePart, "keyboard")
        model.selectNoteTrack("bass")
        XCTAssertEqual(model.notePart, "bass")
        XCTAssertEqual(model.noteTrack?.part, "bass")

        // 4. Solo/mute from original and card slider changes on open mark schedule session.json automatically
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/vocals.wav"))
        try #"{"schema_version":1,"at":"2026-12-06T00:00:00Z","parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true}]}"#
            .write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        model.open(d)
        model.cursor = 0.2
        model.addMark()
        let markID = try XCTUnwrap(model.marks.first?.id)
        model.setCard(markID, .deess, on: true, amount: 0.72, render: false)
        model.toggleSolo("vocals")
        wait {
            guard let s = try? JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: d.appendingPathComponent("session.json"))) else { return false }
            let deess = s.open_mark_chain?.first(where: { $0.kind == "deess" })
            return s.solo_stems == ["vocals"] && deess?.on == true && deess?.amount == 0.72
        }

        // 5. Opening another project prevents an in-flight bad stem load in the old project from overwriting status
        let broken = try makeProject("broken_stems")
        try FileManager.default.createDirectory(at: broken.appendingPathComponent("stems"), withIntermediateDirectories: true)
        try Data("not-a-wav".utf8).write(to: broken.appendingPathComponent("stems/vocals.wav"))
        try #"{"schema_version":1,"at":"old","parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true}]}"#
            .write(to: broken.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        model.open(broken)
        let fresh = try makeProject("fresh_clean")
        model.open(fresh)
        model.status = "깨끗한 프로젝트"
        let exp = expectation(description: "wait background stem load")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)
        XCTAssertEqual(model.status, "깨끗한 프로젝트")
        model.flush()
    }

    @MainActor
    func testWave3AudioQualityModelsDecodeFormantTruePeakLimitAndDiagnostics() throws {
        // true_peak_limit decodes cleanly and normalizes without falling back to gain
        let lim = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"loudness_mode":"true_peak_limit","target":-14,"ceiling":-1}"#.utf8))
        XCTAssertEqual(lim.normalized().loudness_mode, "true_peak_limit")

        // MasterFile decodes max_gr_db & diagnostics leniently
        let masterJSON = #"{"file":"master-tp.wav","created":"2026-12-06","duration":3.0,"inputs":{"fixes":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14,"ceiling":-1,"loudness_mode":"true_peak_limit","lra":11}},"changed":[],"loudness":{"on":true,"target":-14,"ceiling":-1,"before":{"i":-18,"tp":-2},"gain_db":4,"after":{"i":-14,"tp":-1},"stopped_by_peak":false,"mode":"true_peak_limit","effective_mode":"true_peak_limit","target_met":true,"max_gr_db":3.4},"diagnostics":{"true_peak_4x_db":-1.02,"crest_db":9.5,"plr_db":13.0,"low_corr":0.92,"clip_runs":0},"warnings":[]}"#
        let decoded = try JSONDecoder().decode(MasterFile.self, from: Data(masterJSON.utf8))
        XCTAssertEqual(decoded.loudness.max_gr_db, 3.4)
        XCTAssertEqual(decoded.diagnostics?.true_peak_4x_db, -1.02)
        XCTAssertEqual(decoded.diagnostics?.low_corr, 0.92)
        XCTAssertEqual(decoded.diagnostics?.clip_runs, 0)

        // ChainCard preserves formant toggle through JSON encode/decode
        let card = try JSONDecoder().decode(ChainCard.self, from: Data(#"{"kind":"pitch","on":true,"amount":1.0,"cents":-35,"shift_ms":0,"formant":false}"#.utf8))
        XCTAssertEqual(card.formant, false)
        let encoded = try JSONEncoder().encode(card)
        XCTAssertEqual(try JSONDecoder().decode(ChainCard.self, from: encoded).formant, false)

        // Round 3: polish toggle defaults false for legacy files, decodes true, and defaultChain populates .dyneq & .warmth
        let pol = try JSONDecoder().decode(MasterSettings.self, from: Data(#"{"polish":true}"#.utf8))
        XCTAssertTrue(pol.polish)
        XCTAssertFalse(MasterSettings().polish)
        let sampleMark = Mark(id: "m_r3", start: 1.0, end: 2.0, kind: .noise, note: "", amount: .normal, keep: [], status: "open", created: "", updated: "")
        let defChain = AppModel.defaultChain(for: sampleMark)
        XCTAssertEqual(defChain.first { $0.kind == "dyneq" }?.amount, 0.3)
        XCTAssertEqual(defChain.first { $0.kind == "warmth" }?.amount, 0.25)
        XCTAssertEqual(defChain.first { $0.kind == "warmth" }?.on, false)
    }

    @MainActor
    func testMasterOutOfDateDetectsSourceAudioShaChange() throws {
        let d = try makeProject("shachange")
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-s1.wav"))
        // Legacy master without audio_sha256 stays current even if project.json has audio_sha256
        try #"{"schema_version":1,"title":"t","slug":"shachange","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":1.0,"audio_sha256":"sha-v1"}"#
            .write(to: d.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        try #"{"schema_version":1,"created":"2026-12-07T10:00:00.000+09:00","file":"master-s1.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":-20.0,"tp":-6.0},"gain_db":5.0,"after":{"i":-15.0,"tp":-1.0},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(Player.masterSlot) }
        XCTAssertFalse(model.masterOutOfDate)

        // Matching audio_sha256 stays current; mismatch marks masterOutOfDate = true
        try #"{"schema_version":1,"created":"2026-12-07T10:00:00.000+09:00","file":"master-s1.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0},"audio_sha256":"sha-v1"},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":-20.0,"tp":-6.0},"gain_db":5.0,"after":{"i":-15.0,"tp":-1.0},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        model.open(d)
        wait { model.loadedSlots.contains(Player.masterSlot) }
        XCTAssertFalse(model.masterOutOfDate)

        try #"{"schema_version":1,"title":"t","slug":"shachange","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":1.0,"audio_sha256":"sha-v2"}"#
            .write(to: d.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        model.open(d)
        wait { model.loadedSlots.contains(Player.masterSlot) }
        XCTAssertTrue(model.masterOutOfDate)
    }

    @MainActor
    func testMCPStatusReadsReceiptAndMarksSeen() throws {
        let d = try makeProject("mcpcheck")
        let model = AppModel()
        model.open(d)
        model.addMark()
        let markID = try XCTUnwrap(model.marks.first?.id)
        model.request(markID)
        let mark = try XCTUnwrap(model.marks.first)

        let mcpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mcpDir, withIntermediateDirectories: true)
        dirs.append(mcpDir)
        let mcpURL = mcpDir.appendingPathComponent("mcp_seen.json")

        let now = Date()
        let future = ISO.formatter.string(from: now.addingTimeInterval(5))
        let freshJSON = #"{"schema_version":1,"last_seen":"\#(ISO.now())","last_tool":"get_requests","profile":"full","project_requests_seen":{"mcpcheck":"\#(future)"}}"#
        try Data(freshJSON.utf8).write(to: mcpURL)
        model.refreshEnvironmentStatus(force: true, mcpURL: mcpURL)
        if case .connected(_, let prof) = model.mcpStatus {
            XCTAssertEqual(prof, "full")
        } else {
            XCTFail("Expected .connected, got \(model.mcpStatus)")
        }
        XCTAssertTrue(model.hasSeenMCP)
        XCTAssertTrue(model.markRequestSeenByAI(mark))

        let oldTS = ISO.formatter.string(from: now.addingTimeInterval(-3600))
        let staleJSON = #"{"schema_version":1,"last_seen":"\#(oldTS)","last_tool":"get_requests","profile":"core","project_requests_seen":{"mcpcheck":"\#(oldTS)"}}"#
        try Data(staleJSON.utf8).write(to: mcpURL)
        model.refreshEnvironmentStatus(force: true, mcpURL: mcpURL)
        if case .seenBefore(_, let prof) = model.mcpStatus {
            XCTAssertEqual(prof, "core")
        } else {
            XCTFail("Expected .seenBefore, got \(model.mcpStatus)")
        }
        XCTAssertFalse(model.markRequestSeenByAI(mark))

        try FileManager.default.removeItem(at: mcpURL)
        model.refreshEnvironmentStatus(force: true, mcpURL: mcpURL)
        XCTAssertEqual(model.mcpStatus, .notConnected)
        XCTAssertFalse(model.hasSeenMCP)
    }

    @MainActor
    func testUniqueProjectSlugDuplicateExtractionAndErrorState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ss-slugs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("my-song"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("my-song-2"), withIntermediateDirectories: true)
        dirs.append(root)

        XCTAssertEqual(AppModel.uniqueProjectSlug(base: "my-song", in: root), "my-song-3")

        let koOut = "✗ 이미 있는 프로젝트예요: /tmp/projects/Song (Remix) (다시 가져오려면 --force. 마커와 수정본은 남겨요)"
        let enOut = "✗ The project already exists: /tmp/projects/Song (Remix) (use --force to import again; markers and fixes are kept)"
        let jaOut = "✗ プロジェクトはすでにあります: /tmp/projects/Song (Remix)（もう一度取り込むには --force。マークと修正版は残ります）"
        let zhOut = "✗ 项目已存在：/tmp/projects/Song (Remix)（要重新导入请用 --force，标记和修复版会保留）"
        for out in [koOut, enOut, jaOut, zhOut] {
            XCTAssertEqual(AppModel.extractDuplicateProjectURL(from: out)?.path, "/tmp/projects/Song (Remix)")
        }

        let model = AppModel()
        model.presentError(title: "오류 제목", summary: "요약 메시지", detail: "세부 로그\n")
        XCTAssertEqual(model.activeError?.title, "오류 제목")
        XCTAssertEqual(model.activeError?.detail, "세부 로그")
        XCTAssertEqual(model.status, "요약 메시지")
        XCTAssertEqual(model.toastText, "")

        model.status = "새 상태"
        XCTAssertEqual(model.toastText, "새 상태")

        model.dismissError()
        XCTAssertNil(model.activeError)
    }

    @MainActor
    func testDroppedUnsupportedFileShowsPersistentError() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        dirs.append(tmpDir)
        let txt = tmpDir.appendingPathComponent("notes.txt")
        try "hello".write(to: txt, atomically: true, encoding: .utf8)

        let model = AppModel()
        model.handleDroppedURL(txt)
        XCTAssertNotNil(model.activeError)
        XCTAssertEqual(model.activeError?.title, String(localized: "가져올 수 없는 파일이에요"))
    }

    func testSongUndoCoversKindClearBandResetCardsChooseDragAndDismissFinding() throws {
        func step(_ undo: UndoManager, _ body: () -> Void) {
            undo.beginUndoGrouping()
            body()
            undo.endUndoGrouping()
        }

        let d = try makeProject("song-undo")
        let id = "m1"
        try #"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.5,"fmin":1000,"fmax":3000,"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#
            .write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        try writeCandidates(d, [("c1", 1, id)])
        let model = AppModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.open(d)
        wait { model.loadedSlots.contains(0) }
        model.selectMark(id)

        // setKind undo/redo
        step(undo) { model.setKind(id, .melody) }
        XCTAssertTrue(model.canUndo)
        XCTAssertEqual(model.marks.first?.kind, .melody)
        model.performUndo()
        XCTAssertEqual(model.marks.first?.kind, .noise)
        undo.redo()
        XCTAssertEqual(model.marks.first?.kind, .melody)

        // clearBand undo/redo
        step(undo) { model.clearBand(id) }
        XCTAssertNil(model.marks.first?.fmin)
        XCTAssertNil(model.marks.first?.fmax)
        model.performUndo()
        XCTAssertEqual(model.marks.first?.fmin, 1000.0)
        XCTAssertEqual(model.marks.first?.fmax, 3000.0)
        undo.redo()
        XCTAssertNil(model.marks.first?.fmin)

        // resetCards undo
        model.setCard(id, .deess, on: true, amount: 0.7, render: false)
        XCTAssertNotNil(model.marks.first?.chain)
        step(undo) { model.resetCards(id) }
        XCTAssertNil(model.marks.first?.chain)
        model.performUndo()
        XCTAssertEqual(model.marks.first?.chain?.first { $0.kind == CardKind.deess.rawValue }?.amount, 0.7)

        // choose + reopen undo
        let cand = try XCTUnwrap(model.candidates.first { $0.id == "c1" })
        step(undo) { model.choose(cand, for: id) }
        XCTAssertEqual(model.marks.first?.status, "resolved")
        XCTAssertEqual(model.marks.first?.chosen_candidate_id, "c1")
        step(undo) { model.reopen(id) }
        XCTAssertEqual(model.marks.first?.status, "open")
        XCTAssertNil(model.marks.first?.chosen_candidate_id)
        model.performUndo()
        XCTAssertEqual(model.marks.first?.status, "resolved")
        XCTAssertEqual(model.marks.first?.chosen_candidate_id, "c1")
        model.performUndo()
        XCTAssertEqual(model.marks.first?.status, "open")
        XCTAssertNil(model.marks.first?.chosen_candidate_id)

        // nudgeSelectedMark + dragMark undo
        let s0 = try XCTUnwrap(model.marks.first?.start)
        step(undo) { model.nudgeSelectedMark(0.1) }
        XCTAssertEqual(try XCTUnwrap(model.marks.first?.start), s0 + 0.1, accuracy: 1e-6)
        model.performUndo()
        XCTAssertEqual(try XCTUnwrap(model.marks.first?.start), s0, accuracy: 1e-6)

        step(undo) {
            model.beginMarkDrag(id)
            model.moveMark(id, to: s0 + 0.25)
            model.endMarkDrag(id)
        }
        XCTAssertEqual(try XCTUnwrap(model.marks.first?.start), s0 + 0.25, accuracy: 1e-6)
        model.performUndo()
        XCTAssertEqual(try XCTUnwrap(model.marks.first?.start), s0, accuracy: 1e-6)

        // dismissFinding + resetDismissedFindings undo
        let f = Finding(id: "sib-1", check: "sibilance", scope: "place", start: 0.1, end: 0.3,
                          fmin: nil, fmax: nil, score: nil, kind: .noise, title: "치찰음", detail: "detail", chain: nil)
        step(undo) { model.dismissFinding(f) }
        XCTAssertTrue(model.dismissedFindings.contains("sib-1"))
        model.performUndo()
        XCTAssertFalse(model.dismissedFindings.contains("sib-1"))
        step(undo) { model.dismissFinding(f) }
        step(undo) { model.resetDismissedFindings() }
        XCTAssertTrue(model.dismissedFindings.isEmpty)
        model.performUndo()
        XCTAssertTrue(model.dismissedFindings.contains("sib-1"))

        // deleteMark -> subsequent field edit -> undoDelete() preserves newer field undo
        model.selection = 0.6...0.8
        model.selectionBand = nil
        model.addMark()
        let id2 = try XCTUnwrap(model.marks.last?.id)
        let origKind2 = try XCTUnwrap(model.marks.first { $0.id == id2 }?.kind)
        step(undo) { model.deleteMark(id) }
        XCTAssertNotNil(model.deletedMark)
        step(undo) { model.setKind(id2, .ending) }
        XCTAssertEqual(model.deletedMark?.commandZ, false)
        model.undoDelete()
        XCTAssertTrue(model.marks.contains { $0.id == id })
        XCTAssertTrue(model.canUndo)
        XCTAssertEqual(undo.undoActionName, String(localized: "마커 유형 변경"))
        model.performUndo()
        XCTAssertEqual(model.marks.first { $0.id == id2 }?.kind, origKind2)
    }

    func testStaleChosenMarkTrackedOnMoveAndClearedOnRenderOrReopen() throws {
        let d = try makeProject("stale-fix")
        let id = "m1"
        let cardCandID = "cards-\(id)"
        try #"{"schema_version":1,"marks":[{"id":"m1","start":0.1,"end":0.4,"fmin":800,"fmax":2500,"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"open","created":"","updated":""}]}"#
            .write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        try writeCandidates(d, [(cardCandID, 1, id)])
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }
        model.selectMark(id)

        let cand = try XCTUnwrap(model.candidates.first { $0.id == cardCandID })

        model.choose(cand, for: id)
        XCTAssertTrue(model.staleChosenMarks.isEmpty)

        // Moving mark flags chosen card fix as stale
        model.nudgeSelectedMark(0.1)
        XCTAssertTrue(model.staleChosenMarks.contains(id))
        XCTAssertEqual(model.staleChosenMarkNumbers, [1])

        // Completing a render clears stale flag
        model.renderFinished(id, ok: true, text: "")
        XCTAssertFalse(model.staleChosenMarks.contains(id))
        XCTAssertTrue(model.staleChosenMarkNumbers.isEmpty)

        // Resizing mark flags stale again, reopening clears it
        model.updateMark(id) { $0.end += 0.1 }
        XCTAssertTrue(model.staleChosenMarks.contains(id))
        model.reopen(id)
        XCTAssertFalse(model.staleChosenMarks.contains(id))

        // Clearing band on chosen card fix flags stale, choosing original clears it
        model.choose(cand, for: id)
        model.clearBand(id)
        XCTAssertTrue(model.staleChosenMarks.contains(id))
        model.choose(nil, for: id)
        XCTAssertFalse(model.staleChosenMarks.contains(id))
    }

    func testStemImportArgsIncludesSampleLockedAndProvenanceOptions() {
        let urls = [
            URL(fileURLWithPath: "/tmp/-vocals.wav"),
            URL(fileURLWithPath: "/tmp/instrumental.wav"),
        ]

        // Default: no external metadata flags added, double-dash precedes file paths
        let basic = AppModel.stemImportArgs(projectPath: "/tmp/proj", urls: urls)
        XCTAssertEqual(basic, [
            "import", "--json", "--attach-to", "/tmp/proj", "--stems-only",
            "--", "/tmp/-vocals.wav", "/tmp/instrumental.wav",
        ])

        // Sample-locked without explicit provider defaults provider=external and trims tool/URL whitespace
        let sampleLocked = AppModel.stemImportArgs(
            projectPath: "/tmp/proj",
            urls: urls,
            options: AppModel.StemImportOptions(
                sampleLocked: true,
                provider: "  ",
                tool: "  Logic Pro  ",
                termsURL: " https://example.com/terms\n",
                commercialCleared: true
            )
        )
        XCTAssertEqual(sampleLocked, [
            "import", "--json", "--attach-to", "/tmp/proj", "--stems-only",
            "--provider", "external",
            "--tool", "Logic Pro",
            "--terms-url", "https://example.com/terms",
            "--commercial-cleared",
            "--sample-locked",
            "--", "/tmp/-vocals.wav", "/tmp/instrumental.wav",
        ])

        // Explicit provider overrides default
        let explicit = AppModel.stemImportArgs(
            projectPath: "/tmp/proj",
            urls: urls,
            options: AppModel.StemImportOptions(sampleLocked: false, provider: "suno", tool: nil, termsURL: nil, commercialCleared: false)
        )
        XCTAssertEqual(explicit, [
            "import", "--json", "--attach-to", "/tmp/proj", "--stems-only",
            "--provider", "suno",
            "--", "/tmp/-vocals.wav", "/tmp/instrumental.wav",
        ])
    }

    func testNoticeDocumentsReadableFromRepoFallback() throws {
        let notices = try XCTUnwrap(Paths.loadNoticeText("THIRD_PARTY_NOTICES.md"))
        XCTAssertTrue(notices.contains("Kim MelBand RoFormer"))
        XCTAssertTrue(notices.contains("dataset_notice"))
        let license = try XCTUnwrap(Paths.loadNoticeText("LICENSE"))
        XCTAssertTrue(license.contains("MIT License"))
    }

    @MainActor
    func testAppAppearanceResolutionAndSwitching() {
        XCTAssertNil(AppModel.resolveNSAppearance(for: .system, envOverride: nil))
        XCTAssertEqual(AppModel.resolveNSAppearance(for: .light, envOverride: nil)?.name, .aqua)
        XCTAssertEqual(AppModel.resolveNSAppearance(for: .dark, envOverride: nil)?.name, .darkAqua)
        XCTAssertEqual(AppModel.resolveNSAppearance(for: .light, envOverride: "dark")?.name, .darkAqua)
        XCTAssertEqual(AppModel.resolveNSAppearance(for: .dark, envOverride: "light")?.name, .aqua)

        let model = AppModel()
        model.appearance = .dark
        XCTAssertEqual(model.appearance, .dark)
        model.appearance = .light
        XCTAssertEqual(model.appearance, .light)
        model.appearance = .system
        XCTAssertEqual(model.appearance, .system)
    }

    @MainActor
    func testMasterAndCodecNewPeakAndSummaryFieldsDecodeAndListenAround() throws {
        let masterJSON = """
        {
          "schema_version": 1,
          "file": "master-1.wav",
          "created": "2026-12-28T00:00:00Z",
          "duration": 10.0,
          "sample_rate": 48000,
          "loudness": {
            "on": true, "mode": "true_peak_limit", "effective_mode": "true_peak_limit",
            "target": -14.0, "ceiling": -1.0,
            "before": {"i": -18.0, "tp": -2.0}, "after": {"i": -14.0, "tp": -1.0},
            "gain_db": 4.0, "stopped_by_peak": false, "target_met": true,
            "max_gr_db": 2.3, "max_gr_time_s": 4.5,
            "gr_peaks": [{"at": 4.5, "db": 2.3}, {"at": 8.1, "db": 1.7}]
          },
          "diagnostics": {"peak_time_s": 4.5, "clip_runs": 0},
          "changed": [],
          "warnings": [],
          "inputs": {"fixes": [], "settings": {"denoise": false, "soften": false, "loudness": true, "target": -14.0, "ceiling": -1.0}}
        }
        """
        let master = try JSONDecoder().decode(MasterFile.self, from: Data(masterJSON.utf8))
        XCTAssertEqual(master.loudness.max_gr_time_s, 4.5)
        XCTAssertEqual(master.loudness.gr_peaks?.first?.at, 4.5)
        XCTAssertEqual(master.loudness.gr_peaks?.first?.db, 2.3)
        XCTAssertEqual(master.diagnostics?.peak_time_s, 4.5)

        let codecJSON = """
        {
          "schema_version": 1, "recipe": 3, "master_file": "master-1.wav", "created": "2026-12-28T00:00:00Z",
          "sample_rate": 48000, "channels": 2,
          "master_tp": -1.0, "suggested_ceiling": -1.8,
          "previous_summary": {"master_file": "master-0.wav", "ceiling": -0.5, "worst_tp": 0.4, "over_ceiling_count": 1, "overs_samples": 0},
          "versions": [{
            "preset": "apple", "service": "Apple Music", "codec": "AAC", "kbps": 256, "file": "codec-apple.f32",
            "tp": -0.2, "peak_margin": -0.8, "peak_time_s": 3.2,
            "overs": {"samples": 0, "count": 0, "places": []},
            "tp_peaks": [{"at": 3.2, "tp": -0.2}]
          }]
        }
        """
        let codec = try JSONDecoder().decode(CodecFile.self, from: Data(codecJSON.utf8))
        XCTAssertEqual(codec.versions[0].peak_time_s, 3.2)
        XCTAssertEqual(codec.versions[0].tp_peaks?.first?.at, 3.2)
        XCTAssertEqual(codec.versions[0].tp_peaks?.first?.tp, -0.2)
        XCTAssertEqual(codec.previous_summary?.worst_tp, 0.4)
        let line = try XCTUnwrap(CodecBlock.previousSummaryLine(codec, currentCeiling: -1.0))
        XCTAssertTrue(line.contains("-0.5") && line.contains("-1.0") && line.contains("0.4") && line.contains("-0.2"))

        // Verify listenMaster(around:) clamps and sets a 2 s loop on the master slot.
        let d = try makeProject("listen-master-around")
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-1.wav"))
        try JSONSerialization.data(withJSONObject: try JSONSerialization.jsonObject(with: Data(masterJSON.utf8))).write(to: d.appendingPathComponent("master.json"))
        model.reloadMaster()
        wait { model.loadedSlots.contains(Player.masterSlot) }
        model.listenMaster(around: 0.2)
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        XCTAssertTrue(model.looping)
        XCTAssertEqual(model.selection?.lowerBound ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(model.selection?.upperBound ?? 0, 0.5)

        // P1-05: Fmt.time/cs/clock must not overflow on corrupt timestamps (1e20, infinity, nan).
        XCTAssertEqual(Fmt.time(1e20), "60000:00.0")
        XCTAssertEqual(Fmt.time(.infinity), "0:00.0")
        XCTAssertEqual(Fmt.time(.nan), "0:00.0")
        XCTAssertEqual(Fmt.cs(1e20), "60000:00.00")
        XCTAssertEqual(Fmt.clock(.infinity), "0:00")
    }
}
