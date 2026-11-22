// Draws AfterTake's app icon and writes app/Resources/AppIcon.icns (scripts/build-app.sh puts it in the app).
// The picture is the app's first step and its result: a song's waveform with a marker hanging into it like a bookmark
// ribbon, over the loudest bar, and that bar fixed (green, the app's colour for a fixed sound) where it shows below.
// Round 2, 2026-11-22: the first icon (dark plate, thin blue bars, a small flag) read in the Dock as a dim copy of
// Voice Memos and the user found it plain bad. Of four directions (compare, bandage, bookmark, loupe) Antigravity and
// Grok ranked the bookmark first, Codex second (Codex's first was compare). Taken from their notes: seven bars, five
// at 16 and 32 px; the ribbon lower and over one bar (Antigravity; Grok wanted it wider, Antigravity narrower, so only
// the small drawing got wider); the app's coral; green on the marked bar only (Antigravity; Grok wanted every bar
// after it, which reads as a progress bar). Details and the checks that followed: DESIGN.md, 앱 아이콘 2차.
// Usage: swift scripts/make-icon.swift                     → app/Resources/AppIcon.icns
//        swift scripts/make-icon.swift <out.png> [size]    → one PNG, for looking at it
import AppKit
import SwiftUI

let args = CommandLine.arguments
let previewPath = args.count > 1 ? args[1] : nil
let previewSize = args.count > 2 ? Int(args[2]) ?? 1024 : 1024
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

func gradient(_ c: CGContext, _ colors: [CGColor], _ locations: [CGFloat]? = nil, from a: CGPoint, to b: CGPoint) {
    let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
    c.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
func vertical(_ c: CGContext, _ colors: [CGColor], _ locations: [CGFloat]? = nil, top: CGFloat, bottom: CGFloat) {
    gradient(c, colors, locations, from: P(512, top), to: P(512, bottom))
}

/// Shadows are set in device pixels, not in the 1024 drawing's units: scale them with the size being drawn,
/// or a 16 px icon gets the blur meant for 1024 px and every shape sits in a grey haze.
func shadow(_ c: CGContext, _ scale: CGFloat, dy: CGFloat, blur: CGFloat, _ color: CGColor) {
    c.setShadow(offset: CGSize(width: 0, height: dy * scale), blur: blur * scale, color: color)
}

/// The plate: Apple's icon shape, an 824 pt rounded rectangle with continuous corners (radius 185.4) in a 1024
/// canvas. macOS 27 checks a plain .icns against this shape: one that does not match is shown shrunk inside a grey
/// squircle whenever it is drawn above 512 px (Finder's large icons, previews). The superellipse drawn here before
/// was 1-3 px off and got that frame.
func plate() -> CGPath {
    RoundedRectangle(cornerRadius: 185.4, style: .continuous).path(in: CGRect(x: 100, y: 100, width: 824, height: 824)).cgPath
}

/// The marker: a ribbon coming over the plate's top edge, a V cut into its end, the corners rounded a little
func ribbon(centre x: CGFloat, width w: CGFloat, top: CGFloat, tips: CGFloat, notch: CGFloat, corner r: CGFloat) -> CGPath {
    let p = CGMutablePath(), l = x - w / 2, rt = x + w / 2, apex = P(x, tips + notch)
    p.move(to: P(l, top)); p.addLine(to: P(rt, top))
    p.addArc(tangent1End: P(rt, tips), tangent2End: apex, radius: r)
    p.addArc(tangent1End: apex, tangent2End: P(l, tips), radius: r * 1.2)
    p.addArc(tangent1End: P(l, tips), tangent2End: P(l, top), radius: r)
    p.closeSubpath()
    return p
}

struct Layout {
    let heights: [CGFloat]; let marked: Int
    let barW: CGFloat; let gap: CGFloat; let maxH: CGFloat; let midY: CGFloat
    let ribbonW: CGFloat; let tips: CGFloat; let notch: CGFloat; let corner: CGFloat
    let details: Bool   // bar and ribbon shadows, highlights and lit/shaded edges, two plate shadows and a thin rim:
                        // only where there are pixels for them (16 and 32 px get one plate shadow and a wider rim)
}
// seven bars, the marker over the loudest (the fifth), so it marks one moment rather than the middle
let large = Layout(heights: [0.40, 0.66, 0.88, 0.58, 1.0, 0.72, 0.42], marked: 4,
                   barW: 58, gap: 32, maxH: 520, midY: 474,
                   ribbonW: 172, tips: 396, notch: 66, corner: 12, details: true)
// 16 and 32 px: five bars, the marker in the middle and wider
let small = Layout(heights: [0.50, 0.78, 1.0, 0.74, 0.46], marked: 2,
                   barW: 92, gap: 46, maxH: 560, midY: 470,
                   ribbonW: 230, tips: 372, notch: 80, corner: 0, details: false)

func draw(size: Int) -> CGImage {
    let L = size <= 32 ? small : large
    let k = CGFloat(size) / 1024
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: k, y: k)
    c.interpolationQuality = .high
    let shape = plate()

    // shadow: a soft ambient one and a tight contact one, inside the canvas margin (one in between at 16 and 32 px).
    // The plate that casts it is dark, and where the white plate's anti-aliased edge does not cover it, it shows as a
    // thin grey ring. Both only show where the image is drawn as it is: macOS 27 crops the icon to its own squircle
    // and draws its own shadow, which then keeps the white plate's edge on a white window or wallpaper.
    for (dy, blur, a) in L.details ? [(CGFloat(-10), CGFloat(26), CGFloat(0.26)), (-2, 4, 0.14)] : [(-8, 14, 0.22)] {
        c.saveGState()
        shadow(c, k, dy: dy, blur: blur, rgb(0x000000, a))
        c.addPath(shape); c.setFillColor(rgb(0x202020)); c.fillPath()
        c.restoreGState()
    }
    // the plate: white, a little cooler towards the bottom
    c.saveGState()
    c.addPath(shape); c.clip()
    vertical(c, [rgb(0xFFFFFF), rgb(0xF4F6F9), rgb(0xE8ECF2)], [0, 0.5, 1], top: 924, bottom: 100)
    // the rim, inside the plate: bright at the top, a cool grey at the bottom. Drawn before the bars and the
    // ribbon, so the ribbon comes over it.
    c.saveGState()
    c.addPath(shape); c.setLineWidth(L.details ? 7 : 12); c.replacePathWithStrokedPath(); c.clip()
    vertical(c, [rgb(0xFFFFFF, 0.95), rgb(0xFFFFFF, 0.4), rgb(0xA9B4C6, 0.55)], [0, 0.5, 1], top: 924, bottom: 100)
    c.restoreGState()

    // the waveform
    let n = L.heights.count
    let x0 = 512 - (CGFloat(n) * L.barW + CGFloat(n - 1) * L.gap) / 2
    func bar(_ i: Int) -> CGRect {
        let h = L.heights[i] * L.maxH
        return CGRect(x: x0 + CGFloat(i) * (L.barW + L.gap), y: L.midY - h / 2, width: L.barW, height: h)
    }
    for i in 0..<n {
        let r = bar(i)
        let path = CGPath(roundedRect: r, cornerWidth: L.barW / 2, cornerHeight: L.barW / 2, transform: nil)
        // a dark fill under each bar casts its shadow; at 16 and 32 px (no shadow) it still darkens the partly
        // covered pixels at the bar's edges, which keeps the thin green bar as strong as in the picked drawing
        c.saveGState()
        if L.details { shadow(c, k, dy: -8, blur: 14, rgb(0x141923, 0.18)) }
        c.addPath(path); c.setFillColor(rgb(0x2C3140)); c.fillPath()
        c.restoreGState()
        c.saveGState()
        c.addPath(path); c.clip()
        vertical(c, i == L.marked ? [rgb(0x7CCB9F), rgb(0x5AAE83), rgb(0x3F9168)]       // fixed: the app's green
                                  : [rgb(0x48505F), rgb(0x2E3442), rgb(0x1F2430)],      // graphite with a blue cast
                 [0, 0.5, 1], top: r.maxY, bottom: r.minY)
        if L.details {   // light on the rounded top
            gradient(c, [rgb(0xFFFFFF, 0.22), rgb(0xFFFFFF, 0)], from: P(r.midX, r.maxY), to: P(r.midX, r.maxY - 26))
        }
        c.restoreGState()
    }

    // the marker, over the marked bar
    let x = bar(L.marked).midX
    let w = L.ribbonW
    let tab = ribbon(centre: x, width: w, top: 980, tips: L.tips, notch: L.notch, corner: L.corner)
    c.saveGState()
    if L.details { shadow(c, k, dy: -12, blur: 24, rgb(0x6A1F18, 0.30)) }
    c.addPath(tab); c.setFillColor(rgb(0xE5655B)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(tab); c.clip()
    vertical(c, [rgb(0xF07A6F), rgb(0xE5655B), rgb(0xD5554B)], [0, 0.55, 1], top: 924, bottom: 380)
    if L.details {
        c.setFillColor(rgb(0xC24E45, 0.85)); c.fill(CGRect(x: x + w / 2 - 12, y: 0, width: 12, height: 1024))   // the right edge in shade
        c.setFillColor(rgb(0xFFFFFF, 0.16)); c.fill(CGRect(x: x - w / 2, y: 0, width: 8, height: 1024))         // the left edge lit
        gradient(c, [rgb(0x7A1F18, 0.30), rgb(0x7A1F18, 0)], from: P(x, 924), to: P(x, 884))                     // where it comes over the edge
    }
    c.restoreGState()

    c.restoreGState()
    return c.makeImage()!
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
