import AfterTakeCore
import AppKit

/// 쉽게 다듬기's centre (2026-12-13): the whole song as one waveform on the white ground, nothing else to read.
/// No lane names, no 곡 전체 strip, no marker flags: a place to look at is a soft red band over its stretch with
/// two or three words above it, and the bars inside it in the same red (grey once it is finished). Under the
/// waveform, one quiet row of lyrics; the line being sung is in ink. The owner asked for exactly this much: the
/// waveform stays large in the middle ("가운데에 파형은 그래도 전체적으로 보여야지"), and nothing decorates it
/// ("오히려 정신없어 ; 깔끔해야지", no pen circles: "동그라미는 좀 요상해").
struct EasyStage {
    /// The side margins: the waveform does not touch the window's edge or the side panel's line.
    static let margin: CGFloat = 36
    static let barPitch: CGFloat = 4
    static let barWidth: CGFloat = 2

    /// The time labels' top.
    let rulerY: CGFloat
    /// Two rows for the places' labels, right over the waveform.
    let labels: CGRect
    let wave: CGRect
    let lyrics: CGRect

    init(bounds: CGRect, left: CGFloat, width: CGFloat) {
        let rulerH: CGFloat = 44, labelH: CGFloat = 46, lyricH: CGFloat = 60
        let room = bounds.height - rulerH - labelH - lyricH - 12
        let h = max(120, min(440, room))
        let top = rulerH + min(56, max(0, room - h) * 0.3)
        rulerY = 20
        labels = CGRect(x: left, y: top, width: width, height: labelH)
        wave = CGRect(x: left, y: labels.maxY, width: width, height: h)
        lyrics = CGRect(x: left, y: wave.maxY, width: width, height: lyricH)
    }
}

/// A place as it was last drawn: what a click on it opens.
struct EasyPlaceHit {
    let place: AppModel.EasyPlace
    let band: CGRect
    var label: CGRect
}

extension TimelineContentView {
    var easyStage: EasyStage { EasyStage(bounds: bounds, left: gutter, width: contentWidth) }

    /// The place that is open: the open marker, or the found place being heard.
    private func easyOpenPlace(_ places: [AppModel.EasyPlace], _ model: AppModel) -> String? {
        if let id = model.selectedMarkID { return "m-" + id }
        return places.first { p in
            guard let f = p.finding, let s = f.start else { return false }
            return model.isPlaying && model.isHearing(s, min(f.end ?? s, s + 6))
        }?.id
    }

    func drawEasy(_ ctx: CGContext, _ model: AppModel) {
        let S = easyStage
        ctx.setFillColor(Theme.canvas.cgColor)
        ctx.fill(bounds)
        let right = gutter + contentWidth
        drawEasyRuler(ctx, S, right: right)

        let places = model.easyPlaces
        let open = easyOpenPlace(places, model)
        // the bands, under the bars
        var hits: [EasyPlaceHit] = []
        for p in places {
            let a = x(p.start), b = x(p.end)
            guard b >= gutter - 20, a <= right + 20 else { continue }
            let w = max(14, b - a + 6), mid = (a + b) / 2
            let band = CGRect(x: mid - w / 2, y: S.wave.minY, width: w, height: S.wave.height)
            let strong = p.id == open, faded = open != nil && !strong
            let tone = p.done ? Theme.ink : Theme.markTone
            let alpha: CGFloat = p.done ? (faded ? 0.025 : 0.055) : strong ? 0.17 : faded ? 0.045 : 0.10
            ctx.setFillColor(tone.withAlphaComponent(alpha).cgColor)
            ctx.addPath(CGPath(roundedRect: band, cornerWidth: 7, cornerHeight: 7, transform: nil))
            ctx.fillPath()
            hits.append(EasyPlaceHit(place: p, band: band, label: .zero))
        }
        // the stretch being dragged: the same red as a place that is open
        var dragBand: CGRect?
        if let d = easyDrag {
            let a = max(gutter, x(d.lowerBound)), b = min(right, x(d.upperBound))
            let band = CGRect(x: a, y: S.wave.minY, width: max(2, b - a), height: S.wave.height)
            let r = min(7, band.width / 2)
            ctx.setFillColor(Theme.markTone.withAlphaComponent(0.17).cgColor)
            ctx.addPath(CGPath(roundedRect: band, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.fillPath()
            dragBand = band
        }

        // the song, as thin bars on a grid that starts at the song's start (so it scrolls without crawling)
        var bars: [(rect: CGRect, plain: Bool)] = []
        if let pk = model.peaks[0], let sr = model.player?.source(0)?.sampleRate, !pk.mins.isEmpty, pps > 0 {
            let pitch = EasyStage.barPitch
            let half = S.wave.height / 2 * 0.94 / CGFloat(max(pk.top, 1e-4))
            let perBar = Double(pitch) / pps
            let k0 = max(0, Int((viewStart / perBar).rounded(.down))), k1 = Int(((viewStart + Double(contentWidth) / pps) / perBar).rounded(.up))
            let blocks = Double(pk.blockSize) / sr
            if k1 >= k0 {
                for k in k0...k1 {
                    let t0 = Double(k) * perBar
                    guard t0 < duration else { break }
                    let px = x(t0)
                    guard px >= gutter - 0.5, px + EasyStage.barWidth <= right + 0.5 else { continue }
                    let i0 = min(pk.mins.count - 1, max(0, Int(t0 / blocks))), i1 = min(pk.mins.count - 1, max(i0, Int((t0 + perBar) / blocks)))
                    var amp: Float = 0
                    for i in i0...i1 { amp = max(amp, max(-pk.mins[i], pk.maxs[i])) }
                    let h = max(2, CGFloat(amp) * half * 2)
                    let r = CGRect(x: px, y: S.wave.midY - h / 2, width: EasyStage.barWidth, height: h)
                    // a bar belongs to a place while its middle is on the place's band
                    let tc = px + EasyStage.barWidth / 2
                    let hit = hits.last { $0.band.minX <= tc && tc <= $0.band.maxX }
                    var color = Theme.wave
                    var plain = true
                    if let hit {
                        let strong = hit.place.id == open, faded = open != nil && !strong
                        // a long place (a whole section said to be loud) keeps its bars: the band alone says where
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
                    ctx.setFillColor(color.cgColor)
                    ctx.addPath(CGPath(roundedRect: r, cornerWidth: 1, cornerHeight: 1, transform: nil))
                    ctx.fillPath()
                    bars.append((r, plain))
                }
            }
        } else if model.root != nil {
            drawText(String(localized: "오디오 읽는 중…"), at: CGPoint(x: gutter, y: S.wave.midY - 8), color: Theme.sub, size: 13)
        }
        easyBars = bars

        // the labels: the lower row first; one that would run into its neighbour goes up a row, or is left out
        var free: [CGFloat] = [-.infinity, -.infinity]
        for i in hits.indices {
            let p = hits[i].place
            let strong = p.id == open, faded = open != nil && !strong
            let color = (p.done ? Theme.sub : Theme.markTone).withAlphaComponent(faded ? 0.4 : 1)
            let attrs = textAttrs(color: color, size: 13, weight: .semibold, mono: true)
            let size = (p.label as NSString).size(withAttributes: attrs)
            let w = min(size.width, 150)
            let x0 = min(max(hits[i].band.midX - w / 2, gutter), right - w)
            guard x0 >= gutter - 1, hits[i].band.maxX >= gutter, hits[i].band.minX <= right else { continue }
            guard let row = [1, 0].first(where: { x0 >= free[$0] }) else { continue }
            let y = S.labels.minY + (row == 1 ? 24 : 3)
            let rect = CGRect(x: x0, y: y, width: w, height: size.height + 1)
            drawTruncated(p.label, in: rect, attrs: attrs)
            free[row] = rect.maxX + 12
            hits[i].label = rect.insetBy(dx: -4, dy: -3)
        }
        easyHits = hits
        // where the dragged stretch starts and ends, over whatever label is there
        if let d = easyDrag, let band = dragBand {
            let attrs = textAttrs(color: Theme.markTone, size: 13, weight: .semibold, mono: true)
            let text = "\(Fmt.clock(d.lowerBound))–\(Fmt.clock(d.upperBound))" as NSString
            let size = text.size(withAttributes: attrs)
            let x0 = min(max(band.midX - size.width / 2, gutter), right - size.width)
            let rect = CGRect(x: x0, y: S.labels.minY + 24, width: size.width, height: size.height + 1)
            ctx.setFillColor(Theme.canvas.cgColor)
            ctx.fill(rect.insetBy(dx: -6, dy: -2))
            text.draw(at: rect.origin, withAttributes: attrs)
        }
        easyLyricRow = easyLyricLayout(model, S, right: right)
    }

    /// The time, every so often: the song's start, round times, and its end at the right edge.
    private func drawEasyRuler(_ ctx: CGContext, _ S: EasyStage, right: CGFloat) {
        let attrs = textAttrs(color: Theme.sub, size: 12, mono: true)
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        let step = steps.first { $0 * pps >= 120 } ?? 600
        let visible = Double(contentWidth) / pps
        let endX = x(duration)
        let endText = Fmt.clock(duration) as NSString
        let endW = endText.size(withAttributes: attrs).width
        let showsEnd = endX <= right + 1 && endX >= gutter + endW
        if showsEnd { endText.draw(at: CGPoint(x: endX - endW, y: S.rulerY), withAttributes: attrs) }
        var tt = (viewStart / step).rounded(.up) * step
        while tt <= viewStart + visible + 1e-6, tt < duration {
            let text = Fmt.clock(tt) as NSString
            let w = text.size(withAttributes: attrs).width
            // the first label starts at the waveform's edge; the rest sit on their time
            let x0 = min(max(x(tt) - w / 2, gutter), right - w)
            if !showsEnd || x0 + w + 26 <= endX - endW { text.draw(at: CGPoint(x: x0, y: S.rulerY), withAttributes: attrs) }
            tt += step
        }
    }

    /// The lyric row: as many lines as fit side by side, each where it is sung.
    private func easyLyricLayout(_ model: AppModel, _ S: EasyStage, right: CGFloat) -> [(line: LineSpan, x: CGFloat, width: CGFloat)] {
        let attrs = textAttrs(color: Theme.lyricInk, size: 13.5, weight: .semibold)
        let v0 = viewStart, v1 = viewStart + Double(contentWidth) / pps
        var out: [(line: LineSpan, x: CGFloat, width: CGFloat)] = []
        var free: CGFloat = -.infinity
        for line in model.lineSpans where line.e >= v0 && line.s <= v1 && !line.text.isEmpty {
            let w: CGFloat
            if let cached = easyLyricWidths[line.text] { w = cached } else {
                w = (line.text as NSString).size(withAttributes: attrs).width
                easyLyricWidths[line.text] = w
            }
            let x0 = max(x(line.s), gutter)
            guard x0 >= free, x0 + w <= right else { continue }
            out.append((line, x0, w))
            free = x0 + w + 22
        }
        if easyLyricWidths.count > 2000 { easyLyricWidths = [:] }
        return out
    }

    /// The place under a point: its band, or its label.
    func easyPlace(at p: CGPoint) -> EasyPlaceHit? {
        easyHits.last { $0.label.contains(p) } ?? easyHits.last { $0.band.insetBy(dx: -3, dy: 0).contains(p) }
    }

    /// A place clicked: a marker opens, a found place is heard.
    func easyOpen(_ hit: EasyPlaceHit, _ model: AppModel) {
        if let id = hit.place.markID {
            model.easyOpen(id)
        } else if let f = hit.place.finding {
            model.listenFinding(f)
        }
    }
}

extension PlayheadOverlay {
    /// Over the easy side's waveform: the part already played in the stronger blue, the play line, and the lyric
    /// row (here, not in the content view: the line being sung changes as the song plays).
    func drawEasy(_ ctx: CGContext, _ c: TimelineContentView, _ model: AppModel) {
        let S = c.easyStage
        let right = c.gutter + c.contentWidth
        let x = c.x(model.cursor)
        if x > c.gutter {
            ctx.setFillColor(Theme.waveNow.cgColor)
            for b in c.easyBars where b.plain && b.rect.midX <= x {
                ctx.addPath(CGPath(roundedRect: b.rect, cornerWidth: 1, cornerHeight: 1, transform: nil))
            }
            ctx.fillPath()
        }
        // lyrics: the stable row, with the line being sung in ink; a sung line the row had no room for takes the
        // place of the ones it overlaps while it is sung
        let now = model.lineSpan(at: model.cursor)
        var row = c.easyLyricRow
        var sung: (x: CGFloat, width: CGFloat)?
        let nowAttrs = c.textAttrs(color: Theme.ink, size: 13.5, weight: .semibold)
        if let now, !now.text.isEmpty {
            if let i = row.firstIndex(where: { $0.line.index == now.index }) {
                sung = (row[i].x, row[i].width)
                row.remove(at: i)
            } else if now.e >= c.t(c.gutter), now.s <= c.t(right) {
                let w = (now.text as NSString).size(withAttributes: nowAttrs).width
                let x0 = min(max(c.x(now.s), c.gutter), max(c.gutter, right - w))
                sung = (x0, w)
                row.removeAll { $0.x < x0 + w + 16 && x0 < $0.x + $0.width + 16 }
            }
        }
        let y = S.lyrics.minY + 26
        let attrs = c.textAttrs(color: Theme.lyricInk, size: 13.5, weight: .regular)
        for l in row { (l.line.text as NSString).draw(at: CGPoint(x: l.x, y: y), withAttributes: attrs) }
        if let now, let sung { (now.text as NSString).draw(at: CGPoint(x: sung.x, y: y), withAttributes: nowAttrs) }

        guard x >= c.gutter - 1, x <= right + 1 else { return }
        ctx.setFillColor(Theme.playhead.cgColor)
        ctx.fill(CGRect(x: x - 0.75, y: S.wave.minY - 12, width: 1.5, height: S.wave.height + 30))
    }
}
