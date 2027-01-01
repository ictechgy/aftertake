import AfterTakeCore
import AppKit

/// The whole-song overview pane at the top of the unified song stage.
/// When the bottom detail stage is closed (`isCompact == false`), this fills the whole stage with a ruler,
/// 2-row place labels, a large waveform, and a single lyric row.
/// When the detail stage is open (`isCompact == true`), it compacts cleanly to 120pt (minimum 84pt on squeezed
/// windows) and aligns horizontally to `detailGutter ... bounds.width` so playheads match at fit-all.
struct EasyStage {
    /// Fixed horizontal margins so opening/closing the detail stage never shifts the whole-song waveform.
    static let margin: CGFloat = 36
    static let barPitch: CGFloat = 4
    static let barWidth: CGFloat = 2

    let isCompact: Bool
    /// Top strip reserved for the overview title/duration (compact) and the top-right stage toggle pill.
    let header: CGRect
    /// The time labels' top in full mode (header top in compact mode).
    let rulerY: CGFloat
    /// Two rows for the places' labels in full mode (`.zero` in compact mode).
    let labels: CGRect
    let wave: CGRect
    let lyrics: CGRect

    init(bounds: CGRect, left: CGFloat, width: CGFloat, compact: Bool = false) {
        isCompact = compact
        if compact {
            if bounds.height <= 60 {
                header = .zero
                rulerY = 0
                labels = .zero
                wave = CGRect(x: left, y: 4, width: width, height: max(20, bounds.height - 8))
            } else {
                let headerH = min(20, max(14, bounds.height * 0.22))
                header = CGRect(x: left, y: 4, width: width, height: headerH)
                rulerY = 4
                labels = .zero
                wave = CGRect(x: left, y: header.maxY, width: width, height: max(20, bounds.height - header.maxY - 6))
            }
            lyrics = .zero
        } else {
            header = CGRect(x: 0, y: 0, width: bounds.width, height: 40)
            rulerY = 40
            let rulerH: CGFloat = 62, labelH: CGFloat = 46, lyricH: CGFloat = 60
            let room = bounds.height - rulerH - labelH - lyricH - 12
            let h = max(120, min(440, room))
            let top = rulerH + min(56, max(0, room - h) * 0.3)
            labels = CGRect(x: left, y: top, width: width, height: labelH)
            wave = CGRect(x: left, y: labels.maxY, width: width, height: h)
            lyrics = CGRect(x: left, y: wave.maxY, width: width, height: lyricH)
        }
    }
}

/// A place as it was last drawn on the whole-song overview: what a click on it opens.
struct EasyPlaceHit {
    let place: AppModel.EasyPlace
    let band: CGRect
    var label: CGRect
}

struct OverviewPeaksKey: Equatable {
    let frames: Int
    let blockSize: Int
    let top: Float
    let mins: [Float]
    let maxs: [Float]

    init(_ pk: Peaks) {
        frames = pk.frames
        blockSize = pk.blockSize
        top = pk.top
        mins = pk.mins
        maxs = pk.maxs
    }
}

struct EasyPlacesInputsKey: Equatable {
    let marks: [Mark]
    let candidates: [Candidate]
    let archived: Set<String>
    let checkup: CheckupFile?
    let dismissedFindings: Set<String>
    let words: [FlatWord]
}

struct EasyOverviewKey: Equatable {
    let placesInputs: EasyPlacesInputsKey
    let boundsWidth: CGFloat
    let overviewHeight: CGFloat
    let left: CGFloat
    let width: CGFloat
    let isCompact: Bool
    let duration: Double
    let sampleRate: Double
    let analysisVersion: Int
    let peaks: OverviewPeaksKey?
    let openPlaceID: String?
    let easyDrag: ClosedRange<Double>?
    let lineSpans: [LineSpan]
}

extension TimelineContentView {
    var easyStage: EasyStage {
        let ovBounds = CGRect(x: 0, y: 0, width: bounds.width, height: layout.overviewHeight)
        return EasyStage(bounds: ovBounds, left: overviewLeft, width: overviewWidth, compact: isDetailOpen)
    }

    /// Dedicated top grab handle on the overview's detail-viewport frame.
    /// Dragging this handle pans the detail stage's viewport without creating a marker.
    func overviewViewportHandle(in S: EasyStage) -> CGRect? {
        guard isDetailOpen, visibleSeconds < duration * 0.999 else { return nil }
        let right = overviewLeft + overviewWidth
        let a = overviewX(viewStart), b = overviewX(min(duration, viewStart + visibleSeconds))
        let w = min(overviewWidth, max(28, b - a))
        let mid = (a + b) / 2
        let x0 = min(max(mid - w / 2, overviewLeft), max(overviewLeft, right - w))
        return CGRect(x: x0, y: S.wave.minY - 1, width: w, height: 11)
    }

    /// The place that is open: the open marker, or the found place being heard.
    private func easyOpenPlace(_ places: [AppModel.EasyPlace], _ model: AppModel) -> String? {
        if let id = model.selectedMarkID { return "m-" + id }
        return places.first { p in
            guard let f = p.finding, let s = f.start else { return false }
            return model.isPlaying && model.isHearing(s, min(f.end ?? s, s + 6))
        }?.id
    }

    /// Recomputes `easyCachedPlaces`, `easyHits`, `easyBars`, `easyBarColors`, and `easyLyricRow` only when their
    /// inputs change so cursor-only playhead frames stay O(1) and `PlayheadOverlay` never draws stale geometry.
    @discardableResult
    func ensureOverviewLayout(_ model: AppModel) -> EasyStage {
        let S = easyStage
        let left = overviewLeft
        let right = left + overviewWidth
        let placesInputs = EasyPlacesInputsKey(
            marks: model.marks,
            candidates: model.candidates,
            archived: model.archived,
            checkup: model.checkup,
            dismissedFindings: model.dismissedFindings,
            words: model.words
        )
        let places: [AppModel.EasyPlace]
        if easyPlacesKey == placesInputs {
            places = easyCachedPlaces
        } else {
            places = model.easyPlaces
            easyCachedPlaces = places
            easyPlacesKey = placesInputs
        }
        let open = easyOpenPlace(places, model)
        let pk = model.peaks[0]
        let sr = model.player?.source(0)?.sampleRate ?? 0
        let key = EasyOverviewKey(
            placesInputs: placesInputs,
            boundsWidth: bounds.width,
            overviewHeight: layout.overviewHeight,
            left: left,
            width: overviewWidth,
            isCompact: S.isCompact,
            duration: duration,
            sampleRate: sr,
            analysisVersion: model.analysisVersion,
            peaks: pk.map(OverviewPeaksKey.init),
            openPlaceID: open,
            easyDrag: easyDrag,
            lineSpans: model.lineSpans
        )
        if easyOverviewKey == key { return S }

        var hits: [EasyPlaceHit] = []
        for p in places {
            let a = overviewX(p.start), b = overviewX(p.end)
            guard b >= left - 20, a <= right + 20 else { continue }
            let w = max(S.isCompact ? 8 : 14, b - a + (S.isCompact ? 4 : 6))
            let mid = (a + b) / 2
            let band = CGRect(x: max(left - 2, mid - w / 2), y: S.wave.minY, width: min(w, overviewWidth + 4), height: S.wave.height)
            hits.append(EasyPlaceHit(place: p, band: band, label: .zero))
        }

        var dragBand: CGRect?
        if let d = easyDrag {
            let a = max(left, overviewX(d.lowerBound)), b = min(right, overviewX(d.upperBound))
            dragBand = CGRect(x: a, y: S.wave.minY, width: max(2, b - a), height: S.wave.height)
        }

        var bars: [(rect: CGRect, plain: Bool)] = []
        var barColors: [NSColor] = []
        if let pk, sr > 0, !pk.mins.isEmpty, duration > 0 {
            let pitch = EasyStage.barPitch
            let half = S.wave.height / 2 * 0.94 / CGFloat(max(pk.top, 1e-4))
            let barCount = max(1, Int((overviewWidth / pitch).rounded(.down)))
            let perBar = duration / Double(max(1, barCount))
            let blocks = Double(pk.blockSize) / sr
            for k in 0..<barCount {
                let t0 = Double(k) * perBar
                let px = overviewX(t0)
                guard px >= left - 0.5, px + EasyStage.barWidth <= right + 0.5 else { continue }
                let i0 = min(pk.mins.count - 1, max(0, Int(t0 / blocks)))
                let i1 = min(pk.mins.count - 1, max(i0, Int((t0 + perBar) / blocks)))
                var amp: Float = 0
                for i in i0...i1 { amp = max(amp, max(-pk.mins[i], pk.maxs[i])) }
                let h = max(2, CGFloat(amp) * half * 2)
                let r = CGRect(x: px, y: S.wave.midY - h / 2, width: EasyStage.barWidth, height: h)
                let tc = px + EasyStage.barWidth / 2
                let hit = hits.last { $0.band.minX <= tc && tc <= $0.band.maxX }
                var color = Theme.wave
                var plain = true
                if let hit {
                    let strong = hit.place.id == open, faded = open != nil && !strong
                    let long = hit.place.end - hit.place.start > 20 && !strong
                    if !faded, !long {
                        color = hit.place.done ? Theme.dim : Theme.markTone
                        plain = false
                    }
                }
                if let dragBand, dragBand.minX <= tc, tc <= dragBand.maxX {
                    color = Theme.markTone
                    plain = false
                }
                bars.append((r, plain))
                barColors.append(color)
            }
        }

        if !S.isCompact {
            var free: [CGFloat] = [-.infinity, -.infinity]
            let attrs = textAttrs(color: Theme.sub, size: 13, weight: .semibold, mono: true)
            for i in hits.indices {
                let p = hits[i].place
                let size = (p.label as NSString).size(withAttributes: attrs)
                let w = min(size.width, 150)
                let x0 = min(max(hits[i].band.midX - w / 2, left), right - w)
                guard x0 >= left - 1, hits[i].band.maxX >= left, hits[i].band.minX <= right else { continue }
                guard let row = [1, 0].first(where: { x0 >= free[$0] }) else { continue }
                let y = S.labels.minY + (row == 1 ? 24 : 3)
                let rect = CGRect(x: x0, y: y, width: w, height: size.height + 1)
                free[row] = rect.maxX + 12
                hits[i].label = rect.insetBy(dx: -4, dy: -3)
            }
            easyLyricRow = easyLyricLayout(model, left: left, right: right)
        } else {
            easyLyricRow = []
        }

        easyHits = hits
        easyBars = bars
        easyBarColors = barColors
        easyOverviewKey = key
        return S
    }

    /// Draws the top whole-song overview pane using `overviewLeft`, `overviewWidth`, and `overviewX` exclusively.
    func drawOverviewStage(_ ctx: CGContext, _ model: AppModel) {
        let S = ensureOverviewLayout(model)
        let left = overviewLeft
        let right = left + overviewWidth
        let paneRect = CGRect(x: 0, y: 0, width: bounds.width, height: layout.overviewHeight)
        ctx.saveGState()
        ctx.clip(to: paneRect)
        defer { ctx.restoreGState() }
        ctx.setFillColor(Theme.canvas.cgColor)
        ctx.fill(paneRect)
        if S.isCompact {
            ctx.setFillColor(Theme.surface.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: detailGutter, height: layout.overviewHeight))
        }

        if S.isCompact {
            drawCompactOverviewHeader(ctx, S, left: left, right: right, model: model)
        } else {
            drawEasyRuler(ctx, S, left: left, right: right, model: model)
        }

        let open = easyOpenPlace(easyCachedPlaces, model)
        // the bands, under the bars
        for hit in easyHits {
            let p = hit.place
            let strong = p.id == open, faded = open != nil && !strong
            let isFindingOnly = p.finding != nil && p.markID == nil
            let tone = p.done ? Theme.ink : Theme.markTone
            let radius: CGFloat = S.isCompact ? 4 : 7
            let path = CGPath(roundedRect: hit.band, cornerWidth: radius, cornerHeight: radius, transform: nil)
            if isFindingOnly {
                ctx.setFillColor(tone.withAlphaComponent(faded ? 0.02 : 0.04).cgColor)
                ctx.addPath(path); ctx.fillPath()
                ctx.setStrokeColor(tone.withAlphaComponent(strong ? 0.85 : faded ? 0.25 : 0.55).cgColor)
                ctx.setLineWidth(1.2)
                ctx.addPath(path); ctx.strokePath()
            } else {
                let alpha: CGFloat = p.done ? (faded ? 0.025 : 0.055) : strong ? 0.17 : faded ? 0.045 : 0.10
                ctx.setFillColor(tone.withAlphaComponent(alpha).cgColor)
                ctx.addPath(path); ctx.fillPath()
            }
        }

        // the stretch being dragged: the same red as a place that is open
        var dragBand: CGRect?
        if let d = easyDrag {
            let a = max(left, overviewX(d.lowerBound)), b = min(right, overviewX(d.upperBound))
            let band = CGRect(x: a, y: S.wave.minY, width: max(2, b - a), height: S.wave.height)
            let r = min(S.isCompact ? 4 : 7, band.width / 2)
            ctx.setFillColor(Theme.markTone.withAlphaComponent(0.17).cgColor)
            ctx.addPath(CGPath(roundedRect: band, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.fillPath()
            dragBand = band
        }

        // the whole song as thin bars spanning 0 ... duration across overviewWidth
        if !easyBars.isEmpty {
            for (i, b) in easyBars.enumerated() {
                let color = i < easyBarColors.count ? easyBarColors[i] : Theme.wave
                ctx.setFillColor(color.cgColor)
                ctx.addPath(CGPath(roundedRect: b.rect, cornerWidth: 1, cornerHeight: 1, transform: nil))
                ctx.fillPath()
            }
        } else if model.root != nil {
            drawText(String(localized: "오디오 읽는 중…"), at: CGPoint(x: left, y: S.wave.midY - 8), color: Theme.sub, size: 13)
        }

        if S.isCompact {
            // marker dots along the bottom edge of the compact overview waveform
            for m in model.marks {
                let done = model.isFinished(m)
                let dot = CGRect(x: overviewX(m.start) - 3, y: S.wave.maxY - 6, width: 6, height: 6)
                ctx.setFillColor(Theme.canvas.cgColor)
                ctx.fillEllipse(in: dot.insetBy(dx: -1, dy: -1))
                ctx.setFillColor((done ? Theme.faint : Theme.markTone).cgColor)
                ctx.fillEllipse(in: dot)
            }
            // zoom viewport frame drawn at true [a, b] bounds; grab handle centered independently
            if let handle = overviewViewportHandle(in: S) {
                let a = max(left, overviewX(viewStart))
                let b = min(right, overviewX(min(duration, viewStart + visibleSeconds)))
                let fw = max(2, b - a)
                let frame = CGRect(x: a + 0.5, y: S.wave.minY + 0.75, width: max(1, fw - 1), height: max(8, S.wave.height - 1.5))
                let path = CGPath(roundedRect: frame, cornerWidth: min(5, frame.width / 2), cornerHeight: 5, transform: nil)
                ctx.setFillColor(Theme.ink.withAlphaComponent(0.05).cgColor)
                ctx.addPath(path); ctx.fillPath()
                ctx.setStrokeColor(Theme.ink.withAlphaComponent(0.75).cgColor)
                ctx.setLineWidth(1.5)
                ctx.addPath(path); ctx.strokePath()

                let handlePath = CGPath(roundedRect: handle.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                ctx.setFillColor(Theme.ink.withAlphaComponent(0.14).cgColor)
                ctx.addPath(handlePath); ctx.fillPath()
                ctx.setStrokeColor(Theme.ink.withAlphaComponent(0.65).cgColor)
                ctx.setLineWidth(1)
                ctx.addPath(handlePath); ctx.strokePath()
                let gripW = min(22, max(10, handle.width - 10))
                let grip = CGRect(x: handle.midX - gripW / 2, y: handle.midY - 1.5, width: gripW, height: 3)
                ctx.setFillColor(Theme.ink.withAlphaComponent(0.75).cgColor)
                ctx.addPath(CGPath(roundedRect: grip, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
                ctx.fillPath()
            }
            return
        }

        // Full mode: two-row place labels right over the waveform
        for hit in easyHits where hit.label != .zero {
            let p = hit.place
            let strong = p.id == open, faded = open != nil && !strong
            let color = (p.done ? Theme.sub : Theme.markTone).withAlphaComponent(faded ? 0.4 : 1)
            let attrs = textAttrs(color: color, size: 13, weight: .semibold, mono: true)
            let rect = hit.label.insetBy(dx: 4, dy: 3)
            drawTruncated(p.label, in: rect, attrs: attrs)
        }

        if let d = easyDrag, let band = dragBand {
            let attrs = textAttrs(color: Theme.markTone, size: 13, weight: .semibold, mono: true)
            let text = "\(Fmt.clock(d.lowerBound))–\(Fmt.clock(d.upperBound))" as NSString
            let size = text.size(withAttributes: attrs)
            let x0 = min(max(band.midX - size.width / 2, left), right - size.width)
            let rect = CGRect(x: x0, y: S.labels.minY + 24, width: size.width, height: size.height + 1)
            ctx.setFillColor(Theme.canvas.cgColor)
            ctx.fill(rect.insetBy(dx: -6, dy: -2))
            text.draw(at: rect.origin, withAttributes: attrs)
        }
    }

    private func drawCompactOverviewHeader(_ ctx: CGContext, _ S: EasyStage, left: CGFloat, right: CGFloat, model: AppModel) {
        let ovH = layout.overviewHeight
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: max(0, detailGutter - 1), height: ovH))
        let title = String(localized: "곡 전체") as NSString
        let titleAttrs = textAttrs(color: Theme.soft, size: 11.5, weight: .semibold)
        let titleSize = title.size(withAttributes: titleAttrs)
        let titleY = max(4, (ovH - titleSize.height) / 2)
        title.draw(at: CGPoint(x: 14, y: titleY), withAttributes: titleAttrs)
        if model.duration > 0 {
            let dur = Fmt.clock(model.duration) as NSString
            let durAttrs = textAttrs(color: Theme.sub, size: 11, weight: .regular, mono: true)
            let durSize = dur.size(withAttributes: durAttrs)
            let inlineX = 14 + titleSize.width + 6
            if inlineX + durSize.width <= detailGutter - 10 {
                dur.draw(at: CGPoint(x: inlineX, y: max(4, (ovH - durSize.height) / 2)), withAttributes: durAttrs)
            } else if ovH >= 64 {
                dur.draw(at: CGPoint(x: 14, y: titleY + titleSize.height + 2), withAttributes: durAttrs)
            }
        }
        ctx.restoreGState()

        // Section names span the overview time strip when header height permits.
        guard S.header.height >= 14 else { return }
        let maxX = right - 8
        guard left < maxX else { return }
        let secAttrs = textAttrs(color: Theme.sub, size: 10.5, weight: .medium)
        var free = left
        for s in sectionSpans(model) {
            let x0 = max(free, overviewX(s.start) + 2)
            let name = s.name as NSString
            let w = name.size(withAttributes: secAttrs).width
            guard x0 + w <= maxX else { continue }
            name.draw(at: CGPoint(x: x0, y: 5.5), withAttributes: secAttrs)
            free = x0 + w + 10
        }
    }

    /// The time ruler for full overview mode: stays below the top-right stage toggle pill,
    /// with the selection/loop brace positioned between the ruler labels and the place labels.
    private func drawEasyRuler(_ ctx: CGContext, _ S: EasyStage, left: CGFloat, right: CGFloat, model: AppModel) {
        let attrs = textAttrs(color: Theme.sub, size: 12, mono: true)
        let ppsOverview = Double(overviewWidth) / max(duration, 0.1)
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        let step = steps.first { $0 * ppsOverview >= 120 } ?? 600
        let endX = overviewX(duration)
        let endText = Fmt.clock(duration) as NSString
        let endW = endText.size(withAttributes: attrs).width
        let showsEnd = endX <= right + 1 && endX >= left + endW
        if showsEnd { endText.draw(at: CGPoint(x: endX - endW, y: S.rulerY), withAttributes: attrs) }
        var tt = 0.0
        while tt < duration {
            let text = Fmt.clock(tt) as NSString
            let w = text.size(withAttributes: attrs).width
            let x0 = min(max(overviewX(tt) - w / 2, left), right - w)
            if !showsEnd || x0 + w + 26 <= endX - endW {
                text.draw(at: CGPoint(x: x0, y: S.rulerY), withAttributes: attrs)
            }
            tt += step
        }
        let looping = model.looping && model.loopRange != nil
        let isAdHoc = looping && model.adHocLoopRange != nil
            && (model.selection.map { $0.upperBound - $0.lowerBound <= 0.02 } ?? true)
            && model.selectedMark == nil
        guard let span = model.selection.flatMap({ $0.upperBound - $0.lowerBound > 0.005 ? $0 : nil })
                ?? (looping ? model.loopRange : nil) else { return }
        let a = max(left, overviewX(span.lowerBound)), b = min(right, max(overviewX(span.upperBound), a + 2))
        guard b > a else { return }
        let braceTop = S.rulerY + 16
        if isAdHoc {
            ctx.saveGState()
            ctx.setStrokeColor(Theme.cycle.cgColor)
            ctx.setLineWidth(2)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.move(to: CGPoint(x: a, y: braceTop + 4))
            ctx.addLine(to: CGPoint(x: a, y: braceTop + 1))
            ctx.addLine(to: CGPoint(x: b, y: braceTop + 1))
            ctx.addLine(to: CGPoint(x: b, y: braceTop + 4))
            ctx.strokePath()
            ctx.restoreGState()
        } else {
            ctx.setFillColor((looping ? Theme.cycle : Theme.sub.withAlphaComponent(0.7)).cgColor)
            let brace = CGMutablePath()
            brace.move(to: CGPoint(x: a, y: braceTop))
            brace.addLine(to: CGPoint(x: b, y: braceTop))
            brace.addLine(to: CGPoint(x: b, y: braceTop + 3))
            brace.addQuadCurve(to: CGPoint(x: b - min(3, (b - a) / 2), y: braceTop + 5), control: CGPoint(x: b, y: braceTop + 5))
            brace.addLine(to: CGPoint(x: a + min(3, (b - a) / 2), y: braceTop + 5))
            brace.addQuadCurve(to: CGPoint(x: a, y: braceTop + 3), control: CGPoint(x: a, y: braceTop + 5))
            brace.closeSubpath()
            ctx.addPath(brace)
            ctx.fillPath()
        }
    }

    /// The lyric row in full overview mode: as many lines as fit side by side, each where it is sung.
    private func easyLyricLayout(_ model: AppModel, left: CGFloat, right: CGFloat) -> [(line: LineSpan, x: CGFloat, width: CGFloat)] {
        let attrs = textAttrs(color: Theme.lyricInk, size: 13.5, weight: .semibold)
        var out: [(line: LineSpan, x: CGFloat, width: CGFloat)] = []
        var free: CGFloat = -.infinity
        for line in model.lineSpans where line.e >= 0 && line.s <= duration && !line.text.isEmpty {
            let w: CGFloat
            if let cached = easyLyricWidths[line.text] { w = cached } else {
                w = (line.text as NSString).size(withAttributes: attrs).width
                easyLyricWidths[line.text] = w
            }
            let x0 = max(overviewX(line.s), left)
            guard x0 >= free, x0 + w <= right else { continue }
            out.append((line, x0, w))
            free = x0 + w + 22
        }
        if easyLyricWidths.count > 2000 { easyLyricWidths = [:] }
        return out
    }

    /// The place under a point on the whole-song overview: its label or its band.
    func easyPlace(at p: CGPoint) -> EasyPlaceHit? {
        if let model { _ = ensureOverviewLayout(model) }
        return easyHits.last { $0.label.contains(p) } ?? easyHits.last { $0.band.insetBy(dx: -3, dy: 0).contains(p) }
    }

    /// A place clicked on the overview: a marker opens, a found place is heard.
    func easyOpen(_ hit: EasyPlaceHit, _ model: AppModel) {
        if let id = hit.place.markID {
            model.openMarkToListen(id)
        } else if let f = hit.place.finding {
            model.listenFinding(f)
        }
    }
}

extension PlayheadOverlay {
    /// Over the top whole-song overview pane: played bars, optional full-mode lyric row, and the play line.
    func drawOverviewPlayhead(_ ctx: CGContext, _ c: TimelineContentView, _ model: AppModel) {
        let S = c.ensureOverviewLayout(model)
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: c.bounds.width, height: c.layout.overviewHeight))
        defer { ctx.restoreGState() }
        let left = c.overviewLeft
        let right = left + c.overviewWidth
        let ox = c.overviewX(model.cursor)
        if ox > left {
            ctx.setFillColor(Theme.waveNow.cgColor)
            for b in c.easyBars where b.plain && b.rect.midX <= ox {
                ctx.addPath(CGPath(roundedRect: b.rect, cornerWidth: 1, cornerHeight: 1, transform: nil))
            }
            ctx.fillPath()
        }
        if !S.isCompact {
            let now = model.lineSpan(at: model.cursor)
            var row = c.easyLyricRow
            var sung: (x: CGFloat, width: CGFloat)?
            let nowAttrs = c.textAttrs(color: Theme.ink, size: 13.5, weight: .semibold)
            if let now, !now.text.isEmpty {
                if let i = row.firstIndex(where: { $0.line.index == now.index }) {
                    sung = (row[i].x, row[i].width)
                    row.remove(at: i)
                } else if now.e >= 0, now.s <= c.duration {
                    let w = (now.text as NSString).size(withAttributes: nowAttrs).width
                    let x0 = min(max(c.overviewX(now.s), left), max(left, right - w))
                    sung = (x0, w)
                    row.removeAll { $0.x < x0 + w + 16 && x0 < $0.x + $0.width + 16 }
                }
            }
            let y = S.lyrics.minY + 26
            let attrs = c.textAttrs(color: Theme.lyricInk, size: 13.5, weight: .regular)
            for l in row { (l.line.text as NSString).draw(at: CGPoint(x: l.x, y: y), withAttributes: attrs) }
            if let now, let sung { (now.text as NSString).draw(at: CGPoint(x: sung.x, y: y), withAttributes: nowAttrs) }
        }

        guard ox >= left - 1, ox <= right + 1 else { return }
        ctx.setFillColor(Theme.playhead.cgColor)
        if S.isCompact {
            ctx.fill(CGRect(x: ox - 0.75, y: S.wave.minY - 2, width: 1.5, height: S.wave.height + 4))
        } else {
            ctx.fill(CGRect(x: ox - 0.75, y: S.wave.minY - 12, width: 1.5, height: S.wave.height + 30))
        }
    }
}
