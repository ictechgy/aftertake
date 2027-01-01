import SwiftUI
#if DEBUG || AFTERTAKE_TESTHOOKS
import AppKit

/// Debug builds only (a release build takes it with `-Xswiftc -DAFTERTAKE_TESTHOOKS`; the bundle that
/// `scripts/build-app.sh` makes has none of it).
/// Debug: `AFTERTAKE_SCRIPT=<file>` plays a list of clicks, drags and keys into the app's own windows and saves
/// what it shows. The events go into the app's own event queue, so the run needs no permission to control the
/// screen and works while the app is in the background. One step per line, `#` starts a comment:
///
///     wait 0.5                    seconds
///     window 1440 900             the main window's content size
///     settings                    opens 설정… (⌘,) over the middle of the main window
///     shot /path.png              every visible window, drawn where it stands over the main window
///     tree /path.txt              what is on screen as accessibility sees it: role, text, frame (x y w h)
///     state /path.json            the model's state (project, markers, what plays, the timeline's folds)
///     click 200 300 [cmd,shift]   points from the main window's top left (an image's pixels / 2)
///     dclick 200 300   rclick 200 300   move 200 300
///     drag 200 300 400 300 [0.4]  seconds the drag takes
///     hold 200 300   holdto 400 300   release 400 300      a drag in pieces, to take a shot in the middle of it
///     scroll 200 300 0 -40        dx dy
///     clicktext 이걸로 선택 [#2]    the n-th thing with exactly that text (label, title or value)
///     key space [cmd,shift]       a name (space return esc tab delete left right up down) or one character
///     type some text
///     undo                        the top bar's ↩ (⌘Z goes to the key window, and a background run has none)
///     import /folder   open /project-folder   export /folder      what the file panels would have handed over
///     newbeat 이름                 what the 새 비트 name box would have handed over
///     until candidates=1 [30]     waits (seconds, 30 if not given) until a value of `state` is that: a list by its
///                                 count, text by what it holds (`until status=완성`), the rest as written;
///                                 in time or not goes into the log (`FAILED: until …`)
///     log any words               into the log (`AFTERTAKE_SCRIPT_LOG`, else stderr)
///     quit
@MainActor
enum DebugScript {
    private static var logURL: URL?
    private static var eventNumber = 0
    private static var heldWindow: NSWindow?
    private static weak var mainWindow: NSWindow?
    /// classes made to take the first click for this run, with what they answered before
    private static var firstMouse: [(AnyClass, IMP)] = []

    static func start(path: String, model: AppModel) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            FileHandle.standardError.write(Data("script: cannot read \(path)\n".utf8)); return
        }
        if let p = ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT_LOG"] {
            logURL = URL(fileURLWithPath: p)
            try? Data().write(to: logURL!)
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            for raw in lines {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                await step(line, model)
            }
            // a run that does not end in `quit` leaves the app as a person started it
            let sel = #selector(NSView.acceptsFirstMouse(for:))
            for (cls, imp) in firstMouse {
                if let m = class_getInstanceMethod(cls, sel) { class_replaceMethod(cls, sel, imp, method_getTypeEncoding(m)) }
            }
            firstMouse = []
        }
    }

    private static func log(_ s: String) {
        let data = Data((s + "\n").utf8)
        if let logURL, let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            FileHandle.standardError.write(data)
        }
    }

    private static func sleep(_ seconds: Double) async {
        let s = seconds.isFinite ? min(max(0, seconds), 600) : 0   // a mistyped number is not a trap
        try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
    }

    // MARK: - Steps

    private static func step(_ line: String, _ model: AppModel) async {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let cmd = parts[0]
        let rest = parts.count > 1 ? parts[1] : ""
        let words = rest.split(separator: " ").map(String.init)
        let nums = words.compactMap { Double($0) }
        func mods(_ from: Int) -> NSEvent.ModifierFlags {
            words.count > from ? flags(words[from]) : []
        }
        switch cmd {
        case "wait":
            await sleep(nums.first ?? 0.5)
        case "window":
            if nums.count >= 2, let w = main() { w.setContentSize(NSSize(width: nums[0], height: nums[1])) }
            await sleep(0.4)
        case "settings":
            // 설정… (⌘,): the menu bar is out of a background run's reach
            // through the app menu's own item, so a run also shows that the item is there
            let item = NSApp.mainMenu?.items.first?.submenu?.items.first { $0.keyEquivalent == "," }
            if let item, let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
                // over the middle of the main window, where `shot` draws it (it opens wherever it was last)
                try? await Task.sleep(nanoseconds: 700_000_000)
                if let w = main(), let panel = NSApp.windows.first(where: { $0 !== w && $0.isVisible && $0.contentView != nil }) {
                    panel.setFrameOrigin(NSPoint(x: w.frame.midX - panel.frame.width / 2, y: w.frame.midY - panel.frame.height / 2))
                }
                log("settings (\(item.title))")
            } else {
                log("FAILED: settings (no ⌘, item in the app menu)")
            }
        case "shot":
            log(snapshot(to: rest) ? "shot \(rest)" : "FAILED: shot \(rest)")
        case "tree":
            let rows = tree()
            let ok = (try? rows.map(\.line).joined(separator: "\n").write(toFile: rest, atomically: true, encoding: .utf8)) != nil
            log(ok ? "tree \(rest): \(rows.count) rows" : "FAILED: tree \(rest)")
        case "state":
            let data = try? JSONSerialization.data(withJSONObject: state(model), options: [.prettyPrinted, .sortedKeys])
            let ok = data != nil && (try? data!.write(to: URL(fileURLWithPath: rest), options: .atomic)) != nil
            log(ok ? "state \(rest)" : "FAILED: state \(rest)")
        case "until":
            guard let cond = words.first, let eq = cond.firstIndex(of: "=") else { return log("bad: \(line)") }
            let name = String(cond[..<eq]), want = String(cond[cond.index(after: eq)...])
            let limit = words.count > 1 ? (Double(words[1]) ?? 30) : 30
            let began = Date()
            var was = ""
            while true {
                let v = state(model)[name]
                var met = false
                if let list = v as? [Any] { was = String(list.count); met = was == want }
                else if let text = v as? String { was = text; met = text.contains(want) }
                else if let flag = v as? Bool { was = String(flag); met = was == want }
                else if let n = v as? NSNumber { was = n.stringValue; met = n.doubleValue == Double(want) }
                else { was = "nothing by that name" }
                let spent = Date().timeIntervalSince(began)
                if met { log(String(format: "until %@ after %.1f s", cond, spent)); break }
                if spent >= limit { log("FAILED: until \(cond) (\(was)) after \(Int(limit)) s"); break }
                await sleep(0.25)
            }
        case "click", "dclick", "rclick":
            guard nums.count >= 2 else { return log("bad: \(line)") }
            let p = CGPoint(x: nums[0], y: nums[1])
            await click(p, right: cmd == "rclick", count: cmd == "dclick" ? 2 : 1, mods: mods(2))
            log("\(cmd) \(Int(p.x)),\(Int(p.y))")
        case "move":
            guard nums.count >= 2 else { return log("bad: \(line)") }
            post(.mouseMoved, CGPoint(x: nums[0], y: nums[1]), window: nil, clicks: 0)
            await sleep(0.15)
        case "drag":
            guard nums.count >= 4 else { return log("bad: \(line)") }
            await drag(CGPoint(x: nums[0], y: nums[1]), CGPoint(x: nums[2], y: nums[3]), seconds: nums.count > 4 ? nums[4] : 0.4)
            log("drag \(Int(nums[0])),\(Int(nums[1])) -> \(Int(nums[2])),\(Int(nums[3]))")
        case "hold", "holdto", "release":
            guard nums.count >= 2 else { return log("bad: \(line)") }
            let p = CGPoint(x: nums[0], y: nums[1])
            if parts[0] == "hold" { heldWindow = post(.leftMouseDown, p, window: nil, clicks: 1) }
            else if parts[0] == "holdto" { post(.leftMouseDragged, p, window: heldWindow, clicks: 1) }
            else { post(.leftMouseUp, p, window: heldWindow, clicks: 1); heldWindow = nil }
            await sleep(0.15)
            log("\(parts[0]) \(Int(p.x)),\(Int(p.y))")
        case "scroll":
            guard nums.count >= 4 else { return log("bad: \(line)") }
            scroll(CGPoint(x: nums[0], y: nums[1]), dx: nums[2], dy: nums[3])
            await sleep(0.25)
        case "clicktext":
            var text = rest
            var nth = 1
            if let r = rest.range(of: " #", options: .backwards), let n = Int(rest[r.upperBound...]) {
                text = String(rest[..<r.lowerBound]); nth = n
            }
            let hits = tree().filter { $0.text == text && $0.frame.width > 0 }
            guard nth >= 1, hits.count >= nth else { return log("clicktext: no \"\(text)\" #\(nth) (\(hits.count) found)") }
            let f = hits[nth - 1].frame
            await click(CGPoint(x: f.midX, y: f.midY), right: false, count: 1, mods: [])
            log("clicktext \"\(text)\" #\(nth) at \(Int(f.midX)),\(Int(f.midY)) (of \(hits.count))")
        case "key":
            guard let name = words.first else { return }
            await key(name, mods: mods(1))
            log("key \(rest)")
        case "type":
            for ch in rest { await key(String(ch), mods: []) }
            log("type \(rest)")
        case "undo":
            let can = model.canUndo
            model.performUndo()
            log(can ? "undo" : "FAILED: undo (nothing to undo)")
        case "import":
            model.importSong(URL(fileURLWithPath: rest))
            log("import \(rest)")
        case "open":
            model.open(URL(fileURLWithPath: rest))
            log("open \(rest)")
        case "export":
            model.exportMaster(to: URL(fileURLWithPath: rest))
            log("export \(rest)")
        case "newbeat":
            model.newBeat(title: rest.isEmpty ? "새 비트" : rest, template: .boomBap, showVibePicker: true)
            log("newbeat \(rest)")
        case "pane":
            switch rest {
            case "master": model.openTool(.master); log("pane master")
            case "checkup": model.openTool(.checkup); log("pane checkup")
            case "marks", "close": model.closeTool(); log("pane \(rest)")
            default: log("FAILED: pane \(rest)")
            }
        case "attachlyrics":
            model.attachLyrics(URL(fileURLWithPath: rest))
            log("attachlyrics \(rest)")
        case "exportarchive":
            model.exportProjectArchive(to: URL(fileURLWithPath: rest))
            log("exportarchive \(rest)")
        case "importslug":
            let split = rest.split(separator: " ", maxSplits: 1).map(String.init)
            guard split.count == 2 else { return log("bad: \(line)") }
            model.importSong(URL(fileURLWithPath: split[1]), slug: split[0])
            log("importslug \(split[0]) \(split[1])")
        case "clickid":
            guard let v = liveHooks().first(where: { $0.hookID == rest }),
                  let w = v.window, !v.isHiddenOrHasHiddenAncestor,
                  v.bounds.width > 1, v.bounds.height > 1, v.hookEnabled else {
                return log("FAILED: clickid \(rest) (missing or disabled)")
            }
            v.scrollToVisible(v.bounds.insetBy(dx: -8, dy: -24))
            await sleep(0.15)
            let visible = v.bounds.intersection(v.visibleRect)
            guard !visible.isNull, visible.width > 1, visible.height > 1 else {
                return log("FAILED: clickid \(rest) (offscreen)")
            }
            let winRect = v.convert(visible, to: nil)
            let local = localRect(w.convertToScreen(winRect))
            await click(CGPoint(x: local.midX, y: local.midY), right: false, count: 1, mods: [])
            log("clickid \(rest) at \(Int(local.midX)),\(Int(local.midY))")
        case "dclickid":
            guard let v = liveHooks().first(where: { $0.hookID == rest }),
                  let w = v.window, !v.isHiddenOrHasHiddenAncestor,
                  v.bounds.width > 1, v.bounds.height > 1, v.hookEnabled else {
                return log("FAILED: dclickid \(rest) (missing or disabled)")
            }
            v.scrollToVisible(v.bounds.insetBy(dx: -8, dy: -24))
            await sleep(0.15)
            let visible = v.bounds.intersection(v.visibleRect)
            guard !visible.isNull, visible.width > 1, visible.height > 1 else {
                return log("FAILED: dclickid \(rest) (offscreen)")
            }
            let winRect = v.convert(visible, to: nil)
            let local = localRect(w.convertToScreen(winRect))
            await click(CGPoint(x: local.midX, y: local.midY), right: false, count: 2, mods: [])
            log("dclickid \(rest) at \(Int(local.midX)),\(Int(local.midY))")
        case "dragid":
            guard words.count >= 3, let dx = Double(words[1]), let dy = Double(words[2]) else {
                return log("bad: \(line)")
            }
            let id = words[0]
            guard let v = liveHooks().first(where: { $0.hookID == id }),
                  let w = v.window, !v.isHiddenOrHasHiddenAncestor,
                  v.bounds.width > 1, v.bounds.height > 1, v.hookEnabled else {
                return log("FAILED: dragid \(id) (missing or disabled)")
            }
            v.scrollToVisible(v.bounds.insetBy(dx: -8, dy: -24))
            await sleep(0.15)
            let visible = v.bounds.intersection(v.visibleRect)
            guard !visible.isNull, visible.width > 1, visible.height > 1 else {
                return log("FAILED: dragid \(id) (offscreen)")
            }
            let winRect = v.convert(visible, to: nil)
            let local = localRect(w.convertToScreen(winRect))
            let start = CGPoint(x: local.midX, y: local.midY)
            let end = CGPoint(x: start.x + dx, y: start.y + dy)
            await drag(start, end, seconds: 0.35)
            log("dragid \(id) \(Int(start.x)),\(Int(start.y)) -> \(Int(end.x)),\(Int(end.y))")
        case "helpsheet":
            model.showHelpSheet = rest != "off"
            log("helpsheet \(model.showHelpSheet)")
        case "onboarding":
            model.replayOnboarding()
            log("onboarding")
        case "log":
            log(rest)
        case "quit":
            log("quit")
            NSApp.terminate(nil)
        default:
            log("unknown step: \(line)")
        }
    }

    private static func flags(_ s: String) -> NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        for part in s.split(separator: ",") {
            switch part {
            case "cmd": f.insert(.command)
            case "shift": f.insert(.shift)
            case "opt": f.insert(.option)
            case "ctrl": f.insert(.control)
            default: break
            }
        }
        return f
    }

    // MARK: - Windows and points

    /// The document window: the largest visible one that is neither a panel nor a sheet.
    private static func main() -> NSWindow? {
        if let w = mainWindow, w.isVisible { return w }
        let w = NSApp.windows
            .filter { $0.isVisible && $0.contentView != nil && !($0 is NSPanel) && !$0.isSheet && $0.parent == nil }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        mainWindow = w
        return w
    }

    /// A point from the main window's top left, on the screen.
    private static func screenPoint(_ p: CGPoint) -> CGPoint? {
        guard let w = main(), let v = w.contentView else { return nil }
        let inView = CGPoint(x: p.x, y: v.isFlipped ? p.y : v.bounds.height - p.y)
        return w.convertPoint(toScreen: v.convert(inView, to: nil))
    }

    /// A screen rectangle, in points from the main window's top left.
    private static func localRect(_ r: CGRect) -> CGRect {
        guard let w = main(), let v = w.contentView else { return r }
        let origin = w.convertPoint(toScreen: v.convert(CGPoint(x: 0, y: v.isFlipped ? 0 : v.bounds.height), to: nil))
        return CGRect(x: r.minX - origin.x, y: origin.y - r.maxY, width: r.width, height: r.height)
    }

    /// The front visible window under a screen point (a sheet, a popover, a menu or the main window).
    private static func window(at sp: CGPoint) -> NSWindow? {
        NSApp.orderedWindows.first { $0.isVisible && $0.frame.contains(sp) } ?? main()
    }

    // MARK: - Events

    @discardableResult
    private static func post(_ type: NSEvent.EventType, _ p: CGPoint, window fixed: NSWindow?, clicks: Int,
                             mods: NSEvent.ModifierFlags = []) -> NSWindow? {
        guard let sp = screenPoint(p), let w = fixed ?? window(at: sp) else { return nil }
        eventNumber += 1
        guard let e = NSEvent.mouseEvent(with: type, location: w.convertPoint(fromScreen: sp), modifierFlags: mods,
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                         context: nil, eventNumber: eventNumber, clickCount: clicks,
                                         pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1) else { return nil }
        if type == .leftMouseDown || type == .rightMouseDown {
            let hit = w.contentView?.superview?.hitTest(e.locationInWindow) ?? w.contentView?.hitTest(e.locationInWindow)
            if let hit, !NSApp.isActive { takeFirstMouse(hit, e) }
            if verbose {
                log("  down in \(Swift.type(of: w)) active=\(NSApp.isActive) hit=\(hit.map { String(describing: Swift.type(of: $0)) } ?? "nil")")
            }
        }
        NSApp.postEvent(e, atStart: false)
        return w
    }

    private static let verbose = ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT_VERBOSE"] == "1"

    /// A window of an app in the background drops a click on a view that does not take the first mouse, as it
    /// would the click that brings the app forward. The scripted run stays in the background, so for its length
    /// the classes it clicks on are made to take that click (this run only: nothing a person starts sets it, and
    /// the run hands them back when its last step is done). It is the whole class, so a first click on a
    /// window in the background is not something such a run can test.
    private static func takeFirstMouse(_ view: NSView, _ e: NSEvent) {
        guard !view.acceptsFirstMouse(for: e) else { return }
        let cls: AnyClass = type(of: view)
        let sel = #selector(NSView.acceptsFirstMouse(for:))
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let yes: @convention(block) (AnyObject, NSEvent?) -> Bool = { _, _ in true }
        firstMouse.append((cls, method_getImplementation(method)))
        class_replaceMethod(cls, sel, imp_implementationWithBlock(yes), method_getTypeEncoding(method))
    }

    private static func click(_ p: CGPoint, right: Bool, count: Int, mods: NSEvent.ModifierFlags) async {
        let down: NSEvent.EventType = right ? .rightMouseDown : .leftMouseDown
        let up: NSEvent.EventType = right ? .rightMouseUp : .leftMouseUp
        for n in 1...count {
            let w = post(down, p, window: nil, clicks: n, mods: mods)
            await sleep(0.06)
            post(up, p, window: w, clicks: n, mods: mods)
            await sleep(0.08)
        }
        await sleep(0.25)
    }

    private static func drag(_ a: CGPoint, _ b: CGPoint, seconds given: Double) async {
        let seconds = given.isFinite ? min(max(given, 0.05), 30) : 0.4
        let w = post(.leftMouseDown, a, window: nil, clicks: 1)
        await sleep(0.08)
        let steps = max(6, Int(seconds / 0.02))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), window: w, clicks: 1)
            await sleep(seconds / Double(steps))
        }
        await sleep(0.05)
        post(.leftMouseUp, b, window: w, clicks: 1)
        await sleep(0.3)
    }

    private static func scroll(_ p: CGPoint, dx: Double, dy: Double) {
        guard let sp = screenPoint(p), let w = window(at: sp),
              let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                               wheel1: Int32(clamping: Int(dy.isFinite ? min(max(dy, -1e6), 1e6) : 0)),
                               wheel2: Int32(clamping: Int(dx.isFinite ? min(max(dx, -1e6), 1e6) : 0)), wheel3: 0) else { return }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        cg.location = CGPoint(x: sp.x, y: top - sp.y)
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w.windowNumber))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w.windowNumber))
        if let e = NSEvent(cgEvent: cg) { NSApp.postEvent(e, atStart: false) }
    }

    private static let keyCodes: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]
    private static let namedKeys: [String: (UInt16, String)] = [
        "space": (49, " "), "return": (36, "\r"), "esc": (53, "\u{1B}"), "tab": (48, "\t"), "delete": (51, "\u{7F}"),
        "left": (123, "\u{F702}"), "right": (124, "\u{F703}"), "down": (125, "\u{F701}"), "up": (126, "\u{F700}"),
        "home": (115, "\u{F729}"),
    ]

    private static func key(_ name: String, mods: NSEvent.ModifierFlags) async {
        let code: UInt16, chars: String
        if let named = namedKeys[name] { (code, chars) = named }
        else { code = keyCodes[name.lowercased()] ?? 0; chars = name }
        var flags = mods
        if (123...126).contains(code) { flags.insert([.function, .numericPad]) }
        // the window that takes keys: the key one, else the front sheet or panel, else the main window
        guard let w = NSApp.keyWindow ?? NSApp.orderedWindows.first(where: { $0.isVisible && $0.canBecomeKey }) ?? main() else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars.lowercased(),
                                           isARepeat: false, keyCode: code) else { continue }
            // a ⌘ shortcut belongs to the menu bar, which an app in the background does not ask: ask it here
            if type == .keyDown, flags.contains(.command), !NSApp.isActive,
               w.performKeyEquivalent(with: e) || NSApp.mainMenu?.performKeyEquivalent(with: e) == true {
                await sleep(0.2)
                return
            }
            NSApp.postEvent(e, atStart: false)
            await sleep(0.05)
        }
        await sleep(0.2)
    }

    // MARK: - What is on screen

    struct Row {
        var depth: Int
        var role: String
        var text: String
        var extra: String
        var frame: CGRect
        var line: String {
            String(repeating: " ", count: depth) + "\(role) \"\(text)\"" + (extra.isEmpty ? "" : " [\(extra)]")
                + " \(Int(frame.minX)) \(Int(frame.minY)) \(Int(frame.width)) \(Int(frame.height))"
        }
    }

    private static func tree() -> [Row] {
        var rows: [Row] = []
        for w in NSApp.orderedWindows.reversed() where w.isVisible {
            rows.append(Row(depth: 0, role: "window", text: w.title, extra: String(describing: type(of: w)), frame: localRect(w.frame)))
            walk(w, depth: 1, into: &rows)
        }
        return rows
    }

    private static func walk(_ element: Any, depth: Int, into rows: inout [Row]) {
        guard depth < 60, let e = element as? NSAccessibilityProtocol else { return }
        for child in e.accessibilityChildren() ?? [] {
            guard let c = child as? NSAccessibilityProtocol else { continue }
            let role = c.accessibilityRole()?.rawValue.replacingOccurrences(of: "AX", with: "") ?? "?"
            let label = c.accessibilityLabel() ?? ""
            let title = c.accessibilityTitle() ?? ""
            var value = ""
            if let v = c.accessibilityValue() { value = String(describing: v) }
            let text = !label.isEmpty ? label : (!title.isEmpty ? title : value)
            var extra: [String] = []
            if !label.isEmpty, !title.isEmpty, title != label { extra.append("title: \(title)") }
            if !value.isEmpty, value != text { extra.append("value: \(value.prefix(60))") }
            if !c.isAccessibilityEnabled() { extra.append("disabled") }
            if c.isAccessibilitySelected() { extra.append("selected") }
            let frame = localRect(c.accessibilityFrame())
            if !(text.isEmpty && role == "Group") || depth < 3 {
                rows.append(Row(depth: depth, role: role, text: String(text.prefix(80)).replacingOccurrences(of: "\n", with: " "),
                                extra: extra.joined(separator: ", "), frame: frame))
            }
            walk(c, depth: depth + 1, into: &rows)
        }
    }

    private static func state(_ model: AppModel) -> [String: Any] {
        var d: [String: Any] = [
            "project": model.root?.lastPathComponent ?? "",
            "time": (model.clock.time * 1000).rounded() / 1000,
            "duration": model.duration,
            "playing": model.isPlaying,
            "looping": model.looping,
            "active_slot": model.activeSlot,
            "selected_mark": model.selectedMarkID ?? "",
            "takes_folded": model.takesFolded,
            "stems_shown": model.showStems,
            "notes_part": model.notePart ?? "",
            "status": model.status,
            "marks": model.marks.map { m in
                ["id": m.id, "start": m.start, "end": m.end, "kind": m.kind.rawValue, "note": m.note, "status": m.status,
                 "chosen": m.chosen_candidate_id ?? "", "requested": m.requested ?? "", "cards": m.chain?.count ?? 0] as [String: Any]
            },
            "candidates": model.candidates.map { c in
                ["id": c.id, "mark": c.mark_id ?? "", "label": c.shownLabel, "number": model.number(of: c) ?? 0,
                 "archived": model.archived.contains(c.id)] as [String: Any]
            },
            "windows": NSApp.orderedWindows.filter(\.isVisible).map { "\(type(of: $0)) \"\($0.title)\"" },
            "detail_stage": model.showDetailStage,
            "show_spectrum": model.showSpectrum,
            "spectrum_shown": model.spectrumShown,
            "show_lyrics": model.showLyrics,
            "right_panel_width": Double(model.rightPanelWidth),
            "timeline_gutter_width": Double(model.timelineGutterWidth),
            "overview_height": model.overviewHeightOverride.map(Double.init) ?? NSNull(),
            "wave_height": model.waveHeightOverride.map(Double.init) ?? NSNull(),
            "spectro_height": model.spectroHeightOverride.map(Double.init) ?? NSNull(),
            "stem_row_height": model.stemRowHeightOverride.map(Double.init) ?? NSNull(),
            "has_custom_layout": model.hasCustomWorkbenchLayout,
            "checked": model.checkup != nil && !model.checkingUp,
            "findings": model.shownFindings.map { ["check": $0.check, "start": $0.start ?? -1, "fixable": AppModel.easyFixable($0)] as [String: Any] },
            "rendering": model.renderingMarkID ?? "",
            "lyrics_count": model.lines.count,
            "lyrics_source": model.files?.read(LyricsFile.self, "lyrics.json")?.source ?? "",
            "lyrics": model.lines.map { ["text": $0.text, "start": $0.start, "end": $0.end] as [String: Any] },
            "busy": !model.activeJobs.isEmpty || model.isImportingOrCreating,
            "master_loaded": model.loadedSlots.contains(Player.masterSlot),
            "codec_loaded": model.codec != nil && Player.codecSlots.contains { model.loadedSlots.contains($0) },
            "master_ceiling": model.masterSettings.ceiling,
            "loop_start": model.loopRange?.lowerBound ?? -1.0,
            "loop_end": model.loopRange?.upperBound ?? -1.0,
            "hooks": liveHooks().reduce(into: [String: Any]()) { out, h in
                out[h.hookID] = [
                    "text": h.hookText,
                    "enabled": h.hookEnabled,
                    "visible": h.window != nil && !h.isHiddenOrHasHiddenAncestor && h.bounds.width > 1 && h.bounds.height > 1,
                ] as [String: Any]
            },
        ]
        if let b = model.beat {
            d["beat"] = ["playing": b.playing, "looping": b.looping, "detailed": b.detailedMode,
                         "section": b.selectedSectionID, "sections": b.doc.sections.map { "\($0.name) \($0.bars)" },
                         "tab": String(describing: b.editorTab), "tempo": b.doc.tempo] as [String: Any]
        }
        return d
    }

    /// Every visible window, drawn where it stands over the main window (sheets, popovers and menus included).
    private static func snapshot(to path: String) -> Bool {
        guard let w = main(), let view = w.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        let others = NSApp.orderedWindows.reversed().filter { $0.isVisible && $0 !== w && $0.contentView != nil }
        if !others.isEmpty, let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            for other in others {
                // the frame view where there is one: a sheet's or a popover's own edge is part of what is seen
                guard let v = other.contentView?.superview ?? other.contentView,
                      let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: r)
                let local = localRect(other.convertToScreen(v.convert(v.bounds, to: nil)))
                r.draw(in: CGRect(x: local.minX, y: view.bounds.height - local.maxY, width: local.width, height: local.height))
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    private static func liveHooks() -> [SmokeHookView] {
        var out: [SmokeHookView] = []
        func collect(_ view: NSView) {
            if let h = view as? SmokeHookView { out.append(h) }
            for sub in view.subviews { collect(sub) }
        }
        for w in NSApp.orderedWindows.reversed() where w.isVisible {
            if let cv = w.contentView { collect(cv) }
        }
        return out
    }
}

final class SmokeHookView: NSView {
    var hookID: String = ""
    var hookText: String = ""
    var hookEnabled: Bool = true
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct SmokeHookOverlay: NSViewRepresentable {
    let id: String
    let text: String
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> SmokeHookView {
        let v = SmokeHookView()
        v.hookID = id
        v.hookText = text
        v.hookEnabled = isEnabled
        return v
    }

    func updateNSView(_ v: SmokeHookView, context: Context) {
        v.hookID = id
        v.hookText = text
        v.hookEnabled = isEnabled
    }
}
#endif

extension View {
    @ViewBuilder
    func smokeHook(_ id: String, text: String = "") -> some View {
        #if DEBUG || AFTERTAKE_TESTHOOKS
        self.background(SmokeHookOverlay(id: id, text: text))
            .accessibilityIdentifier(id)
        #else
        self.accessibilityIdentifier(id)
        #endif
    }
}
