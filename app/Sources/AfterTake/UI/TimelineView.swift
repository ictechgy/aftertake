import AppKit
import Combine
import SwiftUI

/// Lanes, top to bottom: time ruler (with mark pins), lyrics, sound (waveform), and optionally frequency.
/// Marks are light bands across the lanes with a pin in the ruler.
struct TimelineLayout {
    let bounds: CGRect
    let showSpectrum: Bool
    var stemCount: Int = 0
    /// Lane names live left of the time area; with stems it is wider and holds each part's notes / solo / mute buttons.
    var gutter: CGFloat = 48
    /// 음표: semitone rows in the piano-roll lane (0: lane hidden).
    var noteRows: Int = 0
    var scrollY: CGFloat = 0
    static let gutterPlain: CGFloat = 48
    static let gutterStems: CGFloat = 144
    /// Over the stem rows, in the gutter: the names of the button columns (음표 · 솔로 · 뮤트).
    static let stemHeader: CGFloat = 15
    static let ruler: CGFloat = 40     // time labels on top, mark pins on their own row below
    static let lyrics: CGFloat = 68   // section names, then lyrics, then the line being sung
    static let gap: CGFloat = 8

    static let waveMax: CGFloat = 260   // the sound lane sits right under the lyrics when room allows
    static let waveWithSpectrum: CGFloat = 160
    static let waveMin: CGFloat = 120
    static let spectroMin: CGFloat = 140

    var rulerLane: CGRect { CGRect(x: 0, y: 0, width: bounds.width, height: Self.ruler) }
    var lyricsLane: CGRect { CGRect(x: 0, y: Self.ruler, width: bounds.width, height: Self.lyrics) }
    private var rest: CGFloat { max(60, bounds.height - lyricsLane.maxY - Self.gap) }
    /// 악기별 소리: one thin row per part under the sound lane (thinner when there are many).
    /// With the solo / mute buttons in the gutter a row is at least 26 points, so the buttons stay easy to hit.
    var stemRow: CGFloat { stemCount <= 2 ? 48 : stemCount <= 4 ? 36 : 26 }
    private var stemsHeight: CGFloat { stemCount > 0 ? CGFloat(stemCount) * stemRow + Self.gap + Self.stemHeader : 0 }
    /// 음표: one part's notes as a piano roll, between the sound and the instruments, about 8 points a semitone.
    var showNotes: Bool { noteRows > 0 }
    var notesHeight: CGFloat {
        let want = min(240, max(96, CGFloat(noteRows) * 8 + 4))
        return max(96, want)
    }
    private var notesSpace: CGFloat { showNotes ? notesHeight + Self.gap : 0 }
    private var spectroReserve: CGFloat { showSpectrum ? Self.gap * 2 + Self.spectroMin : 0 }
    private var waveBase: CGRect {
        let ideal = showSpectrum ? Self.waveWithSpectrum : Self.waveMax
        let h = max(Self.waveMin, min(rest - stemsHeight - notesSpace - spectroReserve, ideal))
        return CGRect(x: 0, y: lyricsLane.maxY + Self.gap, width: bounds.width, height: h)
    }
    private var notesBase: CGRect {
        guard showNotes else { return .zero }
        return CGRect(x: 0, y: waveBase.maxY + Self.gap, width: bounds.width, height: notesHeight)
    }
    private var stemsBase: CGRect {
        guard stemCount > 0 else { return .zero }
        let top = showNotes ? notesBase.maxY : waveBase.maxY
        return CGRect(x: 0, y: top + Self.gap + Self.stemHeader, width: bounds.width, height: CGFloat(stemCount) * stemRow)
    }
    private var spectroBase: CGRect {
        guard showSpectrum else { return .zero }
        let y = (stemCount > 0 ? stemsBase.maxY : showNotes ? notesBase.maxY : waveBase.maxY) + Self.gap * 2
        return CGRect(x: 0, y: y, width: bounds.width, height: max(Self.spectroMin, bounds.height - y))
    }
    var contentBottom: CGFloat {
        if showSpectrum { return spectroBase.maxY }
        if stemCount > 0 { return stemsBase.maxY > bounds.height ? stemsBase.maxY + Self.gap : stemsBase.maxY }
        if showNotes { return notesBase.maxY > bounds.height ? notesBase.maxY + Self.gap : notesBase.maxY }
        return waveBase.maxY
    }
    var maxScrollY: CGFloat { max(0, contentBottom - bounds.height) }
    var clampedScrollY: CGFloat { min(maxScrollY, max(0, scrollY)) }
    var wave: CGRect { waveBase.offsetBy(dx: 0, dy: -clampedScrollY) }
    var notesLane: CGRect { notesBase == .zero ? .zero : notesBase.offsetBy(dx: 0, dy: -clampedScrollY) }
    var stemsLane: CGRect { stemsBase == .zero ? .zero : stemsBase.offsetBy(dx: 0, dy: -clampedScrollY) }
    func stemRect(_ i: Int) -> CGRect {
        CGRect(x: 0, y: stemsLane.minY + CGFloat(i) * stemRow, width: bounds.width, height: stemRow)
    }
    var spectro: CGRect { spectroBase == .zero ? .zero : spectroBase.offsetBy(dx: 0, dy: -clampedScrollY) }
}

private final class MarkAccessibilityElement: NSAccessibilityElement {
    weak var model: AppModel?
    let markID: String

    init(model: AppModel, markID: String) {
        self.model = model
        self.markID = markID
        super.init()
    }

    override func accessibilityPerformPress() -> Bool {
        MainActor.assumeIsolated {
            model?.selectMark(markID)
            return true
        }
    }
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
        let later = { (_: Any) in DispatchQueue.main.async(execute: redraw) }
        model.$marks.sink(receiveValue: later).store(in: &bag)
        model.$selection.sink(receiveValue: later).store(in: &bag)
        model.$selectedMarkID.sink(receiveValue: later).store(in: &bag)
        model.$activeSlot.sink(receiveValue: later).store(in: &bag)
        model.$analysisVersion.sink(receiveValue: later).store(in: &bag)
        model.$words.sink(receiveValue: later).store(in: &bag)
        model.$candidates.sink(receiveValue: later).store(in: &bag)
        model.$looping.sink(receiveValue: later).store(in: &bag)
        model.$showSpectrum.dropFirst().removeDuplicates().sink { [weak self] on in
            DispatchQueue.main.async {
                guard let self else { return }
                if on { self.content.revealSpectrum() } else { self.content.clampVerticalScroll() }
                redraw()
            }
        }.store(in: &bag)
        model.$searches.sink(receiveValue: later).store(in: &bag)
        model.$selectionBand.sink(receiveValue: later).store(in: &bag)
        model.$dismissedSuggestions.sink(receiveValue: later).store(in: &bag)
        model.$stems.sink { [weak self] _ in DispatchQueue.main.async { self?.content.clampVerticalScroll(); redraw() } }.store(in: &bag)
        model.$soloStems.sink(receiveValue: later).store(in: &bag)
        model.$mutedStems.sink(receiveValue: later).store(in: &bag)
        model.$loadedStems.sink(receiveValue: later).store(in: &bag)   // a faint solo / mute button lights up when its audio is in
        model.$melody.sink(receiveValue: later).store(in: &bag)
        model.$tempo.sink(receiveValue: later).store(in: &bag)       // 마디 lines
        model.$notePart.sink { [weak self] _ in DispatchQueue.main.async { self?.content.clampVerticalScroll(); redraw() } }.store(in: &bag)
        model.$pickedNote.sink(receiveValue: later).store(in: &bag)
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
        model.$zoomRequest.dropFirst().sink { [weak self] z in
            DispatchQueue.main.async {
                guard let c = self?.content else { return }
                let px = c.x(model.cursor).clamped(c.gutter, c.bounds.width)
                switch z.command {
                case .fit: c.fitAll()
                case .zoomIn: c.zoom(by: 1.6, around: px)
                case .zoomOut: c.zoom(by: 1 / 1.6, around: px)
                case .start: c.showStart()
                }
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
        guard let c = content, let model = c.model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let L = c.layout
        drawSung(ctx, c, model, L.lyricsLane)
        let x = c.x(model.cursor)
        guard x >= c.gutter - 1, x <= bounds.width + 1 else { return }
        ctx.setFillColor(Theme.playhead.cgColor)
        ctx.fill(CGRect(x: x - 0.75, y: TimelineLayout.ruler, width: 1.5, height: bounds.height - TimelineLayout.ruler))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x - 5, y: TimelineLayout.ruler - 7))
        ctx.addLine(to: CGPoint(x: x + 5, y: TimelineLayout.ruler - 7))
        ctx.addLine(to: CGPoint(x: x, y: TimelineLayout.ruler))
        ctx.closePath()
        ctx.fillPath()
    }

    /// What is being sung now. Zoomed in: the word's bar turns to the "now" colour. Zoomed out: the line's bar
    /// fills up to the playhead, and the whole line is shown on a plate at its start, the current word underlined.
    private func drawSung(_ ctx: CGContext, _ c: TimelineContentView, _ model: AppModel, _ r: CGRect) {
        let t = model.cursor
        if c.showsWords {
            guard let w = model.word(at: t) else { return }
            ctx.setFillColor(Theme.lyricNow.cgColor)
            ctx.fill(CGRect(x: c.x(w.s), y: r.minY + TimelineContentView.wordBar - 0.5, width: max(2, c.x(w.e) - c.x(w.s)), height: 3))
            return
        }
        guard let line = model.lineSpan(at: t) else { return }
        let a = c.x(line.s)
        let box = CGRect(x: a, y: r.minY + TimelineContentView.boxTop, width: max(3, c.x(line.e) - a),
                         height: TimelineContentView.boxHeight)
        ctx.setFillColor(Theme.lyricNow.withAlphaComponent(0.22).cgColor)
        ctx.addPath(CGPath(roundedRect: CGRect(x: a, y: box.minY, width: max(2, c.x(t) - a), height: box.height),
                           cornerWidth: 3, cornerHeight: 3, transform: nil))
        ctx.fillPath()
        let attrs = c.textAttrs(color: Theme.ink, size: 12.5, weight: .semibold)
        let size = (line.text as NSString).size(withAttributes: attrs)
        let x0 = min(max(a, c.gutter + 4), bounds.width - size.width - 8)   // keep the whole line on screen
        let y0 = r.minY + TimelineContentView.plateTop
        (line.text as NSString).draw(at: CGPoint(x: x0, y: y0), withAttributes: attrs)
        // underline the word being sung inside the full line (its place in the text, not its time)
        if let w = model.words[line.words].first(where: { $0.s <= t && t < $0.e }) {
            let parts = line.text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard w.index < parts.count else { return }
            let before = parts[..<w.index].map { $0 + " " }.joined()
            let wx = x0 + (before as NSString).size(withAttributes: attrs).width
            let ww = (parts[w.index] as NSString).size(withAttributes: attrs).width
            ctx.setFillColor(Theme.lyricNow.cgColor)
            ctx.fill(CGRect(x: wx, y: y0 + 17, width: max(2, ww), height: 1.5))
        }
    }
}

final class TimelineContentView: NSView {
    weak var model: AppModel?
    private(set) var viewStart: Double = 0
    private(set) var pps: Double = 10
    private var dragStart: CGFloat?
    private var dragging = false
    private var boxStartY: CGFloat?   // a drag that started on the frequency view makes a box
    private var draggingMark: (id: String, edge: Int, grab: Double)?   // edge: 0 = move, -1 = start, 1 = end
    private var drawnGutter = TimelineLayout.gutterPlain
    private var scrollY: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// The view that takes the keys (Space, M, 1-9 …) when no text is being typed.
    private(set) static weak var keys: TimelineContentView?
    override func viewDidMoveToWindow() { Self.keys = self; window?.makeFirstResponder(self) }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    var layout: TimelineLayout {
        TimelineLayout(bounds: bounds, showSpectrum: model?.showSpectrum ?? false,
                       stemCount: min(Player.stemCount, model?.stems?.present.count ?? 0),
                       gutter: gutter,
                       noteRows: model?.noteTrack?.range.count ?? 0,
                       scrollY: scrollY)
    }

    func clampVerticalScroll() {
        scrollY = min(layout.maxScrollY, max(0, scrollY))
    }

    func revealSpectrum() {
        let L = layout
        guard L.maxScrollY > 0 else { return }
        scrollY = L.maxScrollY
        redrawAll()
    }

    // MARK: coordinates

    var gutter: CGFloat { (model?.stems?.present.isEmpty ?? true) ? TimelineLayout.gutterPlain : TimelineLayout.gutterStems }
    var duration: Double { max(model?.duration ?? 1, 0.1) }
    var contentWidth: CGFloat { max(100, bounds.width - gutter) }
    var minPPS: Double { Double(contentWidth) / duration }
    let maxPPS: Double = 40_000   // 1 ms = 40 px

    func x(_ t: Double) -> CGFloat { gutter + CGFloat((t - viewStart) * pps) }
    func t(_ x: CGFloat) -> Double { viewStart + Double(x - gutter) / pps }

    /// Words are drawn one by one once a typical word has room; otherwise whole lines.
    var showsWords: Bool { pps >= 45 }

    private func clampView() {
        pps = min(maxPPS, max(minPPS, pps))
        let visible = Double(contentWidth) / pps
        viewStart = min(max(0, viewStart), max(0, duration - visible))
        clampVerticalScroll()
    }

    private func redrawAll() {
        needsDisplay = true
        superview?.subviews.forEach { $0.needsDisplay = true }
    }

    func fitAll() { pps = minPPS; viewStart = 0; redrawAll() }

    func setView(_ a: Double, _ b: Double) {
        guard b > a else { return }
        pps = Double(contentWidth) / (b - a)
        viewStart = a
        clampView()
        redrawAll()
    }

    /// The song's start in view, at the same zoom (처음으로).
    func showStart() {
        guard viewStart > 0 else { return }
        viewStart = 0
        clampView()
        redrawAll()
    }

    /// Bring `time` into view; zoom in to about 6 s around it when the whole song is shown.
    func reveal(_ time: Double) {
        let visible = Double(contentWidth) / pps
        if visible > 30 {
            pps = Double(contentWidth) / 6
            viewStart = time - 2
            clampView()
            redrawAll()
        } else if time < viewStart || time > viewStart + visible {
            viewStart = time - visible * 0.25
            clampView()
            redrawAll()
        }
    }

    func follow(_ time: Double) {
        let visible = Double(contentWidth) / pps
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
        viewStart = anchor - Double(px - gutter) / pps
        clampView()
        redrawAll()
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        if gutter != drawnGutter {
            // stems came or went: the time area changed width; a whole-song view stays whole
            let wasFit = abs(pps - Double(bounds.width - drawnGutter) / duration) < 1e-6
            drawnGutter = gutter
            if wasFit { pps = minPPS }
            clampView()
        }
        clampVerticalScroll()
        let L = layout
        ctx.setFillColor(Theme.bg.cgColor)
        ctx.fill(bounds)
        let slot = model.loadedSlots.contains(model.activeSlot) ? model.activeSlot : 0
        let scrollClip = CGRect(x: gutter, y: L.lyricsLane.maxY, width: contentWidth, height: max(0, bounds.height - L.lyricsLane.maxY))
        ctx.saveGState()
        ctx.clip(to: scrollClip)
        if model.showSpectrum { drawSpectrogram(ctx, L.spectro, model.spectrograms[slot] ?? model.spectrograms[0]) }
        drawMarkBands(ctx, L, model)
        drawSelection(ctx, L, model, includeBandBox: true)
        drawMarkBoxes(ctx, L, model)
        drawBars(ctx, L.wave, model)
        drawWave(ctx, L.wave, model: model, slot: slot)
        drawStems(ctx, L, model)
        drawNotes(ctx, L.notesLane, model)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.clip(to: CGRect(x: gutter, y: 0, width: contentWidth, height: L.lyricsLane.maxY))
        drawMarkBands(ctx, L, model)
        drawSelection(ctx, L, model, includeBandBox: false)
        drawLyrics(ctx, L.lyricsLane, model)
        drawMelodyChanges(ctx, L.lyricsLane, model: model, slot: slot)
        drawRuler(ctx, L)
        drawSuggestionPins(ctx, L, model)
        drawMarkPins(ctx, L, model)
        drawRangeTag(ctx, L, model)
        ctx.restoreGState()
        drawLaneNames(ctx, L)
        if L.maxScrollY > 0 {
            let trackY = L.lyricsLane.maxY + 4
            let trackH = max(20, bounds.height - trackY - 4)
            let totalH = L.contentBottom - L.lyricsLane.maxY
            let thumbH = max(24, trackH * trackH / max(trackH, totalH))
            let thumbY = trackY + (trackH - thumbH) * (L.clampedScrollY / L.maxScrollY)
            let thumb = CGRect(x: bounds.width - 6, y: thumbY, width: 3.5, height: thumbH)
            ctx.setFillColor(Theme.sub.withAlphaComponent(0.38).cgColor)
            ctx.addPath(CGPath(roundedRect: thumb, cornerWidth: 1.75, cornerHeight: 1.75, transform: nil))
            ctx.fillPath()
        }
        if model.player?.source(0) == nil, model.root != nil {
            drawText(String(localized: "오디오 읽는 중…"), at: CGPoint(x: 64, y: max(L.lyricsLane.maxY + 12, L.wave.midY - 8)), color: Theme.sub, size: 13)
        }
    }

    private func drawLaneNames(_ ctx: CGContext, _ L: TimelineLayout) {
        guard let model else { return }
        let wide = gutter > TimelineLayout.gutterPlain
        let parts = Array((model.stems?.present ?? []).prefix(L.stemCount))
        ctx.setFillColor(Theme.line.cgColor)
        ctx.fill(CGRect(x: gutter - 1, y: L.rulerLane.maxY, width: 1, height: bounds.height - L.rulerLane.maxY))

        func drawLabel(_ name: String, in r: CGRect, right: CGFloat, color: NSColor) {
            guard r.height > 0 else { return }
            let left: CGFloat = wide ? 10 : 2
            var fontSize: CGFloat = 11.5
            var attrs = textAttrs(color: color, size: fontSize, weight: .medium)
            var size = (name as NSString).size(withAttributes: attrs)
            let room = right - left - (wide ? 0 : 6)
            if size.width > room {
                fontSize = max(7.5, fontSize * room / size.width)
                attrs = textAttrs(color: color, size: fontSize, weight: .medium)
                size = (name as NSString).size(withAttributes: attrs)
            }
            let x0 = wide ? left : gutter - 8 - size.width
            (name as NSString).draw(at: CGPoint(x: x0, y: r.midY - size.height / 2), withAttributes: attrs)
        }

        drawLabel(String(localized: "가사"), in: L.lyricsLane, right: gutter, color: Theme.sub)

        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: L.lyricsLane.maxY, width: gutter, height: max(0, bounds.height - L.lyricsLane.maxY)))
        var names: [(String, CGRect, CGFloat, NSColor)] = [(String(localized: "소리"), L.wave, gutter, Theme.sub)]
        if let t = model.noteTrack {
            let multi = (model.melody?.tracks.count ?? 0) > 1
            let noteLabel = multi ? "\(t.shown) ▾\n\(String(localized: "음표"))" : String(localized: "\(t.shown)\n음표")
            names.append((noteLabel, L.notesLane, gutter, Theme.sub))
        }
        for (i, part) in parts.enumerated() {
            // the name stops short of its buttons; a part only for listening is a step fainter
            let room = (trackButtons(i, part, L).map(\.1.minX).min() ?? gutter) - 4
            let heard = model.stemHeard(part.part)
            names.append((part.shown, L.stemRect(i), room, heard ? Theme.ink : Theme.sub))
        }
        if model.showSpectrum { names.append((String(localized: "스펙트로그램"), L.spectro, gutter, Theme.sub)) }
        for (name, r, right, color) in names { drawLabel(name, in: r, right: right, color: color) }
        if let bpm = model.tempo?.bpm, bpm.isFinite, bpm > 0, L.wave.height >= 44 {
            // the song's tempo, small under the sound lane's name (tempo.json)
            let tag = String(format: "%.0f BPM", bpm) as NSString
            let attrs = textAttrs(color: Theme.sub.withAlphaComponent(0.85), size: 8.5, mono: true)
            let size = tag.size(withAttributes: attrs)
            let x0 = wide ? 10 : max(2, gutter - 8 - size.width)
            tag.draw(at: CGPoint(x: x0, y: L.wave.midY + 8), withAttributes: attrs)
        }
        if !parts.isEmpty {
            // column names over the buttons, so the icons read without hovering
            for (b, x0, w) in trackColumns(L) {
                let name = b.title as NSString
                var size: CGFloat = 9.5
                var attrs = textAttrs(color: Theme.sub, size: size, weight: .medium)
                var sz = name.size(withAttributes: attrs)
                let room = w + 4
                if sz.width > room {
                    size = max(7, size * room / sz.width)
                    attrs = textAttrs(color: Theme.sub, size: size, weight: .medium)
                    sz = name.size(withAttributes: attrs)
                }
                name.draw(at: CGPoint(x: x0 + w / 2 - sz.width / 2, y: L.stemsLane.minY - sz.height - 1), withAttributes: attrs)
            }
        }
        for (i, part) in parts.enumerated() {
            for (b, rect) in trackButtons(i, part, L) {
                let ready = b == .notes || model.loadedStems.contains(part.part)
                let on: Bool
                switch b {
                case .solo: on = model.soloStems.contains(part.part)
                case .mute: on = model.mutedStems.contains(part.part)
                case .notes: on = model.notePart == part.part
                }
                let path = CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
                if on {
                    ctx.setFillColor(Theme.ink.cgColor)
                    ctx.addPath(path); ctx.fillPath()
                } else {
                    ctx.setStrokeColor(Theme.sub.withAlphaComponent(ready ? 0.55 : 0.25).cgColor)
                    ctx.setLineWidth(1)
                    ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4, cornerHeight: 4, transform: nil))
                    ctx.strokePath()
                }
                drawSymbol(b.symbol, in: rect, size: min(10.5, rect.height - 5),
                           color: on ? Theme.bg : Theme.sub.withAlphaComponent(ready ? 1 : 0.4))
            }
        }
        ctx.restoreGState()
    }

    /// The buttons in a part's gutter row, left to right 음표 · 솔로 · 뮤트, drawn as icons (a note, headphones,
    /// a crossed-out speaker, as in GarageBand) under their column names. A part without notes leaves its first column empty.
    enum TrackButton: CaseIterable {
        case notes, solo, mute
        var symbol: String {
            switch self {
            case .notes: return "music.note"
            case .solo: return "headphones"
            case .mute: return "speaker.slash.fill"
            }
        }
        var title: String {
            switch self {
            case .notes: return String(localized: "음표")
            case .solo: return String(localized: "솔로")
            case .mute: return String(localized: "뮤트")
            }
        }
    }

    /// Each button column: its left edge and width.
    func trackColumns(_ L: TimelineLayout) -> [(TrackButton, CGFloat, CGFloat)] {
        guard L.gutter > TimelineLayout.gutterPlain else { return [] }
        let w: CGFloat = 24, gap: CGFloat = 4
        return [TrackButton.mute, .solo, .notes].enumerated().map { k, b in (b, L.gutter - 7 - w - CGFloat(k) * (w + gap), w) }
    }

    func trackButtons(_ i: Int, _ part: StemPart, _ L: TimelineLayout) -> [(TrackButton, CGRect)] {
        let r = L.stemRect(i)
        let h = max(10, min(18, r.height - 4))
        return trackColumns(L).compactMap { b, x0, w in
            if b == .notes, model?.melody?.track(part.part) == nil { return nil }
            return (b, CGRect(x: x0, y: r.midY - h / 2, width: w, height: h))
        }
    }

    private func drawSymbol(_ name: String, in rect: CGRect, size: CGFloat, color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        let s = img.size
        img.draw(in: CGRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height),
                 from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// The gutter button under a point, with its part.
    func trackButtonHit(_ p: CGPoint) -> (TrackButton, StemPart)? {
        guard let model, p.x < gutter, p.y >= layout.lyricsLane.maxY else { return nil }
        let L = layout
        for (i, part) in (model.stems?.present ?? []).prefix(L.stemCount).enumerated() where L.stemRect(i).contains(p) {
            for (b, rect) in trackButtons(i, part, L) where rect.insetBy(dx: -1.5, dy: -2).contains(p) { return (b, part) }
        }
        return nil
    }

    private func drawRuler(_ ctx: CGContext, _ L: TimelineLayout) {
        ctx.setFillColor(Theme.line.cgColor)
        ctx.fill(CGRect(x: gutter, y: L.rulerLane.maxY - 1, width: contentWidth, height: 1))
        let visible = Double(contentWidth) / pps
        let steps: [Double] = [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 2, 5, 10, 15, 30, 60]
        let step = steps.first { $0 * pps >= 80 } ?? 60
        var tt = (viewStart / step).rounded(.down) * step
        while tt <= viewStart + visible {
            let px = x(tt)
            ctx.setFillColor(Theme.line.cgColor)
            ctx.fill(CGRect(x: px, y: L.rulerLane.maxY - 5, width: 1, height: 5))
            let label = step < 1 ? Fmt.time(tt, ms: step < 0.1) : Fmt.clock(tt)
            drawText(label, at: CGPoint(x: px + 3, y: 5), color: Theme.sub, size: 10, mono: true)
            tt += step
        }
    }

    /// The smallest bar-label stride (1, 2, 4, 8, …) that keeps bar numbers at least `minGap` points apart.
    static func barStride(barWidth: CGFloat, minGap: CGFloat = 28) -> Int {
        guard barWidth > 0, barWidth.isFinite else { return Int.max }
        var k = 1
        while CGFloat(k) * barWidth < minGap, k < 1 << 20 { k *= 2 }
        return k
    }

    /// 마디 (tempo.json): a hairline at each bar's downbeat behind the sound lane, and its number at the lane's top
    /// edge, every `barStride` bars so numbers never touch. Under the waveform, the ruler's times and the mark pins.
    private func drawBars(_ ctx: CGContext, _ r: CGRect, _ model: AppModel) {
        guard let bars = model.tempo?.bars, !bars.isEmpty, r.height > 0 else { return }
        let v0 = viewStart, v1 = viewStart + Double(contentWidth) / pps
        let lengths = bars.map { $0.end - $0.start }.filter { $0 > 0 }.sorted()
        guard !lengths.isEmpty else { return }
        let barWidth = CGFloat(lengths[lengths.count / 2] * pps)
        let stride = Self.barStride(barWidth: barWidth)
        // every bar's line while bars are wide enough to tell apart; zoomed far out only the numbered ones
        let everyLine = barWidth >= 6
        let line = Theme.line
        let attrs = textAttrs(color: Theme.sub.withAlphaComponent(0.8), size: 8.5, mono: true)
        for b in bars where b.start >= v0 - 1 && b.start <= v1 + 1 {
            let numbered = stride != Int.max && (b.bar - 1) % stride == 0
            guard everyLine || numbered else { continue }
            let px = x(b.start).rounded() + 0.5
            ctx.setFillColor(line.cgColor)
            ctx.fill(CGRect(x: px - 0.5, y: r.minY, width: 1, height: r.height))
            if numbered {
                ("\(b.bar)" as NSString).draw(at: CGPoint(x: px + 2, y: r.minY + 1), withAttributes: attrs)
            }
        }
    }

    /// Lyric text sits exactly where it is sung. Zoomed in, each word starts at its own time and runs at most to
    /// the next word; a thin bar under it shows how long it is sung. Zoomed out, each line is a box from its first
    /// sung word to its last, with as much of its text as fits inside (then "…"); the line being sung is shown
    /// whole on the row below by the playhead overlay, so it never covers another line.
    static let boxTop: CGFloat = 19, boxHeight: CGFloat = 20, plateTop: CGFloat = 45
    static let wordText: CGFloat = 21, wordBar: CGFloat = 46

    private func drawLyrics(_ ctx: CGContext, _ r: CGRect, _ model: AppModel) {
        let v0 = viewStart, v1 = viewStart + Double(contentWidth) / pps
        if showsWords {
            let ws = model.words
            for (k, w) in ws.enumerated() where w.e >= v0 && w.s <= v1 + 1 {
                let a = x(w.s)
                let limit = k + 1 < ws.count ? x(ws[k + 1].s) - 3 : a + 400
                ctx.setFillColor(Theme.lyricBar.cgColor)
                ctx.fill(CGRect(x: a, y: r.minY + Self.wordBar, width: max(2, x(w.e) - a), height: 2))
                if w.index == 0 {
                    ctx.setFillColor(Theme.line.cgColor)
                    ctx.fill(CGRect(x: a - 4, y: r.minY + 19, width: 1, height: 32))
                }
                drawText(w.text, at: CGPoint(x: a, y: r.minY + Self.wordText), color: w.est ? Theme.sub : Theme.lyricInk, size: 14,
                         clip: CGRect(x: a, y: r.minY, width: max(0, limit - a), height: r.height))
            }
        } else {
            let attrs = textAttrs(color: Theme.lyricInk, size: 12)
            for line in model.lineSpans where line.e >= v0 && line.s <= v1 {
                let a = x(line.s), b = max(x(line.e), a + 3)
                let box = CGRect(x: a, y: r.minY + Self.boxTop, width: b - a, height: Self.boxHeight)
                ctx.setFillColor(Theme.lyricBar.cgColor)
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil))
                ctx.fillPath()
                guard box.width >= 40 else { continue }   // under ~2 letters: the box alone says where it is
                drawTruncated(line.text, in: CGRect(x: a + 4, y: box.minY + 3, width: box.width - 7, height: 16), attrs: attrs)
            }
        }
        drawSections(ctx, model)
    }

    /// Where 1절, 후렴, … start: a small name on the lyrics lane's top row and a hairline down through the lanes.
    private func drawSections(_ ctx: CGContext, _ model: AppModel) {
        let L = layout
        var last: String?
        var free: CGFloat = -.infinity
        // the section the view starts inside keeps its name at the left edge until the next one pushes it out
        if let current = model.lineSpans.last(where: { $0.s <= viewStart && $0.section != nil })?.section {
            let attrs = textAttrs(color: Theme.sub, size: 10.5, weight: .medium)
            let next = model.lineSpans.first(where: { $0.s > viewStart && $0.section != current && $0.section != nil })
                .map { x($0.s) - 6 } ?? .infinity
            let w = (current as NSString).size(withAttributes: attrs).width
            let at = min(gutter + 4, next - w - 10)
            if at + w > gutter {
                drawText(current, at: CGPoint(x: at, y: L.lyricsLane.minY + 2), color: Theme.sub, size: 10.5, weight: .medium)
                free = at + w + 6
                last = current
            }
        }
        for line in model.lineSpans {
            defer { last = line.section ?? last }
            guard let sec = line.section, sec != last else { continue }
            let a = x(line.s) - 6
            guard a >= gutter - 80, a <= bounds.width else { continue }
            ctx.setFillColor(Theme.line.cgColor)
            ctx.fill(CGRect(x: a, y: L.lyricsLane.minY + 2, width: 1, height: max(0, L.wave.maxY - L.lyricsLane.minY - 2)))
            guard a + 4 >= free else { continue }
            drawText(sec, at: CGPoint(x: a + 4, y: L.lyricsLane.minY + 2), color: Theme.sub, size: 10.5, weight: .medium)
            free = a + 4 + (sec as NSString).size(withAttributes: textAttrs(color: Theme.sub, size: 10.5, weight: .medium)).width + 6
        }
    }

    private func drawTruncated(_ s: String, in rect: CGRect, attrs: [NSAttributedString.Key: Any]) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        var a = attrs
        a[.paragraphStyle] = para
        (s as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
    }

    private func drawSpectrogram(_ ctx: CGContext, _ r: CGRect, _ sp: Spectrogram?) {
        guard let sp, r.height > 10, let image = sp.image(dark: Theme.isDark(self)) else { return }
        let colDur = Double(sp.hop) / sp.sampleRate
        let c0 = max(0, Int(((viewStart - sp.timeOffset) / colDur).rounded(.down)))
        let visible = Double(contentWidth) / pps
        let c1 = min(sp.width, Int(((viewStart + visible - sp.timeOffset) / colDur).rounded(.up)) + 1)
        guard c1 > c0, let crop = image.cropping(to: CGRect(x: c0, y: 0, width: c1 - c0, height: sp.rows)) else { return }
        let x0 = x(sp.timeOffset + Double(c0) * colDur), x1 = x(sp.timeOffset + Double(c1) * colDur)
        ctx.saveGState()
        ctx.clip(to: r)
        ctx.interpolationQuality = pps > 200 ? .none : .medium
        ctx.translateBy(x: 0, y: r.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(crop, in: CGRect(x: x0, y: 0, width: x1 - x0, height: r.height))
        ctx.restoreGState()
        for hz in [100.0, 1000, 5000] where hz < sp.fMax {
            let y = r.minY + CGFloat(sp.row(for: hz) / Double(sp.rows)) * r.height
            drawText(hz >= 1000 ? "\(Int(hz / 1000))kHz" : "\(Int(hz))Hz", at: CGPoint(x: bounds.width - 44, y: y - 7),
                     color: Theme.sub, size: 9)
        }
    }

    private func drawWave(_ ctx: CGContext, _ r: CGRect, model: AppModel, slot: Int) {
        ctx.setFillColor(Theme.line.cgColor)
        ctx.fill(CGRect(x: 0, y: r.midY, width: bounds.width, height: 0.5))
        drawWaveShape(ctx, r, model: model, slot: 0, color: Theme.wave)
        // a fixed version being heard: drawn in ink only where it differs, so the change is the dark part
        guard slot != 0 else { return }
        let changed = model.changedRanges(slot: slot)   // nil: unknown, draw it all; []: nothing differs
        let spans = (changed ?? []).filter { $0.count == 2 }
        if changed != nil, spans.isEmpty { return }
        ctx.saveGState()
        if !spans.isEmpty {
            ctx.clip(to: spans.map { CGRect(x: x($0[0]) - 1, y: r.minY, width: max(2, x($0[1]) - x($0[0]) + 2), height: r.height) })
        }
        drawWaveShape(ctx, r, model: model, slot: slot, color: Theme.candidate.withAlphaComponent(0.9))
        ctx.restoreGState()
    }

    /// Where the heard fixed version changed the notes: a solid accent line along the bottom of the lyrics,
    /// under the words whose melody moved. Where it only took a sound out, a dashed line in gray.
    private func drawMelodyChanges(_ ctx: CGContext, _ r: CGRect, model: AppModel, slot: Int) {
        guard slot != 0, let c = model.candidate(slot: slot) else { return }
        let differs = (c.melody?.differs ?? []).filter { $0.count == 2 }
        for (spans, color, dashed) in [(c.soundRemoved, Theme.sub, true), (differs, Theme.accent, false)] where !spans.isEmpty {
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(2)
            if dashed { ctx.setLineDash(phase: 0, lengths: [4, 3]) }
            for d in spans {
                ctx.move(to: CGPoint(x: x(d[0]), y: r.maxY - 3))
                ctx.addLine(to: CGPoint(x: max(x(d[0]) + 2, x(d[1])), y: r.maxY - 3))
            }
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    /// One thin row per instrument, in the same blue as the song. A part left out is faint; parts heard alone
    /// are full and the rest faint.
    private func drawStems(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        guard L.stemCount > 0 else { return }
        for (i, part) in (model.stems?.present ?? []).prefix(L.stemCount).enumerated() {
            let r = L.stemRect(i).insetBy(dx: 0, dy: 1.5)
            let heard = model.stemHeard(part.part)
            ctx.setFillColor(Theme.line.cgColor)
            ctx.fill(CGRect(x: 0, y: r.midY, width: bounds.width, height: 0.5))
            guard let pk = model.stemPeaks[part.part] else { continue }
            drawPeaks(ctx, r, pk, sampleRate: model.player?.stem(model.stemIndex(part.part) ?? 0)?.sampleRate ?? 48000,
                      color: Theme.wave.withAlphaComponent(heard ? 0.85 : 0.25))
        }
    }

    /// 음표: the shown part's notes as a piano roll (low at the bottom). Black-key rows are shaded, each C has a
    /// line and its name, and a note wide enough carries its name. The vocal's measured pitch is a thin line,
    /// so slides and vibrato show around the notes.
    /// The piano roll's rows: their height and the middle of a pitch's row (a fractional pitch for the sung line).
    private struct NoteRows {
        let r: CGRect, range: ClosedRange<Int>, rowH: CGFloat
        init(_ r: CGRect, _ range: ClosedRange<Int>) {
            self.r = r; self.range = range; rowH = (r.height - 4) / CGFloat(range.count)
        }
        func y(_ pitch: Double) -> CGFloat { r.maxY - 2 - CGFloat(pitch - Double(range.lowerBound) + 0.5) * rowH }
        /// A note outside the shown range sits on the edge row.
        func row(_ pitch: Int) -> Int { min(max(pitch, range.lowerBound), range.upperBound) }
    }

    private func noteBox(_ n: MelodyTrack.Note, _ g: NoteRows) -> CGRect {
        let a = x(n.s), b = max(a + 2, x(n.e) - 1)
        return CGRect(x: a, y: g.y(Double(g.row(n.pitch))) - g.rowH / 2 + 0.5, width: b - a, height: max(2, g.rowH - 1))
    }

    /// The note under a point in the 음표 lane (a little slack around short or thin boxes).
    func noteHit(_ p: CGPoint) -> MelodyTrack.Note? {
        guard let model, let track = model.noteTrack, p.y >= layout.lyricsLane.maxY, layout.notesLane.contains(p), p.x > gutter else { return nil }
        let g = NoteRows(layout.notesLane, track.range)
        return track.notes
            .filter { noteBox($0, g).insetBy(dx: -2, dy: -max(0, (6 - g.rowH) / 2)).contains(p) }
            .min { abs(noteBox($0, g).midY - p.y) < abs(noteBox($1, g).midY - p.y) }
    }

    private func drawNotes(_ ctx: CGContext, _ r: CGRect, _ model: AppModel) {
        guard let track = model.noteTrack, r.height > 20 else { return }
        let range = track.range
        let g = NoteRows(r, range)
        let rowH = g.rowH
        func y(_ pitch: Double) -> CGFloat { g.y(pitch) }
        let black: Set<Int> = [1, 3, 6, 8, 10]
        let left = gutter
        for p in range {
            let row = CGRect(x: left, y: y(Double(p)) - rowH / 2, width: bounds.width - left, height: rowH)
            if black.contains(((p % 12) + 12) % 12) {
                ctx.setFillColor(Theme.line.withAlphaComponent(0.35).cgColor)
                ctx.fill(row)
            }
            if p % 12 == 0 {
                ctx.setFillColor(Theme.line.cgColor)
                ctx.fill(CGRect(x: left, y: row.maxY - 0.5, width: row.width, height: 0.5))
                drawText(MelodyTrack.name(p), at: CGPoint(x: left + 3, y: row.maxY - 12), color: Theme.sub, size: 9)
            }
        }
        let t0 = t(left), t1 = t(bounds.width)
        let heard = model.stemHeard(track.part)
        let fill = Theme.wave.withAlphaComponent(heard ? 0.8 : 0.35)
        let attrs = textAttrs(color: Theme.bg, size: min(9, max(7, rowH)), weight: .semibold)
        let picked = model.activePickedNote.flatMap { $0.part == track.part ? $0 : nil }
        let noteMarks = model.marks.filter { $0.pitch_part == track.part && $0.pitch != nil }
        for n in track.notes where n.e >= t0 && n.s <= t1 {
            // the rare note outside the shown range sits on the edge row, fainter
            let inside = range.contains(n.pitch)
            let box = noteBox(n, g)
            let path = CGPath(roundedRect: box, cornerWidth: min(2, box.height / 2), cornerHeight: min(2, box.height / 2), transform: nil)
            ctx.setFillColor((inside ? fill : fill.withAlphaComponent(0.3)).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            // the picked note, and notes the user marked: an outline in the mark's colour
            let isPicked = picked.map { $0.pitch == n.pitch && $0.span.lowerBound <= n.s + 0.02 && n.e <= $0.span.upperBound + 0.02 } ?? false
            if let m = model.mark(on: n, part: track.part, among: noteMarks) {
                ctx.setStrokeColor(Theme.mark(m, done: model.isFinished(m)).withAlphaComponent(m.id == model.selectedMarkID ? 1 : 0.75).cgColor)
                ctx.setLineWidth(m.id == model.selectedMarkID ? 2 : 1.25)
                ctx.addPath(CGPath(roundedRect: box.insetBy(dx: -1, dy: -1), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                ctx.strokePath()
            } else if isPicked {
                ctx.setStrokeColor(Theme.ink.cgColor)
                ctx.setLineWidth(1.5)
                ctx.addPath(CGPath(roundedRect: box.insetBy(dx: -1, dy: -1), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                ctx.strokePath()
            }
            let label = MelodyTrack.name(n.pitch) as NSString
            let size = label.size(withAttributes: attrs)
            if box.width > size.width + 6, rowH >= 7 {
                label.draw(at: CGPoint(x: box.minX + 3, y: box.midY - size.height / 2), withAttributes: attrs)
            }
        }
        if let c = track.contour, let hop = model.melody?.hop, hop > 0 {
            ctx.saveGState()
            ctx.clip(to: r)
            ctx.setStrokeColor(Theme.ink.withAlphaComponent(0.45).cgColor)
            ctx.setLineWidth(1)
            let i0 = max(0, Int(t0 / hop) - 1), i1 = min(c.count - 1, Int(t1 / hop) + 1)
            if i1 > i0 {
                let step = max(1, Int(Double(i1 - i0) / Double(bounds.width)))   // about one point per pixel
                var last: Double?
                for i in stride(from: i0, through: i1, by: step) {
                    guard let m = c[i] else { last = nil; continue }
                    let pt = CGPoint(x: x(Double(i) * hop), y: y(m))
                    // a leap of more than half an octave between frames is a new phrase or an octave slip
                    if let l = last, abs(m - l) < 6 { ctx.addLine(to: pt) } else { ctx.move(to: pt) }
                    last = m
                }
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
    }

    /// Each instrument row is scaled to its own loudest moment, so a quiet part is still readable.
    private func drawPeaks(_ ctx: CGContext, _ r: CGRect, _ pk: Peaks, sampleRate sr: Double, color: NSColor) {
        let top = max(pk.top, 1e-4)
        let mid = r.midY, half = r.height / 2 * 0.95 / CGFloat(top)
        ctx.setFillColor(color.cgColor)
        for px in 0..<Int(bounds.width) {
            let a = Int(t(CGFloat(px)) * sr) / pk.blockSize, b = Int(t(CGFloat(px + 1)) * sr) / pk.blockSize
            guard a < pk.mins.count, b >= 0 else { continue }
            var lo: Float = 0, hi: Float = 0
            for i in max(0, a)...min(pk.mins.count - 1, max(a, b)) { lo = min(lo, pk.mins[i]); hi = max(hi, pk.maxs[i]) }
            let y0 = mid - CGFloat(hi) * half, y1 = mid - CGFloat(lo) * half
            ctx.fill(CGRect(x: CGFloat(px), y: y0, width: 1, height: max(1, y1 - y0)))
        }
    }

    private func drawWaveShape(_ ctx: CGContext, _ r: CGRect, model: AppModel, slot: Int, color: NSColor) {
        guard let pcm = model.player?.source(slot) else { return }
        let mid = r.midY, half = r.height / 2 * 0.92
        let sr = pcm.sampleRate
        let width = Int(bounds.width)
        ctx.setFillColor(color.cgColor)
        if sr / pps > 64, let pk = model.peaks[slot] {
            for px in 0..<width {
                let a = Int(t(CGFloat(px)) * sr) / pk.blockSize, b = Int(t(CGFloat(px + 1)) * sr) / pk.blockSize
                guard a < pk.mins.count, b >= 0 else { continue }
                var lo: Float = 0, hi: Float = 0
                for i in max(0, a)...min(pk.mins.count - 1, max(a, b)) { lo = min(lo, pk.mins[i]); hi = max(hi, pk.maxs[i]) }
                let y0 = mid - CGFloat(hi) * half, y1 = mid - CGFloat(lo) * half
                ctx.fill(CGRect(x: CGFloat(px), y: y0, width: 1, height: max(1, y1 - y0)))
            }
        } else {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(1.2)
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

    private func drawMarkBands(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        let top = L.lyricsLane.minY, bottom = bounds.height
        for m in model.marks {
            let a = x(m.start), b = x(m.end)
            guard b >= -10, a <= bounds.width + 10 else { continue }
            let col = Theme.mark(m, done: model.isFinished(m))
            let selected = m.id == model.selectedMarkID
            if m.isPoint {
                ctx.setFillColor(col.withAlphaComponent(selected ? 0.9 : 0.5).cgColor)
                ctx.fill(CGRect(x: a - (selected ? 1 : 0.5), y: top, width: selected ? 2 : 1, height: bottom - top))
            } else {
                ctx.setFillColor(col.withAlphaComponent(selected ? 0.14 : 0.07).cgColor)
                ctx.fill(CGRect(x: a, y: top, width: max(2, b - a), height: bottom - top))
                if selected {
                    ctx.setFillColor(col.withAlphaComponent(0.7).cgColor)
                    ctx.fill(CGRect(x: a, y: top, width: 1, height: bottom - top))
                    ctx.fill(CGRect(x: b - 1, y: top, width: 1, height: bottom - top))
                }
            }
        }
    }

    /// 비슷한 곳: a hollow pin per suggestion still to look at (a range also gets a thin bar). The one
    /// being heard is filled.
    /// The open mark's suggestions: small hollow grey diamonds (red is only for what the user marked).
    private func drawSuggestionPins(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        let col = Theme.sub
        for (_, s) in model.shownSuggestions {
            let a = x(s.start), b = x(s.end)
            guard b >= -10, a <= bounds.width + 10 else { continue }
            let heard = model.isHearing(s.start, s.end)
            if b - a > 2 {
                ctx.setFillColor(col.withAlphaComponent(0.5).cgColor)
                ctx.fill(CGRect(x: a, y: L.rulerLane.maxY - 5, width: b - a, height: 1.5))
            }
            let d: CGFloat = 5.5, cy = L.rulerLane.maxY - 13
            ctx.beginPath()
            ctx.move(to: CGPoint(x: a, y: cy - d)); ctx.addLine(to: CGPoint(x: a + d, y: cy))
            ctx.addLine(to: CGPoint(x: a, y: cy + d)); ctx.addLine(to: CGPoint(x: a - d, y: cy)); ctx.closePath()
            ctx.setFillColor((heard ? Theme.ink : Theme.bg).cgColor)
            ctx.setStrokeColor((heard ? Theme.ink : col).cgColor)
            ctx.setLineWidth(1.5)
            ctx.drawPath(using: .fillStroke)
        }
    }

    /// The selection (or, while repeating, the loop) spelled out on the ruler's top row: "0:30.00–0:32.00 · 2.00초",
    /// with a bar under the ruler. Repeating turns both ink, so the loop reads apart from a plain selection.
    private func drawRangeTag(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        let looping = model.looping && model.loopRange != nil
        guard let r = model.selection.flatMap({ $0.upperBound - $0.lowerBound > 0.005 ? $0 : nil })
                ?? (looping ? model.loopRange : nil) else { return }
        let a = x(r.lowerBound), b = max(x(r.upperBound), a + 1)
        guard b >= gutter, a <= bounds.width else { return }
        let ink = looping ? Theme.loop : Theme.sub
        ctx.setFillColor(ink.withAlphaComponent(looping ? 1 : 0.6).cgColor)
        ctx.fill(CGRect(x: a, y: L.rulerLane.maxY - 3, width: b - a, height: 3))
        var text = "\(Fmt.cs(r.lowerBound))–\(Fmt.cs(r.upperBound)) · \(Fmt.seconds(r.upperBound - r.lowerBound))"
        if looping { text = "↻ " + text }
        let attrs = textAttrs(color: looping ? .white : Theme.ink, size: 10.5, weight: .semibold, mono: true)
        let sz = (text as NSString).size(withAttributes: attrs)
        let w = sz.width + 12, h: CGFloat = 17
        // centred over the range, kept on screen
        let cx = min(max((max(a, gutter) + min(b, bounds.width)) / 2, gutter + w / 2 + 2), bounds.width - w / 2 - 2)
        let tag = CGRect(x: cx - w / 2, y: 2, width: w, height: h)
        ctx.setFillColor((looping ? Theme.loop : Theme.panel).cgColor)
        ctx.addPath(CGPath(roundedRect: tag, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.fillPath()
        if !looping {
            ctx.setStrokeColor(Theme.line.cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(CGPath(roundedRect: tag.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.strokePath()
        }
        (text as NSString).draw(at: CGPoint(x: tag.minX + 6, y: tag.midY - sz.height / 2), withAttributes: attrs)
    }

    /// A pin per mark in the ruler with its number and, when there is room, its kind; a range also gets a bar.
    private func drawMarkPins(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        for (i, m) in model.marks.enumerated() {
            let a = x(m.start), b = x(m.end)
            guard b >= -10, a <= bounds.width + 10 else { continue }
            let col = Theme.mark(m, done: model.isFinished(m))
            let selected = m.id == model.selectedMarkID
            let y = L.rulerLane.maxY - 4
            if !m.isPoint {
                ctx.setFillColor(col.withAlphaComponent(0.8).cgColor)
                ctx.fill(CGRect(x: a, y: y - 2, width: max(2, b - a), height: 3))
            }
            let d: CGFloat = selected ? 16 : 14
            let pin = CGRect(x: a - d / 2, y: L.rulerLane.maxY - 6 - d, width: d, height: d)
            let done = model.isFinished(m)
            ctx.setFillColor(Theme.bg.cgColor)
            ctx.fillEllipse(in: pin.insetBy(dx: -1.5, dy: -1.5))
            ctx.setFillColor(col.cgColor)
            ctx.fillEllipse(in: pin)
            let label = "\(i + 1)" as NSString
            let attrs = textAttrs(color: .white, size: 9.5, weight: .bold, mono: true)
            let sz = label.size(withAttributes: attrs)
            label.draw(at: CGPoint(x: pin.midX - sz.width / 2, y: pin.midY - sz.height / 2), withAttributes: attrs)
            if done {
                let badge = CGRect(x: pin.maxX - 4, y: pin.minY - 2, width: 8, height: 8)
                ctx.setFillColor(Theme.bg.cgColor)
                ctx.fillEllipse(in: badge.insetBy(dx: -1, dy: -1))
                ctx.setFillColor(Theme.fixed.cgColor)
                ctx.fillEllipse(in: badge)
                drawSymbol("checkmark", in: badge, size: 5.5, color: .white)
            }
            // the kind beside the pin, if it fits before the next pin
            let kind = m.kind.label as NSString
            let kattrs = textAttrs(color: col, size: 10, weight: selected ? .bold : .semibold)
            let ksz = kind.size(withAttributes: kattrs)
            let kindX = pin.maxX + (done ? 6 : 3)
            let next = i + 1 < model.marks.count ? x(model.marks[i + 1].start) - d / 2 - 4 : bounds.width
            if kindX + ksz.width <= next {
                ctx.setFillColor(Theme.bg.withAlphaComponent(0.85).cgColor)
                ctx.fill(CGRect(x: kindX - 2, y: pin.midY - ksz.height / 2, width: ksz.width + 4, height: ksz.height))
                kind.draw(at: CGPoint(x: kindX, y: pin.midY - ksz.height / 2), withAttributes: kattrs)
            }
        }
    }

    // MARK: frequency boxes

    private var specRange: (lo: Double, hi: Double) {
        let sp = model?.spectrograms[0]
        return (sp?.fMin ?? 40, sp?.fMax ?? 20000)
    }

    /// Frequency (Hz) at a height in the frequency lane (log scale, low at the bottom), and back.
    func hz(atY y: CGFloat, in r: CGRect) -> Double {
        let (lo, hi) = specRange
        let frac = 1 - Double((y - r.minY) / max(1, r.height))
        return lo * pow(hi / lo, min(1, max(0, frac)))
    }

    func y(forHz f: Double, in r: CGRect) -> CGFloat {
        let (lo, hi) = specRange
        let frac = log(max(lo, min(hi, f)) / lo) / log(hi / lo)
        return r.minY + CGFloat(1 - frac) * r.height
    }

    private func bandRect(_ a: Double, _ b: Double, _ band: ClosedRange<Double>, _ r: CGRect) -> CGRect {
        var x0 = x(a), x1 = x(b)
        if x1 - x0 < 6 { let m = (x0 + x1) / 2; x0 = m - 3; x1 = m + 3 }
        let top = y(forHz: band.upperBound, in: r), bottom = y(forHz: band.lowerBound, in: r)
        return CGRect(x: x0, y: top, width: x1 - x0, height: max(2, bottom - top))
    }

    /// Marks with a band: a box on the frequency view. The selection's box is drawn by drawSelection.
    private func drawMarkBoxes(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        guard model.showSpectrum, L.spectro.height > 10 else { return }
        for m in model.marks {
            guard let band = m.band else { continue }
            let r = bandRect(m.start, m.end, band, L.spectro)
            guard r.maxX >= 0, r.minX <= bounds.width else { continue }
            let col = Theme.mark(m, done: model.isFinished(m))
            ctx.setStrokeColor(col.withAlphaComponent(m.id == model.selectedMarkID ? 1 : 0.7).cgColor)
            ctx.setLineWidth(m.id == model.selectedMarkID ? 2 : 1.25)
            ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
        }
    }

    private func drawSelection(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel, includeBandBox: Bool = true) {
        guard let s = model.selection else { return }
        if let band = model.selectionBand, model.showSpectrum {
            // a box: shade it on the frequency view, and only mark the time span above
            if includeBandBox {
                let r = bandRect(s.lowerBound, s.upperBound, band, L.spectro)
                ctx.setFillColor(Theme.selection.cgColor)
                ctx.fill(r)
                ctx.setStrokeColor(Theme.ink.withAlphaComponent(0.7).cgColor)
                ctx.setLineWidth(1)
                ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
            }
            let a = x(s.lowerBound), b = x(s.upperBound), top = L.lyricsLane.minY
            let bottom = max(top, L.spectro.minY)
            ctx.setFillColor(Theme.ink.withAlphaComponent(0.3).cgColor)
            ctx.fill(CGRect(x: a, y: top, width: 1, height: bottom - top))
            ctx.fill(CGRect(x: b, y: top, width: 1, height: bottom - top))
            return
        }
        let a = x(s.lowerBound), b = x(s.upperBound)
        let top = L.lyricsLane.minY
        ctx.setFillColor(Theme.selection.cgColor)
        ctx.fill(CGRect(x: a, y: top, width: max(1, b - a), height: bounds.height - top))
        ctx.setFillColor(Theme.ink.withAlphaComponent(0.45).cgColor)
        ctx.fill(CGRect(x: a, y: top, width: 1, height: bounds.height - top))
        ctx.fill(CGRect(x: b, y: top, width: 1, height: bounds.height - top))
    }

    // MARK: text

    func textAttrs(color: NSColor, size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false) -> [NSAttributedString.Key: Any] {
        [.foregroundColor: color,
         .font: mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)]
    }

    func drawText(_ s: String, at p: CGPoint, color: NSColor, size: CGFloat, weight: NSFont.Weight = .regular,
                  mono: Bool = false, clip: CGRect? = nil) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if let clip { ctx.saveGState(); ctx.clip(to: clip) }
        (s as NSString).draw(at: p, withAttributes: textAttrs(color: color, size: size, weight: weight, mono: mono))
        if clip != nil { ctx.restoreGState() }
    }

    @objc private func pickNoteTrack(_ item: NSMenuItem) {
        guard let part = item.representedObject as? String else { return }
        model?.selectNoteTrack(part)
    }

    // MARK: mouse

    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = hoverArea { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        hoverArea = a
    }

    override func mouseExited(with e: NSEvent) {
        if draggingMark == nil { NSCursor.arrow.set() }
    }

    /// Zoomed out a line box is too short for its words: hovering shows the whole line.
    override func mouseMoved(with e: NSEvent) {
        guard let model else { return }
        let p = convert(e.locationInWindow, from: nil)
        if p.x >= gutter, let (_, edge) = markHit(p) {
            if edge != 0 { NSCursor.resizeLeftRight.set() } else { NSCursor.openHand.set() }
        } else {
            NSCursor.arrow.set()
        }
        var tip: String?
        if let (b, part) = trackButtonHit(p) {
            switch b {
            case .solo: tip = String(localized: "솔로: \(part.shown)만 들어요. 여러 개 켜면 켠 것끼리 들리고, ⌥-클릭하면 이것만")
            case .mute: tip = String(localized: "뮤트: \(part.shown) 소리를 꺼요")
            case .notes: tip = String(localized: "\(part.shown) 음표를 피아노 롤로 보기")
            }
        } else if p.x < gutter, let part = stemPart(atY: p.y), !(part.fix ?? false) {
            tip = String(localized: "듣기 전용: 원곡과 흐름이 달라 이 스템에서는 수정할 수 없어요. 곡 전체에서 수정해요")
        } else if !showsWords, layout.lyricsLane.contains(p),
           let line = model.lineSpans.first(where: { x($0.s) <= p.x && p.x <= max(x($0.e), x($0.s) + 3) }) {
            tip = line.text
        } else if let n = noteHit(p) {
            tip = String(localized: "\(MelodyTrack.name(n.pitch)) · 클릭: 선택, 더블클릭: 마커 추가")
        }
        if toolTip != tip { toolTip = tip }
    }

    private func stemPart(atY y: CGFloat) -> StemPart? {
        let L = layout
        guard y >= L.lyricsLane.maxY else { return nil }
        return (model?.stems?.present ?? []).prefix(L.stemCount).enumerated()
            .first { L.stemRect($0.offset).minY <= y && y < L.stemRect($0.offset).maxY }?.element
    }

    private func markHit(_ p: CGPoint) -> (Mark, Int)? {
        guard let model else { return nil }
        let inRuler = p.y <= layout.rulerLane.maxY + 2
        for m in model.marks.reversed() {
            let a = x(m.start), b = x(m.end)
            if m.isPoint {
                if abs(p.x - a) <= (inRuler ? 9 : 3) { return (m, 0) }
            } else if inRuler, p.x >= a - 8, p.x <= b + 5 {
                if abs(p.x - a) <= 8 { return (m, -1) }
                if abs(p.x - b) <= 5 { return (m, 1) }
                return (m, 0)
            }
        }
        return nil
    }

    override func mouseDown(with e: NSEvent) {
        guard let model else { return }
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        let L = layout
        dragging = false
        draggingMark = nil
        if let (b, part) = trackButtonHit(p) {
            // solo / mute need the stem's audio (a faint button says it is not there yet); notes only melody.json
            let ready = model.loadedStems.contains(part.part)
            switch b {
            case .solo where ready: model.toggleSolo(part.part, only: e.modifierFlags.contains(.option))
            case .mute where ready: model.toggleMute(part.part)
            case .solo, .mute: model.status = String(localized: "\(part.shown) 스템 소리를 아직 불러오지 못했어요")
            case .notes: model.toggleNotes(part.part)
            }
            return
        }
        if p.x < gutter, p.y >= L.lyricsLane.maxY, L.notesLane.contains(p), let tracks = model.melody?.tracks, tracks.count > 1 {
            let menu = NSMenu()
            for trk in tracks {
                let item = NSMenuItem(title: trk.shown, action: #selector(pickNoteTrack(_:)), keyEquivalent: "")
                item.target = self
                item.state = trk.part == model.notePart ? .on : .off
                item.representedObject = trk.part
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: p, in: self)
            return
        }
        if p.x < gutter { return }
        if let (m, edge) = markHit(p) {
            model.selectMark(m.id, reveal: false)
            model.beginMarkDrag(m.id)
            draggingMark = (m.id, edge, t(p.x) - m.start)
            if edge != 0 { NSCursor.resizeLeftRight.set() } else { NSCursor.closedHand.set() }
            return
        }
        if p.y <= L.rulerLane.maxY + 2,
           let hit = model.shownSuggestions.min(by: { abs(x($0.suggestion.start) - p.x) < abs(x($1.suggestion.start) - p.x) }),
           abs(x(hit.suggestion.start) - p.x) <= 7 {
            // a suggestion: open the mark it came from and hear the place
            if model.selectedMarkID != hit.markID { model.selectMark(hit.markID, reveal: false) }
            model.listenAt(hit.suggestion.start, hit.suggestion.end)
            return
        }
        if let n = noteHit(p), let part = model.notePart {
            if let m = model.mark(on: n, part: part) {
                model.selectMark(m.id, reveal: false)            // a note already marked opens its mark
            } else {
                // one click selects the note (M makes it a mark), a double click marks it right away
                model.pickNote(n, part: part, mark: e.clickCount == 2)
            }
            return
        }
        if L.lyricsLane.contains(p) {
            // a word or line owns the stretch from its start to the next one's start (where its text can be)
            if showsWords, let w = model.words.last(where: { x($0.s) <= p.x }), p.x < x(w.e) + 200 {
                if e.clickCount >= 2 { model.playWord(w) } else { model.clickTo(w.s) }
                return
            }
            if !showsWords, let line = model.lineSpans.last(where: { x($0.s) <= p.x }) {
                model.clickTo(line.s)
                return
            }
        }
        dragStart = max(p.x, gutter)
        boxStartY = model.showSpectrum && p.y >= L.lyricsLane.maxY && L.spectro.contains(p) ? p.y : nil
    }

    override func mouseDragged(with e: NSEvent) {
        guard let model else { return }
        let p = convert(e.locationInWindow, from: nil)
        if let dm = draggingMark {
            if dm.edge != 0 { NSCursor.resizeLeftRight.set() } else { NSCursor.closedHand.set() }
            let tt = t(p.x)
            if dm.edge == 0 {
                model.moveMark(dm.id, to: tt - dm.grab)
            } else {
                model.updateMark(dm.id) { m in
                    switch dm.edge {
                    case -1: m.start = max(0, min(tt, m.end))
                    case 1:
                        let cap = duration > 0 ? duration : max(tt, m.start)
                        m.end = min(cap, max(tt, m.start))
                    default: break
                    }
                }
            }
            return
        }
        guard let s = dragStart else { return }
        if abs(p.x - s) > 3 { dragging = true }
        if dragging {
            let a = min(max(0, t(min(s, p.x))), duration), b = min(max(0, t(max(s, p.x))), duration)
            guard b > a else { return }
            if let y0 = boxStartY {
                // dragged on the frequency view: a box, time and frequency. The band is set before the open
                // mark is let go, so a band being soloed hands over to the box instead of switching solo off.
                let r = layout.spectro
                let yy = min(max(p.y, r.minY), r.maxY)
                var f0 = min(hz(atY: y0, in: r), hz(atY: yy, in: r)), f1 = max(hz(atY: y0, in: r), hz(atY: yy, in: r))
                if f1 / f0 < 1.06 { let c = (f0 * f1).squareRoot(); f0 = c / 1.03; f1 = c * 1.03 }   // never empty
                model.selection = a...b
                model.selectionBand = f0...f1
                model.selectedMarkID = nil
            } else {
                model.selectedMarkID = nil
                model.selection = a...b
                if model.selectionBand != nil { model.selectionBand = nil }
            }
        }
    }

    override func mouseUp(with e: NSEvent) {
        guard let model else { return }
        defer { dragStart = nil; draggingMark = nil; boxStartY = nil }
        if let dm = draggingMark {
            model.endMarkDrag(dm.id)
            NSCursor.arrow.set()
            return
        }
        let p = convert(e.locationInWindow, from: nil)
        if dragging {
            if let s = model.selection { model.seek(s.lowerBound) }
            model.selectionChanged()
        } else if dragStart != nil {
            model.clickTo(t(p.x))
        }
        dragging = false
    }

    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) {
            let p = convert(e.locationInWindow, from: nil)
            zoom(by: pow(1.01, Double(e.scrollingDeltaY)), around: p.x)
            return
        }
        let L = layout
        if L.maxScrollY > 0, !e.modifierFlags.contains(.shift), abs(e.scrollingDeltaY) > abs(e.scrollingDeltaX) {
            scrollY -= e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 12)
            clampVerticalScroll()
            redrawAll()
            return
        }
        let dx = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) ? e.scrollingDeltaX : e.scrollingDeltaY
        viewStart -= Double(dx) / pps * (e.hasPreciseScrollingDeltas ? 1 : 8)
        clampView()
        redrawAll()
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? {
        guard let model else { return nil }
        let L = layout
        return model.marks.enumerated().map { i, m -> NSAccessibilityElement in
            let el = MarkAccessibilityElement(model: model, markID: m.id)
            el.setAccessibilityParent(self)
            el.setAccessibilityRole(.button)
            let a = x(m.start), b = x(m.end)
            let rect = CGRect(x: max(gutter, min(bounds.width - 14, a - 8)),
                              y: L.rulerLane.maxY - 22,
                              width: max(16, min(bounds.width - gutter, b - a + 16)),
                              height: 22)
            el.setAccessibilityFrame(NSAccessibility.screenRect(fromView: self, rect: rect))
            let state = model.isFinished(m) ? String(localized: "완료됨") : String(localized: "열림")
            el.setAccessibilityLabel(String(localized: "마커 \(i + 1), \(m.kind.label), \(Fmt.cs(m.start)), \(state)"))
            el.setAccessibilitySelected(m.id == model.selectedMarkID)
            return el
        }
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
        case 115: model.goToStart(); return                         // home (fn ← on a laptop)
        case 123, 124:                                              // left, right
            let dir: Double = e.keyCode == 123 ? -1 : 1
            if model.selectedMarkID != nil, model.markFocused { model.nudgeSelectedMark(dir * (shift ? 0.001 : 0.01)) }
            else { model.seek(model.cursor + dir * (shift ? 0.1 : 1)) }
            return
        case 51, 117:                                               // delete
            if let id = model.selectedMarkID, model.markFocused { model.deleteMark(id) }
            return
        case 125, 126:                                              // down, up: the next or previous marker
            model.openAdjacentMark(e.keyCode == 125 ? 1 : -1)
            return
        case 53:                                                    // escape: back to the list
            model.closeMark()
            return
        default: break
        }
        guard !e.modifierFlags.contains(.command) else { super.keyDown(with: e); return }
        // key codes, not characters: with the Korean input source "m" arrives as "ㅡ"
        let digits: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
                                     82: 0, 83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9]
        if let d = digits[e.keyCode] { model.pressDigit(d); return }   // 1-9: the open marker's fixes
        switch e.keyCode {
        case 37: model.looping.toggle()                                   // L
        case 46: model.addMark()                                          // M
        case 50: model.toggleAB()                                         // `
        case 15: model.toggleRemoved()                                    // R: what the fix took out
        case 11: model.toggleBandSolo()                                   // B: only the band
        case 24, 69: zoom(by: 1.6, around: x(model.cursor).clamped(0, bounds.width))
        case 27, 78: zoom(by: 1 / 1.6, around: x(model.cursor).clamped(0, bounds.width))
        case 3: fitAll()                                                  // F
        case 33: model.stepSpeed(-1)                                      // [: slower
        case 30: model.stepSpeed(1)                                       // ]: back toward 1×
        default: super.keyDown(with: e)
        }
    }
}

extension CGFloat {
    func clamped(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat { Swift.min(hi, Swift.max(lo, self)) }
}
