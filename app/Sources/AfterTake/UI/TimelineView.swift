import AppKit
import Combine
import SwiftUI

/// The unified dual-stage song timeline.
/// Top pane: whole-song overview (`EasyStage`), full-height when `detailOpen == false`, compact (`120pt`, floor `84pt`)
/// when `detailOpen == true`. Always spans `x = 36 ... bounds.width - 36`.
/// Bottom detail stage (when `detailOpen == true`): pinned `ruler (24pt)` + `markers (28pt)`, followed by scrolling
/// `sections`, `lyrics`, `wave`, open marker's `takes` (with sticky `takeHeader`) + `diff`, `spectrogram`, `notes`,
/// and `stems`.
struct TimelineLayout {
    let bounds: CGRect
    let showSpectrum: Bool
    /// The instruments' rows (0: none, or folded: see `stemsFolded`).
    var stemCount: Int = 0
    /// The header column, left of the detail time area.
    var gutter: CGFloat = TimelineLayout.gutterPlain
    /// 음표: semitone rows in the piano-roll lane (0: lane hidden, or folded: see `notesFolded`).
    var noteRows: Int = 0
    var scrollY: CGFloat = 0
    /// The open marker's fixed versions that have a lane: all of them, or one while they are folded (0: none
    /// open, or it has none).
    var takeCount: Int = 0
    /// Two spectrograms: the original over the fixed version it is compared with.
    var pairedSpectrum = false
    /// Whether the bottom detail stage is open.
    var detailOpen = true
    /// 음표 has notes but shows no part: its header row alone (the caller passes `noteRows` 0).
    var notesFolded = false
    /// The instruments are folded to their header row (the caller passes `stemCount` 0).
    var stemsFolded = false
    /// The song has section names / lyrics: without them 구간 / 가사 take no room.
    var hasSections = true
    var hasLyrics = true
    /// Optional user-dragged lane sizes (Hybrid v3); nil preserves the exact default layout formula.
    var overviewOverride: CGFloat? = nil
    var waveOverride: CGFloat? = nil
    var spectroOverride: CGFloat? = nil
    var stemRowOverride: CGFloat? = nil

    static let gutterPlain: CGFloat = 196
    static let gutterStems: CGFloat = 196
    /// Resizable axis clamp bounds (separate from the 16 shared default layout constants above).
    static let gutterMin: CGFloat = 148
    static let gutterMax: CGFloat = 280
    static let inspectorMin: CGFloat = 328
    static let inspectorMax: CGFloat = 460
    static let inspectorDefault: CGFloat = 364
    static let overviewDragMin: CGFloat = 48
    static let overviewDragMax: CGFloat = 220
    static let waveDragMin: CGFloat = 64
    static let waveDragMax: CGFloat = 300
    static let spectroDragMin: CGFloat = 90
    static let spectroDragMax: CGFloat = 380
    static let stemRowDragMin: CGFloat = 26
    static let stemRowDragMax: CGFloat = 84
    /// A group's header row: the folded spectrogram, 음표 and instruments, and the strip over the stem rows with
    /// the names of the button columns (음표 · 솔로 · 뮤트). The fixed versions' is `takeHeader` (it holds controls).
    static let groupHeader: CGFloat = 28
    static let stemHeader: CGFloat = groupHeader
    static let overviewIdeal: CGFloat = 120
    static let overviewMin: CGFloat = 84
    static let detailMinRoom: CGFloat = 364
    static let overview: CGFloat = overviewIdeal
    static let ruler: CGFloat = 24
    static let sections: CGFloat = 24
    static let markers: CGFloat = 28
    static let lyrics: CGFloat = 38
    /// Pinned rows at the top of the detail stage (`ruler` + `markers`).
    static let detailPinned: CGFloat = ruler + markers
    /// Where the pinned area ends and scrolling begins on standard-height windows (`120 + 24 + 28`).
    static let pinned: CGFloat = overviewIdeal + detailPinned

    static let waveMax: CGFloat = 260
    static let waveWithSpectrum: CGFloat = 136
    static let waveMin: CGFloat = 96
    static let spectroMin: CGFloat = 140
    static let spectroPairMin: CGFloat = 224
    /// The spectrogram folded to its header row.
    static let spectroFold: CGFloat = groupHeader
    static let takeHeader: CGFloat = 36
    static let takeRow: CGFloat = 40
    static let diffRow: CGFloat = 48

    /// The groups that fold, top to bottom as they stand at an open marker.
    enum Group: CaseIterable { case takes, spectrum, notes, stems }

    var overviewHeight: CGFloat {
        guard detailOpen else { return bounds.height }
        if let o = overviewOverride, o.isFinite {
            let maxFit = max(Self.overviewDragMin, bounds.height - Self.detailMinRoom)
            return min(max(Self.overviewDragMin, o), min(Self.overviewDragMax, maxFit))
        }
        return max(Self.overviewMin, min(Self.overviewIdeal, bounds.height - Self.detailMinRoom))
    }
    var pinnedHeight: CGFloat {
        detailOpen ? overviewHeight + Self.ruler + Self.markers : bounds.height
    }
    var overviewLane: CGRect { CGRect(x: 0, y: 0, width: bounds.width, height: overviewHeight) }
    var rulerLane: CGRect {
        detailOpen ? CGRect(x: 0, y: overviewLane.maxY, width: bounds.width, height: Self.ruler) : .zero
    }
    var markersLane: CGRect {
        detailOpen ? CGRect(x: 0, y: rulerLane.maxY, width: bounds.width, height: Self.markers) : .zero
    }
    private var sectionsBase: CGRect {
        detailOpen ? CGRect(x: 0, y: pinnedHeight, width: bounds.width, height: hasSections ? Self.sections : 0) : .zero
    }
    private var lyricsBase: CGRect {
        detailOpen ? CGRect(x: 0, y: sectionsBase.maxY, width: bounds.width, height: hasLyrics ? Self.lyrics : 0) : .zero
    }
    /// Scrollable 구간 row right under pinned `markersLane` (0 height while the song has no section names).
    var sectionsLane: CGRect {
        guard detailOpen else { return .zero }
        return hasSections ? scrolled(sectionsBase) : CGRect(x: 0, y: pinnedHeight, width: bounds.width, height: 0)
    }
    /// Scrollable 가사 row right under `sectionsLane` (0 height while the song has no lyrics).
    var lyricsLane: CGRect {
        guard detailOpen else { return .zero }
        return hasLyrics ? scrolled(lyricsBase) : CGRect(x: 0, y: sectionsLane.maxY, width: bounds.width, height: 0)
    }
    private var aboveWaveHeight: CGFloat { (hasSections ? Self.sections : 0) + (hasLyrics ? Self.lyrics : 0) }
    private var rest: CGFloat { max(60, bounds.height - pinnedHeight) }
    /// 악기별 소리: one thin row per part (thinner when there are many). With the solo / mute buttons in the header a
    /// row is at least 26 points, so the buttons stay easy to hit.
    private var defaultStemRow: CGFloat {
        stemCount <= 2 ? 48 : stemCount <= 4 ? 36 : 26
    }
    var stemRow: CGFloat {
        if let o = stemRowOverride, o.isFinite {
            return min(Self.stemRowDragMax, max(Self.stemRowDragMin, o))
        }
        return defaultStemRow
    }
    private var hasStemsBlock: Bool { detailOpen && (stemCount > 0 || stemsFolded) }
    private var defaultStemsHeight: CGFloat {
        stemCount > 0 ? CGFloat(stemCount) * defaultStemRow + Self.stemHeader : stemsFolded ? Self.groupHeader : 0
    }
    private var stemsHeight: CGFloat {
        stemCount > 0 ? CGFloat(stemCount) * stemRow + Self.stemHeader : stemsFolded ? Self.groupHeader : 0
    }
    /// 음표: one part's notes as a piano roll, about 8 points a semitone.
    var showNotes: Bool { detailOpen && noteRows > 0 }
    var notesHeight: CGFloat { max(96, min(240, CGFloat(noteRows) * 8 + 4)) }
    private var hasNotesBlock: Bool { detailOpen && (showNotes || notesFolded) }
    private var notesSpace: CGFloat { showNotes ? notesHeight : notesFolded ? Self.groupHeader : 0 }
    private var takesHeight: CGFloat {
        detailOpen && takeCount > 0 ? Self.takeHeader + CGFloat(takeCount) * Self.takeRow + Self.diffRow : 0
    }
    private var defaultSpectroNeed: CGFloat {
        guard detailOpen else { return 0 }
        return showSpectrum ? (pairedSpectrum ? Self.spectroPairMin : Self.spectroMin) : Self.spectroFold
    }
    var spectroDragMinBound: CGFloat {
        pairedSpectrum ? 180 : Self.spectroDragMin
    }
    var spectroDragMaxBound: CGFloat {
        guard detailOpen, showSpectrum else { return Self.spectroDragMax }
        let y = spectroTop
        let need = pairedSpectrum ? Self.spectroPairMin : Self.spectroMin
        var below: CGFloat = 0
        if spectroFirst, hasNotesBlock || hasStemsBlock {
            below = showNotes || stemCount > 0 ? 34 : notesSpace + stemsHeight
        }
        let autoHeight = max(need, bounds.height - y - below)
        return max(Self.spectroDragMax, autoHeight)
    }
    private var waveBase: CGRect {
        guard detailOpen else { return .zero }
        if let o = waveOverride, o.isFinite {
            let h = min(Self.waveDragMax, max(Self.waveDragMin, o))
            return CGRect(x: 0, y: lyricsBase.maxY, width: bounds.width, height: h)
        }
        let ideal = showSpectrum ? Self.waveWithSpectrum : Self.waveMax
        let below = takeCount > 0 ? 0 : defaultStemsHeight + notesSpace   // independent of downstream overrides
        let h = max(Self.waveMin, min(rest - aboveWaveHeight - below - takesHeight - defaultSpectroNeed, ideal))
        return CGRect(x: 0, y: lyricsBase.maxY, width: bounds.width, height: h)
    }
    private var takesBase: CGRect {
        guard detailOpen, takeCount > 0 else { return .zero }
        return CGRect(x: 0, y: waveBase.maxY, width: bounds.width, height: takesHeight)
    }
    /// With a marker's fixed versions open, the spectrogram comes right under 차이 (it is what they are compared
    /// on) and 음표 and the instruments follow below it; otherwise it is the last lane.
    private var spectroFirst: Bool { detailOpen && takeCount > 0 }
    private var spectroTop: CGFloat {
        if spectroFirst { return takesBase.maxY }
        return hasStemsBlock ? stemsBlock.maxY : hasNotesBlock ? notesBlock.maxY : waveBase.maxY
    }
    private var spectroBase: CGRect {
        guard detailOpen, showSpectrum else { return .zero }
        let y = spectroTop
        let need = pairedSpectrum ? Self.spectroPairMin : Self.spectroMin
        var below: CGFloat = 0
        if spectroFirst, hasNotesBlock || hasStemsBlock {
            below = showNotes || stemCount > 0 ? 34 : notesSpace + stemsHeight
        }
        let autoHeight = max(need, bounds.height - y - below)
        if let o = spectroOverride, o.isFinite {
            let effectiveMax = max(Self.spectroDragMax, autoHeight)
            let h = min(effectiveMax, max(spectroDragMinBound, o))
            return CGRect(x: 0, y: y, width: bounds.width, height: h)
        }
        return CGRect(x: 0, y: y, width: bounds.width, height: autoHeight)
    }
    private var foldBase: CGRect {
        guard detailOpen, !showSpectrum else { return .zero }
        return CGRect(x: 0, y: spectroTop, width: bounds.width, height: Self.spectroFold)
    }
    private var afterSpectro: CGFloat {
        guard detailOpen else { return 0 }
        return showSpectrum ? spectroBase.maxY : foldBase.maxY
    }
    /// 음표, open or folded.
    private var notesBlock: CGRect {
        guard hasNotesBlock else { return .zero }
        return CGRect(x: 0, y: spectroFirst ? afterSpectro : waveBase.maxY, width: bounds.width, height: notesSpace)
    }
    private var notesBase: CGRect { showNotes ? notesBlock : .zero }
    /// The instruments with their header strip, or their folded row.
    private var stemsBlock: CGRect {
        guard hasStemsBlock else { return .zero }
        let top = hasNotesBlock ? notesBlock.maxY : spectroFirst ? afterSpectro : waveBase.maxY
        return CGRect(x: 0, y: top, width: bounds.width, height: stemsHeight)
    }
    private var stemsBase: CGRect {
        guard detailOpen, stemCount > 0 else { return .zero }
        let b = stemsBlock
        return CGRect(x: 0, y: b.minY + Self.stemHeader, width: b.width, height: b.height - Self.stemHeader)
    }
    var diffBaseMinY: CGFloat { takesBase == .zero ? 0 : takesBase.maxY - Self.diffRow }
    var spectroBaseMinY: CGFloat { spectroBase.minY }
    var contentBottom: CGFloat {
        guard detailOpen else { return 0 }
        guard spectroFirst else { return afterSpectro }
        return hasStemsBlock ? stemsBlock.maxY : hasNotesBlock ? notesBlock.maxY : afterSpectro
    }
    var maxScrollY: CGFloat { detailOpen ? max(0, contentBottom - bounds.height) : 0 }
    var clampedScrollY: CGFloat { min(maxScrollY, max(0, scrollY)) }
    private func scrolled(_ r: CGRect) -> CGRect { r == .zero ? .zero : r.offsetBy(dx: 0, dy: -clampedScrollY) }
    var wave: CGRect { scrolled(waveBase) }
    /// The fold row, the fixed versions' lanes and 차이, as one block.
    var takesLane: CGRect { scrolled(takesBase) }
    /// Sticky header for the open marker's takes + comparison bar: pins right below `pinnedHeight` while scrolled
    /// through the takes/diff/spectrogram group so A/B and R stay visible during ⌘2 band editing.
    var takeHeaderRect: CGRect {
        guard detailOpen, takeCount > 0 else { return .zero }
        let groupBottom = showSpectrum ? spectro.maxY : diffRect.maxY
        let y = min(groupBottom - Self.takeHeader, max(pinnedHeight, takesLane.minY))
        return CGRect(x: 0, y: y, width: bounds.width, height: Self.takeHeader)
    }
    var isTakeHeaderStuck: Bool {
        detailOpen && takeCount > 0 && takeHeaderRect.minY > takesLane.minY + 0.5
    }
    func takeRect(_ i: Int) -> CGRect {
        CGRect(x: 0, y: takesLane.minY + Self.takeHeader + CGFloat(i) * Self.takeRow, width: bounds.width, height: Self.takeRow)
    }
    var diffRect: CGRect {
        detailOpen && takeCount > 0 ? CGRect(x: 0, y: takesLane.maxY - Self.diffRow, width: bounds.width, height: Self.diffRow) : .zero
    }
    var notesLane: CGRect { scrolled(notesBase) }
    /// 음표 folded to its header row (.zero while a part is shown, or the song has no notes).
    var notesFoldLane: CGRect { showNotes || !notesFolded || !detailOpen ? .zero : scrolled(notesBlock) }
    var stemsLane: CGRect { scrolled(stemsBase) }
    /// The strip over the stem rows (.zero while they are folded or there are none).
    var stemsHeaderRect: CGRect {
        guard detailOpen, stemCount > 0 else { return .zero }
        return CGRect(x: 0, y: stemsLane.minY - Self.stemHeader, width: bounds.width, height: Self.stemHeader)
    }
    /// The instruments folded to their header row (.zero while their rows are shown, or there are none).
    var stemsFoldLane: CGRect { stemCount > 0 || !stemsFolded || !detailOpen ? .zero : scrolled(stemsBlock) }
    func stemRect(_ i: Int) -> CGRect {
        CGRect(x: 0, y: stemsLane.minY + CGFloat(i) * stemRow, width: bounds.width, height: stemRow)
    }
    /// The whole spectrogram area (.zero while folded).
    var spectro: CGRect { scrolled(spectroBase) }
    /// The spectrogram's lanes: one, or the original's over the compared fixed version's.
    var spectroLanes: [CGRect] {
        let r = spectro
        guard r != .zero else { return [] }
        guard pairedSpectrum else { return [r] }
        let h = (r.height / 2).rounded(.down)
        return [CGRect(x: 0, y: r.minY, width: r.width, height: h), CGRect(x: 0, y: r.minY + h, width: r.width, height: r.height - h)]
    }
    /// The folded spectrogram's row (.zero while it is shown).
    var spectroFoldLane: CGRect { scrolled(foldBase) }

    /// A group's header in the header column: its own row (the fixed versions' fold row, the strip over the stem
    /// rows, a folded group's row), or the top of an open spectrogram's or 음표's cell. `.zero` while the group is
    /// not there.
    func headerRect(_ g: Group) -> CGRect {
        guard detailOpen else { return .zero }
        let y: CGFloat, h: CGFloat
        switch g {
        case .takes:
            guard takeCount > 0 else { return .zero }
            y = takeHeaderRect.minY; h = Self.takeHeader
        case .spectrum:
            guard let top = spectroLanes.first?.minY ?? (spectroFoldLane == .zero ? nil : spectroFoldLane.minY) else { return .zero }
            y = top; h = Self.groupHeader
        case .notes:
            guard hasNotesBlock else { return .zero }
            y = showNotes ? notesLane.minY : notesFoldLane.minY; h = Self.groupHeader
        case .stems:
            guard hasStemsBlock else { return .zero }
            y = stemCount > 0 ? stemsHeaderRect.minY : stemsFoldLane.minY; h = Self.groupHeader
        }
        return CGRect(x: 0, y: y, width: gutter, height: h)
    }
    /// Whether a group's header is a row of its own (the rest sit on the top of their lane's cell).
    func headerIsRow(_ g: Group) -> Bool {
        switch g {
        case .takes, .stems: return true
        case .spectrum: return !showSpectrum
        case .notes: return !showNotes
        }
    }

    var visibleDetailViewport: CGRect {
        guard detailOpen else { return .zero }
        let top = takeCount > 0 ? max(pinnedHeight, takeHeaderRect.maxY) : pinnedHeight
        return CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    var visibleSpectroRect: CGRect {
        guard detailOpen, showSpectrum, spectro != .zero else { return .zero }
        let clipped = spectro.intersection(visibleDetailViewport)
        return (clipped.isNull || clipped.height < 20) ? .zero : clipped
    }

    /// The original's zoomed-in waveform without the lane's name, where the tour shows a drag. It lies above the
    /// fixed versions' header, so it is cut off there and not under it as the lanes below are.
    var visibleWaveRect: CGRect {
        guard detailOpen else { return .zero }
        let bottom = takeCount > 0 ? takeHeaderRect.minY : bounds.height
        let clipped = CGRect(x: gutter, y: wave.minY, width: max(0, wave.width - gutter), height: wave.height)
            .intersection(CGRect(x: 0, y: pinnedHeight, width: bounds.width, height: max(0, bottom - pinnedHeight)))
        return (clipped.isNull || clipped.height < 20) ? .zero : clipped
    }

    var visibleStemsGutterRect: CGRect {
        guard detailOpen else { return .zero }
        let raw: CGRect
        if stemCount > 0, stemsHeaderRect != .zero {
            raw = CGRect(x: 0, y: stemsHeaderRect.minY, width: gutter, height: stemsHeaderRect.height + stemsLane.height)
        } else if stemsFoldLane != .zero {
            raw = CGRect(x: 0, y: stemsFoldLane.minY, width: gutter, height: stemsFoldLane.height)
        } else {
            return .zero
        }
        let clipped = raw.intersection(visibleDetailViewport)
        return (clipped.isNull || clipped.height < 12) ? .zero : clipped
    }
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

/// A group's header for VoiceOver: a button that folds or unfolds the group.
private final class FoldAccessibilityElement: NSAccessibilityElement {
    var press: (() -> Void)?

    override func accessibilityPerformPress() -> Bool {
        guard let press else { return false }
        MainActor.assumeIsolated { press() }
        return true
    }
}

struct TimelineRepresentable: NSViewRepresentable {
    @ObservedObject var model: AppModel
    func makeNSView(context: Context) -> TimelineContainer { TimelineContainer(model: model) }
    func updateNSView(_ view: TimelineContainer, context: Context) {}
}

/// Static content (redrawn on model changes), a cheap playhead overlay on top (redrawn every frame), and over the
/// fold row of the open marker's fixed versions the switch that compares them (SwiftUI, so it is the same control
/// as everywhere else).
final class TimelineContainer: NSView {
    let content: TimelineContentView
    let overlay: PlayheadOverlay
    private let takeHost = PassThroughView()
    private let takeBar: NSHostingView<TakeBar>
    let bandBar: NSHostingView<SpectrogramBandBar>
    private let stageToggle: NSHostingView<StageControlBar>
    private weak var model: AppModel?
    private var bag = Set<AnyCancellable>()
    private var spotlightReportPending = false

    override var isFlipped: Bool { true }

    init(model: AppModel) {
        self.model = model
        content = TimelineContentView(model: model)
        overlay = PlayheadOverlay(content: content)
        takeBar = NSHostingView(rootView: TakeBar(model: model))
        bandBar = NSHostingView(rootView: SpectrogramBandBar(model: model))
        stageToggle = NSHostingView(rootView: StageControlBar(model: model))
        super.init(frame: .zero)
        addSubview(content)
        addSubview(overlay)
        takeBar.sizingOptions = []
        bandBar.sizingOptions = []
        bandBar.isHidden = true
        takeHost.wantsLayer = true
        takeHost.layer?.masksToBounds = true
        takeHost.addSubview(takeBar)
        takeHost.addSubview(bandBar)
        addSubview(takeHost)
        stageToggle.sizingOptions = []
        addSubview(stageToggle)
        content.lanesMoved = { [weak self] in self?.placeControls() }
        let redraw: () -> Void = { [weak self] in self?.content.needsDisplay = true; self?.overlay.needsDisplay = true }
        let later = { (_: Any) in DispatchQueue.main.async(execute: redraw) }
        let relocate = { [weak self] (_: Any) in
            DispatchQueue.main.async {
                self?.placeControls()
                redraw()
            }
        }
        model.$marks.sink(receiveValue: later).store(in: &bag)
        model.$selection.sink(receiveValue: relocate).store(in: &bag)
        model.$adHocLoopRange.sink(receiveValue: later).store(in: &bag)
        // after the detail stage has opened (its own sink scrolls to the top first) and the view has laid out:
        // two turns of the main queue, then the layout read fresh
        model.$revealStemsToken.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.layoutSubtreeIfNeeded()
                    self.content.revealStemRows()
                    self.placeControls()
                    self.reportSpotlightRects(immediate: true)
                    redraw()
                }
            }
        }.store(in: &bag)
        // a stem chip in the stem pane: its row in view and lit, also when no scroll is needed
        model.$focusStemToken.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async {
                DispatchQueue.main.async {
                    guard let self, let part = self.model?.focusStemPart else { return }
                    self.layoutSubtreeIfNeeded()
                    self.content.focusStem(part)
                    self.placeControls()
                    self.reportSpotlightRects(immediate: true)
                    redraw()
                }
            }
        }.store(in: &bag)
        // another marker (or none): its lanes from the top, the original first
        model.$selectedMarkID.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.scrollToTop()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$activeSlot.sink(receiveValue: later).store(in: &bag)
        model.$hearingRemoved.sink(receiveValue: later).store(in: &bag)
        model.$loadedSlots.sink(receiveValue: later).store(in: &bag)
        model.$archived.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.clampVerticalScroll()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$analysisVersion.sink(receiveValue: later).store(in: &bag)
        model.$words.sink(receiveValue: later).store(in: &bag)
        model.$showLyrics.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.clampVerticalScroll()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$timelineGutterWidth.sink(receiveValue: relocate).store(in: &bag)
        model.$overviewHeightOverride.sink(receiveValue: relocate).store(in: &bag)
        model.$waveHeightOverride.sink(receiveValue: relocate).store(in: &bag)
        model.$spectroHeightOverride.sink(receiveValue: relocate).store(in: &bag)
        model.$stemRowHeightOverride.sink(receiveValue: relocate).store(in: &bag)
        model.$candidates.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.clampVerticalScroll()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$looping.sink(receiveValue: later).store(in: &bag)
        model.$isPlaying.removeDuplicates().sink(receiveValue: later).store(in: &bag)
        model.$showSpectrum.dropFirst().removeDuplicates().sink { [weak self] on in
            DispatchQueue.main.async {
                guard let self, let m = self.model else { return }
                if on && m.showDetailStage { self.content.revealSpectrum() } else { self.content.clampVerticalScroll() }
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$spectrumRevealSerial.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.revealSpectrum()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        // a group folded or unfolded: the lanes under it move
        model.$takesFolded.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.clampVerticalScroll()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$showStems.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.clampVerticalScroll()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$lastHeard.sink(receiveValue: later).store(in: &bag)   // folded, the one lane is the fix compared
        model.$showDetailStage.dropFirst().removeDuplicates().sink { [weak self] open in
            DispatchQueue.main.async {
                guard let self else { return }
                if open {
                    self.content.detailStageDidOpen()
                } else {
                    self.content.scrollToTop()
                    self.content.clampVerticalScroll()
                }
                self.placeControls()
                self.stageToggle.layoutSubtreeIfNeeded()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$checkup.sink(receiveValue: later).store(in: &bag)             // overview draws the found places
        model.$dismissedFindings.sink(receiveValue: later).store(in: &bag)
        model.$searches.sink(receiveValue: later).store(in: &bag)
        model.$selectionBand.sink(receiveValue: relocate).store(in: &bag)
        model.$bandSolo.sink(receiveValue: relocate).store(in: &bag)
        model.$dismissedSuggestions.sink(receiveValue: later).store(in: &bag)
        model.$stems.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.clampVerticalScroll()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$soloStems.sink(receiveValue: later).store(in: &bag)
        model.$mutedStems.sink(receiveValue: later).store(in: &bag)
        model.$loadedStems.sink(receiveValue: later).store(in: &bag)   // a faint solo / mute button lights up when its audio is in
        model.$melody.sink(receiveValue: later).store(in: &bag)
        model.$tempo.sink(receiveValue: later).store(in: &bag)       // 마디 lines
        model.$notePart.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.content.clampVerticalScroll()
                self.placeControls()
                self.reportSpotlightRects(immediate: true)
                redraw()
            }
        }.store(in: &bag)
        model.$pickedNote.sink(receiveValue: later).store(in: &bag)
        model.$root.sink { [weak self] root in
            DispatchQueue.main.async {
                self?.stageToggle.isHidden = root == nil
                self?.content.fitAll()
                self?.placeControls()
                self?.reportSpotlightRects(immediate: true)
            }
        }.store(in: &bag)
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
                let px = c.isDetailOpen ? c.x(model.cursor).clamped(c.detailGutter, c.bounds.width) : c.overviewX(model.cursor)
                switch z.command {
                case .fit: c.fitAll()
                case .zoomIn: c.zoomInFromUser(by: 1.6, around: px)
                case .zoomOut: c.zoomOutFromUser(by: 1 / 1.6, around: px)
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
        placeControls()
    }

    private func placeControls() {
        placeStageToggle()
        placeTakeBar()
        placeBandBar()
        reportSpotlightRects(immediate: false)
    }

    private func placeBandBar() {
        guard let model,
              content.isDetailOpen,
              model.spectrumShown,
              !content.isDraggingSpectrogramBox,
              let sel = model.selection, sel.upperBound > sel.lowerBound,
              let band = model.selectionBand,
              let lane = content.layout.spectroLanes.first,
              takeHost.bounds.width > 40,
              takeHost.bounds.height > 36 else {
            bandBar.isHidden = true
            return
        }
        let L = content.layout
        let top = L.pinnedHeight
        let box = content.bandRect(sel.lowerBound, sel.upperBound, band, lane)
        let bx0 = box.minX - content.detailGutter
        let bx1 = box.maxX - content.detailGutter
        let by0 = box.minY - top
        let by1 = box.maxY - top
        let safeTop: CGFloat = (!takeBar.isHidden && L.takeHeaderRect.maxY > top) ? max(4, L.takeHeaderRect.maxY - top + 4) : 4
        guard bx1 > 8, bx0 < takeHost.bounds.width - 8, by1 > safeTop, by0 < takeHost.bounds.height - 8 else {
            bandBar.isHidden = true
            return
        }
        bandBar.layoutSubtreeIfNeeded()
        let fit = bandBar.fittingSize
        let w = max(fit.width, 220)
        let h = max(fit.height, 34)
        let visX0 = max(0, bx0)
        let visX1 = min(takeHost.bounds.width, bx1)
        let midX = (visX0 + visX1) / 2
        let xPos = min(max(6, midX - w / 2), max(6, takeHost.bounds.width - w - 6))
        let safeBottom = max(safeTop, takeHost.bounds.height - h - 6)
        let yPos: CGFloat
        if by1 + 6 <= safeBottom {
            yPos = max(safeTop, by1 + 6)
        } else if by0 - h - 6 >= safeTop {
            yPos = by0 - h - 6
        } else {
            yPos = min(max(safeTop, by1 - h - 6), safeBottom)
        }
        bandBar.frame = CGRect(x: round(xPos), y: round(yPos), width: ceil(w), height: ceil(h))
        bandBar.isHidden = false
    }

    private func rectApproxEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 0.5 && abs(a.minY - b.minY) <= 0.5
            && abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
    }

    private func reportSpotlightRects(immediate: Bool) {
        guard let model else { return }
        let L = content.layout
        let spectro = L.visibleSpectroRect
        let stems = L.visibleStemsGutterRect
        let wave = L.visibleWaveRect
        let spectroSame = rectApproxEqual(model.timelineSpectroRect, spectro)
        let stemsSame = rectApproxEqual(model.timelineStemsGutterRect, stems)
        let waveSame = rectApproxEqual(model.timelineWaveRect, wave)
        guard !spectroSame || !stemsSame || !waveSame else { return }
        if immediate {
            if !spectroSame { model.timelineSpectroRect = spectro }
            if !stemsSame { model.timelineStemsGutterRect = stems }
            if !waveSame { model.timelineWaveRect = wave }
            return
        }
        guard !spotlightReportPending else { return }
        spotlightReportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.spotlightReportPending = false
            self.reportSpotlightRects(immediate: true)
        }
    }

    private func placeStageToggle() {
        // Layer toggles (정밀 · 스펙트럼 · 스템 · 가사) now live on the left WorkbenchRail.
        // `stageToggle` / `StageControlBar` stay in place for compatibility tests without cluttering the overview.
        stageToggle.isHidden = true
    }

    /// The comparison switch sits on the sticky takes header and clips cleanly below the pinned detail lanes.
    private func placeTakeBar() {
        let L = content.layout
        let top = L.pinnedHeight
        takeHost.isHidden = !L.detailOpen
        takeHost.frame = CGRect(x: content.detailGutter, y: top, width: content.detailWidth,
                                height: max(0, bounds.height - top))
        let visible = L.detailOpen && L.takeCount > 0 && L.takeHeaderRect.maxY > top
        takeBar.isHidden = !visible
        guard visible else { return }
        takeBar.frame = CGRect(x: 0, y: L.takeHeaderRect.minY - top, width: takeHost.bounds.width, height: TimelineLayout.takeHeader)
    }
}

struct StageButtonFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private enum StageCoordSpace {
    case bar
}

/// Fixed top-left 40pt stage control bar kept at the exact same coordinates in open and closed modes:
/// `[정밀 보기 (켜짐/꺼짐)] [스템 분리 ▾ / 스템 N ▾]` (+ subtle hint when closed and wide enough).
struct StageControlBar: View {
    @ObservedObject var model: AppModel
    @State private var toggleHover = false
    @State private var stemsHover = false
    @State private var showStemsPopover = false

    var body: some View {
        let parts = model.stems?.present ?? []
        let detailOpen = model.showDetailStage
        let detailFill = detailOpen
            ? (toggleHover ? Theme.waveEdge.withAlphaComponent(0.35) : Theme.waveFill)
            : (toggleHover ? Theme.well : Theme.lane)
        let detailEdge = detailOpen ? Theme.waveEdge : (toggleHover ? Theme.ink.withAlphaComponent(0.28) : Theme.edge)
        let pctLabel = model.splittingStems ? model.activeStemsPercentLabel : nil
        let progress = model.splittingStems ? model.activeStemsProgress : nil
        let stemsFill = parts.isEmpty ? (stemsHover ? Theme.well : Theme.lane) : Theme.waveFill
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 6) {
            Button { model.setDetailStage(!model.showDetailStage) } label: {
                HStack(spacing: 4) {
                    Image(systemName: detailOpen ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(detailOpen ? Theme.waveNow : Theme.sub))
                    Text("정밀 보기")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                }
                .frame(width: 96, height: 30)
                .background(shape.fill(Color(detailFill)))
                .overlay(shape.strokeBorder(Color(detailEdge), lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { toggleHover = $0 }
            .help(detailOpen
                  ? String(localized: "정밀 보기를 닫고 곡 전체 파형만 크게 봐요 (⌘0)")
                  : String(localized: "확대 파형, 수정본 비교 줄, 스펙트로그램과 스템을 아래에 열어요 (⌘0)"))
            .accessibilityLabel(String(localized: "정밀 보기"))
            .accessibilityValue(detailOpen ? String(localized: "펼쳐짐") : String(localized: "접힘"))
            .accessibilityIdentifier("stage.detailToggle")
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: StageButtonFramesKey.self,
                        value: ["detail": proxy.frame(in: .named(StageCoordSpace.bar))]
                    )
                }
            )

            Button { showStemsPopover.toggle() } label: {
                HStack(spacing: 3) {
                    if model.splittingStems {
                        ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 11, height: 11)
                        if let pctLabel {
                            Text(verbatim: pctLabel)
                                .font(Theme.digits(11.5, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                                .lineLimit(1)
                        } else {
                            Text("나누는 중")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                                .lineLimit(1)
                        }
                    } else {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(parts.isEmpty ? Theme.sub : Theme.waveNow))
                        Text(parts.isEmpty
                             ? String(localized: "스템 분리")
                             : String(localized: "스템 \(parts.count)"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color(Theme.sub))
                    }
                }
                .frame(width: 86, height: 30)
                .background {
                    ZStack(alignment: .leading) {
                        shape.fill(Color(stemsFill))
                        if let progress {
                            GeometryReader { geo in
                                Color(Theme.waveNow).opacity(0.16)
                                    .frame(width: geo.size.width * CGFloat(min(1.0, max(0.0, progress))))
                            }
                            .clipShape(shape)
                        }
                    }
                }
                .overlay(shape.strokeBorder(Color(parts.isEmpty ? Theme.edge : Theme.waveEdge), lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 86, height: 30)
            .onHover { stemsHover = $0 }
            .popover(isPresented: $showStemsPopover, arrowEdge: .bottom) {
                StemsQuickPopover(model: model) { showStemsPopover = false }
            }
            .help(String(localized: "보컬·악기 스템 분리 및 관리"))
            .accessibilityLabel(parts.isEmpty ? String(localized: "스템 분리") : String(localized: "스템 \(parts.count)개"))
            .accessibilityIdentifier("stage.stemsToggle")
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: StageButtonFramesKey.self,
                        value: ["stems": proxy.frame(in: .named(StageCoordSpace.bar))]
                    )
                }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .coordinateSpace(name: StageCoordSpace.bar)
        .overlay(alignment: .leading) {
            GeometryReader { geo in
                if !detailOpen && geo.size.width > 220 {
                    Text("확대 파형 · 비교 · 스펙트로그램 · 스템")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 202)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

struct StemsQuickPopover: View {
    @ObservedObject var model: AppModel
    let close: () -> Void

    var body: some View {
        let parts = model.stems?.present ?? []
        let job = model.activeStemsJob
        VStack(alignment: .leading, spacing: 12) {
            if model.splittingStems {
                let fraction = model.activeStemsProgress
                let pctLabel = model.activeStemsPercentLabel
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: job?.title ?? String(localized: "스템 나누는 중…"))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if let pctLabel {
                            Text(verbatim: pctLabel)
                                .font(Theme.digits(12.5, weight: .semibold))
                                .foregroundStyle(Color(Theme.waveNow))
                                .fixedSize()
                        }
                    }
                    StemProgressBar(fraction: fraction)
                    if let detail = job?.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let timeHint = model.activeStemsTimeHintLabel {
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                                .font(.system(size: 11, weight: .medium))
                            Text(verbatim: timeHint)
                                .font(Theme.digits(11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color(Theme.sub))
                    }
                }
                HStack(spacing: 8) {
                    Button("스템 설정 열기") {
                        close()
                        model.showTool(.stems)
                    }
                    .buttonStyle(PanelActionButtonStyle(kind: .plain, wide: true))
                    if let job, job.cancellable {
                        Button("분리 취소") {
                            close()
                            model.cancelJob(job.id)
                        }
                        .buttonStyle(PanelActionButtonStyle(kind: .plain, wide: true))
                    }
                }
            } else if parts.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("스템 분리")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("보컬·악기를 따로 듣고 한 파트만 다듬어요")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                popoverSection("이 Mac에서 나누기") {
                    localSplitRows(compact: false)
                }
                popoverSection("가져오기 · 외부 도구") {
                    importAndToolRows(compact: false)
                }
                HStack(spacing: 12) {
                    Text("무료 · 실행 전 데이터셋 안내")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    settingsFooterButton
                }
                .padding(.horizontal, 2)
            } else {
                HStack(spacing: 8) {
                    Text(String(localized: "스템 \(parts.count)개"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    ToolBadge(text: stemsProvenance(model.stems?.source))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !model.soloStems.isEmpty || !model.mutedStems.isEmpty {
                        Button("모든 스템 듣기") {
                            model.hearAllStems()
                        }
                        .buttonStyle(TextButtonStyle(size: 12))
                        .fixedSize()
                    }
                }
                let colCount = parts.count >= 9 ? 3 : 2
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: colCount),
                    spacing: 6
                ) {
                    ForEach(parts, id: \.part) { part in
                        let soloed = model.soloStems.contains(part.part)
                        Button {
                            model.toggleSolo(part.part)
                        } label: {
                            HStack(spacing: 4) {
                                if soloed {
                                    Image(systemName: "headphones")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                Text(verbatim: part.shown)
                                    .font(.system(size: 12, weight: soloed ? .semibold : .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .foregroundStyle(Color(soloed ? Theme.waveNow : part.fix == true ? Theme.ink : Theme.sub))
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .padding(.horizontal, 6)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(soloed ? Color(Theme.waveFill) : Color(Theme.lane)))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(soloed ? Color(Theme.waveNow) : Color(Theme.hairline), lineWidth: 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                popoverSection("다시 나누기") {
                    localSplitRows(compact: true)
                }
                popoverSection("가져오기 · 외부 도구") {
                    importAndToolRows(compact: true)
                }
                HStack(spacing: 12) {
                    Button("스템 줄 보기") {
                        close()
                        model.jumpToStems()
                    }
                    .buttonStyle(TextButtonStyle(size: 12))
                    Spacer(minLength: 4)
                    settingsFooterButton
                }
                .padding(.horizontal, 2)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private func popoverSection<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(Theme.sub))
                .padding(.leading, 2)
            EasyGroup {
                content()
            }
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(Theme.groupLine), lineWidth: 1))
        }
    }

    @ViewBuilder
    private func localSplitRows(compact: Bool) -> some View {
        let canSix = SetupGuideSheet.isAppleSilicon
        PopoverActionRow(
            symbol: "mic",
            title: "보컬 · 반주 분리",
            subtitle: compact ? nil : "목소리와 반주 2개로 빠르게 나눠요",
            trailingText: model.stemTimeEstimate(for: .localVocals).compactBadgeText
        ) {
            close()
            model.pendingStemAction = .localVocals
        }
        .disabled(!model.canImportMIDI)
        EasyRowLine().padding(.leading, 40)
        PopoverActionRow(
            symbol: "square.stack.3d.up",
            title: "4스템 분리",
            subtitle: compact ? nil : "보컬 · 드럼 · 베이스 · 그 밖",
            trailingText: model.stemTimeEstimate(for: .localFour(model: model.stemFourModel)).compactBadgeText
        ) {
            close()
            model.pendingStemAction = .localFourStems
        }
        .disabled(!model.canImportMIDI)
        EasyRowLine().padding(.leading, 40)
        PopoverActionRow(
            symbol: "square.stack.3d.up.fill",
            title: "6스템 분리",
            subtitle: compact ? nil : (canSix ? "4스템에 기타 · 건반까지" : "Apple Silicon Mac에서만 나눌 수 있어요"),
            badge: String(localized: "연구용"),
            trailingText: canSix ? model.stemTimeEstimate(for: .localSix).compactBadgeText : nil
        ) {
            close()
            model.pendingStemAction = .localSixStems
        }
        .disabled(!model.canImportMIDI || !canSix)
    }

    @ViewBuilder
    private func importAndToolRows(compact: Bool) -> some View {
        PopoverActionRow(
            symbol: "folder",
            title: "스템 가져오기…",
            subtitle: compact ? nil : "WAV · 폴더 · Suno ZIP"
        ) {
            close()
            Panels.importStems(model)
        }
        .disabled(!model.canImportMIDI)
        EasyRowLine().padding(.leading, 40)
        PopoverActionRow(
            symbol: "square.grid.3x3",
            title: "12스템 외부 러너…",
            subtitle: compact ? nil : "DeFormer 등을 설치해 이 Mac에서 나눠요"
        ) {
            close()
            model.presentCustomStemRunners(deformerGuide: true)
        }
        ForEach(Array(model.customStemRunners.prefix(3))) { runner in
            let shortName = AppModel.conciseStemRunnerTitle(runner.name)
            EasyRowLine().padding(.leading, 40)
            PopoverActionRow(
                symbol: "terminal",
                verbatimTitle: String(localized: "\(shortName) 실행"),
                trailingText: model.stemTimeEstimate(
                    for: .fromCustomRunner(runner),
                    runnerArgs: runner.args,
                    isManagedRunner: StemTimeEstimator.isManagedRunnerExecutable(runner.executable)
                ).compactBadgeText,
                truncationMode: .tail
            ) {
                close()
                model.runCustomStemRunner(runner)
            }
            .disabled(!model.canImportMIDI)
        }
        EasyRowLine().padding(.leading, 40)
        PopoverActionRow(
            symbol: "pianokeys",
            title: "MIDI 가져오기…",
            subtitle: compact ? nil : "악기별 음표를 가져와요"
        ) {
            close()
            Panels.importMIDI(model)
        }
        .disabled(!model.canImportMIDI)
    }

    private var settingsFooterButton: some View {
        Button {
            close()
            model.showTool(.stems)
        } label: {
            HStack(spacing: 4) {
                Text("스템 설정")
                Chevron()
                    .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                    .frame(width: 5, height: 8)
            }
        }
        .buttonStyle(TextButtonStyle(size: 12))
    }
}

/// Holds a control over the timeline: a click anywhere else goes through to the timeline under it.
private final class PassThroughView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self ? nil : v
    }
}

struct SpectrogramBandBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let band = model.selectionBand, let sel = model.selection, sel.upperBound > sel.lowerBound {
            ViewThatFits(in: .horizontal) {
                bandBar(band: band, compact: false)
                bandBar(band: band, compact: true)
            }
            .studioHUD()
        }
    }

    func bandBar(band: ClosedRange<Double>, compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            Text(verbatim: Fmt.band(band))
                .font(Theme.digits(compact ? 11 : 11.5, weight: .semibold))
                .foregroundStyle(Color(Theme.hudInk).opacity(0.82))
                .lineLimit(1)
                .fixedSize()
            Button {
                model.addMark()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                    Text(compact ? String(localized: "마커") : String(localized: "이 영역 마커 만들기"))
                        .font(.system(size: compact ? 11.5 : 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color(Theme.hud))
                .padding(.horizontal, compact ? 8 : 10)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.hudInk)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(String(localized: "선택한 시간·주파수 영역으로 마커 만들기 (M)"))
            .accessibilityLabel(String(localized: "이 영역 마커 만들기"))
            .accessibilityIdentifier("spectrogram.createBandMark")

            Button {
                model.toggleBandSolo()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: model.bandSolo ? "speaker.wave.2.fill" : "headphones")
                        .font(.system(size: 10, weight: .semibold))
                    if !compact {
                        Text(model.bandSolo ? String(localized: "대역 듣는 중") : String(localized: "대역만 듣기"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(Color(Theme.hudInk))
                .padding(.horizontal, compact ? 7 : 8)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(Theme.hudInk).opacity(model.bandSolo ? 0.26 : 0.13)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(String(localized: "선택한 주파수 대역만 듣기 (B)"))
            .accessibilityLabel(model.bandSolo ? String(localized: "대역 듣는 중") : String(localized: "대역만 듣기"))

            Button {
                model.clearSpectrogramSelection()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(Theme.hudInk).opacity(0.75))
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "영역 선택 해제 (Esc)"))
            .accessibilityLabel(String(localized: "영역 선택 해제"))
        }
        .padding(.leading, compact ? 8 : 10)
        .padding(.trailing, compact ? 4 : 6)
        .frame(height: 34)
        .fixedSize()
    }
}

/// On the sticky fold row over the open marker's fixed versions: the 원본 | 수정본 switch and 차이 듣기 (R).
/// Progressively sheds key caps and the diff text label so all 4 languages fit comfortably inside 419pt at 960×540.
struct TakeBar: View {
    @ObservedObject var model: AppModel

    static let horizontalPadding: CGFloat = 10
    static let groupSpacing: CGFloat = 10
    static let segmentedChrome: CGFloat = 43
    static let diffTextPadding: CGFloat = 22
    static let keyCapBudget: CGFloat = 64
    static let diffIconWidth: CGFloat = 32

    private enum Tier { case full, noKeys, iconOnly }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(.full)
            content(.noKeys)
            content(.iconOnly)
        }
        .padding(.horizontal, Self.horizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func content(_ tier: Tier) -> some View {
        HStack(spacing: Self.groupSpacing) {
            if model.selectedMark != nil, let c = model.compareFix {
                let removed = model.hearingRemoved && model.activeSlot != 0
                let fixLabel = model.number(of: c).map { String(localized: "수정본 \($0)") } ?? model.title(of: c)
                let segKeys: [Int: String] = tier == .full
                    ? (model.key(of: c).map { [0: "0", 1: "\($0)"] } ?? [0: "0"])
                    : [:]
                Segmented(items: [(0, String(localized: "원본")), (1, fixLabel)],
                          selection: Binding(get: { model.activeSlot == 0 ? 0 : 1 },
                                             set: { v in if (v == 0) != (model.activeSlot == 0) { model.toggleAB() } }),
                          compact: true, keys: segKeys,
                          tints: [1: Theme.candidate])
                    .help("원본과 수정본 전환 (` 키). 숫자 키로 바로 골라 들어요: 0 원본, 1–9 이 마커의 수정본")
                    .fixedSize(horizontal: tier != .iconOnly, vertical: false)
                    .truncationMode(.tail)

                Button { model.toggleRemoved() } label: {
                    switch tier {
                    case .full:
                        HStack(spacing: 6) {
                            diffLabel(removed: removed)
                            KeyCap(key: "R")
                        }
                    case .noKeys:
                        diffLabel(removed: removed)
                    case .iconOnly:
                        Image(systemName: "plusminus")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: Self.diffIconWidth - 8, height: 22)
                    }
                }
                .buttonStyle(OutlineButtonStyle(on: removed))
                .fixedSize()
                .accessibilityLabel(removed ? String(localized: "수정본 듣기") : String(localized: "차이 듣기"))
                .help(removed ? String(localized: "수정본으로 돌아가기 (R)")
                      : String(localized: "원본과 이 수정본의 차이만 들어요. 목소리나 악기가 들리면 너무 강하게 수정한 거예요 (R)"))
            }
            Spacer(minLength: 0)
        }
    }

    private func diffLabel(removed: Bool) -> some View {
        ZStack {
            Text(String(localized: "차이 듣기")).opacity(removed ? 0 : 1).accessibilityHidden(removed)
            Text(String(localized: "수정본 듣기")).opacity(removed ? 1 : 0).accessibilityHidden(!removed)
        }
        .lineLimit(1)
        .fixedSize()
    }
}

final class PlayheadOverlay: NSView {
    weak var content: TimelineContentView?
    init(content: TimelineContentView) { self.content = content; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // clicks go to the content view
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = content, let model = c.model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawOverviewPlayhead(ctx, c, model)
        guard c.isDetailOpen else { return }
        let L = c.layout
        if L.lyricsLane.height > 8, L.lyricsLane.maxY > L.pinnedHeight, L.lyricsLane.minY < bounds.height {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: c.detailGutter, y: L.pinnedHeight, width: c.detailWidth, height: max(0, bounds.height - L.pinnedHeight)))
            drawSung(ctx, c, model, L.lyricsLane)
            ctx.restoreGState()
        }
        let x = c.x(model.cursor)
        guard x >= c.detailGutter - 1, x <= bounds.width + 1 else { return }
        // the play line, from the ruler down through every detail lane; a faint halo keeps it legible over a dense
        // waveform or the spectrogram
        let top = L.rulerLane.minY
        ctx.setFillColor(Theme.lane.withAlphaComponent(0.45).cgColor)
        ctx.fill(CGRect(x: x - 2, y: top + 8, width: 4, height: bounds.height - top - 8))
        ctx.setFillColor(Theme.playhead.cgColor)
        ctx.fill(CGRect(x: x - 0.75, y: top, width: 1.5, height: bounds.height - top))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x - 6, y: top))
        ctx.addLine(to: CGPoint(x: x + 6, y: top))
        ctx.addLine(to: CGPoint(x: x, y: top + 8))
        ctx.closePath()
        ctx.fillPath()
    }

    /// What is being sung now. Zoomed in: the word's underline turns to the "now" colour. Zoomed out: the line's box
    /// fills up to the playhead, and the whole line is written over it on a plate, the current word underlined.
    /// Bounds of the zoomed-out sung lyric plate, clamped so it never collides with the next phrase or window edge.
    static func sungPlateRect(
        lineStartX: CGFloat,
        lineEndX: CGFloat,
        nextStartX: CGFloat?,
        gutter: CGFloat,
        boundsWidth: CGFloat,
        top: CGFloat,
        height: CGFloat
    ) -> CGRect? {
        let rawB = max(lineEndX, lineStartX + 3)
        let nextLimit = nextStartX.map { $0 - 6 } ?? (boundsWidth - 4)
        let b = min(rawB, max(lineStartX + 3, nextLimit))
        let visibleRight = min(b, boundsWidth - 4)
        let plateLeft = max(lineStartX, gutter)
        let plateW = visibleRight - plateLeft
        guard plateW >= 3 else { return nil }
        return CGRect(x: plateLeft, y: top, width: plateW, height: height)
    }

    private func drawSung(_ ctx: CGContext, _ c: TimelineContentView, _ model: AppModel, _ r: CGRect) {
        guard r.height > 8 else { return }   // no lyrics: the lane is not there
        let t = model.cursor
        ctx.saveGState()
        ctx.clip(to: CGRect(x: c.gutter, y: r.minY, width: max(0, bounds.width - c.gutter), height: r.height))
        defer { ctx.restoreGState() }
        if c.showsWords {
            guard let w = model.word(at: t) else { return }
            ctx.setFillColor(Theme.lyricNow.cgColor)
            ctx.fill(CGRect(x: c.x(w.s), y: r.minY + TimelineContentView.wordBar - 0.5, width: max(2, c.x(w.e) - c.x(w.s)), height: 3))
            return
        }
        let spans = model.lineSpans
        guard let idx = spans.firstIndex(where: { $0.s <= t && t < $0.e }) else { return }
        let line = spans[idx]
        let a = c.x(line.s)
        let nextStartX = idx + 1 < spans.count ? c.x(spans[idx + 1].s) : nil
        guard let plate = Self.sungPlateRect(
            lineStartX: a,
            lineEndX: c.x(line.e),
            nextStartX: nextStartX,
            gutter: c.gutter,
            boundsWidth: bounds.width,
            top: r.minY + TimelineContentView.boxTop,
            height: TimelineContentView.boxHeight
        ) else { return }
        ctx.setFillColor(Theme.lane.cgColor)
        ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.fillPath()
        ctx.setFillColor(Theme.selected.cgColor)
        ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.fillPath()
        ctx.saveGState()
        ctx.clip(to: plate)
        defer { ctx.restoreGState() }
        ctx.setFillColor(Theme.lyricNow.withAlphaComponent(0.16).cgColor)
        ctx.addPath(CGPath(roundedRect: CGRect(x: a, y: plate.minY, width: max(2, min(c.x(t), plate.maxX) - a), height: plate.height),
                           cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.fillPath()
        guard plate.width >= 20 else { return }
        let attrs = c.textAttrs(color: Theme.ink, size: 12.5, weight: .semibold)
        let textRect = CGRect(x: plate.minX + 5, y: plate.minY + 3, width: max(0, plate.width - 9), height: 16)
        c.drawTruncated(line.text, in: textRect, attrs: attrs)
        // underline the word being sung inside the line (clipped to the plate)
        if let w = model.words[line.words].first(where: { $0.s <= t && t < $0.e }) {
            let parts = line.text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard w.index < parts.count else { return }
            let before = parts[..<w.index].map { $0 + " " }.joined()
            let wx = plate.minX + 5 + (before as NSString).size(withAttributes: attrs).width
            guard wx < plate.maxX - 4 else { return }
            let ww = (parts[w.index] as NSString).size(withAttributes: attrs).width
            ctx.saveGState()
            ctx.clip(to: plate.insetBy(dx: 4, dy: 0))
            ctx.setFillColor(Theme.lyricNow.cgColor)
            ctx.fill(CGRect(x: wx, y: plate.maxY - 3.5, width: max(2, ww), height: 1.5))
            ctx.restoreGState()
        }
    }
}

/// The original's channels, each with its own peaks (AppModel keeps the mono mix).
private struct ChannelPeaks {
    let blockSize: Int
    let mins: [[Float]], maxs: [[Float]]

    init(_ pcm: PCM, blockSize: Int = 64) {
        let n = (pcm.frames + blockSize - 1) / blockSize, ch = pcm.channels
        let p = pcm.base, frames = pcm.frames
        var mins = [[Float]](), maxs = [[Float]]()
        for c in 0..<ch {
            var lo = [Float](repeating: 0, count: n), hi = [Float](repeating: 0, count: n)
            for b in 0..<n {
                var l: Float = 0, h: Float = 0
                var f = b * blockSize
                let e = min(frames, f + blockSize)
                while f < e {
                    let v = p[f * ch + c]
                    if v < l { l = v }
                    if v > h { h = v }
                    f += 1
                }
                lo[b] = l; hi[b] = h
            }
            mins.append(lo); maxs.append(hi)
        }
        self.blockSize = blockSize; self.mins = mins; self.maxs = maxs
    }
}

/// What a fixed version took out of a stretch of the song: the original minus it, taking the dominant channel
/// difference per frame so opposite-phase stereo differences never cancel out to zero.
struct DiffPeaks {
    let start: Int          // first frame
    let blockSize: Int
    let mins: [Float], maxs: [Float]
    let top: Float          // the loudest absolute value

    init(original a: PCM, fixed b: PCM, frames range: Range<Int>) {
        let n = max(1, range.count)
        let block = max(1, n / 6000)
        let count = (n + block - 1) / block
        var lo = [Float](repeating: 0, count: count), hi = [Float](repeating: 0, count: count)
        var top: Float = 0
        let ch = min(a.channels, b.channels)
        let pa = a.base, pb = b.base, ca = a.channels, cb = b.channels
        for k in 0..<count {
            var l: Float = 0, h: Float = 0
            var f = range.lowerBound + k * block
            let e = min(range.upperBound, f + block)
            while f < e {
                var dominant: Float = 0
                for c in 0..<ch {
                    let dc = pa[f * ca + c] - pb[f * cb + c]
                    if abs(dc) > abs(dominant) { dominant = dc }
                }
                if dominant < l { l = dominant }
                if dominant > h { h = dominant }
                f += 1
            }
            lo[k] = l; hi[k] = h
            top = max(top, -l, h)
        }
        start = range.lowerBound; blockSize = block; mins = lo; maxs = hi; self.top = top
    }
}

final class TimelineContentView: NSView {
    weak var model: AppModel?
    private(set) var viewStart: Double = 0
    private(set) var pps: Double = 10
    private var dragStart: CGFloat?
    private var dragging = false
    private var boxLane: CGRect?      // a drag that started on a spectrogram makes a box there
    private var boxStartY: CGFloat?
    private var overviewDrag = false  // dragging the top viewport handle pans the detail stage
    private var overviewDragGrab: Double = 0
    private var topDrag = false       // dragging the top whole-song waveform marks using overviewT
    private var waveDrag = false      // dragging on the detail waveform creates a marker
    private var easyRulerDrag = false // dragging on the full overview ruler selects a plain range
    private var draggingMark: (id: String, edge: Int, grab: Double, origStart: Double, origEnd: Double)?   // edge: 0 = move, -1 = start, 1 = end
    enum AxisResizeKind: Equatable { case gutter, overview, wave, spectro, stemRow }
    struct ActiveAxisResize {
        let kind: AxisResizeKind
        let startPoint: CGPoint
        let startValue: CGFloat
        let prevOverride: CGFloat?
        let stemDivisor: CGFloat
        var moved: Bool
        let wasFit: Bool
    }
    private var resizingAxis: ActiveAxisResize?
    private var hoveredResizeAxis: AxisResizeKind?

    var scrollY: CGFloat = 0
    /// The fold row of the fixed versions moved (a marker opened, a scroll): the container places its switch.
    var lanesMoved: (() -> Void)?
    private var drawnTakeHeader = CGRect.null
    private var stereo: (pcm: PCM, peaks: ChannelPeaks)?
    private var stereoBusy: PCM?
    private var diff: (original: PCM, fixed: PCM, frames: Range<Int>, peaks: DiffPeaks)?
    private var diffBusy: (PCM, PCM, Range<Int>)?
    /// Top whole-song overview (EasyStage.swift): what was last laid out/drawn, for the playhead overlay and clicks.
    var easyBars: [(rect: CGRect, plain: Bool)] = []
    var easyBarColors: [NSColor] = []
    var easyPlacesKey: EasyPlacesInputsKey?
    var easyCachedPlaces: [AppModel.EasyPlace] = []
    var easyOverviewKey: EasyOverviewKey?
    var easyHits: [EasyPlaceHit] = []
    var easyLyricRow: [(line: LineSpan, x: CGFloat, width: CGFloat)] = []
    var easyLyricWidths: [String: CGFloat] = [:]
    /// The stretch being dragged over the top whole-song waveform (it becomes a marker on mouse-up).
    var easyDrag: ClosedRange<Double>?
    /// The place the mouse went down on in the top overview: it opens on mouse-up, unless the mouse was dragged.
    var easyDown: EasyPlaceHit?
    var isDetailOpen: Bool { model?.showDetailStage ?? true }
    var lastDetailOpen: Bool?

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

    /// The open marker's fixed versions (not the ones put away), by number.
    var allTakes: [Candidate] {
        guard let model, isDetailOpen, let m = model.selectedMark else { return [] }
        return model.shownCandidates(for: m.id).sorted { (model.number(of: $0) ?? .max) < (model.number(of: $1) ?? .max) }
    }

    /// The ones that have a lane: each of them, or, folded, only the one the original is compared with (the
    /// switch's 수정본 N, 차이 and the second spectrogram are all about that one).
    var takeLanes: [Candidate] {
        let all = allTakes
        guard let model, model.takesFolded, all.count >= 2 else { return all }
        return [model.compareFix.flatMap { c in all.first { $0.id == c.id } } ?? all[0]]
    }

    /// The instruments the song has (shown as rows, or folded to one).
    private var stemsPresent: Int {
        guard let model, isDetailOpen else { return 0 }
        return min(Player.stemCount, model.stems?.present.count ?? 0)
    }

    var layout: TimelineLayout {
        let detail = isDetailOpen
        let takes = takeLanes.count
        let spectrum = detail && (model?.spectrumShown ?? false)
        let stems = stemsPresent, stemsShown = model?.showStems ?? true
        let noteRows = detail ? (model?.noteTrack?.range.count ?? 0) : 0
        return TimelineLayout(bounds: bounds, showSpectrum: spectrum,
                              stemCount: stemsShown ? stems : 0,
                              gutter: detailGutter,
                              noteRows: noteRows,
                              scrollY: scrollY,
                              takeCount: takes,
                              pairedSpectrum: spectrum && takes > 0 && model?.compareFix != nil,
                              detailOpen: detail,
                              notesFolded: detail && noteRows == 0 && (model?.hasNotes ?? false),
                              stemsFolded: detail && stems > 0 && !stemsShown,
                              hasSections: detail && (model?.lineSpans.contains { $0.section != nil } ?? false),
                              hasLyrics: detail && (model?.showLyrics ?? true) && !(model?.words.isEmpty ?? true),
                              overviewOverride: model?.overviewHeightOverride,
                              waveOverride: model?.waveHeightOverride,
                              spectroOverride: model?.spectroHeightOverride,
                              stemRowOverride: model?.stemRowHeightOverride)
    }

    func clampVerticalScroll() {
        scrollY = min(layout.maxScrollY, max(0, scrollY))
    }

    func scrollToTop() {
        scrollY = 0
    }

    /// The scroll that puts `top` (a row, or the header strip over it) at the top of the detail viewport when
    /// `row` is not wholly in view; the scroll unchanged when it is. Rects are in view coordinates at `scrollY`.
    static func scrollToShow(row: CGRect, top: CGFloat, viewport: CGRect, scrollY: CGFloat, maxScrollY: CGFloat) -> CGFloat {
        guard row != .zero, viewport != .zero else { return scrollY }
        if row.minY >= viewport.minY - 0.5, row.maxY <= viewport.maxY + 0.5 { return scrollY }
        return min(maxScrollY, max(0, scrollY + (top - viewport.minY)))
    }

    /// 스템 줄 보기 / 스템 안내 보기: the stem group's header strip (or its folded row) at the top of the viewport.
    func revealStemRows() {
        let L = layout
        guard L.detailOpen else { return }
        let group = L.stemsHeaderRect != .zero
            ? L.stemsHeaderRect.union(L.stemsLane)
            : L.stemsFoldLane
        guard group != .zero else { return }
        // the whole group need not fit: its top is what is shown
        let head = CGRect(x: group.minX, y: group.minY, width: group.width, height: min(group.height, TimelineLayout.stemHeader + 1))
        scrollY = Self.scrollToShow(row: head, top: group.minY, viewport: L.visibleDetailViewport,
                                    scrollY: clampedScrollY(L), maxScrollY: L.maxScrollY)
    }

    private func clampedScrollY(_ L: TimelineLayout) -> CGFloat { min(L.maxScrollY, max(0, scrollY)) }

    /// The stem row lit after its chip in the stem pane was pressed, until `until`.
    private(set) var flashStem: (part: String, until: Date)?
    private var flashTimer: Timer?
    static let stemFlashSeconds: TimeInterval = 1.2

    /// A stem chip: scroll the part's row into view (with the group's header strip when there is room) and light it.
    func focusStem(_ part: String) {
        guard let model else { return }
        let L = layout
        guard L.detailOpen,
              let i = (model.stems?.present ?? []).prefix(L.stemCount).firstIndex(where: { $0.part == part })
        else { return }
        let row = L.stemRect(i)
        let top = L.stemsHeaderRect == .zero ? row.minY
            : (row.maxY - L.stemsHeaderRect.minY <= L.visibleDetailViewport.height ? L.stemsHeaderRect.minY : row.minY)
        scrollY = Self.scrollToShow(row: row, top: top, viewport: L.visibleDetailViewport,
                                    scrollY: clampedScrollY(L), maxScrollY: L.maxScrollY)
        flashStem = (part, Date().addingTimeInterval(Self.stemFlashSeconds))
        flashTimer?.invalidate()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                self.needsDisplay = true
                if let f = self.flashStem, f.until.timeIntervalSinceNow <= 0 {
                    self.flashStem = nil
                    t.invalidate()
                }
            }
        }
        needsDisplay = true
    }

    /// How strongly the lit stem row shows: full for most of the flash, fading out over its last 0.5 s.
    static func stemFlashAlpha(remaining: TimeInterval) -> CGFloat {
        guard remaining > 0 else { return 0 }
        return CGFloat(min(1, remaining / 0.5))
    }

    /// Called when the bottom detail stage opens so it zooms onto the open marker/selection and reveals the
    /// spectrogram if enabled. Idempotent across synchronous calls and Combine delivery.
    func detailStageDidOpen() {
        guard lastDetailOpen != true else { return }
        lastDetailOpen = true
        clampView()
        scrollToTop()
        if let m = model?.selectedMark {
            reveal(m.start)
        } else if let s = model?.selection, s.upperBound - s.lowerBound > 0.02 {
            let len = s.upperBound - s.lowerBound
            let span = min(max(len * 4, 3), max(len * 1.5, 20))
            pps = Double(detailWidth) / span
            viewStart = (s.lowerBound + s.upperBound) / 2 - span / 2
            clampView()
        } else {
            fitAll()
        }
        if model?.showSpectrum == true { revealSpectrum() }
        redrawAll()
    }

    func zoomInFromUser(by factor: Double, around px: CGFloat) {
        if !isDetailOpen {
            let anchor = overviewT(px)
            openDetailStage(around: anchor, factor: factor)
            model?.status = String(localized: "정밀 보기를 열었어요")
            return
        }
        zoom(by: factor, around: px)
    }

    func zoomOutFromUser(by factor: Double, around px: CGFloat) {
        guard isDetailOpen else { return }
        zoom(by: factor, around: px)
    }

    private func openDetailStage(around anchorTime: Double, factor: Double) {
        guard let model else { return }
        lastDetailOpen = true
        model.setDetailStage(true)
        clampView()
        scrollToTop()
        // Start from the fit-all view or zoomed around `anchorTime`
        let basePPS = max(pps, minPPS)
        pps = min(maxPPS, max(minPPS, basePPS * factor))
        let visible = Double(detailWidth) / pps
        viewStart = anchorTime - visible / 2
        clampView()
        if model.showSpectrum { revealSpectrum() }
        lanesMoved?()
        redrawAll()
    }

    /// Scrolls the detail stage so the spectrogram (and `diff` right above it when room permits) sits cleanly
    /// beneath the pinned header and sticky `takeHeader`.
    func revealSpectrum() {
        guard isDetailOpen else { return }
        let L = layout
        guard L.showSpectrum, L.maxScrollY > 0 else { return }
        if takeLanes.isEmpty {
            scrollY = L.maxScrollY
        } else {
            let topLimit = L.pinnedHeight + TimelineLayout.takeHeader
            if L.spectro.maxY <= bounds.height && L.diffRect.minY >= topLimit { return }
            let avail = bounds.height - topLimit
            if avail >= TimelineLayout.diffRow + TimelineLayout.spectroPairMin {
                scrollY = min(L.maxScrollY, max(0, L.diffBaseMinY - topLimit))
            } else {
                // Extreme compact height (e.g., stacked banners): prioritize both spectrograms in view.
                scrollY = min(L.maxScrollY, max(0, L.spectroBaseMinY - topLimit))
            }
        }
        clampVerticalScroll()
        redrawAll()
    }

    // MARK: coordinates

    /// Whole-song overview coordinates: aligns to `detailGutter..width` when detail stage is open,
    /// and uses centered `EasyStage.margin` when closed.
    var overviewLeft: CGFloat { isDetailOpen ? detailGutter : EasyStage.margin }
    var overviewWidth: CGFloat { isDetailOpen ? detailWidth : max(100, bounds.width - EasyStage.margin * 2) }
    /// Bottom detail stage coordinates (clamped to user-dragged gutter width).
    var detailGutter: CGFloat {
        let maxFit = max(TimelineLayout.gutterMin, min(TimelineLayout.gutterMax, bounds.width - 200))
        return min(maxFit, max(TimelineLayout.gutterMin, model?.timelineGutterWidth ?? TimelineLayout.gutterPlain))
    }
    var detailWidth: CGFloat { max(100, bounds.width - detailGutter) }
    /// Compatibility accessors pointing to the active pane's horizontal coordinate system.
    var gutter: CGFloat { isDetailOpen ? detailGutter : overviewLeft }
    var contentWidth: CGFloat { isDetailOpen ? detailWidth : overviewWidth }
    var duration: Double { max(model?.duration ?? 1, 0.1) }
    var minPPS: Double { Double(detailWidth) / duration }
    let maxPPS: Double = 40_000   // 1 ms = 40 px

    func overviewX(_ t: Double) -> CGFloat { overviewLeft + CGFloat(t / duration) * overviewWidth }
    func overviewT(_ px: CGFloat) -> Double {
        max(0, min(duration, Double((px - overviewLeft) / overviewWidth) * duration))
    }
    func x(_ t: Double) -> CGFloat { isDetailOpen ? detailGutter + CGFloat((t - viewStart) * pps) : overviewX(t) }
    func t(_ px: CGFloat) -> Double { isDetailOpen ? viewStart + Double(px - detailGutter) / pps : overviewT(px) }
    var visibleSeconds: Double { Double(detailWidth) / pps }

    /// Words are drawn one by one once a typical word has room; otherwise whole lines.
    var showsWords: Bool { pps >= 45 }

    private func clampView() {
        pps = min(maxPPS, max(minPPS, pps))
        let visible = Double(detailWidth) / pps
        viewStart = min(max(0, viewStart), max(0, duration - visible))
        clampVerticalScroll()
    }

    var isDraggingSpectrogramBox: Bool { dragging && boxLane != nil }

    private func redrawAll() {
        needsDisplay = true
        superview?.subviews.forEach { $0.needsDisplay = true }
        lanesMoved?()
    }

    func fitAll() { pps = minPPS; viewStart = 0; redrawAll() }

    func setView(_ a: Double, _ b: Double) {
        guard b > a else { return }
        pps = Double(detailWidth) / (b - a)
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

    /// Bring `time` into view inside the detail stage. Opening a marker while the detail stage is closed never
    /// auto-opens it; once open, A3 zooms to `min(max(6t, 3), max(1.5t, 20))` seconds around the marker.
    func reveal(_ time: Double) {
        guard isDetailOpen else { return }
        let visible = visibleSeconds
        if let m = model?.selectedMark, abs(m.start - time) < 1e-6, !m.isPoint {
            let length = m.end - m.start, width = CGFloat(length * pps)
            if visible > 30 || width < 48 || width > detailWidth * 0.8 {
                let span = min(max(length * 6, 3), max(length * 1.5, 20))
                pps = Double(detailWidth) / span
                viewStart = (m.start + m.end) / 2 - span / 2
                clampView()
                redrawAll()
                return
            }
        }
        if visible > 30 {
            pps = Double(detailWidth) / 6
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
        guard isDetailOpen else { return }
        let visible = Double(detailWidth) / pps
        if time > viewStart + visible * 0.95 || time < viewStart {
            viewStart = time - visible * 0.05
            clampView()
            redrawAll()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let wasFit = abs(pps - minPPS) < 1e-6
        super.setFrameSize(newSize)
        if wasFit { pps = minPPS }
        if resizingAxis == nil && hoveredResizeAxis != nil {
            hoveredResizeAxis = nil
        }
        easyOverviewKey = nil
        clampView()
        needsDisplay = true
        superview?.subviews.forEach { $0.needsDisplay = true }
    }

    func zoom(by factor: Double, around px: CGFloat) {
        guard isDetailOpen else {
            if factor > 1.01 { zoomInFromUser(by: factor, around: px) }
            return
        }
        let anchor = t(px)
        pps *= factor
        clampView()
        viewStart = anchor - Double(px - detailGutter) / pps
        clampView()
        redrawAll()
    }

    // MARK: drawing

    /// The slot of the fixed version compared at the open marker, once its audio is in.
    private func compareSlot(_ model: AppModel) -> Int? {
        model.compareFix.flatMap { model.playSlot(of: $0) }.flatMap { model.loadedSlots.contains($0) ? $0 : nil }
    }

    /// Where a fixed version sits on its lane: its own stretch of the song, else its marker's.
    private func span(of c: Candidate, at m: Mark?) -> ClosedRange<Double> {
        if let r = c.region, r.count == 2, r[1] > r[0] { return r[0]...r[1] }
        let changed = (c.changed ?? []).filter { $0.count == 2 }
        if let a = changed.map({ $0[0] }).min(), let b = changed.map({ $0[1] }).max(), b > a { return a...b }
        if let m { return m.isPoint ? max(0, m.start - 0.2)...(m.start + 0.2) : m.start...m.end }
        return 0...duration
    }

    /// A lane's frame: the header cell, the body, and the line under both. `ends`: the last lane of its group,
    /// which is parted from the next group by the stronger line (inside a group the quieter one).
    private func laneFrame(_ ctx: CGContext, _ r: CGRect, body: NSColor = Theme.lane, header: NSColor = Theme.gutterBg,
                           ends: Bool = false) {
        guard r.height > 0 else { return }
        ctx.setFillColor(header.cgColor)
        ctx.fill(CGRect(x: 0, y: r.minY, width: gutter, height: r.height))
        ctx.setFillColor(body.cgColor)
        ctx.fill(CGRect(x: gutter, y: r.minY, width: bounds.width - gutter, height: r.height))
        ctx.setFillColor((ends ? Theme.hairline : Theme.line2).cgColor)
        ctx.fill(CGRect(x: 0, y: r.maxY - 1, width: bounds.width, height: 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let detail = isDetailOpen
        lastDetailOpen = detail
        drawOverviewStage(ctx, model)
        guard detail else {
            if drawnTakeHeader != .null {
                drawnTakeHeader = .null
                DispatchQueue.main.async { [weak self] in self?.lanesMoved?() }
            }
            return
        }
        clampVerticalScroll()
        let L = layout
        let takes = takeLanes
        let open = model.selectedMark
        let slot = model.loadedSlots.contains(model.activeSlot) ? model.activeSlot : 0
        let compare = compareSlot(model)
        let pinned = L.pinnedHeight
        ctx.setFillColor(Theme.canvas.cgColor)
        ctx.fill(CGRect(x: 0, y: pinned, width: bounds.width, height: max(0, bounds.height - pinned)))

        // the scrolling detail lanes (sections, lyrics, wave, takes, diff, spectrogram, notes, stems)
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: pinned, width: bounds.width, height: max(0, bounds.height - pinned)))
        laneFrame(ctx, L.sectionsLane)
        laneFrame(ctx, L.lyricsLane)
        laneFrame(ctx, L.wave, ends: true)
        if L.takeCount > 0 {
            for i in takes.indices { laneFrame(ctx, L.takeRect(i)) }
            laneFrame(ctx, L.diffRect, ends: true)
        }
        if L.showNotes { laneFrame(ctx, L.notesLane, ends: true) }
        laneFrame(ctx, L.notesFoldLane, body: Theme.surface, ends: true)
        if L.stemCount > 0 {
            laneFrame(ctx, L.stemsHeaderRect, body: Theme.surface)
            for i in 0..<L.stemCount { laneFrame(ctx, L.stemRect(i), ends: i == L.stemCount - 1) }
            if let f = flashStem,
               let i = (model.stems?.present ?? []).prefix(L.stemCount).firstIndex(where: { $0.part == f.part }) {
                let a = Self.stemFlashAlpha(remaining: f.until.timeIntervalSinceNow)
                if a > 0 {
                    let r = L.stemRect(i).insetBy(dx: 1, dy: 1)
                    ctx.setFillColor(Theme.accent.withAlphaComponent(0.16 * a).cgColor)
                    ctx.fill(r)
                    ctx.setStrokeColor(Theme.accent.withAlphaComponent(0.9 * a).cgColor)
                    ctx.setLineWidth(1.5)
                    ctx.stroke(r.insetBy(dx: 0.75, dy: 0.75))
                }
            }
        }
        laneFrame(ctx, L.stemsFoldLane, body: Theme.surface, ends: true)
        let spectroLanes = L.spectroLanes
        for (i, r) in spectroLanes.enumerated() { laneFrame(ctx, r, ends: i == spectroLanes.count - 1) }
        laneFrame(ctx, L.spectroFoldLane, body: Theme.surface, ends: true)

        ctx.saveGState()
        ctx.clip(to: CGRect(x: detailGutter, y: pinned, width: detailWidth, height: max(0, bounds.height - pinned)))
        drawSections(ctx, L.sectionsLane, model)
        drawLyrics(ctx, L.lyricsLane, model)
        drawMelodyChanges(ctx, L.lyricsLane, model: model, slot: compare ?? slot)
        if model.spectrumShown {
            let lanes = L.spectroLanes
            if lanes.count == 2 {
                drawSpectrogram(ctx, lanes[0], model.spectrograms[0])
                drawSpectrogram(ctx, lanes[1], compare.flatMap { model.spectrograms[$0] })
            } else if let r = lanes.first {
                drawSpectrogram(ctx, r, model.spectrograms[slot] ?? model.spectrograms[0])
            }
        }
        drawBars(ctx, L.wave.insetBy(dx: 0, dy: 5), model)
        drawWave(ctx, L.wave, model: model, slot: takes.isEmpty ? slot : 0)
        if L.takeCount > 0 {
            for (i, c) in takes.enumerated() {
                drawTake(ctx, L.takeRect(i), c, model: model, open: open)
            }
            drawDiff(ctx, L.diffRect, model: model, slot: compare, open: open)
        }
        drawStems(ctx, L, model)
        drawNotes(ctx, L.notesLane, model)
        drawMarkSpans(ctx, L, model, top: pinned)
        drawSelection(ctx, L, model, top: pinned, includeBandBox: true)
        drawMarkBoxes(ctx, L, model)
        ctx.restoreGState()
        drawScrollHeaders(ctx, L, model, takes: takes, compare: compare)

        // Sticky takes header drawn ON TOP of scrolled rows so scrolled rows pass cleanly beneath it.
        if L.takeCount > 0 {
            laneFrame(ctx, L.takeHeaderRect, body: Theme.surface, ends: L.isTakeHeaderStuck)
            groupHeader(ctx, .takes, L, name: groupTitle(.takes, model), open: !model.takesFolded,
                        folds: allTakes.count >= 2, icon: .takes)
        }
        ctx.restoreGState()

        // the pinned detail lanes (ruler + markers)
        laneFrame(ctx, L.rulerLane, body: Theme.surface)
        laneFrame(ctx, L.markersLane)
        ctx.saveGState()
        ctx.clip(to: CGRect(x: detailGutter, y: L.overviewLane.maxY, width: detailWidth, height: L.rulerLane.height + L.markersLane.height))
        drawRuler(ctx, L, model)
        drawMarkSpans(ctx, L, model, top: L.markersLane.minY, bottom: pinned)
        drawSelection(ctx, L, model, top: L.markersLane.minY, bottom: pinned, includeBandBox: false)
        drawSuggestionPins(ctx, L, model)
        drawFlags(ctx, L, model)
        ctx.restoreGState()
        drawPinnedHeaders(ctx, L, model)

        // Separators: vertical gutter divider runs full height when open, plus horizontal dividers.
        ctx.setFillColor(Theme.line.cgColor)
        ctx.fill(CGRect(x: 0, y: L.overviewLane.maxY - 1, width: bounds.width, height: 1))
        ctx.fill(CGRect(x: detailGutter - 1, y: 0, width: 1, height: bounds.height))
        ctx.fill(CGRect(x: 0, y: pinned - 1, width: bounds.width, height: 1))
        if let axis = resizingAxis?.kind ?? hoveredResizeAxis {
            ctx.setFillColor(Theme.waveNow.cgColor)
            switch axis {
            case .gutter:
                ctx.fill(CGRect(x: detailGutter - 1.5, y: 0, width: 2, height: bounds.height))
            case .overview:
                ctx.fill(CGRect(x: 0, y: L.overviewLane.maxY - 1.5, width: bounds.width, height: 2))
            case .wave where L.wave.height > 0 && L.wave.maxY >= pinned && L.wave.maxY <= bounds.height:
                ctx.fill(CGRect(x: 0, y: L.wave.maxY - 1.5, width: bounds.width, height: 2))
            case .spectro where L.spectro.height > 0 && L.spectro.maxY >= pinned && L.spectro.maxY <= bounds.height:
                ctx.fill(CGRect(x: 0, y: L.spectro.maxY - 1.5, width: bounds.width, height: 2))
            case .stemRow where L.stemCount > 0:
                for i in 0..<L.stemCount {
                    let sr = L.stemRect(i)
                    if sr.maxY >= pinned && sr.maxY <= bounds.height {
                        ctx.fill(CGRect(x: 0, y: sr.maxY - 1.5, width: bounds.width, height: 2))
                    }
                }
            default:
                break
            }
        }
        if L.maxScrollY > 0 {
            let trackY = pinned + 4
            let trackH = max(20, bounds.height - trackY - 4)
            let totalH = L.contentBottom - pinned
            let thumbH = max(24, trackH * trackH / max(trackH, totalH))
            let thumbY = trackY + (trackH - thumbH) * (L.clampedScrollY / L.maxScrollY)
            let thumb = CGRect(x: bounds.width - 6, y: thumbY, width: 3.5, height: thumbH)
            ctx.setFillColor(Theme.sub.withAlphaComponent(0.45).cgColor)
            ctx.addPath(CGPath(roundedRect: thumb, cornerWidth: 1.75, cornerHeight: 1.75, transform: nil))
            ctx.fillPath()
        }
        if model.player?.source(0) == nil, model.root != nil {
            drawText(String(localized: "오디오 읽는 중…"), at: CGPoint(x: detailGutter + 14, y: L.wave.midY - 8), color: Theme.sub, size: 13)
        }
        let header = L.takeCount > 0 ? L.takeHeaderRect : .null
        if header != drawnTakeHeader {
            drawnTakeHeader = header
            DispatchQueue.main.async { [weak self] in self?.lanesMoved?() }
        }
    }

    // MARK: headers

    /// The header column's three columns (2026-12-13): a fold chevron, then a picture (a key cap or a lane's icon;
    /// a row under a group header that has no picture starts its text here), then the text.
    enum Col {
        /// The chevron's centre.
        static let chevron: CGFloat = 8
        /// A key cap's left edge (18 wide); an icon's box is 16...30.
        static let glyph: CGFloat = 14
        /// A stem's name, under its group header's icon.
        static let child: CGFloat = 16
        static let text: CGFloat = 40
    }

    /// What kind of lane a header is: a small grey picture before its name. Kinds only: the fixed versions' own
    /// lanes have their key caps and the instruments' rows their buttons.
    enum LaneIcon: CaseIterable {
        case overview, tempo, sections, markers, lyrics, original, takes, diff, spectrum, notes, stems

        /// The SF Symbol (nil: drawn here, no symbol says a spectrogram).
        var symbol: String? {
            switch self {
            case .overview: return "map"
            case .tempo: return "metronome"
            case .sections: return "rectangle.split.3x1"
            case .markers: return "flag"
            case .lyrics: return "text.alignleft"
            case .original: return "waveform"
            case .takes: return "rectangle.stack"
            case .diff: return "plusminus"
            case .spectrum: return nil
            case .notes: return "music.note"
            case .stems: return "slider.vertical.3"
            }
        }
    }

    private func laneIcon(_ ctx: CGContext, _ icon: LaneIcon, midY: CGFloat) {
        let box = CGRect(x: 16, y: midY - 7, width: 14, height: 14)
        if let name = icon.symbol {
            drawSymbol(name, in: box, size: 11, color: Theme.sub, weight: .medium)
            return
        }
        // the spectrogram: three bands, faint at the top and full at the bottom, as the picture itself is
        for (k, alpha) in [0.35, 0.65, 1.0].enumerated() {
            let bar = CGRect(x: box.minX + 1, y: box.minY + 1.5 + CGFloat(k) * 4, width: 12, height: 3)
            ctx.setFillColor(Theme.sub.withAlphaComponent(alpha).cgColor)
            ctx.addPath(CGPath(roundedRect: bar, cornerWidth: 1, cornerHeight: 1, transform: nil))
            ctx.fillPath()
        }
    }

    /// A lane's name in its header cell, with a quieter second line (beside the name when the lane is too low) and
    /// its icon before it. `quiet`: a pinned lane's name, a step under the lanes one works on.
    private func headerName(_ name: String, sub: String? = nil, in r: CGRect, left: CGFloat = Col.text, right: CGFloat? = nil,
                            color: NSColor = Theme.ink, quiet: Bool = false, icon: LaneIcon? = nil) {
        guard r.height > 4 else { return }
        let right = right ?? gutter - 10
        let attrs = textAttrs(color: color, size: quiet ? 12 : 12.5, weight: quiet ? .medium : .semibold)
        let size = (name as NSString).size(withAttributes: attrs)
        let subAttrs = textAttrs(color: Theme.sub, size: 11.5, weight: .medium)
        let two = sub != nil && r.height >= 40
        let y = two ? r.midY - size.height + 1 : r.midY - size.height / 2
        if let icon, let ctx = NSGraphicsContext.current?.cgContext { laneIcon(ctx, icon, midY: y + size.height / 2) }
        drawTruncated(name, in: CGRect(x: left, y: y, width: max(0, right - left), height: size.height + 1), attrs: attrs)
        guard let sub else { return }
        if two {
            drawTruncated(sub, in: CGRect(x: left, y: y + size.height, width: max(0, right - left), height: 16), attrs: subAttrs)
        } else {
            let sx = left + min(size.width, right - left) + 7
            if sx < right - 12 {
                drawTruncated(sub, in: CGRect(x: sx, y: r.midY - 7, width: right - sx, height: 16), attrs: subAttrs)
            }
        }
    }

    /// The sound being heard: a speaker at a header's right end (the top bar says which in words, and the
    /// header's tooltip). Returns where the header's text has to stop.
    @discardableResult
    private func heardMark(in r: CGRect, color: NSColor) -> CGFloat {
        let box = CGRect(x: gutter - 24, y: r.midY - 7, width: 14, height: 14)
        drawSymbol("speaker.wave.2.fill", in: box, size: 9.5, color: color)
        return box.minX - 6
    }

    /// A key cap drawn by hand: the digit that plays a lane.
    private func keyCap(_ ctx: CGContext, _ key: String, at p: CGPoint, color: NSColor) {
        let box = CGRect(x: p.x, y: p.y - 9, width: 18, height: 18)
        ctx.setStrokeColor(color.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(CGPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4.5, cornerHeight: 4.5, transform: nil))
        ctx.strokePath()
        let attrs = textAttrs(color: color, size: 11, weight: .semibold, mono: true)
        let size = (key as NSString).size(withAttributes: attrs)
        (key as NSString).draw(at: CGPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2), withAttributes: attrs)
    }

    /// A small tag at a header's right end ("고를 것 2", "선택됨"). Returns where it starts.
    private func endTag(_ text: String, midY: CGFloat, right: CGFloat? = nil, color: NSColor, weight: NSFont.Weight = .bold) -> CGFloat {
        let attrs = textAttrs(color: color, size: 11.5, weight: weight)
        let size = (text as NSString).size(withAttributes: attrs)
        let x0 = (right ?? gutter - 10) - size.width
        (text as NSString).draw(at: CGPoint(x: x0, y: midY - size.height / 2), withAttributes: attrs)
        return x0
    }

    private func drawPinnedHeaders(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        if let bpm = model.tempo?.bpm, bpm.isFinite, bpm > 0 {
            headerName(String(format: "%.0f BPM", bpm), in: L.rulerLane, color: Theme.sub, quiet: true, icon: .tempo)
        }
        // the count gives way to the tag: "Markers 12" would run into "To choose: 12"
        let n = model.markCounts
        var right: CGFloat?
        if n.toChoose > 0 {
            right = endTag(String(localized: "고를 것 \(n.toChoose)"), midY: L.markersLane.midY, color: Theme.markTone) - 8
        }
        headerName(String(localized: "마커"), sub: model.marks.isEmpty ? nil : "\(model.marks.count)", in: L.markersLane,
                   right: right, color: Theme.soft, quiet: true, icon: .markers)
    }

    /// A group's header: its cell in the one grey (a step darker under the mouse), the chevron when it folds, then
    /// its icon and name.
    private func groupHeader(_ ctx: CGContext, _ g: TimelineLayout.Group, _ L: TimelineLayout, name: String, sub: String? = nil,
                             right: CGFloat? = nil, open: Bool, folds: Bool = true, icon: LaneIcon) {
        let r = L.headerRect(g)
        guard r != .zero else { return }
        let hot = folds && hoveredGroup == g
        ctx.setFillColor((hot ? Theme.wellShade : Theme.well).cgColor)
        ctx.fill(CGRect(x: 0, y: r.minY, width: gutter - 1, height: r.height - (L.headerIsRow(g) ? 1 : 0)))
        if folds { drawFold(ctx, open: open, at: CGPoint(x: Col.chevron, y: r.midY), color: hot ? Theme.ink : Theme.sub) }
        headerName(name, sub: sub, in: r, right: right, icon: icon)
    }

    /// A fixed version's name on its lane: "치익 소리 줄임 · 보통" is the recipe, and its strength on a second line.
    /// Right under a lane of the same recipe (one group at several strengths) only the strength is written: the
    /// recipe's name three times over told nothing apart.
    static func takeLabel(at i: Int, in takes: [Candidate], title: (Candidate) -> String) -> (name: String, sub: String?) {
        func split(_ t: String) -> (String, String)? {
            t.range(of: " · ").map { (String(t[..<$0.lowerBound]), String(t[$0.upperBound...])) }
        }
        let full = title(takes[i])
        guard let (name, strength) = split(full) else { return (full, nil) }
        if i > 0, let g = takes[i].group, takes[i - 1].group == g, split(title(takes[i - 1]))?.0 == name {
            return (strength, nil)
        }
        return (name, strength)
    }

    /// A group's name as its header says it (and as VoiceOver reads it).
    func groupTitle(_ g: TimelineLayout.Group, _ model: AppModel) -> String {
        switch g {
        case .takes:
            let n = model.selectedMark.map { model.number(of: $0) } ?? 0
            return String(localized: "마커 \(n)의 수정본 \(allTakes.count)개")
        case .spectrum: return String(localized: "스펙트로그램")
        case .notes: return String(localized: "음표")
        case .stems: return String(localized: "스템")
        }
    }

    /// Whether a group is unfolded now.
    func groupOpen(_ g: TimelineLayout.Group, _ model: AppModel) -> Bool {
        switch g {
        case .takes: return !model.takesFolded
        case .spectrum: return model.spectrumShown
        case .notes: return model.notesShown
        case .stems: return model.showStems
        }
    }

    private func drawScrollHeaders(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel, takes: [Candidate], compare: Int?) {
        let parts = Array((model.stems?.present ?? []).prefix(L.stemCount))
        let open = model.selectedMark
        let hearingOriginal = model.activeSlot == 0
        headerName(String(localized: "구간"), in: L.sectionsLane, color: Theme.soft, quiet: true, icon: .sections)
        headerName(String(localized: "가사"), in: L.lyricsLane, color: Theme.soft, quiet: true, icon: .lyrics)
        // 원본: at an open marker its key cap, and the speaker while it is the one heard
        if !takes.isEmpty {
            var right: CGFloat?
            if hearingOriginal { right = heardMark(in: L.wave, color: Theme.waveNow) }
            keyCap(ctx, "0", at: CGPoint(x: Col.glyph, y: L.wave.midY), color: hearingOriginal ? Theme.ink : Theme.sub)
            headerName(String(localized: "원본"), in: L.wave, right: right)
        } else {
            headerName(String(localized: "원본"), sub: model.activeSlot != 0 ? model.activeLabel : nil, in: L.wave, icon: .original)
        }
        if let m = open, !takes.isEmpty {
            // while the difference is heard the speaker is on 차이 alone (sticky header itself is drawn after this pass)
            let removed = model.hearingRemoved && !hearingOriginal
            for (i, c) in takes.enumerated() {
                let r = L.takeRect(i)
                let heard = model.playSlot(of: c).map { model.activeSlot == $0 } ?? false
                var right = gutter - 10
                if heard, !removed {
                    right = heardMark(in: r, color: Theme.waveNow)
                } else if m.chosen_candidate_id == c.id {
                    right = endTag(String(localized: "선택됨"), midY: r.midY, color: Theme.ink, weight: .semibold) - 8
                }
                if let key = model.key(of: c) {
                    keyCap(ctx, "\(key)", at: CGPoint(x: Col.glyph, y: r.midY), color: heard ? Theme.ink : Theme.sub)
                }
                let label = Self.takeLabel(at: i, in: takes, title: model.title(of:))
                headerName(label.name, sub: label.sub, in: r, right: right, color: heard ? Theme.ink : Theme.soft)
            }
            let what = model.compareFix.flatMap { model.number(of: $0) }.map { String(localized: "원본과 수정본 \($0)의 차이") }
            var right: CGFloat?
            if removed { right = heardMark(in: L.diffRect, color: Theme.waveNow) }
            headerName(String(localized: "차이"), sub: what, in: L.diffRect, right: right, icon: .diff)
        }
        // 음표: the part shown beside the name (a menu when there are several), or folded to the name alone
        if L.showNotes, let t = model.noteTrack {
            let multi = (model.melody?.tracks.count ?? 0) > 1
            groupHeader(ctx, .notes, L, name: groupTitle(.notes, model), sub: multi ? "\(t.shown) ▾" : t.shown, open: true, icon: .notes)
        } else {
            groupHeader(ctx, .notes, L, name: groupTitle(.notes, model), open: false, icon: .notes)
        }
        for (i, part) in parts.enumerated() {
            // the name stops short of its buttons; a part only for listening is a step fainter
            let room = (trackButtons(i, part, L).map(\.1.minX).min() ?? gutter) - 6
            headerName(part.shown, in: L.stemRect(i), left: Col.child, right: room, color: model.stemHeard(part.part) ? Theme.ink : Theme.sub)
        }
        if !parts.isEmpty {
            // the header strip: the group's name, and the column names over the buttons, so the icons read
            // without hovering
            let strip = L.stemsHeaderRect
            groupHeader(ctx, .stems, L, name: groupTitle(.stems, model), sub: "\(parts.count)",
                        right: (trackColumns(L).map(\.1).min() ?? gutter) - 6, open: true, icon: .stems)
            for (b, x0, w) in trackColumns(L) {
                let cx = x0 + w / 2
                if b == .notes {
                    drawSymbol("music.note", in: CGRect(x: x0, y: strip.minY, width: w, height: strip.height), size: 10, color: Theme.sub)
                } else {
                    let glyph = (b == .solo ? "S" : "M") as NSString
                    let attrs = textAttrs(color: Theme.sub, size: 10.5, weight: .bold)
                    let sz = glyph.size(withAttributes: attrs)
                    glyph.draw(at: CGPoint(x: cx - sz.width / 2, y: strip.midY - sz.height / 2), withAttributes: attrs)
                }
            }
        } else if L.stemsFoldLane != .zero {
            // folded, the parts still sound as their 솔로 and 뮤트 say: the row says how many are on, or the
            // changed sound would have no reason on screen
            let present = Array((model.stems?.present ?? []).prefix(Player.stemCount))
            let solo = present.filter { model.soloStems.contains($0.part) }.count
            let mute = present.filter { model.mutedStems.contains($0.part) }.count
            var tags: [(String, NSColor)] = []
            if mute > 0 { tags.append((String(localized: "뮤트 \(mute)"), Theme.caution)) }
            if solo > 0 { tags.append((String(localized: "솔로 \(solo)"), Theme.loop)) }
            let attrs = textAttrs(color: Theme.ink, size: 11.5, weight: .bold)
            let widths = tags.map { ($0.0 as NSString).size(withAttributes: attrs).width }
            let start = gutter - 10 - widths.reduce(0, +) - CGFloat(max(0, tags.count - 1)) * 8
            groupHeader(ctx, .stems, L, name: groupTitle(.stems, model), sub: "\(present.count)",
                        right: tags.isEmpty ? nil : start - 8, open: false, icon: .stems)
            var x = gutter - 10
            for (text, color) in tags { x = endTag(text, midY: L.stemsFoldLane.midY, right: x, color: color) - 8 }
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
                // a flat lamp button: grey when off; filled when on (solo blue, mute amber, 음표 ink)
                let path = CGPath(roundedRect: rect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                let lamp: NSColor = b == .solo ? Theme.loop : b == .mute ? Theme.caution : Theme.ink
                ctx.setFillColor((on ? lamp : Theme.button.withAlphaComponent(ready ? 1 : 0.5)).cgColor)
                ctx.addPath(path)
                ctx.fillPath()
                let onInk: NSColor = b == .solo ? .white : b == .mute ? NSColor(srgbRed: 0.11, green: 0.09, blue: 0.05, alpha: 1) : Theme.primaryInk
                drawSymbol(b.symbol, in: rect, size: min(10.5, rect.height - 5),
                           color: on ? onInk : Theme.sub.withAlphaComponent(ready ? 1 : 0.4))
            }
        }
        // the spectrogram's header: its name (a click folds it), and whose sound each lane shows
        let lanes = L.spectroLanes
        groupHeader(ctx, .spectrum, L, name: groupTitle(.spectrum, model), open: !lanes.isEmpty, icon: .spectrum)
        if let first = lanes.first {
            let top: String
            if lanes.count == 2 { top = String(localized: "원본") }
            else { top = model.activeSlot != 0 && model.loadedSlots.contains(model.activeSlot) ? model.activeLabel : String(localized: "원본") }
            drawText(top, at: CGPoint(x: Col.text, y: first.minY + TimelineLayout.groupHeader + 3), color: Theme.sub, size: 11.5,
                     weight: .medium, clip: CGRect(x: Col.text, y: first.minY, width: gutter - 10 - Col.text, height: first.height))
            if lanes.count == 2 {
                let name = model.compareFix.flatMap { model.number(of: $0) }.map { String(localized: "수정본 \($0)") } ?? String(localized: "수정본")
                drawText(name, at: CGPoint(x: Col.text, y: lanes[1].minY + 8), color: Theme.ink, size: 11.5, weight: .semibold,
                         clip: CGRect(x: Col.text, y: lanes[1].minY, width: max(0, gutter - 10 - Col.text), height: lanes[1].height))
            }
        }
    }

    /// The small chevron of a group that folds: ▸ folded, ▾ open.
    private func drawFold(_ ctx: CGContext, open: Bool, at c: CGPoint, color: NSColor = Theme.sub) {
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.6)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.beginPath()
        if open {
            ctx.move(to: CGPoint(x: c.x - 4, y: c.y - 2)); ctx.addLine(to: CGPoint(x: c.x, y: c.y + 2.5)); ctx.addLine(to: CGPoint(x: c.x + 4, y: c.y - 2))
        } else {
            ctx.move(to: CGPoint(x: c.x - 2, y: c.y - 4)); ctx.addLine(to: CGPoint(x: c.x + 2.5, y: c.y)); ctx.addLine(to: CGPoint(x: c.x - 2, y: c.y + 4))
        }
        ctx.strokePath()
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

    /// Each button column: its left edge and width. Omits `.notes` when no stem has a melody track.
    func trackColumns(_ L: TimelineLayout) -> [(TrackButton, CGFloat, CGFloat)] {
        guard L.stemCount > 0 else { return [] }
        let compact = L.gutter < 168
        let w: CGFloat = compact ? 22 : 26
        let gap: CGFloat = compact ? 3 : 4
        let pad: CGFloat = compact ? 8 : 10
        let hasAnyNotes = (model?.stems?.present ?? []).prefix(L.stemCount).contains { model?.melody?.track($0.part) != nil }
        let cols: [TrackButton] = hasAnyNotes ? [.mute, .solo, .notes] : [.mute, .solo]
        return cols.enumerated().map { k, b in (b, L.gutter - pad - w - CGFloat(k) * (w + gap), w) }
    }

    func trackButtons(_ i: Int, _ part: StemPart, _ L: TimelineLayout) -> [(TrackButton, CGRect)] {
        let r = L.stemRect(i)
        let h = max(10, min(18, r.height - 4))
        return trackColumns(L).compactMap { b, x0, w in
            if b == .notes, model?.melody?.track(part.part) == nil { return nil }
            return (b, CGRect(x: x0, y: r.midY - h / 2, width: w, height: h))
        }
    }

    private func drawSymbol(_ name: String, in rect: CGRect, size: CGFloat, color: NSColor, weight: NSFont.Weight = .semibold) {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        let s = img.size
        img.draw(in: CGRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height),
                 from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// The gutter button under a point, with its part.
    func trackButtonHit(_ p: CGPoint) -> (TrackButton, StemPart)? {
        let L = layout
        guard let model, isDetailOpen, p.x < detailGutter, p.y >= L.pinnedHeight, !L.takeHeaderRect.contains(p) else { return nil }
        for (i, part) in (model.stems?.present ?? []).prefix(L.stemCount).enumerated() where L.stemRect(i).contains(p) {
            for (b, rect) in trackButtons(i, part, L) where rect.insetBy(dx: -1.5, dy: -2).contains(p) { return (b, part) }
        }
        return nil
    }

    // MARK: pinned lanes

    /// The time ruler. While a stretch repeats (or is selected) a brace hangs from its top edge: amber for the
    /// loop, grey for a plain selection.
    private func drawRuler(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        let r = L.rulerLane
        let visible = visibleSeconds
        let steps: [Double] = [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 2, 5, 10, 15, 30, 60]
        let step = steps.first { $0 * pps >= 80 } ?? 60
        var tt = (viewStart / step).rounded(.down) * step
        // minor ticks between the labelled ones: fifths of a 1 or a 5, quarters or thirds of the rest
        let minors: Int = step == 2 || step == 60 ? 4 : step == 15 || step == 30 ? 3 : 5
        while tt <= viewStart + visible {
            let px = x(tt)
            ctx.setFillColor(Theme.faint.cgColor)
            for k in 1..<minors {
                let mx = x(tt + step * Double(k) / Double(minors)).rounded()
                ctx.fill(CGRect(x: mx, y: r.maxY - 6, width: 1, height: 5))
            }
            ctx.setFillColor(Theme.sub.cgColor)
            ctx.fill(CGRect(x: px.rounded(), y: r.maxY - 11, width: 1, height: 10))
            let label = step < 1 ? Fmt.time(tt, ms: step < 0.1) : Fmt.clock(tt)
            // a label that starts left of the lanes would be cut by the header column: leave it out
            if px + 4 >= gutter + 2 {
                drawText(label, at: CGPoint(x: px + 4, y: r.minY + 6), color: Theme.sub, size: 10.5, mono: true)
            }
            tt += step
        }
        let looping = model.looping && model.loopRange != nil
        let isAdHoc = looping && model.adHocLoopRange != nil
            && (model.selection.map { $0.upperBound - $0.lowerBound <= 0.02 } ?? true)
            && model.selectedMark == nil
        guard let span = model.selection.flatMap({ $0.upperBound - $0.lowerBound > 0.005 ? $0 : nil })
                ?? (looping ? model.loopRange : nil) else { return }
        let a = x(span.lowerBound), b = max(x(span.upperBound), a + 2)
        guard b >= gutter, a <= bounds.width else { return }
        if isAdHoc {
            ctx.saveGState()
            ctx.setStrokeColor(Theme.cycle.cgColor)
            ctx.setLineWidth(2)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.move(to: CGPoint(x: a, y: r.minY + 6))
            ctx.addLine(to: CGPoint(x: a, y: r.minY + 2))
            ctx.addLine(to: CGPoint(x: b, y: r.minY + 2))
            ctx.addLine(to: CGPoint(x: b, y: r.minY + 6))
            ctx.strokePath()
            ctx.restoreGState()
        } else {
            ctx.setFillColor((looping ? Theme.cycle : Theme.sub.withAlphaComponent(0.7)).cgColor)
            let brace = CGMutablePath()
            brace.move(to: CGPoint(x: a, y: r.minY))
            brace.addLine(to: CGPoint(x: b, y: r.minY))
            brace.addLine(to: CGPoint(x: b, y: r.minY + 4))
            brace.addQuadCurve(to: CGPoint(x: b - min(3, (b - a) / 2), y: r.minY + 7), control: CGPoint(x: b, y: r.minY + 7))
            brace.addLine(to: CGPoint(x: a + min(3, (b - a) / 2), y: r.minY + 7))
            brace.addQuadCurve(to: CGPoint(x: a, y: r.minY + 4), control: CGPoint(x: a, y: r.minY + 7))
            brace.closeSubpath()
            ctx.addPath(brace)
            ctx.fillPath()
        }
    }

    /// 1절, 후렴, …: each from its first line to the next section's first line (the last to the song's end).
    func sectionSpans(_ model: AppModel) -> [(name: String, start: Double, end: Double)] {
        var out: [(name: String, start: Double, end: Double)] = []
        var last: String?
        for line in model.lineSpans {
            guard let sec = line.section, sec != last else { continue }
            if !out.isEmpty { out[out.count - 1].end = line.s }
            out.append((sec, line.s, duration))
            last = sec
        }
        return out
    }

    /// 구간: a grey block per section; its name stays in view while any of it is.
    private func drawSections(_ ctx: CGContext, _ r: CGRect, _ model: AppModel) {
        guard r.height > 8 else { return }   // no section names: the lane is not there
        let attrs = textAttrs(color: Theme.sub, size: 11.5, weight: .medium)
        for s in sectionSpans(model) {
            let a = x(s.start), b = x(s.end) - 2
            guard b >= gutter, a <= bounds.width, b - a > 2 else { continue }
            let block = CGRect(x: a, y: r.minY + 3, width: b - a, height: r.height - 7)
            ctx.setFillColor(Theme.well.cgColor)
            ctx.addPath(CGPath(roundedRect: block, cornerWidth: 4, cornerHeight: 4, transform: nil))
            ctx.fillPath()
            let tx = max(a + 8, gutter + 6)
            let room = b - tx - 4
            guard room > 14 else { continue }
            let size = (s.name as NSString).size(withAttributes: attrs)
            drawTruncated(s.name, in: CGRect(x: tx, y: block.midY - size.height / 2, width: room, height: size.height + 1), attrs: attrs)
        }
    }

    /// Where a marker stands, as its chip says it: fixes to choose among (a wash of red), nothing to choose yet
    /// (white), finished (grey).
    private enum FlagLook { case choose, waiting, done }

    private func flagLook(_ m: Mark, _ model: AppModel) -> FlagLook {
        if model.isFinished(m) { return .done }
        if case .fixes = model.state(of: m) { return .choose }
        return .waiting
    }

    /// 마커: each marker's flag (its number; the open one also its name), left to right.
    func flags(_ L: TimelineLayout, _ model: AppModel) -> [(index: Int, mark: Mark, rect: CGRect, name: String?)] {
        let lane = L.markersLane
        let numAttrs = textAttrs(color: .white, size: 12, weight: .bold, mono: true)
        let nameAttrs = textAttrs(color: .white, size: 12, weight: .semibold)
        let marks = model.marks
        return marks.enumerated().map { i, m in
            let a = x(m.start)
            let nw = ("\(i + 1)" as NSString).size(withAttributes: numAttrs).width
            var w = nw + 14
            var name: String?
            if m.id == model.selectedMarkID {
                let text = model.markName(m)
                let next = marks.indices.contains(i + 1) ? x(marks[i + 1].start) - 6 : bounds.width - 6
                let room = min(240, next - a - w - 8)
                if room > 30 {
                    name = text
                    w += min(room, (text as NSString).size(withAttributes: nameAttrs).width) + 8
                }
            }
            return (i, m, CGRect(x: a, y: lane.minY + 4, width: w, height: 20), name)
        }
    }

    private func drawFlags(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        let lane = L.markersLane
        for f in flags(L, model) {
            let m = f.mark, a = x(m.start), b = x(m.end)
            guard max(b, f.rect.maxX) >= gutter - 10, a <= bounds.width + 10 else { continue }
            let look = flagLook(m, model)
            let selected = m.id == model.selectedMarkID
            let tone = look == .done ? Theme.dim : Theme.markTone
            if !m.isPoint {
                // the marker's own stretch, along the lane's bottom edge
                ctx.setFillColor(tone.withAlphaComponent(selected ? 1 : 0.8).cgColor)
                ctx.fill(CGRect(x: a, y: lane.maxY - 4, width: max(2, b - a), height: 3))
            }
            // a chip: white with the marker's red edge while it waits on the user (a wash of the red once there
            // are fixed versions to choose among), grey once finished; the open one has the heavier edge
            let r = f.rect
            let shape = CGPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 5.5, cornerHeight: 5.5, transform: nil)
            let ink: NSColor
            ctx.setFillColor((look == .done ? Theme.well : Theme.lane).cgColor)
            ctx.addPath(shape); ctx.fillPath()
            switch look {
            case .choose:
                ctx.setFillColor(Theme.markTone.withAlphaComponent(0.12).cgColor); ctx.addPath(shape); ctx.fillPath()
                ink = Theme.markTone
            case .done:
                ink = Theme.sub
            case .waiting:
                ink = Theme.markTone
            }
            if look != .done || selected {
                ctx.setStrokeColor((look == .done ? Theme.dim : Theme.markTone).cgColor)
                ctx.setLineWidth(selected ? 1.6 : 1)
                ctx.addPath(shape); ctx.strokePath()
            }
            let num = "\(f.index + 1)" as NSString
            let numAttrs = textAttrs(color: ink, size: 12, weight: .bold, mono: true)
            let ns = num.size(withAttributes: numAttrs)
            num.draw(at: CGPoint(x: r.minX + 7, y: r.midY - ns.height / 2), withAttributes: numAttrs)
            if let name = f.name {
                let attrs = textAttrs(color: ink, size: 12, weight: .semibold)
                let x0 = r.minX + 7 + ns.width + 7
                drawTruncated(name, in: CGRect(x: x0, y: r.midY - ns.height / 2, width: max(0, r.maxX - 6 - x0), height: ns.height + 1), attrs: attrs)
            }
        }
    }

    /// 비슷한 곳: a hollow grey diamond per suggestion still to look at, on the marker lane (a range also gets a
    /// thin bar). The one being heard is filled. Red is only for what the user marked.
    private func drawSuggestionPins(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        let col = Theme.sub
        let lane = L.markersLane
        for (_, s) in model.shownSuggestions {
            let a = x(s.start), b = x(s.end)
            guard b >= -10, a <= bounds.width + 10 else { continue }
            let heard = model.isHearing(s.start, s.end)
            if b - a > 2 {
                ctx.setFillColor(col.withAlphaComponent(0.5).cgColor)
                ctx.fill(CGRect(x: a, y: lane.maxY - 3.5, width: b - a, height: 1.5))
            }
            let d: CGFloat = 5.5, cy = lane.midY - 1
            ctx.beginPath()
            ctx.move(to: CGPoint(x: a, y: cy - d)); ctx.addLine(to: CGPoint(x: a + d, y: cy))
            ctx.addLine(to: CGPoint(x: a, y: cy + d)); ctx.addLine(to: CGPoint(x: a - d, y: cy)); ctx.closePath()
            ctx.setFillColor((heard ? Theme.ink : Theme.lane).cgColor)
            ctx.setStrokeColor((heard ? Theme.ink : col).cgColor)
            ctx.setLineWidth(1.5)
            ctx.drawPath(using: .fillStroke)
        }
    }

    /// Lyric text sits exactly where it is sung. Zoomed in, each word starts at its own time and runs at most to
    /// the next word; a line under it shows how long it is sung. Zoomed out, each line is a box from its first
    /// sung word to its last, with as much of its text as fits inside (then "…"); the line being sung is written
    /// whole over its box by the playhead overlay.
    static let boxTop: CGFloat = 8, boxHeight: CGFloat = 22
    static let wordText: CGFloat = 7, wordBar: CGFloat = 30

    private func drawLyrics(_ ctx: CGContext, _ r: CGRect, _ model: AppModel) {
        guard r.height > 8 else { return }   // no lyrics: the lane is not there
        let v0 = viewStart, v1 = viewStart + visibleSeconds
        if showsWords {
            let ws = model.words
            for (k, w) in ws.enumerated() where w.e >= v0 && w.s <= v1 + 1 {
                let a = x(w.s)
                let limit = k + 1 < ws.count ? x(ws[k + 1].s) - 3 : a + 400
                ctx.setFillColor(Theme.lyricBar.cgColor)
                ctx.fill(CGRect(x: a, y: r.minY + Self.wordBar, width: max(2, x(w.e) - a), height: 2))
                if w.index == 0 {
                    ctx.setFillColor(Theme.line.cgColor)
                    ctx.fill(CGRect(x: a - 4, y: r.minY + 6, width: 1, height: r.height - 12))
                }
                drawText(w.text, at: CGPoint(x: a, y: r.minY + Self.wordText), color: w.est ? Theme.sub : Theme.lyricInk, size: 14,
                         weight: .medium, clip: CGRect(x: a, y: r.minY, width: max(0, limit - a), height: r.height))
            }
        } else {
            let attrs = textAttrs(color: Theme.lyricInk, size: 12, weight: .medium)
            let spans = model.lineSpans
            for (idx, line) in spans.enumerated() where line.e >= v0 && line.s <= v1 {
                let a = x(line.s)
                let rawB = max(x(line.e), a + 3)
                let nextLimit = idx + 1 < spans.count ? x(spans[idx + 1].s) - 6 : rawB
                let b = min(rawB, max(a + 3, nextLimit))
                let box = CGRect(x: a, y: r.minY + Self.boxTop, width: b - a, height: Self.boxHeight)
                ctx.setFillColor(Theme.selected.cgColor)
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil))
                ctx.fillPath()
                guard box.width >= 40 else { continue }   // under ~2 letters: the box alone says where it is
                drawTruncated(line.text, in: CGRect(x: a + 5, y: box.minY + 3.5, width: box.width - 9, height: 16), attrs: attrs)
            }
        }
    }

    /// Where the compared fixed version changed the notes: a solid red line along the bottom of the lyrics, under
    /// the words whose melody moved. Where it only took a sound out, a dashed line in grey.
    private func drawMelodyChanges(_ ctx: CGContext, _ r: CGRect, model: AppModel, slot: Int) {
        guard r.height > 8, slot != 0, let c = model.candidate(slot: slot) else { return }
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

    // MARK: sound lanes

    /// 원본: the song's waveform on the bare lane in the pale blue, its channels one over the other (왼쪽, 오른쪽).
    private func drawWave(_ ctx: CGContext, _ lane: CGRect, model: AppModel, slot: Int) {
        guard lane.height > 12 else { return }
        let r = lane.insetBy(dx: 0, dy: 5)
        let a = max(x(0), gutter - 12), b = min(x(duration), bounds.width + 12)
        guard b > a else { return }
        let clip = CGRect(x: a, y: r.minY, width: b - a, height: r.height)
        let path = CGPath(rect: clip, transform: nil)
        guard let pcm = model.player?.source(0) else { return }
        let channels = min(2, pcm.channels)
        let stereo = channels == 2 ? channelPeaks(pcm) : nil
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        for c in 0..<channels {
            let h = clip.height / CGFloat(channels)
            let row = CGRect(x: clip.minX, y: clip.minY + CGFloat(c) * h, width: clip.width, height: h)
            if c > 0 {
                ctx.setFillColor(Theme.line2.cgColor)
                ctx.fill(CGRect(x: gutter, y: row.minY - 0.5, width: bounds.width - gutter, height: 1))
            }
            drawChannel(ctx, row, pcm: pcm, channel: channels == 2 ? c : nil, peaks: stereo, mono: model.peaks[0], color: Theme.wave)
            // a fixed version heard with no marker open (the 완성본, a fix without a marker): the heard blue where it differs
            if slot != 0, let other = model.player?.source(slot) {
                let changed = model.changedRanges(slot: slot)   // nil: unknown, draw it all; []: nothing differs
                let spans = (changed ?? []).filter { $0.count == 2 }
                if changed == nil || !spans.isEmpty {
                    ctx.saveGState()
                    if !spans.isEmpty {
                        ctx.clip(to: spans.map { CGRect(x: x($0[0]) - 1, y: row.minY, width: max(2, x($0[1]) - x($0[0]) + 2), height: row.height) })
                    }
                    drawChannel(ctx, row, pcm: other, channel: nil, peaks: nil, mono: model.peaks[slot], color: Theme.waveNow)
                    ctx.restoreGState()
                }
            }
        }
        ctx.restoreGState()
        guard channels == 2 else { return }
        // which channel a row is, in words (L and R are a mixing desk's letters)
        for (c, name) in [String(localized: "왼쪽"), String(localized: "오른쪽")].enumerated() {
            let h = clip.height / 2
            let attrs = textAttrs(color: Theme.sub, size: 11, weight: .medium)
            let sz = (name as NSString).size(withAttributes: attrs)
            let plate = CGRect(x: gutter + 6, y: clip.minY + CGFloat(c) * h + 3, width: sz.width + 8, height: sz.height + 2)
            ctx.setFillColor(Theme.lane.withAlphaComponent(0.85).cgColor)
            ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 4, cornerHeight: 4, transform: nil))
            ctx.fillPath()
            (name as NSString).draw(at: CGPoint(x: plate.minX + 4, y: plate.minY + 1), withAttributes: attrs)
        }
    }

    /// One channel of a sound (nil: its mono mix) in a row: peaks while zoomed out, the samples themselves once
    /// a point holds only a few.
    private func drawChannel(_ ctx: CGContext, _ r: CGRect, pcm: PCM, channel: Int?, peaks: ChannelPeaks?, mono: Peaks?, color: NSColor) {
        let mid = r.midY, half = r.height / 2 * 0.9
        let sr = pcm.sampleRate
        let px0 = max(Int(gutter), Int(r.minX)), px1 = min(Int(bounds.width), Int(r.maxX))
        guard px1 > px0 else { return }
        ctx.setFillColor(color.cgColor)
        let block = peaks?.blockSize ?? mono?.blockSize ?? 64
        let count = channel.flatMap { c in peaks?.mins[c].count } ?? mono?.mins.count ?? 0
        if sr / pps > 64, count > 0 {
            for px in px0..<px1 {
                let a = Int(t(CGFloat(px)) * sr) / block, b = Int(t(CGFloat(px + 1)) * sr) / block
                guard a < count, b >= 0 else { continue }
                var lo: Float = 0, hi: Float = 0
                if let c = channel, let pk = peaks {
                    for i in max(0, a)...min(count - 1, max(a, b)) { lo = min(lo, pk.mins[c][i]); hi = max(hi, pk.maxs[c][i]) }
                } else if let pk = mono {
                    for i in max(0, a)...min(count - 1, max(a, b)) { lo = min(lo, pk.mins[i]); hi = max(hi, pk.maxs[i]) }
                }
                let y0 = mid - CGFloat(hi) * half, y1 = mid - CGFloat(lo) * half
                ctx.fill(CGRect(x: CGFloat(px), y: y0, width: 1, height: max(1, y1 - y0)))
            }
        } else if sr / pps <= 64 {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(1.2)
            let f0 = max(0, Int(t(CGFloat(px0)) * sr) - 1), f1 = min(pcm.frames - 1, Int(t(CGFloat(px1)) * sr) + 1)
            guard f1 > f0 else { return }
            ctx.beginPath()
            for f in f0...f1 {
                var m: Float = 0
                if let c = channel, c < pcm.channels { m = pcm.sample(f, c) } else {
                    for c in 0..<pcm.channels { m += pcm.sample(f, c) }
                    m /= Float(pcm.channels)
                }
                let p = CGPoint(x: x(Double(f) / sr), y: mid - CGFloat(m) * half)
                if f == f0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
            }
            ctx.strokePath()
        }
    }

    /// The original's per-channel peaks, worked out once off the main thread (the mono mix is drawn until then).
    private func channelPeaks(_ pcm: PCM) -> ChannelPeaks? {
        if let s = stereo, s.pcm === pcm { return s.peaks }
        guard stereoBusy !== pcm else { return nil }
        stereoBusy = pcm
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let pk = ChannelPeaks(pcm)
            DispatchQueue.main.async {
                guard let self, self.stereoBusy === pcm else { return }
                self.stereo = (pcm, pk)
                self.stereoBusy = nil
                self.needsDisplay = true
            }
        }
        return nil
    }

    /// A fixed version's lane: a clip over its own stretch of the song with its waveform inside. The heard blue,
    /// with an edge in it, while it is the one heard; grey otherwise.
    private func drawTake(_ ctx: CGContext, _ lane: CGRect, _ c: Candidate, model: AppModel, open: Mark?) {
        let slot = model.playSlot(of: c)
        let loaded = slot.map { model.loadedSlots.contains($0) } ?? false
        let heard = slot.map { model.activeSlot == $0 } ?? false
        let s = span(of: c, at: open)
        var a = x(s.lowerBound), b = x(s.upperBound)
        if b - a < 8 { let m = (a + b) / 2; a = m - 4; b = m + 4 }
        guard b >= gutter - 4, a <= bounds.width + 4 else { return }
        let clip = CGRect(x: a, y: lane.minY + 4, width: b - a, height: lane.height - 9)
        let path = CGPath(roundedRect: clip, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor((heard ? Theme.lane : Theme.dimFill).cgColor)
        ctx.addPath(path); ctx.fillPath()
        if loaded, let slot, let pcm = model.player?.source(slot) {
            ctx.saveGState()
            ctx.addPath(path); ctx.clip()
            drawChannel(ctx, clip, pcm: pcm, channel: nil, peaks: nil, mono: model.peaks[slot], color: heard ? Theme.heardWave : Theme.dim)
            ctx.restoreGState()
        }
        if heard {
            ctx.setStrokeColor(Theme.waveNow.cgColor)
            ctx.setLineWidth(1.5)
            ctx.addPath(CGPath(roundedRect: clip.insetBy(dx: 0.75, dy: 0.75), cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.strokePath()
        }
        if !loaded, slot.map({ model.isReading($0) }) ?? false {
            drawText(String(localized: "읽는 중…"), at: CGPoint(x: max(b + 8, gutter + 10), y: lane.midY - 8), color: Theme.sub, size: 11.5)
        }
    }

    /// 차이: what the compared fixed version took out of the original, at its own scale (a faint hiss would be a
    /// flat line otherwise) with its loudest level written at the end. Voice or drums in here mean too much went.
    private func drawDiff(_ ctx: CGContext, _ lane: CGRect, model: AppModel, slot: Int?, open: Mark?) {
        guard let slot, let c = model.candidate(slot: slot), let original = model.player?.source(0),
              let fixed = model.player?.source(slot), original.sampleRate == fixed.sampleRate else { return }
        let s = span(of: c, at: open)
        let sr = original.sampleRate
        let frames = min(original.frames, fixed.frames)
        let f0 = max(0, min(frames, Int(s.lowerBound * sr))), f1 = max(f0, min(frames, Int((s.upperBound * sr).rounded(.up))))
        guard f1 > f0, let pk = diffPeaks(original, fixed, f0..<f1) else { return }
        let r = lane.insetBy(dx: 0, dy: 5)
        ctx.setFillColor(Theme.line2.cgColor)
        ctx.fill(CGRect(x: gutter, y: r.midY - 0.5, width: contentWidth, height: 1))
        let top = max(pk.top, 1e-6), half = r.height / 2 * 0.92 / CGFloat(top)
        ctx.setFillColor(Theme.diff.cgColor)
        let px0 = max(Int(gutter), Int(x(Double(f0) / sr))), px1 = min(Int(bounds.width), Int(x(Double(f1) / sr)) + 1)
        if px1 > px0 {
            for px in px0..<px1 {
                let a = (Int(t(CGFloat(px)) * sr) - pk.start) / pk.blockSize, b = (Int(t(CGFloat(px + 1)) * sr) - pk.start) / pk.blockSize
                guard a < pk.mins.count, b >= 0 else { continue }
                var lo: Float = 0, hi: Float = 0
                for i in max(0, a)...min(pk.mins.count - 1, max(a, b)) { lo = min(lo, pk.mins[i]); hi = max(hi, pk.maxs[i]) }
                let y0 = r.midY - CGFloat(hi) * half, y1 = r.midY - CGFloat(lo) * half
                ctx.fill(CGRect(x: CGFloat(px), y: y0, width: 1, height: max(1, y1 - y0)))
            }
        }
        // the lane is drawn to its own peak, so a faint difference can be read: say how loud it really is, and
        // that it is enlarged (next to the original's lane it would look as loud as the song otherwise)
        let text: String
        if pk.top > 1e-6 {
            let db = Int((20 * log10(Double(pk.top))).rounded())
            text = db < -1 ? String(localized: "최고 \(db) dB (확대)") : String(localized: "최고 \(db) dB")
        } else {
            text = String(localized: "차이 없음")
        }
        let attrs = textAttrs(color: Theme.sub, size: 10.5, weight: .medium, mono: true)
        let size = (text as NSString).size(withAttributes: attrs)
        // right of the stretch; where that runs off the view, left of it, so the label never sits on the waveform
        var tx = max(gutter + 6, x(s.upperBound) + 8)
        if tx + size.width > bounds.width - 10 {
            let left = x(s.lowerBound) - 8 - size.width
            tx = left >= gutter + 6 ? left : bounds.width - size.width - 10
        }
        (text as NSString).draw(at: CGPoint(x: tx, y: r.midY - size.height / 2), withAttributes: attrs)
    }

    /// The difference peaks for a stretch, kept until the sounds or the stretch change. A long stretch is worked
    /// out off the main thread.
    private func diffPeaks(_ original: PCM, _ fixed: PCM, _ frames: Range<Int>) -> DiffPeaks? {
        if let d = diff, d.original === original, d.fixed === fixed, d.frames == frames { return d.peaks }
        if frames.count <= 600_000 {
            let pk = DiffPeaks(original: original, fixed: fixed, frames: frames)
            diff = (original, fixed, frames, pk)
            return pk
        }
        if let busy = diffBusy, busy.0 === original, busy.1 === fixed, busy.2 == frames { return nil }
        diffBusy = (original, fixed, frames)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let pk = DiffPeaks(original: original, fixed: fixed, frames: frames)
            DispatchQueue.main.async {
                guard let self, let busy = self.diffBusy, busy.0 === original, busy.1 === fixed, busy.2 == frames else { return }
                self.diff = (original, fixed, frames, pk)
                self.diffBusy = nil
                self.needsDisplay = true
            }
        }
        return nil
    }

    /// One thin row per instrument, in grey so the original above stays the one blue sound (Codex: blue stems
    /// competed with it). A part left out is faint; parts heard alone are full and the rest faint.
    private func drawStems(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        guard L.stemCount > 0 else { return }
        for (i, part) in (model.stems?.present ?? []).prefix(L.stemCount).enumerated() {
            let r = L.stemRect(i).insetBy(dx: 0, dy: 2.5)
            let heard = model.stemHeard(part.part)
            guard let pk = model.stemPeaks[part.part] else { continue }
            drawPeaks(ctx, r, pk, sampleRate: model.player?.stem(model.stemIndex(part.part) ?? 0)?.sampleRate ?? 48000,
                      color: Theme.dim.withAlphaComponent(heard ? 0.95 : 0.3))
        }
    }

    private func drawSpectrogram(_ ctx: CGContext, _ r: CGRect, _ sp: Spectrogram?) {
        guard r.height > 10 else { return }
        guard let sp, let image = sp.image(dark: Theme.isDark(self)) else {
            drawText(String(localized: "읽는 중…"), at: CGPoint(x: gutter + 14, y: r.midY - 8), color: Theme.sub, size: 12.5)
            return
        }
        let colDur = Double(sp.hop) / sp.sampleRate
        let c0 = max(0, Int(((viewStart - sp.timeOffset) / colDur).rounded(.down)))
        let c1 = min(sp.width, Int(((viewStart + visibleSeconds - sp.timeOffset) / colDur).rounded(.up)) + 1)
        guard c1 > c0, let crop = image.cropping(to: CGRect(x: c0, y: 0, width: c1 - c0, height: sp.rows)) else { return }
        let x0 = x(sp.timeOffset + Double(c0) * colDur), x1 = x(sp.timeOffset + Double(c1) * colDur)
        let body = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height - 1)
        ctx.saveGState()
        ctx.clip(to: body)
        ctx.interpolationQuality = pps > 200 ? .none : .medium
        ctx.translateBy(x: 0, y: body.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(crop, in: CGRect(x: x0, y: 0, width: x1 - x0, height: body.height))
        ctx.restoreGState()
        // frequencies on their own plates, so they read over any colour
        for hz in [100.0, 1000, 5000] where hz < sp.fMax {
            let y = body.minY + CGFloat(sp.row(for: hz) / Double(sp.rows)) * body.height
            guard y > body.minY + 9, y < body.maxY - 9 else { continue }
            let text = (hz >= 1000 ? "\(Int(hz / 1000)) kHz" : "\(Int(hz)) Hz") as NSString
            let attrs = textAttrs(color: Theme.specLabel, size: 10.5, weight: .medium, mono: true)
            let size = text.size(withAttributes: attrs)
            let plate = CGRect(x: bounds.width - size.width - 18, y: y - 8.5, width: size.width + 10, height: 17)
            ctx.setFillColor(Theme.canvas.cgColor)
            ctx.addPath(CGPath(roundedRect: plate, cornerWidth: 4, cornerHeight: 4, transform: nil))
            ctx.fillPath()
            text.draw(at: CGPoint(x: plate.minX + 5, y: plate.midY - size.height / 2), withAttributes: attrs)
        }
    }

    // MARK: markers over the lanes

    /// A marker's stretch over the lanes between `top` and `bottom`: a coral wash for the open one (a line for a
    /// point), a faint line for the rest. The spectrogram is left clear, with a thin line at each edge instead, so
    /// the colours being compared are not tinted.
    private func drawMarkSpans(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel, top: CGFloat, bottom: CGFloat? = nil) {
        let spectro = L.spectro
        let end = bottom ?? bounds.height
        let end0 = bottom ?? bounds.height
        for m in model.marks {
            let a = x(m.start), b = x(m.end)
            guard b >= -10, a <= bounds.width + 10 else { continue }
            let selected = m.id == model.selectedMarkID
            let tone = Theme.mark(m, done: model.isFinished(m))
            if selected, !m.isPoint {
                ctx.setFillColor(Theme.markSoft.cgColor)
                if bottom == nil, spectro != .zero {
                    ctx.fill(CGRect(x: a, y: top, width: max(2, b - a), height: max(0, spectro.minY - top)))
                    ctx.fill(CGRect(x: a, y: spectro.maxY, width: max(2, b - a), height: max(0, end0 - spectro.maxY)))
                } else {
                    ctx.fill(CGRect(x: a, y: top, width: max(2, b - a), height: max(0, end0 - top)))
                }
                if bottom == nil, spectro != .zero {
                    ctx.setFillColor(Theme.ink.withAlphaComponent(0.55).cgColor)
                    ctx.fill(CGRect(x: a - 0.5, y: spectro.minY, width: 1, height: spectro.height))
                    ctx.fill(CGRect(x: b - 0.5, y: spectro.minY, width: 1, height: spectro.height))
                }
            } else {
                ctx.setFillColor(tone.withAlphaComponent(selected ? 0.9 : 0.35).cgColor)
                ctx.fill(CGRect(x: a - (selected ? 0.75 : 0.5), y: top, width: selected ? 1.5 : 1, height: end - top))
            }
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
        let line = Theme.waveEdge.withAlphaComponent(0.55)
        let attrs = textAttrs(color: Theme.sub, size: 9.5, mono: true)
        for b in bars where b.start >= v0 - 1 && b.start <= v1 + 1 {
            let numbered = stride != Int.max && (b.bar - 1) % stride == 0
            guard everyLine || numbered else { continue }
            let px = x(b.start).rounded() + 0.5
            ctx.setFillColor(line.cgColor)
            ctx.fill(CGRect(x: px - 0.5, y: r.minY, width: 1, height: r.height))
            if numbered {
                ("\(b.bar)" as NSString).draw(at: CGPoint(x: px + 3, y: r.maxY - 13), withAttributes: attrs)
            }
        }
    }

    func drawTruncated(_ s: String, in rect: CGRect, attrs: [NSAttributedString.Key: Any]) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        var a = attrs
        a[.paragraphStyle] = para
        (s as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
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
        let L = layout
        guard let model, isDetailOpen, let track = model.noteTrack, p.y >= L.pinnedHeight, !L.takeHeaderRect.contains(p),
              L.notesLane.contains(p), p.x > detailGutter else { return nil }
        let g = NoteRows(L.notesLane, track.range)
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
        let attrs = textAttrs(color: Theme.lane, size: min(9, max(7, rowH)), weight: .semibold)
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

    func bandRect(_ a: Double, _ b: Double, _ band: ClosedRange<Double>, _ r: CGRect) -> CGRect {
        var x0 = x(a), x1 = x(b)
        if x1 - x0 < 6 { let m = (x0 + x1) / 2; x0 = m - 3; x1 = m + 3 }
        let top = y(forHz: band.upperBound, in: r), bottom = y(forHz: band.lowerBound, in: r)
        return CGRect(x: x0, y: top, width: x1 - x0, height: max(2, bottom - top))
    }

    /// The spectrogram lane under a point (a box can be drawn in either of the two).
    private func spectroLane(at p: CGPoint, _ L: TimelineLayout) -> CGRect? {
        L.spectroLanes.first { $0.contains(p) }
    }

    /// Marks with a band: a box on each spectrogram, an outline only (a fill would tint what is being compared).
    /// The selection's box is drawn by drawSelection.
    private func drawMarkBoxes(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel) {
        guard model.spectrumShown else { return }
        for lane in L.spectroLanes where lane.height > 10 {
            for m in model.marks {
                guard let band = m.band else { continue }
                let r = bandRect(m.start, m.end, band, lane)
                guard r.maxX >= 0, r.minX <= bounds.width else { continue }
                let selected = m.id == model.selectedMarkID
                ctx.setStrokeColor((selected ? Theme.ink : Theme.mark(m, done: model.isFinished(m)).withAlphaComponent(0.8)).cgColor)
                ctx.setLineWidth(selected ? 1.5 : 1.25)
                ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
            }
        }
    }

    private func drawSelection(_ ctx: CGContext, _ L: TimelineLayout, _ model: AppModel, top: CGFloat, bottom: CGFloat? = nil,
                               includeBandBox: Bool = true) {
        guard let s = model.selection else { return }
        let end = bottom ?? bounds.height
        let a = x(s.lowerBound), b = x(s.upperBound)
        if let band = model.selectionBand, model.spectrumShown {
            // a box: shade it on the spectrogram, and only mark the time span above
            if includeBandBox {
                for lane in L.spectroLanes {
                    let r = bandRect(s.lowerBound, s.upperBound, band, lane)
                    ctx.setFillColor(Theme.selection.cgColor)
                    ctx.fill(r)
                    ctx.setStrokeColor(Theme.ink.withAlphaComponent(0.8).cgColor)
                    ctx.setLineWidth(1)
                    ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
                }
            }
            ctx.setFillColor(Theme.ink.withAlphaComponent(0.3).cgColor)
            ctx.fill(CGRect(x: a, y: top, width: 1, height: end - top))
            ctx.fill(CGRect(x: b, y: top, width: 1, height: end - top))
            return
        }
        ctx.setFillColor(Theme.selection.cgColor)
        ctx.fill(CGRect(x: a, y: top, width: max(1, b - a), height: end - top))
        ctx.setFillColor(Theme.ink.withAlphaComponent(0.45).cgColor)
        ctx.fill(CGRect(x: a, y: top, width: 1, height: end - top))
        ctx.fill(CGRect(x: b, y: top, width: 1, height: end - top))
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

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            hoveredResizeAxis = nil
            resizingAxis = nil
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with e: NSEvent) {
        if hoveredResizeAxis != nil {
            hoveredResizeAxis = nil
            needsDisplay = true
        }
        if draggingMark == nil && resizingAxis == nil { NSCursor.arrow.set() }
        hover(nil)
    }

    /// The group header under the mouse (its cell is a step darker and its chevron ink).
    private(set) var hoveredGroup: TimelineLayout.Group?

    /// Only the two header cells are drawn again, not the whole timeline on every move.
    private func hover(_ g: TimelineLayout.Group?) {
        guard g != hoveredGroup else { return }
        let L = layout
        for one in [hoveredGroup, g].compactMap({ $0 }) { setNeedsDisplay(L.headerRect(one)) }
        hoveredGroup = g
    }

    /// The group a click at a point folds or unfolds: a point on its header, in the header column. Not the fixed
    /// versions' when there is one (nothing to fold), not 음표's part name when the song has several parts (that
    /// opens the menu of parts), not the stems' column names.
    func foldHit(_ p: CGPoint, _ given: TimelineLayout? = nil) -> TimelineLayout.Group? {
        guard let model, isDetailOpen else { return nil }
        let L = given ?? layout
        guard p.x < detailGutter, p.y >= L.pinnedHeight else { return nil }
        // Sticky takes header wins over any scrolled header beneath it.
        if L.takeCount > 0, L.takeHeaderRect.contains(p) {
            return model.canFoldTakes ? .takes : nil
        }
        guard let g = TimelineLayout.Group.allCases.first(where: { $0 != .takes && L.headerRect($0).contains(p) }) else { return nil }
        switch g {
        case .takes: return model.canFoldTakes ? g : nil
        case .spectrum: return g
        case .notes: return L.showNotes && (model.melody?.tracks.count ?? 0) > 1 && p.x >= 36 ? nil : g
        case .stems: return p.x < (trackColumns(L).map(\.1).min() ?? detailGutter) ? g : nil
        }
    }

    func toggleFold(_ g: TimelineLayout.Group) {
        guard let model else { return }
        switch g {
        case .takes: model.toggleTakesFold()
        case .spectrum: model.showSpectrum.toggle()
        case .notes: model.toggleNotesLane()
        case .stems: model.showStems.toggle()
        }
    }

    private func foldTip(_ g: TimelineLayout.Group, _ model: AppModel) -> String {
        switch g {
        case .takes:
            return model.takesFolded ? String(localized: "수정본 \(allTakes.count)개 모두 펼치기") : String(localized: "비교하는 수정본만 남기고 접기")
        case .spectrum: return model.spectrumShown ? String(localized: "스펙트로그램 접기") : String(localized: "스펙트로그램 펼치기")
        case .notes: return model.notesShown ? String(localized: "음표 접기") : String(localized: "음표 펼치기")
        case .stems: return model.showStems ? String(localized: "스템 접기") : String(localized: "스템 펼치기")
        }
    }

    /// The fixed version whose lane (header or body) is under a point.
    private func takeHit(_ p: CGPoint, _ L: TimelineLayout) -> Candidate? {
        guard L.detailOpen, L.takeCount > 0, p.y >= L.pinnedHeight, !L.takeHeaderRect.contains(p) else { return nil }
        return takeLanes.enumerated().first { L.takeRect($0.offset).contains(p) }?.element
    }

    func hitResizeAxis(_ p: CGPoint, _ L: TimelineLayout) -> (kind: AxisResizeKind, stemDivisor: CGFloat)? {
        guard isDetailOpen else { return nil }
        // Overview horizontal divider spans the full width.
        if abs(p.y - L.overviewLane.maxY) <= 4.0 { return (.overview, 1) }
        // Keep the gutter handle strictly on the header side so 0:00 marker trimming & seeking stay untouched.
        if p.x < detailGutter, detailGutter - p.x <= 6.0, trackButtonHit(p) == nil { return (.gutter, 1) }
        // Restrict lane-height resize handles to the gutter column so waveform/stem/spectrogram gestures never collide.
        guard p.x < detailGutter, p.y >= L.pinnedHeight, p.y <= bounds.height, trackButtonHit(p) == nil else { return nil }
        // The waveform ends where the fixed versions' header begins: its divider is taken before that header covers
        // the lanes scrolled under it, and only at the header's top edge.
        if L.wave.height > 0, L.wave.maxY >= L.pinnedHeight, L.wave.maxY <= bounds.height, abs(p.y - L.wave.maxY) <= 4.5,
           L.takeCount == 0 || (L.wave.maxY >= L.takeHeaderRect.minY - 0.5 && p.y <= L.takeHeaderRect.minY + 2.0) {
            return (.wave, 1)
        }
        let topGuard = L.takeCount > 0 ? max(L.pinnedHeight, L.takeHeaderRect.maxY) : L.pinnedHeight
        guard p.y >= topGuard else { return nil }
        if L.spectro.height > 0, L.spectro.maxY >= topGuard, L.spectro.maxY <= bounds.height, abs(p.y - L.spectro.maxY) <= 4.5 {
            return (.spectro, 1)
        }
        if L.stemCount > 0 {
            var best: CGFloat = 3.0
            var bestIdx: Int?
            for i in 0..<L.stemCount {
                let y = L.stemRect(i).maxY
                let d = abs(p.y - y)
                if y >= topGuard, y <= bounds.height, d <= best {
                    best = d
                    bestIdx = i + 1
                }
            }
            if let idx = bestIdx { return (.stemRow, CGFloat(idx)) }
        }
        return nil
    }

    private func currentAxisValue(_ kind: AxisResizeKind, _ L: TimelineLayout) -> CGFloat {
        switch kind {
        case .gutter: return detailGutter
        case .overview: return L.overviewLane.height
        case .wave: return L.wave.height
        case .spectro: return L.spectro.height
        case .stemRow: return L.stemRow
        }
    }

    private func currentAxisOverride(_ kind: AxisResizeKind, _ model: AppModel) -> CGFloat? {
        switch kind {
        case .gutter: return model.timelineGutterWidth
        case .overview: return model.overviewHeightOverride
        case .wave: return model.waveHeightOverride
        case .spectro: return model.spectroHeightOverride
        case .stemRow: return model.stemRowHeightOverride
        }
    }

    private func restoreAxisOverride(_ kind: AxisResizeKind, _ value: CGFloat?, _ model: AppModel) {
        switch kind {
        case .gutter: model.timelineGutterWidth = value ?? TimelineLayout.gutterPlain
        case .overview: model.overviewHeightOverride = value
        case .wave: model.waveHeightOverride = value
        case .spectro: model.spectroHeightOverride = value
        case .stemRow: model.stemRowHeightOverride = value
        }
    }

    private func resetAxis(_ kind: AxisResizeKind, _ model: AppModel) {
        let wasFit = kind == .gutter && duration > 0 && visibleSeconds >= duration * 0.999
        restoreAxisOverride(kind, nil, model)
        if kind == .gutter {
            if wasFit {
                pps = minPPS
                viewStart = 0
            }
            clampView()
        }
        clampVerticalScroll()
        lanesMoved?()
        redrawAll()
    }

    /// Zoomed out a line box is too short for its words: hovering shows the whole line.
    override func mouseMoved(with e: NSEvent) {
        guard let model else { return }
        let p = convert(e.locationInWindow, from: nil)
        let L = layout
        if let hit = hitResizeAxis(p, L) {
            let axis = hit.kind
            if hoveredResizeAxis != axis {
                hoveredResizeAxis = axis
                needsDisplay = true
            }
            if axis == .gutter { NSCursor.resizeLeftRight.set() } else { NSCursor.resizeUpDown.set() }
            let tip: String = switch axis {
            case .gutter: String(localized: "드래그해 좌측 거터 너비 조절 · 더블클릭 초기화")
            case .overview: String(localized: "드래그해 곡 전체 높이 조절 · 더블클릭 초기화")
            case .wave: String(localized: "드래그해 파형 높이 조절 · 더블클릭 초기화")
            case .spectro: String(localized: "드래그해 스펙트로그램 높이 조절 · 더블클릭 초기화")
            case .stemRow: String(localized: "드래그해 스템 행 높이 조절 · 더블클릭 초기화")
            }
            if toolTip != tip { toolTip = tip }
            return
        } else if hoveredResizeAxis != nil {
            hoveredResizeAxis = nil
            NSCursor.arrow.set()
            toolTip = nil
            needsDisplay = true
        }
        if p.y < L.overviewLane.maxY {
            hover(nil)
            let S = easyStage
            if let handle = overviewViewportHandle(in: S), handle.insetBy(dx: -4, dy: -4).contains(p) {
                NSCursor.openHand.set()
                let tip = String(localized: "끌어서 아래 정밀 보기의 위치를 옮겨요")
                if toolTip != tip { toolTip = tip }
                return
            }
            let hit = easyPlace(at: p)
            if hit != nil { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            let tip = hit?.place.title
            if toolTip != tip { toolTip = tip }
            return
        }
        guard isDetailOpen else { return }
        let scrolling = p.y >= L.pinnedHeight
        let onStickyHeader = L.takeCount > 0 && L.takeHeaderRect.contains(p)
        let button = onStickyHeader ? nil : trackButtonHit(p)
        let fold = button == nil ? foldHit(p, L) : nil
        let take = (!onStickyHeader && fold == nil) ? takeHit(p, L) : nil
        let onDiff = !onStickyHeader && fold == nil && L.takeCount > 0 && scrolling && L.diffRect.contains(p)
        let onOriginal = !onStickyHeader && L.takeCount > 0 && scrolling && p.x < detailGutter && L.wave.contains(p)
        hover(fold)
        if p.x >= detailGutter, let (_, edge) = markHit(p) {
            if edge != 0 { NSCursor.resizeLeftRight.set() } else { NSCursor.openHand.set() }
        } else if fold != nil || button != nil || (p.x < detailGutter && (take != nil || onDiff || onOriginal)) {
            NSCursor.pointingHand.set()   // a header that does something when pressed
        } else {
            NSCursor.arrow.set()
        }
        // the header column says "heard" with a speaker alone: the tooltip says it in words
        let heardWord = String(localized: "듣는 중")
        var tip: String?
        if let (b, part) = button {
            switch b {
            case .solo: tip = String(localized: "솔로: \(part.shown)만 들어요. 여러 개 켜면 켠 것끼리 들리고, ⌥-클릭하면 이것만")
            case .mute: tip = String(localized: "뮤트: \(part.shown) 소리를 꺼요")
            case .notes: tip = String(localized: "\(part.shown) 음표를 피아노 롤로 보기")
            }
        } else if let fold {
            tip = foldTip(fold, model)
        } else if let c = take {
            var parts: [String] = [model.title(of: c)]
            if let n = c.shownNote, !n.isEmpty { parts.append(n) }
            if model.playSlot(of: c) == model.activeSlot, !model.hearingRemoved { parts.append(heardWord) }
            parts.append(model.key(of: c).map { String(localized: "\($0) 키로 재생") } ?? String(localized: "숫자 키 없음: 줄을 눌러 들어요"))
            tip = parts.joined(separator: "\n")
        } else if onDiff {
            tip = String(localized: "원본과 이 수정본의 차이만 들어요. 목소리나 악기가 들리면 너무 강하게 수정한 거예요 (R)")
            if model.hearingRemoved, model.activeSlot != 0 { tip = heardWord + "\n" + (tip ?? "") }
        } else if onOriginal {
            tip = model.activeSlot == 0 ? String(localized: "원본") + "\n" + heardWord : String(localized: "원본")
        } else if p.x < detailGutter, scrolling, !onStickyHeader, let part = stemPart(atY: p.y) {
            tip = part.fix ?? false ? part.shown
                : part.shown + "\n" + String(localized: "듣기 전용: 원곡과 흐름이 달라 이 스템에서는 수정할 수 없어요. 곡 전체에서 수정해요")
        } else if !showsWords, scrolling, !onStickyHeader, L.lyricsLane.contains(p),
                  let line = model.lineSpans.enumerated().first(where: { idx, span in
                      let startX = x(span.s)
                      let nextLimit = idx + 1 < model.lineSpans.count ? x(model.lineSpans[idx + 1].s) - 6 : max(x(span.e), startX + 3)
                      return startX <= p.x && p.x <= min(max(x(span.e), startX + 3), nextLimit)
                  })?.element {
            tip = line.text
        } else if L.markersLane.contains(p), p.x >= detailGutter,
                  let f = flags(L, model).last(where: { $0.rect.insetBy(dx: -3, dy: -2).contains(p) }) {
            tip = String(localized: "마커 \(f.index + 1), \(model.markName(f.mark))")
        } else if let n = noteHit(p) {
            tip = String(localized: "\(MelodyTrack.name(n.pitch)) · 클릭: 선택, 더블클릭: 마커 추가")
        }
        if toolTip != tip { toolTip = tip }
    }

    private func stemPart(atY y: CGFloat) -> StemPart? {
        let L = layout
        guard y >= L.pinnedHeight else { return nil }
        return (model?.stems?.present ?? []).prefix(L.stemCount).enumerated()
            .first { L.stemRect($0.offset).minY <= y && y < L.stemRect($0.offset).maxY }?.element
    }

    /// The marker under a point, and what a drag from there does: 0 moves it, -1 / 1 move its start / end. A flag
    /// (and a range's bar) is grabbed on the marker lane; a point marker's line also on the lanes below.
    private func markHit(_ p: CGPoint) -> (Mark, Int)? {
        guard let model, isDetailOpen else { return nil }
        let L = layout
        guard L.markersLane.insetBy(dx: 0, dy: -1).contains(p) else {
            guard p.y > L.pinnedHeight, !L.takeHeaderRect.contains(p) else { return nil }
            return model.marks.reversed().first { $0.isPoint && abs(p.x - x($0.start)) <= 3 }.map { ($0, 0) }
        }
        for f in flags(L, model).reversed() {
            let m = f.mark, a = x(m.start), b = x(m.end)
            if m.isPoint {
                if p.x >= a - 4, p.x <= f.rect.maxX + 2 { return (m, 0) }
                continue
            }
            guard p.x >= a - 6, p.x <= max(b + 5, f.rect.maxX + 2) else { continue }
            if abs(p.x - b) <= 5, p.x > f.rect.maxX || b - a > f.rect.width + 10 { return (m, 1) }
            if abs(p.x - a) <= 5 { return (m, -1) }
            return (m, 0)
        }
        return nil
    }

    override func mouseDown(with e: NSEvent) {
        guard let model else { return }
        window?.makeFirstResponder(self)
        if model.checkupNotice != nil {
            model.checkupNotice = nil
        }
        let p = convert(e.locationInWindow, from: nil)
        let L = layout
        dragging = false
        draggingMark = nil
        overviewDrag = false
        topDrag = false
        waveDrag = false
        easyRulerDrag = false
        easyDown = nil
        easyDrag = nil
        boxLane = nil
        boxStartY = nil
        dragStart = nil
        resizingAxis = nil

        if let hit = hitResizeAxis(p, L) {
            if e.clickCount >= 2 {
                resetAxis(hit.kind, model)
                NSCursor.arrow.set()
            } else {
                let wasFit = duration > 0 && visibleSeconds >= duration * 0.999
                resizingAxis = ActiveAxisResize(
                    kind: hit.kind,
                    startPoint: p,
                    startValue: currentAxisValue(hit.kind, L),
                    prevOverride: currentAxisOverride(hit.kind, model),
                    stemDivisor: hit.stemDivisor,
                    moved: false,
                    wasFit: wasFit
                )
                if hit.kind == .gutter { NSCursor.resizeLeftRight.set() } else { NSCursor.resizeUpDown.set() }
                needsDisplay = true
            }
            return
        }
        if hoveredResizeAxis != nil {
            hoveredResizeAxis = nil
            needsDisplay = true
        }

        // Top whole-song overview pane.
        if p.y < L.overviewLane.maxY {
            if isDetailOpen && p.x < detailGutter { return }
            let S = easyStage
            if let handle = overviewViewportHandle(in: S), handle.insetBy(dx: -4, dy: -4).contains(p) {
                overviewDrag = true
                overviewDragGrab = overviewT(p.x) - (viewStart + visibleSeconds / 2)
                NSCursor.closedHand.set()
                return
            }
            let left = overviewLeft, right = overviewLeft + overviewWidth
            easyDown = easyPlace(at: p)
            if !isDetailOpen, easyDown == nil, p.y < S.labels.minY, p.x >= left - 8, p.x <= right + 8 {
                easyRulerDrag = true
                dragStart = max(left, min(p.x, right))
            } else if easyDown != nil || (p.x >= left - 8 && p.x <= right + 8) {
                topDrag = true
                dragStart = max(left, min(p.x, right))
            }
            return
        }

        // Bottom detail stage (coordinates: detailGutter / detailWidth / t).
        guard isDetailOpen else { return }
        let scrolling = p.y >= L.pinnedHeight

        // Sticky takes header intercepts folds and blocks click-through to scrolled lanes underneath.
        if L.takeCount > 0, L.takeHeaderRect.contains(p) {
            if let g = foldHit(p, L) { toggleFold(g) }
            return
        }
        if let (b, part) = trackButtonHit(p) {
            let ready = model.loadedStems.contains(part.part)
            switch b {
            case .solo where ready: model.toggleSolo(part.part, only: e.modifierFlags.contains(.option))
            case .mute where ready: model.toggleMute(part.part)
            case .solo, .mute: model.status = String(localized: "\(part.shown) 스템 소리를 아직 불러오지 못했어요")
            case .notes: model.toggleNotes(part.part)
            }
            return
        }
        if let c = takeHit(p, L), let id = model.selectedMarkID {
            model.listen(to: c, at: id, removed: false)
            return
        }
        if scrolling, L.takeCount > 0, L.diffRect.contains(p), let c = model.compareFix, let id = model.selectedMarkID {
            model.listen(to: c, at: id, removed: true)
            return
        }
        if scrolling, L.takeCount > 0, p.x < detailGutter, L.wave.contains(p), let id = model.selectedMarkID {
            model.listen(to: nil, at: id)
            return
        }
        if let g = foldHit(p, L) { toggleFold(g); return }
        if p.x < detailGutter, scrolling, L.notesLane.contains(p), let tracks = model.melody?.tracks, tracks.count > 1 {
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
        if p.x < detailGutter { return }
        if let (m, edge) = markHit(p) {
            model.selectMark(m.id, reveal: false)
            model.beginMarkDrag(m.id)
            draggingMark = (m.id, edge, t(p.x) - m.start, m.start, m.end)
            if edge != 0 { NSCursor.resizeLeftRight.set() } else { NSCursor.closedHand.set() }
            return
        }
        if L.markersLane.contains(p),
           let hit = model.shownSuggestions.min(by: { abs(x($0.suggestion.start) - p.x) < abs(x($1.suggestion.start) - p.x) }),
           abs(x(hit.suggestion.start) - p.x) <= 7 {
            if model.selectedMarkID != hit.markID { model.selectMark(hit.markID, reveal: false) }
            model.listenAt(hit.suggestion.start, hit.suggestion.end)
            return
        }
        if let n = noteHit(p), let part = model.notePart {
            if let m = model.mark(on: n, part: part) {
                model.selectMark(m.id, reveal: false)
            } else {
                model.pickNote(n, part: part, mark: e.clickCount == 2)
            }
            return
        }
        if scrolling, L.lyricsLane.contains(p) {
            if showsWords, let w = model.words.last(where: { x($0.s) <= p.x }), p.x < x(w.e) + 200 {
                if e.clickCount >= 2 { model.playWord(w) } else { model.clickTo(w.s) }
                return
            }
            if !showsWords, let line = model.lineSpans.last(where: { x($0.s) <= p.x }) {
                model.clickTo(line.s)
                return
            }
        }
        dragStart = max(p.x, detailGutter)
        boxLane = model.spectrumShown && scrolling ? spectroLane(at: p, L) : nil
        boxStartY = boxLane != nil ? p.y : nil
        waveDrag = boxLane == nil && scrolling && L.wave.contains(p)
    }

    override func mouseDragged(with e: NSEvent) {
        guard let model else { return }
        let p = convert(e.locationInWindow, from: nil)
        if var rz = resizingAxis {
            let delta = rz.kind == .gutter ? p.x - rz.startPoint.x : p.y - rz.startPoint.y
            if !rz.moved && abs(delta) < 2.0 { return }
            if !rz.moved {
                rz.moved = true
                resizingAxis = rz
            }
            let L = layout
            switch rz.kind {
            case .gutter:
                let maxFit = max(TimelineLayout.gutterMin, min(TimelineLayout.gutterMax, bounds.width - 200))
                model.timelineGutterWidth = min(maxFit, max(TimelineLayout.gutterMin, (rz.startValue + delta).rounded()))
                if rz.wasFit {
                    pps = minPPS
                    viewStart = 0
                }
                clampView()
                NSCursor.resizeLeftRight.set()
            case .overview:
                let maxFit = max(TimelineLayout.overviewDragMin, min(TimelineLayout.overviewDragMax, bounds.height - TimelineLayout.detailMinRoom))
                model.overviewHeightOverride = min(maxFit, max(TimelineLayout.overviewDragMin, (rz.startValue + delta).rounded()))
                NSCursor.resizeUpDown.set()
            case .wave:
                model.waveHeightOverride = min(TimelineLayout.waveDragMax, max(TimelineLayout.waveDragMin, (rz.startValue + delta).rounded()))
                NSCursor.resizeUpDown.set()
            case .spectro:
                model.spectroHeightOverride = min(L.spectroDragMaxBound, max(L.spectroDragMinBound, (rz.startValue + delta).rounded()))
                NSCursor.resizeUpDown.set()
            case .stemRow:
                model.stemRowHeightOverride = min(TimelineLayout.stemRowDragMax, max(TimelineLayout.stemRowDragMin, (rz.startValue + delta / max(1, rz.stemDivisor)).rounded()))
                NSCursor.resizeUpDown.set()
            }
            clampVerticalScroll()
            lanesMoved?()
            redrawAll()
            return
        }
        if overviewDrag {
            NSCursor.closedHand.set()
            viewStart = overviewT(p.x) - overviewDragGrab - visibleSeconds / 2
            clampView()
            redrawAll()
            return
        }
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
        if topDrag || easyRulerDrag {
            if abs(p.x - s) > 4 { dragging = true }
            if dragging {
                let a = overviewT(min(s, p.x)), b = overviewT(max(s, p.x))
                if easyRulerDrag {
                    if b > a {
                        model.selectedMarkID = nil
                        model.selection = a...b
                        if model.selectionBand != nil { model.selectionBand = nil }
                    }
                    needsDisplay = true
                } else {
                    easyDrag = b > a ? a...b : nil
                    needsDisplay = true
                }
            }
            return
        }
        if abs(p.x - s) > 4 { dragging = true }
        if dragging {
            let a = min(max(0, t(min(s, p.x))), duration), b = min(max(0, t(max(s, p.x))), duration)
            guard b > a else { return }
            if let y0 = boxStartY, let r = boxLane {
                let yy = min(max(p.y, r.minY), r.maxY)
                var f0 = min(hz(atY: y0, in: r), hz(atY: yy, in: r)), f1 = max(hz(atY: y0, in: r), hz(atY: yy, in: r))
                if f1 / f0 < 1.06 { let c = (f0 * f1).squareRoot(); f0 = c / 1.03; f1 = c * 1.03 }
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
        defer {
            dragging = false; dragStart = nil; draggingMark = nil; boxStartY = nil; boxLane = nil
            overviewDrag = false; topDrag = false; waveDrag = false; easyRulerDrag = false
            resizingAxis = nil
            lanesMoved?()
        }
        if resizingAxis != nil {
            hoveredResizeAxis = nil
            NSCursor.arrow.set()
            needsDisplay = true
            return
        }
        if overviewDrag {
            NSCursor.openHand.set()
            return
        }
        if let dm = draggingMark {
            model.endMarkDrag(dm.id)
            NSCursor.arrow.set()
            return
        }
        let p = convert(e.locationInWindow, from: nil)
        if topDrag || easyRulerDrag {
            let rulerDragged = easyRulerDrag && dragging
            let dragged = dragging && topDrag ? easyDrag : nil
            let down = easyDown
            easyDrag = nil; easyDown = nil; dragging = false
            needsDisplay = true
            if rulerDragged {
                if let s = model.selection { model.seek(s.lowerBound) }
                model.selectionChanged()
            } else if let dragged {
                model.markRange(dragged)
            } else if let down {
                easyOpen(down, model)
            } else if dragStart != nil {
                let tt = overviewT(p.x)
                model.clickTo(tt)
                if isDetailOpen, tt < viewStart || tt > viewStart + visibleSeconds {
                    viewStart = tt - visibleSeconds / 2
                    clampView()
                    redrawAll()
                }
            }
            return
        }
        if dragging {
            if waveDrag {
                let dragged = model.selection
                if let dragged {
                    if dragged.upperBound - dragged.lowerBound <= 0.005 {
                        model.selection = nil
                        model.selectionChanged()
                    } else {
                        model.markRange(dragged)
                    }
                }
            } else {
                if let s = model.selection { model.seek(s.lowerBound) }
                model.selectionChanged()
            }
        } else if dragStart != nil {
            model.clickTo(t(p.x))
        }
        dragging = false
    }

    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) {
            let p = convert(e.locationInWindow, from: nil)
            let factor = pow(1.01, Double(e.scrollingDeltaY))
            if !isDetailOpen {
                if e.scrollingDeltaY > 0 { zoomInFromUser(by: factor, around: p.x) }
                return
            }
            zoom(by: factor, around: p.x)
            return
        }
        let L = layout
        if isDetailOpen, L.maxScrollY > 0, !e.modifierFlags.contains(.shift), abs(e.scrollingDeltaY) > abs(e.scrollingDeltaX) {
            scrollY -= e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 12)
            clampVerticalScroll()
            lanesMoved?()
            redrawAll()
            return
        }
        guard isDetailOpen else { return }
        let dx = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) ? e.scrollingDeltaX : e.scrollingDeltaY
        viewStart -= Double(dx) / pps * (e.hasPreciseScrollingDeltas ? 1 : 8)
        clampView()
        redrawAll()
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? {
        guard let model else { return nil }
        if !isDetailOpen {
            _ = ensureOverviewLayout(model)
            return easyHits.compactMap { h -> NSAccessibilityElement? in
                guard let id = h.place.markID else { return nil }
                let el = MarkAccessibilityElement(model: model, markID: id)
                el.setAccessibilityParent(self)
                el.setAccessibilityRole(.button)
                el.setAccessibilityFrame(NSAccessibility.screenRect(fromView: self, rect: h.band.union(h.label)))
                el.setAccessibilityLabel(h.place.title)
                el.setAccessibilitySelected(id == model.selectedMarkID)
                return el
            }
        }
        let L = layout
        let flagElements = flags(L, model).map { f -> NSAccessibilityElement in
            let m = f.mark
            let el = MarkAccessibilityElement(model: model, markID: m.id)
            el.setAccessibilityParent(self)
            el.setAccessibilityRole(.button)
            let b = x(m.end)
            let rect = CGRect(x: max(detailGutter, min(bounds.width - 14, f.rect.minX - 2)), y: L.markersLane.minY,
                              width: max(16, min(bounds.width - detailGutter, max(f.rect.width, b - f.rect.minX) + 4)),
                              height: L.markersLane.height)
            el.setAccessibilityFrame(NSAccessibility.screenRect(fromView: self, rect: rect))
            let state = model.isFinished(m) ? String(localized: "완료됨") : String(localized: "열림")
            el.setAccessibilityLabel(String(localized: "마커 \(f.index + 1), \(m.kind.label), \(Fmt.cs(m.start)), \(state)"))
            el.setAccessibilitySelected(m.id == model.selectedMarkID)
            return el
        }
        return flagElements + foldElements(L, model)
    }

    /// The groups that fold, top to bottom: a button each, named as its header is, saying 펼쳐짐 or 접힘. A marker's
    /// single fixed version has nothing to fold and gets none.
    func foldElements(_ L: TimelineLayout, _ model: AppModel) -> [NSAccessibilityElement] {
        guard isDetailOpen else { return [] }
        return TimelineLayout.Group.allCases
            .filter { L.headerRect($0) != .zero && ($0 != .takes || model.canFoldTakes) }
            .sorted { L.headerRect($0).minY < L.headerRect($1).minY }
            .map { g in
                let el = FoldAccessibilityElement()
                el.press = { [weak self] in self?.toggleFold(g) }
                el.setAccessibilityParent(self)
                el.setAccessibilityRole(.button)
                el.setAccessibilityFrame(NSAccessibility.screenRect(fromView: self, rect: L.headerRect(g)))
                var name = groupTitle(g, model)
                if g == .notes, let t = model.noteTrack { name += ", " + t.shown }
                if g == .stems { name += " \(stemsPresent)" }
                el.setAccessibilityLabel(name)
                el.setAccessibilityValue(groupOpen(g, model) ? String(localized: "펼쳐짐") : String(localized: "접힘"))
                return el
            }
    }

    override func magnify(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let factor = 1 + Double(e.magnification)
        if !isDetailOpen {
            if e.magnification > 0.01 { zoomInFromUser(by: factor, around: p.x) }
            return
        }
        zoom(by: factor, around: p.x)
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
            if let id = model.selectedMarkID, model.markFocused {
                model.deleteMark(id)
            } else if model.selectedMarkID == nil, model.activePanePage == nil,
                      model.isSelectingMarks, !model.selectedMarkIDsForDeletion.isEmpty {
                model.requestDeleteMarks(model.selectedMarkIDsForDeletion)
            }
            return
        case 125, 126:                                              // down, up: the next or previous marker
            model.openAdjacentMark(e.keyCode == 125 ? 1 : -1)
            return
        case 53:                                                    // escape: cancel active drag, close tool page, else back to list
            if let rz = resizingAxis {
                if rz.moved {
                    restoreAxisOverride(rz.kind, rz.prevOverride, model)
                    if rz.kind == .gutter {
                        if rz.wasFit {
                            pps = minPPS
                            viewStart = 0
                        }
                        clampView()
                    }
                    clampVerticalScroll()
                }
                resizingAxis = nil
                hoveredResizeAxis = nil
                NSCursor.arrow.set()
                lanesMoved?()
                redrawAll()
                return
            }
            if let dm = draggingMark {
                model.updateMark(dm.id) { m in
                    m.start = dm.origStart
                    m.end = dm.origEnd
                }
                model.endMarkDrag(dm.id)
                draggingMark = nil
                NSCursor.arrow.set()
                needsDisplay = true
                return
            }
            if dragging || topDrag || overviewDrag || waveDrag || easyRulerDrag || boxLane != nil {
                dragging = false
                dragStart = nil
                easyDrag = nil
                easyDown = nil
                topDrag = false
                overviewDrag = false
                easyRulerDrag = false
                waveDrag = false
                boxStartY = nil
                boxLane = nil
                model.selection = nil
                model.selectionBand = nil
                model.applyBand()
                needsDisplay = true
                lanesMoved?()
                return
            }
            if model.selectionBand != nil {
                model.clearSpectrogramSelection()
                needsDisplay = true
                lanesMoved?()
                return
            }
            if model.checkupNotice != nil {
                model.checkupNotice = nil
                return
            }
            if model.activePanePage != nil {
                model.closeTool()
                return
            }
            if model.markDirectSubpageID != nil {
                model.closeDirectEditSubpage()
                return
            }
            if model.selectedMarkID == nil, model.activePanePage == nil, model.isSelectingMarks {
                model.exitMarkSelectionMode()
                return
            }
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
        case 37: model.toggleLoopingByUser()                              // L
        case 46: model.addMark()                                          // M
        case 50: model.toggleAB()                                         // `
        case 15: model.toggleRemoved()                                    // R: what the fix took out
        case 11: model.toggleBandSolo()                                   // B: only the band
        case 24, 69:                                                      // +
            let anchorPx = isDetailOpen ? x(model.cursor).clamped(detailGutter, bounds.width) : overviewX(model.cursor)
            zoomInFromUser(by: 1.6, around: anchorPx)
        case 27, 78:                                                      // −
            zoomOutFromUser(by: 1 / 1.6, around: x(model.cursor).clamped(detailGutter, bounds.width))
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
