import AppKit
import Combine
import SwiftUI

/// Lanes, top to bottom: ruler, marks, changed ranges, spectrogram, waveform, lyric words.
struct TimelineLayout {
    let bounds: CGRect
    static let ruler: CGFloat = 18
    static let marks: CGFloat = 20
    static let changed: CGFloat = 7
    static let lyrics: CGFloat = 46

    var marksLane: CGRect { CGRect(x: 0, y: Self.ruler, width: bounds.width, height: Self.marks) }
    var changedLane: CGRect { CGRect(x: 0, y: marksLane.maxY, width: bounds.width, height: Self.changed) }
    private var bodyTop: CGFloat { changedLane.maxY }
    private var bodyHeight: CGFloat { max(40, bounds.height - bodyTop - Self.lyrics) }
    var spectro: CGRect { CGRect(x: 0, y: bodyTop, width: bounds.width, height: (bodyHeight * 0.6).rounded()) }
    var wave: CGRect { CGRect(x: 0, y: spectro.maxY, width: bounds.width, height: bodyHeight - spectro.height) }
    var lyrics: CGRect { CGRect(x: 0, y: wave.maxY, width: bounds.width, height: Self.lyrics) }
}

enum Palette {
    static func kind(_ k: MarkKind) -> NSColor {
        switch k {
        case .noise: return NSColor(calibratedRed: 0.95, green: 0.35, blue: 0.35, alpha: 1)
        case .beat: return NSColor(calibratedRed: 0.30, green: 0.65, blue: 0.95, alpha: 1)
        case .melody: return NSColor(calibratedRed: 0.70, green: 0.45, blue: 0.95, alpha: 1)
        case .ending: return NSColor(calibratedRed: 0.35, green: 0.80, blue: 0.55, alpha: 1)
        case .other: return NSColor(calibratedWhite: 0.65, alpha: 1)
        }
    }
    static let bg = NSColor(calibratedRed: 0.075, green: 0.078, blue: 0.09, alpha: 1)
    static let lane = NSColor(calibratedRed: 0.11, green: 0.115, blue: 0.13, alpha: 1)
    static let wave = NSColor(calibratedRed: 0.55, green: 0.80, blue: 0.95, alpha: 1)
    static let waveCandidate = NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.40, alpha: 1)
    static let text = NSColor(calibratedWhite: 0.92, alpha: 1)
    static let dim = NSColor(calibratedWhite: 0.55, alpha: 1)
    static let selection = NSColor(calibratedRed: 0.40, green: 0.70, blue: 1.0, alpha: 0.20)
    static let playhead = NSColor(calibratedRed: 1.0, green: 0.85, blue: 0.30, alpha: 1)
}

struct TimelineRepresentable: NSViewRepresentable {
    @ObservedObject var model: AppModel

    func makeNSView(context: Context) -> TimelineContainer { TimelineContainer(model: model) }
    func updateNSView(_ view: TimelineContainer, context: Context) {}
}

/// Static content (redrawn on model changes) with a cheap playhead overlay on top (redrawn every frame).
final class TimelineContainer: NSView {
    let content: TimelineContentView
    let overlay: PlayheadOverlay
    private var bag = Set<AnyCancellable>()

    init(model: AppModel) {
        content = TimelineContentView(model: model)
        overlay = PlayheadOverlay(content: content)
        super.init(frame: .zero)
        addSubview(content)
        addSubview(overlay)
        let redraw: () -> Void = { [weak self] in self?.content.needsDisplay = true; self?.overlay.needsDisplay = true }
        model.$marks.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$selection.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$selectedMarkID.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$activeSlot.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$analysisVersion.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$words.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$candidates.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$looping.sink { _ in DispatchQueue.main.async(execute: redraw) }.store(in: &bag)
        model.$root.sink { [weak self] _ in DispatchQueue.main.async { self?.content.fitAll() } }.store(in: &bag)
        model.$debugView.sink { [weak self] v in
            guard let v else { return }
            DispatchQueue.main.async { self?.content.setView(v.0, v.1) }
        }.store(in: &bag)
        model.clock.$time.sink { [weak self] t in
            DispatchQueue.main.async {
                guard let self else { return }
                if model.isPlaying { self.content.follow(t) }
                self.overlay.needsDisplay = true
            }
        }.store(in: &bag)
        model.$revealRequest.sink { [weak self] r in
            DispatchQueue.main.async { self?.content.reveal(r.time) }
        }.store(in: &bag)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        content.frame = bounds
        overlay.frame = bounds
    }
}

final class PlayheadOverlay: NSView {
    weak var content: TimelineContentView?
    init(content: TimelineContentView) { self.content = content; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // clicks go to the content view

    override func draw(_ dirtyRect: NSRect) {
        guard let c = content, let model = c.model else { return }
        let x = c.x(model.cursor)
        guard x >= -1, x <= bounds.width + 1 else { return }
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.setFillColor(Palette.playhead.cgColor)
        ctx.fill(CGRect(x: x - 0.5, y: TimelineLayout.ruler, width: 1.5, height: bounds.height - TimelineLayout.ruler))
        // current word highlight
        if let w = model.word(at: model.cursor) {
            let l = TimelineLayout(bounds: bounds).lyrics
            let r = CGRect(x: c.x(w.s), y: l.minY + 3, width: max(2, c.x(w.e) - c.x(w.s)), height: l.height - 6)
            ctx.setStrokeColor(Palette.playhead.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
        }
    }
}

final class TimelineContentView: NSView {
    weak var model: AppModel?
    /// Viewport: seconds at the left edge, pixels per second.
    private(set) var viewStart: Double = 0
    private(set) var pps: Double = 10
    private var dragStart: CGFloat?
    private var dragging = false
    private var draggingMark: (id: String, edge: Int, grab: Double)?   // edge: 0 = move, -1 = start, 1 = end

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }

    // MARK: coordinates

    var duration: Double { max(model?.duration ?? 1, 0.1) }
    var minPPS: Double { Double(max(bounds.width, 100)) / duration }
    let maxPPS: Double = 40_000   // 1 ms = 40 px

    func x(_ t: Double) -> CGFloat { CGFloat((t - viewStart) * pps) }
    func t(_ x: CGFloat) -> Double { viewStart + Double(x) / pps }

    private func clampView() {
        pps = min(maxPPS, max(minPPS, pps))
        let visible = Double(bounds.width) / pps
        viewStart = min(max(0, viewStart), max(0, duration - visible))
    }

    func fitAll() {
        pps = minPPS
        viewStart = 0
        needsDisplay = true
    }

    func reveal(_ time: Double) {
        let visible = Double(bounds.width) / pps
        if time < viewStart || time > viewStart + visible {
            viewStart = time - visible * 0.25
            clampView()
            needsDisplay = true
        }
    }

    /// While playing, page forward when the playhead leaves the view.
    func follow(_ time: Double) {
        let visible = Double(bounds.width) / pps
        if time > viewStart + visible * 0.95 || time < viewStart {
            viewStart = time - visible * 0.05
            clampView()
            needsDisplay = true
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let wasFit = abs(pps - minPPS) < 1e-6
        super.setFrameSize(newSize)
        if wasFit { pps = minPPS }
        clampView()
    }

    func zoom(by factor: Double, around px: CGFloat) {
        let anchor = t(px)
        pps *= factor
        clampView()
        viewStart = anchor - Double(px) / pps
        clampView()
        needsDisplay = true
        superview?.subviews.forEach { $0.needsDisplay = true }
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let L = TimelineLayout(bounds: bounds)
        ctx.setFillColor(Palette.bg.cgColor)
        ctx.fill(bounds)
        for lane in [L.marksLane, L.lyrics] {
            ctx.setFillColor(Palette.lane.cgColor)
            ctx.fill(lane)
        }
        let slot = model.loadedSlots.contains(model.activeSlot) ? model.activeSlot : 0
        drawSpectrogram(ctx, L.spectro, model.spectrograms[slot] ?? model.spectrograms[0])
        drawWave(ctx, L.wave, slot: slot, model: model)
        drawRuler(ctx, L)
        drawChanged(ctx, L.changedLane, model)
        drawMarks(ctx, L, model)
        drawWords(ctx, L.lyrics, model)
        drawSelection(ctx, L, model)
        if model.status.isEmpty, model.player?.source(0) == nil, model.root != nil {
            drawText("오디오 읽는 중…", at: CGPoint(x: 12, y: L.spectro.midY), color: Palette.dim, size: 13)
        }
    }

    private func drawRuler(_ ctx: CGContext, _ L: TimelineLayout) {
        let visible = Double(bounds.width) / pps
        let steps: [Double] = [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 2, 5, 10, 15, 30, 60]
        let step = steps.first { $0 * pps >= 70 } ?? 60
        var tt = (viewStart / step).rounded(.down) * step
        ctx.setFillColor(NSColor(calibratedWhite: 1, alpha: 0.18).cgColor)
        while tt <= viewStart + visible {
            let px = x(tt)
            ctx.fill(CGRect(x: px, y: 10, width: 1, height: 8))
            let label = step < 0.01 ? String(format: "%.3f", tt.truncatingRemainder(dividingBy: 60))
                : step < 1 ? Fmt.time(tt, ms: true) : Fmt.time(tt).replacingOccurrences(of: ".0", with: "")
            drawText(label, at: CGPoint(x: px + 3, y: 2), color: Palette.dim, size: 9.5)
            tt += step
        }
    }

    private func drawSpectrogram(_ ctx: CGContext, _ r: CGRect, _ sp: Spectrogram?) {
        guard let sp else { return }
        let colDur = Double(sp.hop) / sp.sampleRate
        let c0 = max(0, Int(((viewStart - sp.timeOffset) / colDur).rounded(.down)))
        let visible = Double(bounds.width) / pps
        let c1 = min(sp.image.width, Int(((viewStart + visible - sp.timeOffset) / colDur).rounded(.up)) + 1)
        guard c1 > c0, let crop = sp.image.cropping(to: CGRect(x: c0, y: 0, width: c1 - c0, height: sp.rows)) else { return }
        let x0 = x(sp.timeOffset + Double(c0) * colDur), x1 = x(sp.timeOffset + Double(c1) * colDur)
        ctx.saveGState()
        ctx.clip(to: r)
        ctx.interpolationQuality = pps > 200 ? .none : .medium
        // CGContext draws images bottom-up; this view is flipped
        ctx.translateBy(x: 0, y: r.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(crop, in: CGRect(x: x0, y: 0, width: x1 - x0, height: r.height))
        ctx.restoreGState()
        // frequency guides
        for hz in [100.0, 1000, 5000, 10000] where hz < sp.fMax {
            let y = r.minY + CGFloat(sp.row(for: hz) / Double(sp.rows)) * r.height
            ctx.setFillColor(NSColor(calibratedWhite: 1, alpha: 0.10).cgColor)
            ctx.fill(CGRect(x: 0, y: y, width: bounds.width, height: 0.5))
            drawText(hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))", at: CGPoint(x: 3, y: y - 11),
                     color: NSColor(calibratedWhite: 1, alpha: 0.35), size: 9)
        }
    }

    private func drawWave(_ ctx: CGContext, _ r: CGRect, slot: Int, model: AppModel) {
        ctx.setFillColor(NSColor(calibratedWhite: 1, alpha: 0.06).cgColor)
        ctx.fill(CGRect(x: 0, y: r.midY, width: bounds.width, height: 0.5))
        guard let pcm = model.player?.source(slot) else { return }
        let color = slot == 0 ? Palette.wave : Palette.waveCandidate
        let mid = r.midY, half = r.height / 2 * 0.95
        let sr = pcm.sampleRate
        let width = Int(bounds.width)
        let framesPerPx = sr / pps
        ctx.setFillColor(color.withAlphaComponent(0.85).cgColor)
        if framesPerPx > 64, let pk = model.peaks[slot] {
            for px in 0..<width {
                let a = Int(t(CGFloat(px)) * sr) / pk.blockSize, b = Int(t(CGFloat(px + 1)) * sr) / pk.blockSize
                guard a < pk.mins.count, b >= 0 else { continue }
                var lo: Float = 0, hi: Float = 0
                for i in max(0, a)...min(pk.mins.count - 1, max(a, b)) { lo = min(lo, pk.mins[i]); hi = max(hi, pk.maxs[i]) }
                let y0 = mid - CGFloat(hi) * half, y1 = mid - CGFloat(lo) * half
                ctx.fill(CGRect(x: CGFloat(px), y: y0, width: 1, height: max(1, y1 - y0)))
            }
        } else {
            // zoomed in: draw the samples themselves (mono mix)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(1)
            let f0 = max(0, Int(t(0) * sr) - 1), f1 = min(pcm.frames - 1, Int(t(bounds.width) * sr) + 1)
            guard f1 > f0 else { return }
            ctx.beginPath()
            for f in f0...f1 {
                var m: Float = 0
                for c in 0..<pcm.channels { m += pcm.sample(f, c) }
                m /= Float(pcm.channels)
                let p = CGPoint(x: x(Double(f) / sr), y: mid - CGFloat(m) * half)
                if f == f0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
            }
            ctx.strokePath()
        }
    }

    /// Where candidates differ from the original: every candidate faint, the one being heard bright.
    private func drawChanged(_ ctx: CGContext, _ r: CGRect, _ model: AppModel) {
        let sorted = model.candidates.sorted { ($0.slot == model.activeSlot ? 1 : 0) < ($1.slot == model.activeSlot ? 1 : 0) }
        for c in sorted {
            let on = c.slot != nil && c.slot == model.activeSlot
            let color = Palette.waveCandidate.withAlphaComponent(on ? 0.95 : 0.3).cgColor
            for span in c.changed ?? [] where span.count == 2 {
                let a = x(span[0]), b = x(span[1])
                guard b >= 0, a <= bounds.width else { continue }
                ctx.setFillColor(color)   // drawing the label text below changes the fill color
                ctx.fill(CGRect(x: a, y: r.minY + 1, width: max(2, b - a), height: r.height - 2))
                if on || b - a > 30, let slot = c.slot {
                    drawText("\(slot)", at: CGPoint(x: a + 2, y: r.minY - 3), color: .black, size: 8)
                }
            }
        }
    }

    /// Debug: show [a, b] seconds.
    func setView(_ a: Double, _ b: Double) {
        guard b > a else { return }
        pps = Double(bounds.width) / (b - a)
        viewStart = a
        clampView()
        needsDisplay = true
        superview?.subviews.forEach { $0.needsDisplay = true }
    }

    private func drawMarks(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        let lane = L.marksLane
        for m in model.marks {
            let a = x(m.start), b = x(m.end)
            guard b >= -10, a <= bounds.width + 10 else { continue }
            let col = Palette.kind(m.kind)
            let selected = m.id == model.selectedMarkID
            let alpha: CGFloat = m.status == "resolved" ? 0.45 : 1
            if m.isPoint {
                ctx.setFillColor(col.withAlphaComponent(alpha).cgColor)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: a - 6, y: lane.minY + 2))
                ctx.addLine(to: CGPoint(x: a + 6, y: lane.minY + 2))
                ctx.addLine(to: CGPoint(x: a, y: lane.maxY - 2))
                ctx.closePath()
                ctx.fillPath()
                ctx.setFillColor(col.withAlphaComponent(selected ? 0.9 : 0.45 * alpha).cgColor)
                ctx.fill(CGRect(x: a - 0.5, y: lane.maxY, width: selected ? 1.5 : 1, height: L.wave.maxY - lane.maxY))
            } else {
                let rr = CGRect(x: a, y: lane.minY + 3, width: max(3, b - a), height: lane.height - 6)
                ctx.setFillColor(col.withAlphaComponent(0.75 * alpha).cgColor)
                ctx.fill(rr)
                ctx.setFillColor(col.withAlphaComponent((selected ? 0.16 : 0.07) * alpha).cgColor)
                ctx.fill(CGRect(x: a, y: lane.maxY, width: max(1, b - a), height: L.wave.maxY - lane.maxY))
            }
            if selected {
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(1.5)
                ctx.stroke(CGRect(x: a - (m.isPoint ? 7 : 1), y: lane.minY + 1, width: max(3, b - a) + (m.isPoint ? 14 : 2),
                                  height: lane.height - 2))
            }
            if b - a > 40 || m.isPoint {
                let label = m.kind.label + (m.status == "resolved" ? " ✓" : "")
                drawText(label, at: CGPoint(x: (m.isPoint ? a + 8 : a + 4), y: lane.minY + 3), color: .white, size: 10)
            }
        }
    }

    private func drawWords(_ ctx: CGContext, _ r: CGRect, _ model: AppModel) {
        let visible0 = viewStart, visible1 = viewStart + Double(bounds.width) / pps
        var lastLine = -1
        for w in model.words where w.e >= visible0 && w.s <= visible1 {
            let a = x(w.s), b = x(w.e)
            let box = CGRect(x: a, y: r.minY + 3, width: max(1, b - a), height: r.height - 6)
            ctx.setFillColor((w.est ? NSColor(calibratedWhite: 1, alpha: 0.04) : NSColor(calibratedWhite: 1, alpha: 0.09)).cgColor)
            ctx.fill(box.insetBy(dx: 0.5, dy: 0))
            ctx.setFillColor(NSColor(calibratedWhite: 1, alpha: 0.25).cgColor)
            ctx.fill(CGRect(x: a, y: r.minY + 3, width: 1, height: r.height - 6))
            if w.line != lastLine {
                drawText("\(w.line)", at: CGPoint(x: a + 2, y: r.minY + 3), color: Palette.dim, size: 8.5)
                lastLine = w.line
            }
            let attrs = textAttrs(color: w.est ? Palette.dim : Palette.text, size: 13)
            let size = (w.text as NSString).size(withAttributes: attrs)
            if size.width < box.width - 2 || pps > 60 {
                ctx.saveGState()
                ctx.clip(to: box)
                (w.text as NSString).draw(at: CGPoint(x: a + 3, y: r.minY + 18), withAttributes: attrs)
                ctx.restoreGState()
            }
        }
    }

    private func drawSelection(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        guard let s = model.selection else { return }
        let a = x(s.lowerBound), b = x(s.upperBound)
        ctx.setFillColor(Palette.selection.cgColor)
        ctx.fill(CGRect(x: a, y: TimelineLayout.ruler, width: max(1, b - a), height: bounds.height - TimelineLayout.ruler))
        ctx.setFillColor(NSColor(calibratedRed: 0.4, green: 0.7, blue: 1, alpha: 0.8).cgColor)
        ctx.fill(CGRect(x: a, y: TimelineLayout.ruler, width: 1, height: bounds.height))
        ctx.fill(CGRect(x: b, y: TimelineLayout.ruler, width: 1, height: bounds.height))
        if model.looping {
            drawText("반복", at: CGPoint(x: a + 4, y: L.spectro.minY + 3), color: .white, size: 10)
        }
    }

    private func textAttrs(color: NSColor, size: CGFloat) -> [NSAttributedString.Key: Any] {
        [.foregroundColor: color, .font: NSFont.systemFont(ofSize: size, weight: .medium)]
    }

    private func drawText(_ s: String, at p: CGPoint, color: NSColor, size: CGFloat) {
        (s as NSString).draw(at: p, withAttributes: textAttrs(color: color, size: size))
    }

    // MARK: mouse

    private func markHit(_ p: CGPoint) -> (Mark, Int)? {
        guard let model else { return nil }
        let L = TimelineLayout(bounds: bounds)
        guard p.y >= L.marksLane.minY, p.y <= L.marksLane.maxY else { return nil }
        for m in model.marks.reversed() {
            let a = x(m.start), b = x(m.end)
            if m.isPoint {
                if abs(p.x - a) <= 7 { return (m, 0) }
            } else if p.x >= a - 4 && p.x <= b + 4 {
                if abs(p.x - a) <= 4 { return (m, -1) }
                if abs(p.x - b) <= 4 { return (m, 1) }
                return (m, 0)
            }
        }
        return nil
    }

    override func mouseDown(with e: NSEvent) {
        guard let model else { return }
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        let L = TimelineLayout(bounds: bounds)
        dragging = false
        draggingMark = nil
        if let (m, edge) = markHit(p) {
            model.selectMark(m.id, reveal: false)   // keep the view still under the mouse while dragging
            draggingMark = (m.id, edge, t(p.x) - m.start)
            return
        }
        if p.y >= L.lyrics.minY, let w = model.words.first(where: { x($0.s) <= p.x && p.x < x($0.e) }) {
            if e.clickCount >= 2 { model.playWord(w) } else {
                model.selectedMarkID = nil
                model.selection = nil
                model.seek(w.s)
                model.selectionChanged()
            }
            return
        }
        dragStart = p.x
    }

    override func mouseDragged(with e: NSEvent) {
        guard let model else { return }
        let p = convert(e.locationInWindow, from: nil)
        if let dm = draggingMark {
            let tt = t(p.x)
            model.updateMark(dm.id) { m in
                switch dm.edge {
                case -1: m.start = min(tt, m.end)
                case 1: m.end = max(tt, m.start)
                default:
                    let len = m.end - m.start
                    m.start = tt - dm.grab
                    m.end = m.start + len
                }
            }
            return
        }
        guard let s = dragStart else { return }
        if abs(p.x - s) > 3 { dragging = true }
        if dragging {
            let a = t(min(s, p.x)), b = t(max(s, p.x))
            model.selectedMarkID = nil
            model.selection = max(0, a)...min(duration, b)
        }
    }

    override func mouseUp(with e: NSEvent) {
        guard let model else { return }
        defer { dragStart = nil; draggingMark = nil }
        if draggingMark != nil { return }
        let p = convert(e.locationInWindow, from: nil)
        if dragging {
            if let s = model.selection { model.seek(s.lowerBound) }
            model.selectionChanged()
        } else if dragStart != nil {
            model.selectedMarkID = nil
            model.selection = nil
            model.seek(t(p.x))
            model.selectionChanged()
        }
        dragging = false
    }

    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) {
            let p = convert(e.locationInWindow, from: nil)
            zoom(by: pow(1.01, Double(e.scrollingDeltaY)), around: p.x)
            return
        }
        let dx = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) ? e.scrollingDeltaX : e.scrollingDeltaY
        viewStart -= Double(dx) / pps * (e.hasPreciseScrollingDeltas ? 1 : 8)
        clampView()
        needsDisplay = true
        superview?.subviews.forEach { $0.needsDisplay = true }
    }

    override func magnify(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        zoom(by: 1 + Double(e.magnification), around: p.x)
    }

    // MARK: keys

    override func keyDown(with e: NSEvent) {
        guard let model else { return }
        let shift = e.modifierFlags.contains(.shift)
        switch e.keyCode {
        case 49: model.togglePlay(); return                         // space
        case 123, 124:                                              // left, right
            let dir: Double = e.keyCode == 123 ? -1 : 1
            if model.selectedMarkID != nil { model.nudgeSelectedMark(dir * (shift ? 0.001 : 0.01)) }
            else { model.seek(model.cursor + dir * (shift ? 0.1 : 1)) }
            return
        case 51, 117:                                               // delete
            if let id = model.selectedMarkID { model.deleteMark(id) }
            return
        case 53:                                                    // escape
            model.selectedMarkID = nil
            model.selection = nil
            model.looping = false
            return
        default: break
        }
        guard !e.modifierFlags.contains(.command) else { super.keyDown(with: e); return }
        // key codes, not characters: with the Korean input source "m" arrives as "ㅡ"
        let digits: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
                                     82: 0, 83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9]
        if let d = digits[e.keyCode] { model.setActive(d); return }
        switch e.keyCode {
        case 37: model.looping.toggle()                                   // L
        case 46: model.addMark()                                          // M
        case 50: model.toggleAB()                                         // ` (₩ on Korean layouts)
        case 24, 69: zoom(by: 1.6, around: x(model.cursor).clamped(0, bounds.width))    // = / keypad +
        case 27, 78: zoom(by: 1 / 1.6, around: x(model.cursor).clamped(0, bounds.width)) // - / keypad -
        case 3: fitAll(); superview?.subviews.forEach { $0.needsDisplay = true }          // F
        default: super.keyDown(with: e)
        }
    }
}

extension CGFloat {
    func clamped(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat { Swift.min(hi, Swift.max(lo, self)) }
}
