import AppKit
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// The timeline's groups that fold (2026-12-13): the open marker's fixed versions, the spectrogram, 음표 and the
/// instruments; the pinned lanes that leave when the song has nothing for them; the header column's icons.
@MainActor
final class TimelineFoldTests: ProjectTestCase {
    private typealias L = TimelineLayout

    private func layout(_ size: CGSize, takes: Int, stems: Int = 0, notes: Int = 0, notesFolded: Bool = false,
                        stemsFolded: Bool = false, spectrum: Bool = true) -> TimelineLayout {
        TimelineLayout(bounds: CGRect(origin: .zero, size: size), showSpectrum: spectrum, stemCount: stems,
                       gutter: L.gutterStems, noteRows: notes, takeCount: takes, pairedSpectrum: spectrum && takes > 0,
                       notesFolded: notesFolded, stemsFolded: stemsFolded)
    }

    // MARK: layout

    func testFoldedFixedVersionsLeaveOneLaneAndGiveTheirRoomToTheSpectrogram() {
        // the window of the screenshot that started this: seven fixed versions against one
        let big = CGSize(width: 1914, height: 1158)
        let seven = layout(big, takes: 7), one = layout(big, takes: 1)
        XCTAssertEqual(one.takeRect(0).minY, one.takeHeaderRect.maxY)
        XCTAssertEqual(one.diffRect.minY, one.takeRect(0).maxY)             // 차이 right under the one lane
        XCTAssertEqual(one.diffRect.height, L.diffRow)
        XCTAssertEqual(seven.spectro.minY - one.spectro.minY, 6 * L.takeRow)   // 240 points higher
        // a laptop-sized window (detail stage: 120 overview + 52 ruler/markers + 24 sections + 38 lyrics + 136 wave = 370):
        // seven takes leave 116pt -> clamped to 224pt pair (112 each); one take leaves 356pt (178 each)
        let small = CGSize(width: 1440, height: 850)
        XCTAssertEqual(layout(small, takes: 7).spectroLanes.map(\.height), [112, 112])
        XCTAssertEqual(layout(small, takes: 1).spectroLanes.map(\.height), [178, 178])
        // with 음표 and the instruments open under it, their strip stays at the bottom
        XCTAssertEqual(layout(small, takes: 1, stems: 4, notes: 16).spectroLanes.map(\.height), [161, 161])
    }

    func testFoldedNotesAndStemsAreOneRowEachAndInViewAtAnOpenMarker() {
        let size = CGSize(width: 1440, height: 850)
        let folded = layout(size, takes: 1, notesFolded: true, stemsFolded: true)
        XCTAssertEqual(folded.notesFoldLane.height, L.groupHeader)
        XCTAssertEqual(folded.stemsFoldLane.height, 28)
        XCTAssertEqual(folded.notesLane, .zero)
        XCTAssertEqual(folded.stemsLane, .zero)
        // under the spectrogram, one after the other, and the spectrogram leaves room for the rows themselves
        XCTAssertEqual(folded.notesFoldLane.minY, folded.spectro.maxY)
        XCTAssertEqual(folded.stemsFoldLane.minY, folded.notesFoldLane.maxY)
        XCTAssertEqual(folded.contentBottom, folded.stemsFoldLane.maxY)
        XCTAssertEqual(folded.stemsFoldLane.maxY, size.height)
        XCTAssertEqual(folded.maxScrollY, 0)                                // no scrolling to see them
        // one folded, the other open: the strip that says "more below", as before
        let half = layout(size, takes: 1, stems: 4, notesFolded: true)
        XCTAssertEqual(half.notesFoldLane.height, 28)
        XCTAssertEqual(half.stemsHeaderRect.minY, half.notesFoldLane.maxY)
        XCTAssertEqual(half.spectro.maxY, size.height - 34)
        XCTAssertEqual(half.contentBottom, half.stemsLane.maxY)
        // no marker open: the rows keep their place between 원본 and the spectrogram
        let plain = layout(size, takes: 0, notesFolded: true, stemsFolded: true)
        XCTAssertEqual(plain.notesFoldLane.minY, plain.wave.maxY)
        XCTAssertEqual(plain.stemsFoldLane.minY, plain.notesFoldLane.maxY)
        XCTAssertEqual(plain.spectro.minY, plain.stemsFoldLane.maxY)
        XCTAssertEqual(plain.spectro.maxY, size.height)
        // a song with neither has neither row
        let none = layout(size, takes: 1)
        XCTAssertEqual(none.notesFoldLane, .zero)
        XCTAssertEqual(none.stemsFoldLane, .zero)
        XCTAssertEqual(none.headerRect(.notes), .zero)
        XCTAssertEqual(none.headerRect(.stems), .zero)
    }

    func testPinnedLanesWithNothingToShowTakeNoRoom() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 700)
        let full = TimelineLayout(bounds: bounds, showSpectrum: false)
        XCTAssertEqual(full.pinnedHeight, L.pinned)
        XCTAssertEqual(full.sectionsLane.minY, L.pinned)
        XCTAssertEqual(full.lyricsLane.minY, L.pinned + L.sections)
        XCTAssertEqual(full.wave.minY, L.pinned + L.sections + L.lyrics)
        // no section names: lyrics and wave move up directly under pinned markers
        let noSections = TimelineLayout(bounds: bounds, showSpectrum: false, hasSections: false)
        XCTAssertEqual(noSections.sectionsLane.height, 0)
        XCTAssertEqual(noSections.markersLane.minY, L.overview + L.ruler)
        XCTAssertEqual(noSections.lyricsLane.minY, L.pinned)
        XCTAssertEqual(noSections.wave.minY, L.pinned + L.lyrics)
        // no lyrics either: only overview, ruler and markers sit above wave
        let bare = TimelineLayout(bounds: bounds, showSpectrum: false, hasSections: false, hasLyrics: false)
        XCTAssertEqual(bare.pinnedHeight, L.pinned)
        XCTAssertEqual(bare.lyricsLane.height, 0)
        XCTAssertEqual(bare.lyricsLane.maxY, L.pinned)
        XCTAssertEqual(bare.wave.minY, L.pinned)
        // the room goes to the lanes under them
        XCTAssertEqual(bare.spectroFoldLane.minY, bare.wave.maxY)
        XCTAssertEqual(full.wave.height, L.waveMax)
        XCTAssertEqual(bare.wave.height, L.waveMax)
    }

    func testGroupHeadersAreTheHeaderColumnsCellFoldedAndOpen() {
        let size = CGSize(width: 1440, height: 850)
        let open = layout(size, takes: 3, stems: 4, notes: 16)
        let shut = layout(size, takes: 1, notesFolded: true, stemsFolded: true, spectrum: false)
        for l in [open, shut] {
            XCTAssertEqual(l.headerRect(.takes), CGRect(x: 0, y: l.takeHeaderRect.minY, width: L.gutterStems, height: 36))
            for g in [L.Group.spectrum, .notes, .stems] {
                XCTAssertEqual(l.headerRect(g).height, 28)
                XCTAssertEqual(l.headerRect(g).minX, 0)
                XCTAssertEqual(l.headerRect(g).width, L.gutterStems)
            }
        }
        XCTAssertEqual(open.headerRect(.spectrum).minY, open.spectro.minY)        // the top of the open lane's cell
        XCTAssertEqual(open.headerRect(.notes).minY, open.notesLane.minY)
        XCTAssertEqual(open.headerRect(.stems).maxY, open.stemsLane.minY)         // the strip over the rows
        XCTAssertEqual(shut.headerRect(.spectrum).minY, shut.spectroFoldLane.minY)
        XCTAssertEqual(shut.headerRect(.notes).minY, shut.notesFoldLane.minY)
        XCTAssertEqual(shut.headerRect(.stems).minY, shut.stemsFoldLane.minY)
        XCTAssertFalse(open.headerIsRow(.spectrum))
        XCTAssertTrue(shut.headerIsRow(.spectrum))
        // no marker open: no fixed versions' header
        XCTAssertEqual(layout(size, takes: 0).headerRect(.takes), .zero)
        // closed detail stage has none of the groups
        let closed = TimelineLayout(bounds: CGRect(origin: .zero, size: size), showSpectrum: false, detailOpen: false)
        for g in L.Group.allCases { XCTAssertEqual(closed.headerRect(g), .zero) }
    }

    // MARK: the icons

    func testEveryLaneIconIsASymbolThisMacHas() {
        let names = TimelineContentView.LaneIcon.allCases.compactMap(\.symbol)
        XCTAssertEqual(names.count, 10)                                     // the spectrogram's is drawn by hand
        XCTAssertEqual(Set(names).count, 10)
        XCTAssertNil(TimelineContentView.LaneIcon.spectrum.symbol)
        for name in names + ["speaker.wave.2.fill"] {
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), name)
        }
    }

    // MARK: the fixed versions' fold

    /// A song with markers that have 3, 4, 1 and no fixed versions.
    private func foldProject(_ name: String) throws -> URL {
        let d = try makeProject(name)
        try writeMarks(d, [markRow("m3", 0.10, 0.20), markRow("m4", 0.30, 0.40), markRow("m1", 0.50, 0.60), markRow("m0", 0.70, 0.80)])
        try writeFixes(d, fixes())
        return d
    }

    private func fixes(extra: [(id: String, number: Int?, mark: String?)] = []) -> [(id: String, number: Int?, mark: String?)] {
        [("a1", 1, "m3"), ("a2", 2, "m3"), ("a3", 3, "m3"),
         ("b1", 1, "m4"), ("b2", 2, "m4"), ("b3", 3, "m4"), ("b4", 4, "m4"),
         ("c1", 1, "m1")] + extra
    }

    func testAMarkerWithFourFixedVersionsOpensFoldedAndTheHandSetChoiceStays() throws {
        let d = try foldProject("foldrule")
        let model = AppModel()
        model.open(d)
        XCTAssertFalse(model.takesFolded)
        XCTAssertFalse(model.canFoldTakes)                                  // no marker open
        model.selectMark("m3")
        XCTAssertFalse(model.takesFolded)                                   // three: all shown
        XCTAssertTrue(model.canFoldTakes)
        model.selectMark("m4")
        XCTAssertTrue(model.takesFolded)                                    // four: folded
        model.setTakesFolded(false)
        XCTAssertFalse(model.takesFolded)
        model.selectMark("m3")
        model.toggleTakesFold()
        XCTAssertTrue(model.takesFolded)                                    // folded by hand
        model.selectMark("m4")
        XCTAssertFalse(model.takesFolded)                                   // each marker keeps its own
        model.selectMark(nil)
        XCTAssertFalse(model.takesFolded)
        model.selectMark("m3")
        XCTAssertTrue(model.takesFolded)
        XCTAssertEqual(model.takeFoldChoice, ["m3": true, "m4": false])
        // saying the same state twice changes nothing (the menu's switch and the env variable set, not toggle)
        model.setTakesFolded(true)
        model.setTakesFolded(true)
        XCTAssertTrue(model.takesFolded)
    }

    func testAFixedVersionArrivingAtAnOpenMarkerDoesNotFoldItsLanes() throws {
        let d = try foldProject("foldarrive")
        let model = AppModel()
        model.open(d)
        model.selectMark("m3")
        XCTAssertFalse(model.takesFolded)
        try writeFixes(d, fixes(extra: [("a4", 4, "m3")]))
        wait { model.shownCandidates(for: "m3").count == 4 }
        XCTAssertEqual(model.shownCandidates(for: "m3").count, 4)
        XCTAssertFalse(model.takesFolded)                                   // the new lane does not vanish as it comes
        XCTAssertTrue(model.takeFoldChoice.isEmpty)                         // and nothing was chosen for the person
        model.selectMark("m4")
        model.selectMark("m3")
        XCTAssertTrue(model.takesFolded)                                    // opened again, it is a marker with four
        // a marker that had none: its first fixed versions follow the rule as they are read
        model.selectMark("m0")
        XCTAssertFalse(model.takesFolded)
        try writeFixes(d, fixes(extra: [("a4", 4, "m3"), ("d1", 1, "m0"), ("d2", 2, "m0"), ("d3", 3, "m0"), ("d4", 4, "m0")]))
        wait { model.shownCandidates(for: "m0").count == 4 }
        XCTAssertTrue(model.takesFolded)
    }

    func testTheFoldedLaneIsTheFixedVersionComparedWith() throws {
        let d = try foldProject("foldlane")
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        model.selectMark("m4")
        XCTAssertTrue(model.takesFolded)
        XCTAssertEqual(timeline.allTakes.map(\.id), ["b1", "b2", "b3", "b4"])
        XCTAssertEqual(timeline.takeLanes.map(\.id), ["b1"])                // none heard or chosen: the first
        XCTAssertEqual(timeline.layout.takeCount, 1)
        XCTAssertEqual(timeline.layout.diffRect.minY, timeline.layout.takeRect(0).maxY)
        // the one chosen for the marker
        let third = try XCTUnwrap(model.candidates.first { $0.id == "b3" })
        model.choose(third, for: "m4")
        XCTAssertEqual(model.compareFix?.id, "b3")
        XCTAssertEqual(timeline.takeLanes.map(\.id), ["b3"])
        // the one heard: its digit still plays it while it has no lane
        wait { model.loadedSlots.contains(2) }
        model.pressDigit(2)
        XCTAssertEqual(model.compareFix?.id, "b2")
        XCTAssertEqual(timeline.takeLanes.map(\.id), ["b2"])
        // unfolded, every lane again
        model.setTakesFolded(false)
        XCTAssertEqual(timeline.takeLanes.map(\.id), ["b1", "b2", "b3", "b4"])
        XCTAssertEqual(timeline.layout.takeCount, 4)
    }

    func testAMarkersOnlyFixedVersionHasNothingToFold() throws {
        let d = try foldProject("foldone")
        let model = AppModel()
        model.open(d)
        let (win, timeline) = window(model)
        defer { win.orderOut(nil) }
        model.selectMark("m1")
        let layout = timeline.layout
        let header = layout.headerRect(.takes)
        XCTAssertEqual(header.height, 36)                                   // the header is there (the switch sits on it)
        XCTAssertFalse(model.canFoldTakes)                                  // ⌘1 has nothing to act on
        XCTAssertNil(timeline.foldHit(CGPoint(x: 8, y: header.midY)))
        timeline.mouseMoved(with: NSEvent.mouseEvent(with: .mouseMoved, location: timeline.convert(CGPoint(x: 8, y: header.midY), to: nil),
                                                     modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: 0, pressure: 0)!)
        XCTAssertNil(timeline.hoveredGroup)                                 // no hover shade, no fold tooltip
        XCTAssertNil(timeline.toolTip)
        click(CGPoint(x: 8, y: header.midY), on: timeline, in: win)
        XCTAssertFalse(model.takesFolded)
        model.setTakesFolded(true)
        model.toggleTakesFold()
        XCTAssertFalse(model.takesFolded)
        XCTAssertTrue(model.takeFoldChoice.isEmpty)
        XCTAssertEqual(timeline.takeLanes.map(\.id), ["c1"])
        // VoiceOver gets no fold button for it either (the spectrogram's is still there)
        let labels = timeline.foldElements(layout, model).compactMap { $0.accessibilityLabel() }
        XCTAssertEqual(labels, ["스펙트로그램"])
        // two: the same header folds
        model.selectMark("m3")
        XCTAssertEqual(timeline.foldHit(CGPoint(x: 8, y: timeline.layout.headerRect(.takes).midY)), .takes)
    }

    // MARK: the header column

    private func window(_ model: AppModel, size: CGSize = CGSize(width: 1200, height: 800)) -> (NSWindow, TimelineContentView) {
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(origin: .zero, size: size)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.addSubview(timeline)
        win.contentView = root
        win.orderFront(nil)
        return (win, timeline)
    }

    /// A click at a point of the timeline (its own flipped coordinates).
    private func click(_ p: CGPoint, on timeline: TimelineContentView, in win: NSWindow) {
        let at = timeline.convert(p, to: nil)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: at, modifierFlags: [], timestamp: 0,
                                      windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        timeline.mouseDown(with: down)
    }

    /// Two instruments and two parts' notes, as the engine writes them.
    private func addStemsAndNotes(_ d: URL) throws {
        try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
        for part in ["vocals", "bass"] {
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/\(part).wav"))
        }
        try #"""
        {"schema_version":1,"parts":[
          {"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true,"gain":1.0,"take":1},
          {"part":"bass","name":"베이스","file":"stems/bass.wav","fix":false,"gain":1.0,"take":1}]}
        """#.write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
        try #"""
        {"schema_version":1,"hop":0.01,"tracks":[
          {"part":"bass","name":"베이스","source":"pitch","notes":[{"s":0.1,"e":0.4,"pitch":40,"cents":-3}]},
          {"part":"vocals","name":"보컬","source":"suno","notes":[{"s":0.1,"e":0.3,"pitch":64,"vel":90}]}]}
        """#.write(to: d.appendingPathComponent("melody.json"), atomically: true, encoding: .utf8)
    }

    func testAClickOnAGroupsHeaderFoldsItAndOneBesideItDoesNot() throws {
        let d = try foldProject("foldclick")
        try addStemsAndNotes(d)
        let model = AppModel()
        model.open(d)
        let (win, timeline) = window(model, size: CGSize(width: 1200, height: 1000))
        defer { win.orderOut(nil) }
        model.selectMark("m3")
        model.showSpectrum = true
        XCTAssertEqual(model.notePart, "vocals")
        XCTAssertTrue(model.showStems)
        func header(_ g: TimelineLayout.Group) -> CGRect { timeline.layout.headerRect(g) }
        func inView(_ g: TimelineLayout.Group) -> Bool { header(g) != .zero && header(g).maxY <= timeline.bounds.height }
        func state() -> [Bool] { [model.takesFolded, model.spectrumShown, model.notesShown, model.showStems] }
        XCTAssertEqual(state(), [false, true, true, true])
        XCTAssertTrue(inView(.takes) && inView(.spectrum))
        // beside the header, in the header column: the spectrogram's cell under its header
        click(CGPoint(x: 8, y: header(.spectrum).maxY + 40), on: timeline, in: win)
        XCTAssertEqual(state(), [false, true, true, true])
        XCTAssertNil(timeline.foldHit(CGPoint(x: 8, y: header(.spectrum).maxY + 40)))
        // past the header column nothing folds
        XCTAssertNil(timeline.foldHit(CGPoint(x: 400, y: header(.takes).midY)))
        // the pointer over a header marks that header, and nothing once it has moved off
        func move(_ p: CGPoint) {
            timeline.mouseMoved(with: NSEvent.mouseEvent(with: .mouseMoved, location: timeline.convert(p, to: nil), modifierFlags: [],
                                                         timestamp: 0, windowNumber: win.windowNumber, context: nil, eventNumber: 0,
                                                         clickCount: 0, pressure: 0)!)
        }
        move(CGPoint(x: 100, y: header(.takes).midY))
        XCTAssertEqual(timeline.hoveredGroup, .takes)
        move(CGPoint(x: 100, y: header(.spectrum).midY))
        XCTAssertEqual(timeline.hoveredGroup, .spectrum)
        XCTAssertEqual(timeline.toolTip, "스펙트로그램 접기")
        move(CGPoint(x: 400, y: header(.spectrum).midY))
        XCTAssertNil(timeline.hoveredGroup)
        // each header, on its chevron
        click(CGPoint(x: 8, y: header(.takes).midY), on: timeline, in: win)
        XCTAssertEqual(state(), [true, true, true, true])
        XCTAssertEqual(timeline.layout.takeCount, 1)
        click(CGPoint(x: 8, y: header(.spectrum).midY), on: timeline, in: win)
        XCTAssertEqual(state(), [true, false, true, true])
        // with the spectrogram folded, 음표 and the instruments are in view under it
        XCTAssertTrue(inView(.notes) && inView(.stems))
        // a stem's row is not its group's header; nor are the column names over the buttons; the part name of a
        // song with several parts opens the menu of parts
        click(CGPoint(x: 60, y: timeline.layout.stemRect(1).midY), on: timeline, in: win)
        XCTAssertEqual(state(), [true, false, true, true])
        XCTAssertNil(timeline.foldHit(CGPoint(x: 150, y: header(.stems).midY)))
        XCTAssertNil(timeline.foldHit(CGPoint(x: 60, y: header(.notes).midY)))
        XCTAssertEqual(timeline.foldHit(CGPoint(x: 20, y: header(.notes).midY)), .notes)
        click(CGPoint(x: 8, y: header(.notes).midY), on: timeline, in: win)
        XCTAssertEqual(state(), [true, false, false, true])
        click(CGPoint(x: 60, y: header(.stems).midY), on: timeline, in: win)      // its name folds it too
        XCTAssertEqual(state(), [true, false, false, false])
        // folded, every header is a 28-point row (the fixed versions' 36) and the whole row's cell unfolds it
        XCTAssertEqual(header(.takes).height, 36)
        for g in [TimelineLayout.Group.spectrum, .notes, .stems] { XCTAssertEqual(header(g).height, 28) }
        XCTAssertEqual(timeline.layout.notesFoldLane.height, 28)
        XCTAssertEqual(timeline.layout.stemsFoldLane.height, 28)
        // VoiceOver: a button per group, top to bottom, saying its state; pressing one toggles it
        let elements = timeline.foldElements(timeline.layout, model)
        XCTAssertEqual(elements.compactMap { $0.accessibilityLabel() }, ["마커 1의 수정본 3개", "스펙트로그램", "음표", "스템 2"])
        XCTAssertEqual(elements.compactMap { $0.accessibilityValue() as? String }, ["접힘", "접힘", "접힘", "접힘"])
        XCTAssertEqual(elements.map { $0.accessibilityRole() }, Array(repeating: .button, count: 4))
        XCTAssertTrue(elements[3].accessibilityPerformPress())
        XCTAssertTrue(model.showStems)
        XCTAssertEqual(timeline.foldElements(timeline.layout, model).last?.accessibilityValue() as? String, "펼쳐짐")
        // anywhere on a folded row's cell unfolds it (the spectrogram last: open, it pushes the others down)
        for g in [TimelineLayout.Group.notes, .takes, .spectrum] { click(CGPoint(x: 100, y: header(g).midY), on: timeline, in: win) }
        XCTAssertEqual(state(), [false, true, true, true])
        XCTAssertEqual(model.notePart, "vocals")
    }

    func testFoldingTheStemsKeepsSoloAndMuteAndFoldingTheNotesLetsThePickedNoteGo() throws {
        let d = try makeProject("foldkeep")
        try addStemsAndNotes(d)
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        XCTAssertTrue(model.hasStems)
        XCTAssertTrue(model.hasNotes)
        model.toggleSolo("vocals")
        model.toggleMute("bass")
        XCTAssertEqual(timeline.layout.stemCount, 2)
        model.showStems = false
        XCTAssertEqual(model.soloStems, ["vocals"])
        XCTAssertEqual(model.mutedStems, ["bass"])
        XCTAssertEqual(timeline.layout.stemCount, 0)
        XCTAssertEqual(timeline.layout.stemsFoldLane.height, 28)
        model.showStems = true
        XCTAssertEqual(model.soloStems, ["vocals"])
        XCTAssertEqual(timeline.layout.stemCount, 2)
        // 음표: the part last shown comes back; a note picked in the lane goes with the lane
        model.toggleNotes("bass")
        XCTAssertEqual(model.notePart, "bass")
        let note = try XCTUnwrap(model.noteTrack?.notes.first)
        model.pickNote(note, part: "bass")
        XCTAssertNotNil(model.pickedNote)
        model.toggleNotesLane()
        XCTAssertNil(model.notePart)
        XCTAssertNil(model.pickedNote)
        XCTAssertFalse(model.notesShown)
        XCTAssertEqual(timeline.layout.noteRows, 0)
        XCTAssertEqual(timeline.layout.notesFoldLane.height, 28)
        model.toggleNotesLane()
        XCTAssertEqual(model.notePart, "bass")
        XCTAssertGreaterThan(timeline.layout.noteRows, 0)
        // the menu's switch says the state it wants: twice is once
        model.setNotesShown(true)
        XCTAssertEqual(model.notePart, "bass")
        model.setNotesShown(false)
        model.setNotesShown(false)
        XCTAssertNil(model.notePart)
        XCTAssertEqual(model.lastNotePart, "bass")
    }

    func testASongWithoutSectionsOrLyricsHasNoLaneForThem() throws {
        let d = try makeProject("foldpinned")
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        XCTAssertTrue(model.words.isEmpty)
        XCTAssertFalse(timeline.layout.hasLyrics)
        XCTAssertFalse(timeline.layout.hasSections)
        XCTAssertEqual(timeline.layout.pinnedHeight, TimelineLayout.pinned)
        XCTAssertEqual(timeline.layout.wave.minY, TimelineLayout.pinned)
        // closed detail stage fills the whole timeline with overview
        model.showDetailStage = false
        XCTAssertEqual(timeline.layout.overviewHeight, timeline.bounds.height)
        XCTAssertEqual(timeline.layout.pinnedHeight, timeline.bounds.height)
        for g in TimelineLayout.Group.allCases { XCTAssertEqual(timeline.layout.headerRect(g), .zero) }
        XCTAssertFalse(model.canFoldTakes)
    }

    // MARK: names on the lanes

    func testAStrengthGroupWritesItsRecipeOnceAndThenOnlyTheStrength() throws {
        func fix(_ id: String, _ label: String, group: String?, strength: String?) throws -> Candidate {
            let g = group.map { #","group":"\#($0)""# } ?? "", s = strength.map { #","strength":"\#($0)""# } ?? ""
            let json = #"{"id":"\#(id)","label":"\#(label)","file":"candidates/\#(id).wav","mark_id":"m"\#(g)\#(s)}"#
            return try JSONDecoder().decode(Candidate.self, from: Data(json.utf8))
        }
        let model = AppModel()
        let takes = [try fix("a", "치익 소리 줄임", group: "g1", strength: "soft"),
                     try fix("b", "치익 소리 줄임", group: "g1", strength: "normal"),
                     try fix("c", "치익 소리 줄임", group: "g1", strength: "hard"),
                     try fix("d", "딸깍 소리 지움", group: nil, strength: nil),
                     try fix("e", "치익 소리 줄임", group: "g2", strength: "soft")]
        let labels = takes.indices.map { TimelineContentView.takeLabel(at: $0, in: takes, title: model.title(of:)) }
        XCTAssertEqual(labels.map(\.name), ["치익 소리 줄임", "보통", "세게", "딸깍 소리 지움", "치익 소리 줄임"])
        XCTAssertEqual(labels.map(\.sub), ["약하게", nil, nil, nil, "약하게"])
        // folded to one lane, it is a first lane: the whole name
        let one = TimelineContentView.takeLabel(at: 0, in: [takes[2]], title: model.title(of:))
        XCTAssertEqual(one.name, "치익 소리 줄임")
        XCTAssertEqual(one.sub, "세게")
    }

    // MARK: what is kept, and what is not

    func testTheFoldSettingsNeitherReadNorWriteTheSavedOnesInTests() {
        let defaults = UserDefaults.standard
        let keys = ["showStems", "showSpectrum", "showSpectrumAtMarker"]
        let before = keys.map { defaults.object(forKey: $0) }
        defer { for (k, v) in zip(keys, before) { if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) } } }
        defaults.set(false, forKey: "showStems")
        defaults.set(true, forKey: "showSpectrum")
        XCTAssertTrue(AppModel.viewPref("showStems", true))                 // the saved "folded" is not read
        XCTAssertFalse(AppModel.savedPref("showSpectrum", false))
        let model = AppModel()
        XCTAssertTrue(model.showStems)
        XCTAssertFalse(model.showSpectrum)
        for k in keys { defaults.removeObject(forKey: k) }
        model.showStems = false
        model.showSpectrum = true
        model.showStems = true
        for k in keys { XCTAssertNil(defaults.object(forKey: k), k) }      // and nothing is written
        // the fixed versions' fold is never saved anywhere
        XCTAssertNil(defaults.object(forKey: "takesFolded"))
        XCTAssertNil(defaults.object(forKey: "takeFoldChoice"))
    }

    func testAnotherProjectOrNoneStartsWithNoFoldsChosen() throws {
        let d = try foldProject("foldreset")
        try addStemsAndNotes(d)
        let other = try foldProject("foldreset2")
        try addStemsAndNotes(other)
        let model = AppModel()
        model.open(d)
        model.selectMark("m3")
        model.setTakesFolded(true)
        model.toggleNotes("bass")
        XCTAssertEqual(model.takeFoldChoice, ["m3": true])
        XCTAssertEqual(model.lastNotePart, "bass")
        // the same project opened again keeps them (as it keeps its undo steps)
        model.open(d)
        XCTAssertEqual(model.takeFoldChoice, ["m3": true])
        // another one: the same marker ids there mean other markers
        model.open(other)
        XCTAssertTrue(model.takeFoldChoice.isEmpty)
        XCTAssertFalse(model.takesFolded)
        XCTAssertEqual(model.notePart, "vocals")                            // not the part the other song showed
        model.selectMark("m3")
        XCTAssertFalse(model.takesFolded)                                   // three, and no choice carried over
        model.selectMark("m4")
        XCTAssertTrue(model.takesFolded)
        model.setTakesFolded(false)
        model.toggleNotes("bass")
        model.toggleNotesLane()
        XCTAssertEqual(model.lastNotePart, "bass")
        // closed: nothing left for the next song
        model.closeProject()
        XCTAssertTrue(model.takeFoldChoice.isEmpty)
        XCTAssertNil(model.lastNotePart)
        XCTAssertFalse(model.takesFolded)
        XCTAssertFalse(model.canFoldTakes)
        model.open(d)
        model.selectMark("m4")
        XCTAssertTrue(model.takesFolded)                                    // the rule again, not the old choice
        XCTAssertEqual(model.notePart, "vocals")
    }
}
