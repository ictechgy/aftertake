import AppKit
import SwiftUI

// MARK: - Bodymovin shape compositions

struct LottieAnimation: Decodable {
    struct Marker: Decodable {
        let tm: Double
        let cm: String
        let dr: Double?
    }

    let frameRate, inPoint, outPoint, width, height: Double
    let layers: [LottieLayer]
    let markers: [Marker]
    fileprivate let parents: [Int: LottieLayer]

    var duration: Double { (outPoint - inPoint) / max(frameRate, 1) }
    var heroFrame: Double {
        markers.first { $0.cm == "hero" }?.tm ?? inPoint + (outPoint - inPoint) * 0.65
    }

    private enum CodingKeys: String, CodingKey { case fr, ip, op, w, h, layers, markers }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        frameRate = try data.decode(Double.self, forKey: .fr)
        inPoint = try data.decode(Double.self, forKey: .ip)
        outPoint = try data.decode(Double.self, forKey: .op)
        width = try data.decode(Double.self, forKey: .w)
        height = try data.decode(Double.self, forKey: .h)
        layers = try data.decode([LottieLayer].self, forKey: .layers)
        markers = try data.decodeIfPresent([Marker].self, forKey: .markers) ?? []
        parents = Dictionary(layers.compactMap { layer in layer.ind.map { ($0, layer) } },
                             uniquingKeysWith: { first, _ in first })
    }

    static func decode(data: Data) throws -> LottieAnimation {
        try JSONDecoder().decode(Self.self, from: data)
    }

    static func load(name: String) -> LottieAnimation? {
        guard let file = Paths.resourceFileURL("Lottie/\(name).json") else { return nil }
        return try? decode(data: Data(contentsOf: file))
    }

    func frame(elapsed: TimeInterval, speed: Double) -> Double {
        let span = outPoint - inPoint
        let frames = elapsed * speed * frameRate
        guard span.isFinite, span > 0, frames.isFinite else { return inPoint }
        let offset = frames.truncatingRemainder(dividingBy: span)
        return inPoint + (offset < 0 ? offset + span : offset)
    }
}

struct LottieLayer: Decodable {
    let ty: Int
    let nm: String?
    let ind, parent: Int?
    let ip, op, st: Double?
    let hd: Bool?
    fileprivate let ks: LottieTransform?
    fileprivate let shapes: [LottieShape]?
}

// MARK: - Keyframes

protocol LottieSample: Decodable {
    func interpolated(to end: Self, progress: (Int) -> Double) -> Self
}

/// A scalar and a single-element vector are interchangeable in Bodymovin keyframes.
struct LottieVector: LottieSample {
    let values: [Double]

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Double.self) {
            values = [number]
        } else {
            values = try value.decode([Double].self)
        }
    }

    private init(_ values: [Double]) { self.values = values }

    func interpolated(to end: Self, progress: (Int) -> Double) -> Self {
        LottieVector(values.enumerated().map { index, start in
            guard index < end.values.count else { return start }
            let value = start + (end.values[index] - start) * progress(index)
            return value.isFinite ? value : start
        })
    }

    func component(_ index: Int) -> Double {
        values.indices.contains(index) ? values[index] : values.first ?? 0
    }
}

private struct TimingHandle: Decodable {
    let x, y: LottieVector

    // Solve x(t) = time within the bracket. Flat tangents fall back to bisection.
    func ease(_ time: Double, incoming: TimingHandle, component: Int) -> Double {
        let x1 = x.component(component).unit, x2 = incoming.x.component(component).unit
        let y1 = y.component(component), y2 = incoming.y.component(component)
        func cubic(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
        }
        var t = time, low = 0.0, high = 1.0
        for _ in 0..<24 {
            let error = cubic(t, x1, x2) - time
            if abs(error) < 1e-8 { break }
            if error > 0 { high = t } else { low = t }
            let u = 1 - t
            let slope = 3 * (u * u * x1 + 2 * u * t * (x2 - x1) + t * t * (1 - x2))
            let next = slope > 1e-8 ? t - error / slope : low
            t = next > low && next < high ? next : (low + high) / 2
        }
        return cubic(t, y1, y2).unit
    }
}

struct LottieTrack<Value: LottieSample>: Decodable {
    private struct Keyframe: Decodable {
        let t: Double
        let s, e: Value?
        let o, i: TimingHandle?
        let h: Int?
    }

    private let fixed: Value?
    private let frames: [Keyframe]
    private enum CodingKeys: String, CodingKey { case a, k }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        let animated = try data.decodeIfPresent(Int.self, forKey: .a)
        if animated != 1, let value = try? data.decode(Value.self, forKey: .k) {
            fixed = value
            frames = []
        } else {
            fixed = nil
            frames = try data.decode([Keyframe].self, forKey: .k)
        }
    }

    func value(at frame: Double) -> Value? {
        guard !frames.isEmpty else { return fixed }
        guard let index = frames.lastIndex(where: { $0.t <= frame }) else { return frames[0].s }
        let key = frames[index]
        // Some exports use a terminal timestamp without a value.
        guard let start = key.s else {
            guard index > 0 else { return nil }
            return frames[index - 1].e ?? frames[index - 1].s
        }
        guard key.h != 1, index + 1 < frames.count, frame > key.t else { return start }
        let next = frames[index + 1]
        guard next.t > key.t, let end = key.e ?? next.s else { return start }
        let time = ((frame - key.t) / (next.t - key.t)).unit
        return start.interpolated(to: end) { component in
            guard let outgoing = key.o, let incoming = key.i else { return time }
            return outgoing.ease(time, incoming: incoming, component: component)
        }
    }
}

private extension Double {
    var unit: Double { isFinite ? min(1, max(0, self)) : 0 }
}

typealias LottieValue = LottieTrack<LottieVector>

private extension LottieTrack where Value == LottieVector {
    func scalar(_ frame: Double) -> Double? { value(at: frame)?.values.first }

    func point(_ frame: Double) -> CGPoint? {
        guard let numbers = value(at: frame)?.values, numbers.count >= 2 else { return nil }
        return CGPoint(x: numbers[0], y: numbers[1])
    }
}

private struct LottieTransform: Decodable {
    let a, p, s, r, o: LottieValue?

    func matrix(at frame: Double) -> CGAffineTransform {
        let anchor = a?.point(frame) ?? .zero
        let position = p?.point(frame) ?? .zero
        let scale = s?.point(frame) ?? CGPoint(x: 100, y: 100)
        let angle = (r?.scalar(frame) ?? 0) * (.pi / 180)
        return CGAffineTransform(translationX: position.x, y: position.y)
            .rotated(by: angle)
            .scaledBy(x: scale.x / 100, y: scale.y / 100)
            .translatedBy(x: -anchor.x, y: -anchor.y)
    }
}

private struct Box: Decodable {
    let p, s, r: LottieValue?
    let d: Int?
}

private struct Paint: Decodable {
    struct Dash: Decodable {
        let n: String
        let v: LottieValue
    }

    let nm: String?
    let c, o, w: LottieValue?
    let r, lc, lj: Int?
    let d: [Dash]?
}

private struct Trim: Decodable {
    let s, e, o: LottieValue?
    let m: Int?
}

private enum LottieShape: Decodable {
    case group([LottieShape])
    case box(Box, ellipse: Bool), path(LottieTrack<BezierData>)
    case trim(Trim), paint(Paint, stroke: Bool), transform(LottieTransform)
    case ignored

    private enum CodingKeys: String, CodingKey { case ty, it, ks, hd }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        if try data.decodeIfPresent(Bool.self, forKey: .hd) == true {
            self = .ignored
            return
        }
        switch try data.decode(String.self, forKey: .ty) {
        case "gr": self = .group(try data.decode([LottieShape].self, forKey: .it))
        case "rc": self = .box(try Box(from: decoder), ellipse: false)
        case "el": self = .box(try Box(from: decoder), ellipse: true)
        case "sh": self = .path(try data.decode(LottieTrack<BezierData>.self, forKey: .ks))
        case "tm": self = .trim(try Trim(from: decoder))
        case "fl": self = .paint(try Paint(from: decoder), stroke: false)
        case "st": self = .paint(try Paint(from: decoder), stroke: true)
        case "tr": self = .transform(try LottieTransform(from: decoder))
        default: self = .ignored
        }
    }
}

// MARK: - Cubic geometry

private extension CGPoint {
    func toward(_ end: CGPoint, _ fraction: CGFloat) -> CGPoint {
        CGPoint(x: x + (end.x - x) * fraction, y: y + (end.y - y) * fraction)
    }

    func adding(_ delta: CGPoint) -> CGPoint { CGPoint(x: x + delta.x, y: y + delta.y) }
    func distance(to end: CGPoint) -> CGFloat { hypot(end.x - x, end.y - y) }
    var finite: Bool { x.isFinite && y.isFinite }
}

/// Bodymovin stores incoming and outgoing handles relative to each vertex.
private struct BezierData: LottieSample {
    let c: Bool
    let v, i, o: [CGPoint]

    private enum CodingKeys: String, CodingKey { case c, v, i, o }

    init(from decoder: Decoder) throws {
        // Keyframes can wrap a single shape in an array.
        if var array = try? decoder.unkeyedContainer() {
            self = try array.decode(Self.self)
            return
        }
        let data = try decoder.container(keyedBy: CodingKeys.self)
        c = try data.decodeIfPresent(Bool.self, forKey: .c) ?? false
        v = try data.decode([CGPoint].self, forKey: .v)
        i = try data.decode([CGPoint].self, forKey: .i)
        o = try data.decode([CGPoint].self, forKey: .o)
    }

    private init(closed: Bool, vertices: [CGPoint], incoming: [CGPoint], outgoing: [CGPoint]) {
        c = closed
        v = vertices
        i = incoming
        o = outgoing
    }

    func interpolated(to end: Self, progress: (Int) -> Double) -> Self {
        guard v.count == end.v.count, i.count == end.i.count, o.count == end.o.count else { return self }
        let t = progress(0)
        func blend(_ a: [CGPoint], _ b: [CGPoint]) -> [CGPoint] {
            zip(a, b).map { $0.toward($1, t) }
        }
        return Self(closed: c, vertices: blend(v, end.v), incoming: blend(i, end.i), outgoing: blend(o, end.o))
    }

    func outline(index: Int) -> Outline? {
        guard v.count >= 2, i.count == v.count, o.count == v.count else { return nil }
        let segments = (0..<(c ? v.count : v.count - 1)).map { j in
            let next = (j + 1) % v.count
            return Cubic(v[j], v[j].adding(o[j]), v[next].adding(i[next]), v[next])
        }
        return Outline(index: index, segments: segments, closed: c)
    }
}

private struct Cubic {
    let a, b, c, d: CGPoint

    init(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
    }

    static func line(_ a: CGPoint, _ d: CGPoint) -> Cubic { Cubic(a, a, d, d) }
    var isLine: Bool { a == b && c == d }
    var finite: Bool { a.finite && b.finite && c.finite && d.finite }

    // de Casteljau keeps the exact control points on both sides of a cut.
    func split(_ t: CGFloat) -> (Cubic, Cubic) {
        let ab = a.toward(b, t), bc = b.toward(c, t), cd = c.toward(d, t)
        let left = ab.toward(bc, t), right = bc.toward(cd, t)
        let point = left.toward(right, t)
        return (Cubic(a, ab, left, point), Cubic(point, right, cd, d))
    }

    func length(depth: Int = 0) -> CGFloat {
        let chord = a.distance(to: d)
        if isLine { return chord }
        let polygon = a.distance(to: b) + b.distance(to: c) + c.distance(to: d)
        guard polygon.isFinite else { return 0 }
        if depth >= 12 || polygon - chord < 0.001 { return (polygon + chord) / 2 }
        let (left, right) = split(0.5)
        return left.length(depth: depth + 1) + right.length(depth: depth + 1)
    }

    func slice(from start: CGFloat, to end: CGFloat, length: CGFloat) -> Cubic {
        if start <= 0 && end >= length { return self }
        if isLine { return .line(a.toward(d, start / length), a.toward(d, end / length)) }

        // Bisect by distance, not parameter. Even collinear handles can have nonuniform speed.
        func parameter(_ distance: CGFloat) -> CGFloat {
            if distance <= 0 { return 0 }
            if distance >= length { return 1 }
            var segment = self, remaining = distance, t: CGFloat = 0, step: CGFloat = 0.5
            for _ in 0..<20 {
                let (left, right) = segment.split(0.5)
                let leftLength = left.length()
                if remaining < leftLength {
                    segment = left
                } else {
                    remaining -= leftLength
                    segment = right
                    t += step
                }
                step *= 0.5
            }
            return t + step
        }
        let upper = parameter(end)
        return split(upper).0.split(parameter(start) / upper).1
    }
}

private struct Outline {
    // Retain the source item so each paint sees only the geometry above it.
    let index: Int
    let segments: [Cubic]
    let closed: Bool

    func append(to path: CGMutablePath) {
        guard let first = segments.first, segments.allSatisfy(\.finite) else { return }
        path.move(to: first.a)
        for segment in segments {
            if segment.isLine {
                path.addLine(to: segment.d)
            } else {
                path.addCurve(to: segment.d, control1: segment.b, control2: segment.c)
            }
        }
        if closed { path.closeSubpath() }
    }
}

private extension Box {
    func outline(index: Int, frame: Double, ellipse: Bool) -> Outline? {
        guard let size = s?.point(frame), size.x > 0, size.y > 0 else { return nil }
        let center = p?.point(frame) ?? .zero
        let x = size.x / 2, y = size.y / 2
        let radius = min(x, y, max(0, r?.scalar(frame) ?? 0))
        let rx = ellipse ? x : radius, ry = ellipse ? y : radius
        let dx = rx * 0.5519, dy = ry * 0.5519
        func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint { CGPoint(x: center.x + u, y: center.y + v) }

        // Lottie ellipses start at twelve o'clock. Rectangles start on the right edge.
        var segments: [Cubic] = []
        func side(_ start: CGPoint, _ end: CGPoint, _ corner: Cubic) {
            if start != end { segments.append(.line(start, end)) }
            if rx > 0 { segments.append(corner) }
        }
        side(pt(x, -y + ry), pt(x, y - ry),
             Cubic(pt(x, y - ry), pt(x, y - ry + dy), pt(x - rx + dx, y), pt(x - rx, y)))
        side(pt(x - rx, y), pt(-x + rx, y),
             Cubic(pt(-x + rx, y), pt(-x + rx - dx, y), pt(-x, y - ry + dy), pt(-x, y - ry)))
        side(pt(-x, y - ry), pt(-x, -y + ry),
             Cubic(pt(-x, -y + ry), pt(-x, -y + ry - dy), pt(-x + rx - dx, -y), pt(-x + rx, -y)))
        side(pt(-x + rx, -y), pt(x - rx, -y),
             Cubic(pt(x - rx, -y), pt(x - rx + dx, -y), pt(x, -y + ry - dy), pt(x, -y + ry)))
        if ellipse { segments.insert(segments.removeLast(), at: 0) }
        if d == 3 { segments = segments.reversed().map { Cubic($0.d, $0.c, $0.b, $0.a) } }
        return Outline(index: index, segments: segments, closed: true)
    }
}

// MARK: - Trim paths

private extension Trim {
    func apply(to paths: [Outline], frame: Double) -> [Outline] {
        let start = ((s?.scalar(frame) ?? 0) / 100).unit
        let end = ((e?.scalar(frame) ?? 100) / 100).unit
        let span = abs(end - start)
        if span == 1 { return paths }
        if span == 0 { return [] }
        let offset = (o?.scalar(frame) ?? 0) / 360
        let lower = min(start, end) + offset
        let from = lower - floor(lower)
        let to = from + span
        let ranges = to > 1 ? [from...1, 0...(to - 1)] : [from...to]

        // Simultaneous trims repeat the interval per contour. Individual trims
        // place all contours end-to-end on a single length axis.
        let lengths = paths.map { $0.segments.map { $0.length() } }
        let totals = lengths.map { $0.reduce(0, +) }
        let combined = totals.reduce(0, +)
        guard combined.isFinite, combined > 0 else { return [] }
        var result: [Outline] = []
        var origin: CGFloat = 0
        for (index, path) in paths.enumerated() {
            let length = totals[index]
            let extent = m == 2 ? combined : length
            defer { if m == 2 { origin += length } }
            guard length > 0 else { continue }
            var pieces: [[Cubic]] = []
            for range in ranges {
                let lo = max(0, range.lowerBound * extent - origin)
                let hi = min(length, range.upperBound * extent - origin)
                guard hi > lo else { continue }
                if lo == 0 && hi == length {
                    result.append(path)
                    continue
                }
                var position: CGFloat = 0
                var curves: [Cubic] = []
                for (segment, distance) in zip(path.segments, lengths[index]) {
                    let a = max(0, lo - position), b = min(distance, hi - position)
                    if b > a { curves.append(segment.slice(from: a, to: b, length: distance)) }
                    position += distance
                    if position >= hi { break }
                }
                if !curves.isEmpty { pieces.append(curves) }
            }
            // Join a closed path across its seam so the stroke has no extra caps there.
            if path.closed && pieces.count == 2 { pieces = [pieces[0] + pieces[1]] }
            for piece in pieces { result.append(Outline(index: path.index, segments: piece, closed: false)) }
        }
        return result
    }
}

// MARK: - Core Graphics

enum LottieRenderer {
    private static let tokens: [String: NSColor] = [
        "@canvas": Theme.canvas, "@surface": Theme.surface, "@lane": Theme.lane, "@well": Theme.well,
        "@hairline": Theme.hairline, "@edge": Theme.edge, "@ink": Theme.ink, "@primaryInk": Theme.primaryInk,
        "@sub": Theme.sub, "@faint": Theme.faint, "@wave": Theme.wave, "@waveNow": Theme.waveNow,
        "@waveFill": Theme.waveFill, "@waveEdge": Theme.waveEdge, "@markTone": Theme.markTone,
        "@markInk": Theme.markInk, "@dim": Theme.dim, "@hud": Theme.hud, "@hudInk": Theme.hudInk,
        "@specLabel": Theme.specLabel, "@specBg": Theme.specBg,
        "@specLow": Theme.specLow, "@specMid": Theme.specMid, "@specHot": Theme.specHot,
    ]

    private static let lightColors = palette(dark: false)
    private static let darkColors = palette(dark: true)

    private static func palette(dark: Bool) -> [String: CGColor] {
        var colors: [String: CGColor] = [:]
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            colors = tokens.compactMapValues { $0.usingColorSpace(.sRGB)?.cgColor }
        }
        return colors
    }

    static func resolveColor(token: String?, fallbackRGBA: [Double], dark: Bool) -> CGColor {
        if let token, let color = (dark ? darkColors : lightColors)[token] { return color }
        func channel(_ index: Int, default value: Double = 0) -> CGFloat {
            fallbackRGBA.indices.contains(index) ? fallbackRGBA[index].unit : value
        }
        return CGColor(srgbRed: channel(0), green: channel(1), blue: channel(2), alpha: channel(3, default: 1))
    }

    /// The caller supplies a top-left origin with y increasing down, as in SwiftUI Canvas.
    static func draw(_ animation: LottieAnimation, frame: Double, in ctx: CGContext, rect: CGRect, dark: Bool) {
        guard frame.isFinite, animation.width > 0, animation.height > 0,
              rect.size.width > 0, rect.size.height > 0, rect.midX.isFinite, rect.midY.isFinite else { return }
        let scale = min(rect.width / animation.width, rect.height / animation.height)
        guard scale.isFinite, scale > 0 else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: rect.midX - animation.width * scale / 2, y: rect.midY - animation.height * scale / 2)
        ctx.scaleBy(x: scale, y: scale)
        ctx.clip(to: CGRect(x: 0, y: 0, width: animation.width, height: animation.height))

        for layer in animation.layers.reversed() where layer.ty == 4 && layer.hd != true {
            guard frame >= (layer.ip ?? animation.inPoint), frame < (layer.op ?? animation.outPoint),
                  let shapes = layer.shapes else { continue }
            let local = frame - (layer.st ?? 0)
            var matrix = layer.ks?.matrix(at: local) ?? .identity
            // Parents (including nulls) contribute their transform, not their own paint or visibility.
            var parent = layer.parent
            var visited = Set<Int>()
            if let id = layer.ind { visited.insert(id) }
            while let id = parent, visited.insert(id).inserted, let ancestor = animation.parents[id] {
                if let transform = ancestor.ks {
                    matrix = matrix.concatenating(transform.matrix(at: frame - (ancestor.st ?? 0)))
                }
                parent = ancestor.parent
            }
            composite(in: ctx, matrix: matrix, opacity: layer.ks?.o?.scalar(local)) {
                drawItems(shapes, frame: local, in: ctx, dark: dark)
            }
        }
    }

    private static func composite(in ctx: CGContext, matrix: CGAffineTransform, opacity: Double?, draw: () -> Void) {
        let alpha = ((opacity ?? 100) / 100).unit
        let determinant = matrix.a * matrix.d - matrix.b * matrix.c
        guard alpha > 0, matrix.tx.isFinite, matrix.ty.isFinite, determinant.isFinite, determinant != 0 else { return }
        ctx.saveGState()
        ctx.concatenate(matrix)
        if alpha < 1 {
            ctx.setAlpha(alpha)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        draw()
        if alpha < 1 { ctx.endTransparencyLayer() }
        ctx.restoreGState()
    }

    private static func drawItems(_ items: [LottieShape], frame: Double, in ctx: CGContext, dark: Bool) {
        var transform: LottieTransform?
        var paths: [Outline] = []
        // Collect local geometry before painting. A trim can also follow the stroke in the export.
        for (index, item) in items.enumerated() {
            switch item {
            case .box(let box, let ellipse):
                if let path = box.outline(index: index, frame: frame, ellipse: ellipse) { paths.append(path) }
            case .path(let track):
                if let path = track.value(at: frame)?.outline(index: index) { paths.append(path) }
            case .trim(let trim): paths = trim.apply(to: paths, frame: frame)
            case .transform(let tr): transform = tr
            default: break
            }
        }
        composite(in: ctx, matrix: transform?.matrix(at: frame) ?? .identity, opacity: transform?.o?.scalar(frame)) {
            for index in items.indices.reversed() {
                switch items[index] {
                case .group(let children):
                    drawItems(children, frame: frame, in: ctx, dark: dark)
                case .paint(let paint, let stroke):
                    let path = CGMutablePath()
                    for outline in paths where outline.index < index { outline.append(to: path) }
                    guard !path.isEmpty else { continue }
                    apply(paint, to: path, stroke: stroke, frame: frame, in: ctx, dark: dark)
                default: break
                }
            }
        }
    }

    private static func apply(_ paint: Paint, to path: CGPath, stroke: Bool, frame: Double, in ctx: CGContext, dark: Bool) {
        let opacity = ((paint.o?.scalar(frame) ?? 100) / 100).unit
        guard opacity > 0 else { return }
        let color = resolveColor(token: paint.nm, fallbackRGBA: paint.c?.value(at: frame)?.values ?? [], dark: dark)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setAlpha(opacity)
        if stroke {
            let width = paint.w?.scalar(frame) ?? 1
            guard width.isFinite, width > 0 else { return }
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.setLineCap(paint.lc == 2 ? .round : paint.lc == 3 ? .square : .butt)
            ctx.setLineJoin(paint.lj == 2 ? .round : paint.lj == 3 ? .bevel : .miter)
            var dash: [CGFloat] = []
            var phase: CGFloat = 0
            for entry in paint.d ?? [] {
                guard let value = entry.v.scalar(frame), value.isFinite else { continue }
                if entry.n == "o" { phase = value }
                if entry.n == "d" || entry.n == "g" { dash.append(max(0, value)) }
            }
            if dash.contains(where: { $0 > 0 }) { ctx.setLineDash(phase: phase, lengths: dash) }
            ctx.addPath(path)
            ctx.strokePath()
        } else {
            ctx.setFillColor(color)
            ctx.addPath(path)
            ctx.fillPath(using: paint.r == 2 ? .evenOdd : .winding)
        }
    }

    private static func bitmap(_ animation: LottieAnimation, frame: Double, width: Int, height: Int, dark: Bool) -> CGContext? {
        guard width > 0, height > 0, width <= Int.max / 4 / height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                      CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.clear(bounds)
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        draw(animation, frame: frame, in: ctx, rect: bounds, dark: dark)
        return ctx
    }

    static func renderImage(_ animation: LottieAnimation, frame: Double, size: CGSize, dark: Bool,
                            scale: CGFloat = 2.0) -> NSImage {
        guard scale > 0, let width = Int(exactly: (size.width * scale).rounded()),
              let height = Int(exactly: (size.height * scale).rounded()),
              let image = bitmap(animation, frame: frame, width: width, height: height, dark: dark)?.makeImage()
        else { return NSImage(size: .zero) }
        return NSImage(cgImage: image, size: size)
    }

    /// Tightly packed, premultiplied sRGB pixels in top-to-bottom row order.
    static func renderRGBA(_ animation: LottieAnimation, frame: Double, width: Int, height: Int, dark: Bool) -> [UInt8] {
        guard let ctx = bitmap(animation, frame: frame, width: width, height: height, dark: dark),
              let data = ctx.data else { return [] }
        return withExtendedLifetime(ctx) {
            Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: ctx.bytesPerRow * height))
        }
    }
}

// MARK: - SwiftUI playback

@MainActor
enum LottieCache {
    private static var animations: [String: LottieAnimation] = [:]

    static func animation(named name: String) -> LottieAnimation? {
        if let animation = animations[name] { return animation }
        let animation = LottieAnimation.load(name: name)
        animations[name] = animation
        return animation
    }
}

struct LottieView: View {
    let name: String
    var playing: Bool = true
    var speed: Double = 1.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var startDate: Date = .now

    var body: some View {
        let paused = reduceMotion || !playing
        let dark = colorScheme == .dark
        Group {
            if let animation = LottieCache.animation(named: name) {
                TimelineView(.animation(paused: paused)) { timeline in
                    let elapsed = timeline.date.timeIntervalSince(startDate)
                    let frame = paused ? animation.heroFrame : animation.frame(elapsed: elapsed, speed: speed)
                    Canvas { ctx, size in
                        ctx.withCGContext { cg in
                            LottieRenderer.draw(animation, frame: frame, in: cg,
                                                rect: CGRect(origin: .zero, size: size), dark: dark)
                        }
                    }
                }
            }
        }
        .onChange(of: name) { startDate = .now }
        .accessibilityHidden(true)
    }
}
