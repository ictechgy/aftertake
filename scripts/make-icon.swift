// Draws AfterTake's app icon and writes app/Resources/AppIcon.icns (scripts/build-app.sh puts it in the app).
// The picture is the app in one glance: a song's waveform, one marked spot on it (a marker, as on the timeline's
// ruler) and that spot fixed (green, the app's colour for a fixed sound), on the app's graphite.
// Reviewed 2026-11-22 by Codex, Grok and Antigravity: the dark plate; fewer, bolder bars; the spot in the middle;
// a DAW-style marker flag (a map pin read as Maps, a numbered circle as an unread badge); a continuous corner;
// a simpler drawing for 16 and 32 px.
// Usage: swift scripts/make-icon.swift                     → app/Resources/AppIcon.icns
//        swift scripts/make-icon.swift <out.png> [size]    → one PNG, for looking at it
import AppKit

let args = CommandLine.arguments
let previewPath = args.count > 1 ? args[1] : nil
let previewSize = args.count > 2 ? Int(args[2]) ?? 1024 : 1024
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func gradient(_ ctx: CGContext, _ colors: [CGColor], from top: CGFloat, to bottom: CGFloat, x: CGFloat = 512) {
    let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: CGPoint(x: x, y: top), end: CGPoint(x: x, y: bottom),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// The plate: Apple's 824 pt squircle in a 1024 canvas, drawn as a superellipse (|x|^5 + |y|^5 = 1), so the
/// corner turns into the sides without the kink a circular corner has.
func plate() -> CGPath {
    let p = CGMutablePath(), c: CGFloat = 512, a: CGFloat = 412, n: CGFloat = 5
    for i in 0..<720 {
        let t = CGFloat(i) / 720 * 2 * .pi
        let ct = cos(t), st = sin(t)
        let x = c + a * (ct < 0 ? -1 : 1) * pow(abs(ct), 2 / n)
        let y = c + a * (st < 0 ? -1 : 1) * pow(abs(st), 2 / n)
        if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
    }
    p.closeSubpath()
    return p
}

/// The marker: a flag with a flat top and a point at the bottom (a timeline marker, not a map pin).
func flag(centre x: CGFloat, top: CGFloat, width w: CGFloat, body: CGFloat, point: CGFloat) -> CGPath {
    let r: CGFloat = w * 0.2, l = x - w / 2, rt = x + w / 2, shoulder = top - body, tip = shoulder - point
    let p = CGMutablePath()
    p.move(to: CGPoint(x: x, y: tip + 3))
    p.addQuadCurve(to: CGPoint(x: x - 6, y: tip + 9), control: CGPoint(x: x - 2, y: tip))   // a rounded point
    p.addLine(to: CGPoint(x: l + 4, y: shoulder + 6))
    p.addQuadCurve(to: CGPoint(x: l, y: shoulder + 16), control: CGPoint(x: l, y: shoulder + 8))
    p.addLine(to: CGPoint(x: l, y: top - r))
    p.addQuadCurve(to: CGPoint(x: l + r, y: top), control: CGPoint(x: l, y: top))
    p.addLine(to: CGPoint(x: rt - r, y: top))
    p.addQuadCurve(to: CGPoint(x: rt, y: top - r), control: CGPoint(x: rt, y: top))
    p.addLine(to: CGPoint(x: rt, y: shoulder + 16))
    p.addQuadCurve(to: CGPoint(x: rt - 4, y: shoulder + 6), control: CGPoint(x: rt, y: shoulder + 8))
    p.addLine(to: CGPoint(x: x + 6, y: tip + 9))
    p.addQuadCurve(to: CGPoint(x: x, y: tip + 3), control: CGPoint(x: x + 2, y: tip))
    p.closeSubpath()
    return p
}

struct Layout {
    let heights: [CGFloat]; let fixed: ClosedRange<Int>
    let barW: CGFloat; let gap: CGFloat; let maxH: CGFloat; let midY: CGFloat
    let flagW: CGFloat; let flagBody: CGFloat; let flagPoint: CGFloat
    let details: Bool   // highlights, the band's edge and shadows: only where there are pixels for them
}

// 13 bars with the three in the middle fixed (calmer); tall neighbours make the calm spot read
let large = Layout(heights: [0.26, 0.48, 0.70, 0.56, 0.94, 0.40, 0.48, 0.40, 0.90, 0.60, 0.76, 0.46, 0.26],
                   fixed: 5...7, barW: 32, gap: 18, maxH: 340, midY: 452,
                   flagW: 112, flagBody: 76, flagPoint: 46, details: true)
// 16 and 32 px: seven bars, one fixed, a bigger flag
let small = Layout(heights: [0.36, 0.70, 0.94, 0.42, 0.90, 0.66, 0.34],
                   fixed: 3...3, barW: 66, gap: 34, maxH: 380, midY: 446,
                   flagW: 150, flagBody: 96, flagPoint: 56, details: false)

func draw(size: Int) -> CGImage {
    let L = size <= 32 ? small : large
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    ctx.interpolationQuality = .high
    let shape = plate()

    // shadow: a soft ambient one and a tight contact one, inside the canvas margin
    for (dy, blur, a) in [(CGFloat(-10), CGFloat(26), CGFloat(0.30)), (-2, 4, 0.16)] {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: dy), blur: blur, color: rgb(0x000000, a))
        ctx.addPath(shape)
        ctx.setFillColor(rgb(0x1A1B1E))
        ctx.fillPath()
        ctx.restoreGState()
    }
    // the plate: graphite, lit from above
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    gradient(ctx, [rgb(0x383A42), rgb(0x1E1F23), rgb(0x141517)], from: 924, to: 100)
    if L.details {
        let sheen = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.07), rgb(0xFFFFFF, 0)] as CFArray, locations: nil)!
        ctx.drawRadialGradient(sheen, startCenter: CGPoint(x: 512, y: 880), startRadius: 0,
                               endCenter: CGPoint(x: 512, y: 880), endRadius: 520, options: [])
    }
    // an inner edge, brighter at the top: drawn inside the plate (the clip keeps it from bleeding out)
    ctx.addPath(shape)
    ctx.setLineWidth(L.details ? 6 : 10)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    gradient(ctx, [rgb(0xFFFFFF, 0.20), rgb(0xFFFFFF, 0.05), rgb(0xFFFFFF, 0.02)], from: 924, to: 100)
    ctx.restoreGState()

    // the waveform
    let n = L.heights.count
    let total = CGFloat(n) * L.barW + CGFloat(n - 1) * L.gap
    let x0 = 512 - total / 2
    func barX(_ i: Int) -> CGFloat { x0 + CGFloat(i) * (L.barW + L.gap) }

    // the marked spot: a band behind the fixed bars, a little taller than the loudest bar
    let pad: CGFloat = L.details ? 15 : 20
    let left = barX(L.fixed.lowerBound) - pad
    let band = CGRect(x: left, y: L.midY - L.maxH / 2 - 8,
                      width: barX(L.fixed.upperBound) + L.barW + pad - left, height: L.maxH + 16)
    let corner: CGFloat = L.details ? 24 : 40
    let bandPath = CGPath(roundedRect: band, cornerWidth: corner, cornerHeight: corner, transform: nil)
    ctx.saveGState()
    ctx.addPath(bandPath)
    ctx.clip()
    gradient(ctx, [rgb(0x66B78D, 0.30), rgb(0x66B78D, 0.16)], from: band.maxY, to: band.minY)
    if L.details {   // its edge, inside the band
        ctx.addPath(bandPath)
        ctx.setLineWidth(4)
        ctx.setStrokeColor(rgb(0x8EDDB2, 0.38))
        ctx.strokePath()
    }
    ctx.restoreGState()

    for (i, h) in L.heights.enumerated() {
        let bh = max(L.barW, h * L.maxH)
        let bar = CGRect(x: barX(i), y: L.midY - bh / 2, width: L.barW, height: bh)
        let path = CGPath(roundedRect: bar, cornerWidth: L.barW / 2, cornerHeight: L.barW / 2, transform: nil)
        if L.details {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 10, color: rgb(0x000000, 0.32))
            ctx.addPath(path)
            ctx.setFillColor(rgb(0x000000))
            ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let fixed = L.fixed.contains(i)
        gradient(ctx, fixed ? [rgb(0x86D3A8), rgb(0x66B78D), rgb(0x4C9E76)] : [rgb(0xA9BCF3), rgb(0x7D96DB), rgb(0x5E77C2)],
                 from: bar.maxY, to: bar.minY)
        ctx.restoreGState()
    }

    // the marker flag, its point tucked into the top of the band
    let tip = band.maxY - 8
    let top = tip + L.flagPoint + L.flagBody
    let f = flag(centre: band.midX, top: top, width: L.flagW, body: L.flagBody, point: L.flagPoint)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: L.details ? 18 : 10, color: rgb(0x000000, 0.42))
    ctx.addPath(f)
    ctx.setFillColor(rgb(0xE15A50))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(f)
    ctx.clip()
    gradient(ctx, [rgb(0xF4968B), rgb(0xE5655B), rgb(0xD24E45)], from: top, to: tip)
    if L.details {   // light from above, fading down the flag
        gradient(ctx, [rgb(0xFFFFFF, 0.22), rgb(0xFFFFFF, 0)], from: top, to: top - L.flagBody * 0.7)
    }
    ctx.restoreGState()

    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ url: URL) {
    try! NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: url)
}

if let previewPath {
    writePNG(draw(size: previewSize), URL(fileURLWithPath: previewPath))
    exit(0)
}

// the iconset: each size drawn at its own resolution (not scaled down), then iconutil makes the .icns
let fm = FileManager.default
let res = root.appendingPathComponent("app/Resources")
let set = fm.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try! fm.createDirectory(at: set, withIntermediateDirectories: true)
try! fm.createDirectory(at: res, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    writePNG(draw(size: pt), set.appendingPathComponent("icon_\(pt)x\(pt).png"))
    writePNG(draw(size: pt * 2), set.appendingPathComponent("icon_\(pt)x\(pt)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", res.appendingPathComponent("AppIcon.icns").path]
try! p.run()
p.waitUntilExit()
try? fm.removeItem(at: set)
guard p.terminationStatus == 0 else { fatalError("iconutil failed") }
print(res.appendingPathComponent("AppIcon.icns").path)
