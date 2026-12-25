import AppKit
import SwiftUI
import XCTest
@testable import AfterTake

/// After typing a memo, a click outside text hands the keys (1-9, Space, M) back to the timeline; a click on
/// the memo itself keeps typing.
@MainActor
final class FocusTests: XCTestCase {
    func testAClickOutsideTextGivesTheKeysBackToTheTimeline() throws {
        let model = AppModel()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                           backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let memo = NSHostingView(rootView: VStack(spacing: 0) {
            TextField("메모", text: .constant("칙"), axis: .vertical).frame(width: 300, height: 40)
            Text("수정본 줄").frame(width: 300, height: 60)
        }.frame(width: 400, height: 200, alignment: .top))
        memo.frame = NSRect(x: 0, y: 100, width: 400, height: 200)
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        root.addSubview(memo)
        root.addSubview(timeline)
        win.contentView = root
        win.orderFront(nil)
        defer { win.orderOut(nil) }
        memo.layoutSubtreeIfNeeded()

        func click(_ p: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                               windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func typing() throws {
            let field = try XCTUnwrap(Self.textView(in: memo))
            XCTAssertTrue(win.makeFirstResponder(field))
            XCTAssertTrue(win.firstResponder is NSTextView)
        }
        // the memo sits at the top (y 260...300 in window coordinates), the row text under it
        try typing()
        AppDelegate.returnKeysToTimeline(after: click(NSPoint(x: 200, y: 280)))
        XCTAssertTrue(win.firstResponder is NSTextView, "a click into the memo keeps typing")
        AppDelegate.returnKeysToTimeline(after: click(NSPoint(x: 200, y: 230)))
        XCTAssertTrue(win.firstResponder === timeline, "a click on a row gives the keys back")
        try typing()
        AppDelegate.returnKeysToTimeline(after: click(NSPoint(x: 200, y: 50)))
        XCTAssertTrue(win.firstResponder === timeline)
    }

    func testEscWhileTypingGivesTheKeysBackUnlessComposing() throws {
        let model = AppModel()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                           backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let memo = NSHostingView(rootView: TextField("메모", text: .constant("칙"), axis: .vertical).frame(width: 300, height: 40))
        memo.frame = NSRect(x: 0, y: 200, width: 400, height: 100)
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        root.addSubview(memo)
        root.addSubview(timeline)
        win.contentView = root
        win.orderFront(nil)
        defer { win.orderOut(nil) }
        memo.layoutSubtreeIfNeeded()
        func key(_ code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber,
                             context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                             keyCode: code)!
        }
        let field = try XCTUnwrap(Self.textView(in: memo))
        XCTAssertTrue(win.makeFirstResponder(field))
        let text = try XCTUnwrap(win.firstResponder as? NSTextView)
        XCTAssertFalse(AppDelegate.escapeLeavesText(key(12)), "only Esc")
        text.setMarkedText("ㅎ", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(AppDelegate.escapeLeavesText(key(53)), "Esc while composing Hangul belongs to the input method")
        text.unmarkText()
        XCTAssertTrue(AppDelegate.escapeLeavesText(key(53)))
        XCTAssertTrue(win.firstResponder === timeline)
    }

    func testBeatScreenClickOutsideAndEscLeaveTextButIgnoreAlerts() throws {
        let dir = tempBeat()
        let beat = BeatModel(root: dir, title: "t")
        defer { beat.close() }
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                           backing: .buffered, defer: false)
        let host = NSHostingView(rootView: VStack(spacing: 20) {
            TextField("빠르기", text: .constant("90")).frame(width: 100, height: 30)
            Text("타임라인").frame(width: 200, height: 60)
        }.frame(width: 400, height: 300, alignment: .top))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        win.contentView = host
        win.orderFront(nil)
        defer { win.orderOut(nil) }
        host.layoutSubtreeIfNeeded()

        func click(_ p: NSPoint, in w: NSWindow) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                               windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func escKey(in w: NSWindow) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                             context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                             keyCode: 53)!
        }

        let field = try XCTUnwrap(Self.textView(in: host))
        XCTAssertTrue(win.makeFirstResponder(field))
        XCTAssertTrue(win.firstResponder is NSTextView)

        // clicking inside the field keeps typing
        AppDelegate.returnKeysToTimeline(after: click(NSPoint(x: 200, y: 285), in: win), beat: beat)
        XCTAssertTrue(win.firstResponder is NSTextView)
        XCTAssertEqual(beat.keysBack, 0)

        // clicking outside hands keys back to the beat screen
        AppDelegate.returnKeysToTimeline(after: click(NSPoint(x: 200, y: 50), in: win), beat: beat)
        XCTAssertFalse(win.firstResponder is NSTextView)
        XCTAssertEqual(beat.keysBack, 1)

        // Esc cancels tempo editing and hands keys back
        XCTAssertTrue(win.makeFirstResponder(field))
        XCTAssertTrue(AppDelegate.escapeLeavesText(escKey(in: win), beat: beat))
        XCTAssertFalse(win.firstResponder is NSTextView)
        XCTAssertEqual(beat.tempoCancel, 1)
        XCTAssertEqual(beat.keysBack, 2)

        // NSPanel (dialogs/alerts) is ignored so Cancel still handles Esc
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120), styleMask: [.titled],
                            backing: .buffered, defer: false)
        let panelHost = NSHostingView(rootView: TextField("이름", text: .constant("새 비트")).frame(width: 200, height: 30))
        panelHost.frame = NSRect(x: 0, y: 0, width: 300, height: 120)
        panel.contentView = panelHost
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        panelHost.layoutSubtreeIfNeeded()
        let panelField = try XCTUnwrap(Self.textView(in: panelHost))
        XCTAssertTrue(panel.makeFirstResponder(panelField))
        XCTAssertFalse(AppDelegate.escapeLeavesText(escKey(in: panel), beat: beat))
        AppDelegate.returnKeysToTimeline(after: click(NSPoint(x: 10, y: 10), in: panel), beat: beat)
        XCTAssertEqual(beat.tempoCancel, 1)
        XCTAssertEqual(beat.keysBack, 2)
    }

    func testUnifiedMarkDetailMemoClickAndEscFollowTimelineRules() throws {
        let model = AppModel()
        let mark = Mark(id: "m1", start: 0.2, end: 0.8, kind: .noise, note: "칙", amount: .normal,
                        keep: ["melody", "timing"], anchor: nil, status: "open",
                        chosen_candidate_id: nil, created: "", updated: "")
        model.marks = [mark]
        model.selectedMarkID = mark.id

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 1100), styleMask: [.titled],
                           backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 1100))
        let detail = NSHostingView(rootView: ScrollView {
            MarkDetail(model: model, mark: mark)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }.frame(width: 344, height: 1100))
        detail.frame = NSRect(x: 416, y: 0, width: 344, height: 1100)
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 416, height: 1100)
        root.addSubview(timeline)
        root.addSubview(detail)
        win.contentView = root
        win.orderFront(nil)
        detail.layoutSubtreeIfNeeded()

        func click(_ p: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                               windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func escKey() -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber,
                             context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                             keyCode: 53)!
        }

        let memoView = try XCTUnwrap(Self.textView(in: detail))
        let memoCenter = memoView.convert(NSPoint(x: memoView.bounds.midX, y: memoView.bounds.midY), to: nil)
        XCTAssertTrue(win.makeFirstResponder(memoView))
        XCTAssertTrue(win.firstResponder is NSTextView)

        // Clicking inside memo keeps focus; clicking timeline returns keys
        AppDelegate.returnKeysToTimeline(after: click(memoCenter))
        XCTAssertTrue(win.firstResponder is NSTextView)
        AppDelegate.returnKeysToTimeline(after: click(NSPoint(x: 100, y: 300)))
        XCTAssertTrue(win.firstResponder === timeline)

        // Esc while composing Hangul belongs to IME; Esc after unmark returns keys to timeline
        XCTAssertTrue(win.makeFirstResponder(memoView))
        let text = try XCTUnwrap(win.firstResponder as? NSTextView)
        text.setMarkedText("ㅎ", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(AppDelegate.escapeLeavesText(escKey()))
        text.unmarkText()
        XCTAssertTrue(AppDelegate.escapeLeavesText(escKey()))
        XCTAssertTrue(win.firstResponder === timeline)
    }

    // MARK: Space and the arrows reach the timeline while a button or picker has the focus

    func testSpaceArrowsHomeAndEscGoToTheTimelineWhenAButtonHasTheFocusButNeverFromText() throws {
        let model = AppModel()
        model.root = tempBeat()                                   // a song is open (no beat screen)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                           backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let button = NSButton(title: "솔로", target: nil, action: nil)
        button.frame = NSRect(x: 10, y: 250, width: 80, height: 30)
        let field = NSTextField(string: "메모")
        field.frame = NSRect(x: 100, y: 250, width: 200, height: 24)
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        root.addSubview(button)
        root.addSubview(field)
        root.addSubview(timeline)
        win.contentView = root
        win.orderFront(nil)
        defer { win.orderOut(nil) }
        XCTAssertTrue(TimelineContentView.keys === timeline)

        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in w: NSWindow? = nil) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: (w ?? win).windowNumber, context: nil, characters: " ",
                             charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code)!
        }

        XCTAssertTrue(win.makeFirstResponder(button))
        for code: UInt16 in [49, 123, 124, 125, 126, 115, 53] {
            XCTAssertTrue(AppDelegate.timelineKeyTarget(for: key(code), model: model) === timeline, "key \(code)")
        }
        XCTAssertTrue(AppDelegate.timelineKeyTarget(for: key(123, .shift), model: model) === timeline, "⇧← nudges finer")
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(12), model: model), "other keys go their usual way")
        for flags: NSEvent.ModifierFlags in [.command, .control, .option] {
            XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49, flags), model: model), "menu shortcuts")
        }
        // the forwarded Esc does what the timeline's Esc does: the open tool page closes
        model.activePanePage = .stems
        let esc = try XCTUnwrap(AppDelegate.timelineKeyTarget(for: key(53), model: model))
        esc.keyDown(with: key(53))
        XCTAssertNil(model.activePanePage)
        XCTAssertTrue(win.firstResponder === button, "the focus itself stays where it was")

        // text being typed keeps its keys (Space types a space, ← moves the caret)
        XCTAssertTrue(win.makeFirstResponder(field))
        XCTAssertTrue(AppDelegate.isEditableText(win.firstResponder))
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49), model: model))
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(123), model: model))
        // the timeline itself: the usual dispatch, nothing to forward
        XCTAssertTrue(win.makeFirstResponder(timeline))
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49), model: model))

        XCTAssertTrue(win.makeFirstResponder(button))
        model.showSetupGuide = true                               // a sheet, alert or confirmation is up
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49), model: model))
        model.showSetupGuide = false
        model.pendingStemAction = .localSixStems
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49), model: model))
        model.pendingStemAction = nil
        XCTAssertNotNil(AppDelegate.timelineKeyTarget(for: key(49), model: model))
        // a spotlight tour or a contextual guide is up (ContentView syncs the flag): ←/→, Space and Esc are its own,
        // so the timeline must not take them while the focus is on a button
        model.keyCapturingOverlayOpen = true
        for code: UInt16 in [49, 123, 124, 53] {
            XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(code), model: model), "overlay keeps key \(code)")
        }
        model.keyCapturingOverlayOpen = false
        XCTAssertNotNil(AppDelegate.timelineKeyTarget(for: key(49), model: model))

        // another window (a panel, the settings window) never sends its keys to the song's timeline
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                            backing: .buffered, defer: false)
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49, in: panel), model: model))

        // the start screen (no song) and the beat screen keep their own keys
        let noSong = AppModel()
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49), model: noSong))
        let beat = BeatModel(root: tempBeat(), title: "t")
        defer { beat.close() }
        model.beat = beat
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49), model: model))
        model.beat = nil
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(49), model: nil))
    }

    private func tempBeat() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("focus-beat-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    private static func textView(in view: NSView) -> NSView? {
        if let tv = view as? NSTextView, tv.isEditable { return tv }
        if let tf = view as? NSTextField, tf.isEditable { return tf }
        for v in view.subviews { if let t = textView(in: v) { return t } }
        return nil
    }
}
