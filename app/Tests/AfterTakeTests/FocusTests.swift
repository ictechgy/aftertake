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

    private static func textView(in view: NSView) -> NSView? {
        if view is NSTextView || view is NSTextField { return view }
        for v in view.subviews { if let t = textView(in: v) { return t } }
        return nil
    }
}
