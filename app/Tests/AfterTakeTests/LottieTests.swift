import AppKit
import XCTest
@testable import AfterTake

final class LottieTests: XCTestCase {
    private let red = #"{"ty":"fl","c":{"k":[1,0,0,1]}}"#
    private let blue = #"{"ty":"fl","c":{"k":[0,0,1,1]}}"#
    private let stroke = #"{"ty":"st","w":{"k":4},"lc":1,"lj":1,"c":{"k":[1,0,0]}}"#
    private let line = """
        {"ty":"sh","ks":{"a":0,"k":{"c":false,"v":[[10,20],[90,20]],
         "i":[[0,0],[0,0]],"o":[[0,0],[0,0]]}}}
        """

    private func decode(_ json: String) throws -> LottieAnimation {
        try LottieAnimation.decode(data: Data(json.utf8))
    }

    private func composition(_ layers: String) throws -> LottieAnimation {
        try decode("""
            {"v":"5.7.14","w":100,"h":100,"ip":0,"op":100,"fr":10,"layers":[\(layers)]}
            """)
    }

    private func shapes(_ items: String) throws -> LottieAnimation {
        try composition(#"{"ty":4,"ind":1,"shapes":[\#(items)]}"#)
    }

    private func pixels(_ animation: LottieAnimation, at frame: Double = 0, dark: Bool = false) -> [UInt8] {
        LottieRenderer.renderRGBA(animation, frame: frame, width: 100, height: 100, dark: dark)
    }

    private func rgba(_ pixels: [UInt8], _ x: Int, _ y: Int) -> [UInt8] {
        let offset = 4 * (100 * y + x)
        guard offset + 3 < pixels.count else {
            XCTFail("Missing pixel at (\(x), \(y))")
            return [0, 0, 0, 0]
        }
        return Array(pixels[offset..<(offset + 4)])
    }

    private func alpha(_ pixels: [UInt8], _ x: Int, _ y: Int) -> UInt8 { rgba(pixels, x, y)[3] }

    func testMixedScalarAndArrayKeyframesHoldAndTerminalTimestamp() throws {
        let json = """
            {"a":1,"k":[{"t":2,"s":10,"o":{"x":0.333333333,"y":[0]},"i":{"x":[0.666666667],"y":0}},
                        {"t":10,"s":[90],"h":1},{"t":16,"s":30,"e":[50]},{"t":20}]}
            """
        let track = try JSONDecoder().decode(LottieValue.self, from: Data(json.utf8))
        XCTAssertEqual(track.value(at: -2)?.values, [10])
        // x(t) = t, y(t) = t^3. The absent end value comes from the next start.
        XCTAssertEqual(try XCTUnwrap(track.value(at: 6)?.values.first), 20, accuracy: 1e-6)
        XCTAssertEqual(track.value(at: 15.99)?.values, [90])
        XCTAssertEqual(track.value(at: 16)?.values, [30])
        XCTAssertEqual(track.value(at: 18)?.values, [40])
        XCTAssertEqual(track.value(at: 21)?.values, [50])
    }

    func testPerComponentCubicTimingWithOmittedAnimationFlag() throws {
        let json = """
            {"k":[{"t":0,"s":[0,0],"o":{"x":[0,1],"y":[0,0]},
                   "i":{"x":[0,1],"y":[1,1]}},{"t":8,"s":[100,100]}]}
            """
        let track = try JSONDecoder().decode(LottieValue.self, from: Data(json.utf8))
        // Invert x = t^3 and its mirror. y(t) is smoothstep on both axes.
        let halfway = try XCTUnwrap(track.value(at: 4)?.values)
        XCTAssertEqual(halfway[0], 88.988, accuracy: 0.001)
        XCTAssertEqual(halfway[1], 11.012, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(track.value(at: 1)?.values.first), 50, accuracy: 0.001)
    }

    func testHeroMarkerFallbackDurationAndLoop() throws {
        let marked = try decode("""
            {"w":320,"h":140,"ip":10,"op":220,"fr":60,"layers":[],
             "markers":[{"cm":"start","tm":10},{"cm":"hero","tm":145,"dr":0}]}
            """)
        XCTAssertEqual(marked.duration, 3.5)
        XCTAssertEqual(marked.heroFrame, 145)
        XCTAssertEqual(marked.frame(elapsed: 3.5, speed: 1), 10)
        XCTAssertEqual(marked.frame(elapsed: 2, speed: 2), 40)
        XCTAssertEqual(marked.frame(elapsed: 0.5, speed: -1), 190)
        let fallback = try decode(#"{"w":1,"h":1,"ip":5,"op":105,"fr":0,"layers":[]}"#)
        XCTAssertEqual(fallback.heroFrame, 70)
        XCTAssertEqual(fallback.duration, 100)
    }

    func testNullParentChainChildAnchorAndVisibility() throws {
        let animation = try composition("""
            {"ty":4,"ind":3,"parent":2,"ip":10,"op":20,"ks":{"a":{"k":[5,5]},"p":{"k":[10,0]}},
             "shapes":[{"ty":"rc","p":{"k":[5,5]},"s":{"k":[6,6]}},\(red)]},
            {"ty":3,"ind":2,"parent":1,"ks":{"r":{"k":90},"s":{"k":[200,100,100]}}},
            {"ty":3,"ind":1,"ks":{"p":{"a":1,"k":[{"t":0,"s":[20,10,0]},{"t":20,"s":[60,10,0]}]}}}
            """)
        XCTAssertFalse(pixels(animation, at: 9.99).contains { $0 != 0 })
        XCTAssertEqual(alpha(pixels(animation, at: 10), 40, 30), 255)
        XCTAssertEqual(alpha(pixels(animation, at: 15), 50, 30), 255)
        XCTAssertFalse(pixels(animation, at: 20).contains { $0 != 0 })
    }

    func testParentCycleAndMissingParentDoNotRepeatTransforms() throws {
        let animation = try composition("""
            {"ty":4,"ind":1,"parent":2,"ks":{"p":{"k":[5,0]}},
             "shapes":[{"ty":"el","s":{"k":[8,8]},"p":{"k":[0,20]}},\(blue)]},
            {"ty":3,"ind":2,"parent":1,"ks":{"p":{"k":[10,0]}}},
            {"ty":4,"ind":3,"parent":99,"shapes":[{"ty":"el","s":{"k":[8,8]},"p":{"k":[70,20]}},\(red)]}
            """)
        let image = pixels(animation)
        XCTAssertEqual(rgba(image, 15, 20), [0, 0, 255, 255])
        XCTAssertEqual(rgba(image, 70, 20), [255, 0, 0, 255])
        XCTAssertEqual(alpha(image, 25, 20), 0)
    }

    func testGroupIsolationTransformAndStackingAcrossLayers() throws {
        let animation = try composition("""
            {"ty":4,"shapes":[
              {"ty":"gr","it":[
                {"ty":"gr","it":[{"ty":"rc","s":{"k":[10,10]},"p":{"k":[5,0]}},\(red)]},
                {"ty":"gr","it":[{"ty":"el","s":{"k":[30,30]},"p":{"k":[5,0]}},\(blue)]},
                {"ty":"tr","a":{"k":[5,0]},"s":{"k":[200,100]},"r":{"k":90},"p":{"k":[50,50]}}]},
              {"ty":"gr","it":[{"ty":"rc","s":{"k":[80,80]},"p":{"k":[50,50]}},
                                 {"ty":"fl","c":{"k":[0,1,0]}}]},\(red)]},
            {"ty":4,"shapes":[{"ty":"rc","s":{"k":[100,100]},"p":{"k":[50,50]}},\(blue)]}
            """)
        let image = pixels(animation)
        XCTAssertEqual(rgba(image, 50, 58), [255, 0, 0, 255])
        XCTAssertEqual(rgba(image, 58, 50), [0, 0, 255, 255])
        XCTAssertEqual(rgba(image, 50, 70), [0, 0, 255, 255])
        XCTAssertEqual(rgba(image, 20, 20), [0, 255, 0, 255])
        XCTAssertEqual(rgba(image, 5, 5), [0, 0, 255, 255])
    }

    func testCumulativeGeometryRoundedCornersEllipseAndEvenOddFill() throws {
        let animation = try shapes("""
            {"ty":"rc","s":{"k":[60,60]},"p":{"k":[40,40]},"r":{"k":15}},
            {"ty":"el","s":{"k":[20,30]},"p":{"k":[40,40]}},
            {"ty":"el","s":{"k":[20,30]},"p":{"k":[85,40]}},
            {"ty":"fl","r":2,"c":{"k":[1,0,0]}}
            """)
        let image = pixels(animation)
        XCTAssertEqual(alpha(image, 11, 11), 0)
        XCTAssertEqual(alpha(image, 40, 11), 255)
        XCTAssertEqual(alpha(image, 40, 40), 0)
        XCTAssertEqual(alpha(image, 85, 40), 255)
        XCTAssertEqual(alpha(image, 76, 26), 0)
    }

    func testLayerAndGroupOpacityCompositeOverlapsOnce() throws {
        let animation = try composition("""
            {"ty":4,"ks":{"o":{"k":50}},"shapes":[{"ty":"gr","it":[
                {"ty":"gr","it":[{"ty":"rc","p":{"k":[40,50]},"s":{"k":[40,20]}},\(red)]},
                {"ty":"gr","it":[{"ty":"rc","p":{"k":[60,50]},"s":{"k":[40,20]}},\(blue)]},
                {"ty":"tr","o":{"k":50}}]}]}
            """)
        let image = pixels(animation)
        XCTAssertEqual(Int(alpha(image, 25, 50)), 64, accuracy: 1)
        XCTAssertEqual(alpha(image, 25, 50), alpha(image, 50, 50))
    }

    func testPaintAffectsOnlyEarlierPathsInItsGroup() throws {
        let animation = try shapes("""
            {"ty":"rc","p":{"k":[20,30]},"s":{"k":[15,15]}},\(red),
            {"ty":"rc","p":{"k":[70,30]},"s":{"k":[15,15]}},\(blue),
            {"ty":"rc","p":{"k":[50,80]},"s":{"k":[15,15]}}
            """)
        let image = pixels(animation)
        XCTAssertEqual(rgba(image, 20, 30), [255, 0, 0, 255])
        XCTAssertEqual(rgba(image, 70, 30), [0, 0, 255, 255])
        XCTAssertEqual(alpha(image, 50, 80), 0)
    }

    func testPathMorphInterpolatesVerticesAndRelativeHandles() throws {
        let animation = try shapes("""
            {"ty":"sh","ks":{"a":1,"k":[
              {"t":0,"s":[{"c":false,"v":[[10,10],[90,10]],"i":[[0,0],[0,0]],"o":[[0,0],[0,0]]}]},
              {"t":10,"s":{"c":false,"v":[[10,30],[90,30]],"i":[[0,0],[0,80]],"o":[[0,80],[0,0]]}}
            ]}},\(stroke)
            """)
        XCTAssertEqual(alpha(pixels(animation), 50, 10), 255)
        let midpoint = pixels(animation, at: 5)
        XCTAssertEqual(alpha(midpoint, 50, 50), 255)
        XCTAssertEqual(alpha(midpoint, 50, 20), 0)
        XCTAssertEqual(alpha(pixels(animation, at: 10), 50, 90), 255)
    }

    func testTrimWrapAroundOffsetAndFullOrEmptyInterval() throws {
        func trimmed(_ start: Int, _ end: Int, _ offset: Int) throws -> [UInt8] {
            try pixels(shapes("""
                \(line),{"ty":"tm","s":{"k":\(start)},"e":{"k":\(end)},"o":{"k":\(offset)},"m":1},\(stroke)
                """))
        }
        let image = try trimmed(0, 50, 270)
        XCTAssertEqual(alpha(image, 20, 20), 255)
        XCTAssertEqual(alpha(image, 50, 20), 0)
        XCTAssertEqual(alpha(image, 80, 20), 255)
        XCTAssertTrue(image == (try trimmed(0, 50, -90)))
        XCTAssertFalse(try trimmed(30, 30, 0).contains { $0 != 0 })
        XCTAssertEqual(alpha(try trimmed(0, 100, 270), 50, 20), 255)
    }

    func testTrimUsesCubicArcLengthAndPreservesClosedSeam() throws {
        // A straight horizontal curve with x(t) = 10 + 80t^3 still ends halfway at x=50.
        let uneven = try shapes("""
            {"ty":"sh","ks":{"k":{"c":false,"v":[[10,20],[90,20]],"i":[[0,0],[-80,0]],"o":[[0,0],[0,0]]}}},
            \(stroke),{"ty":"tm","e":{"k":50}}
            """)
        XCTAssertEqual(alpha(pixels(uneven), 48, 20), 255)
        XCTAssertEqual(alpha(pixels(uneven), 51, 20), 0)
        // The retained half must still be curved, passing through (22.5, 55) at t = 0.25.
        let arch = try shapes("""
            {"ty":"sh","ks":{"k":{"c":false,"v":[[10,10],[90,10]],"i":[[0,0],[0,80]],"o":[[0,80],[0,0]]}}},
            {"ty":"tm","e":{"k":50}},\(stroke)
            """)
        let halfArch = pixels(arch)
        XCTAssertEqual(alpha(halfArch, 22, 55), 255)
        XCTAssertEqual(alpha(halfArch, 48, 70), 255)
        XCTAssertEqual(alpha(halfArch, 77, 55), 0)
        let circle = try shapes("""
            {"ty":"el","p":{"k":[50,50]},"s":{"k":[80,80]}},
            {"ty":"tm","e":{"k":50},"o":{"k":-90}},\(stroke)
            """)
        let image = pixels(circle)
        XCTAssertEqual(alpha(image, 50, 10), 255)
        XCTAssertGreaterThan(alpha(image, 22, 22), 200)
        XCTAssertGreaterThan(alpha(image, 78, 22), 200)
        XCTAssertEqual(alpha(image, 50, 90), 0)
    }

    func testSimultaneousAndIndividualTrimModes() throws {
        func trimmed(_ mode: Int) throws -> [UInt8] {
            try pixels(shapes("""
                \(line),\(line.replacingOccurrences(of: ",20]", with: ",60]")),
                {"ty":"tm","e":{"k":50},"m":\(mode)},\(stroke)
                """))
        }
        let simultaneous = try trimmed(1), individual = try trimmed(2)
        XCTAssertEqual(alpha(simultaneous, 80, 20), 0)
        XCTAssertEqual(alpha(simultaneous, 20, 60), 255)
        XCTAssertEqual(alpha(individual, 80, 20), 255)
        XCTAssertEqual(alpha(individual, 20, 60), 0)
    }

    func testAnimatedDashPhaseAndStrokeCaps() throws {
        let animation = try shapes("""
            \(line),{"ty":"st","w":{"k":4},"lc":1,"lj":3,"c":{"k":[1,0,0]},
             "d":[{"n":"d","v":{"k":10}},{"n":"g","v":{"k":10}},
                  {"n":"o","v":{"a":1,"k":[{"t":0,"s":0},{"t":10,"s":10}]}}]}
            """)
        let initial = pixels(animation), shifted = pixels(animation, at: 10)
        XCTAssertEqual(alpha(initial, 15, 20), 255)
        XCTAssertEqual(alpha(initial, 25, 20), 0)
        XCTAssertEqual(alpha(shifted, 15, 20), 0)
        XCTAssertEqual(alpha(shifted, 25, 20), 255)
        XCTAssertEqual(alpha(initial, 9, 20), 0)
        let round = try shapes(#"\#(line),{"ty":"st","w":{"k":10},"lc":2,"lj":2}"#)
        XCTAssertEqual(alpha(pixels(round), 7, 20), 255)
    }

    func testAllThemeTokensUseExplicitAppearanceAndSRGB() throws {
        let colors: [(String, Int, Int)] = [
            ("@canvas", 0xECEEF2, 0x17181C), ("@surface", 0xE6E9EF, 0x1D1F24),
            ("@lane", 0xFFFFFF, 0x101114), ("@well", 0xE5E8EE, 0x262930),
            ("@hairline", 0xDDE0E7, 0x292C35), ("@edge", 0xC7CCD6, 0x3D414E),
            ("@ink", 0x171A21, 0xF1F3F7), ("@primaryInk", 0xFFFFFF, 0x17181C),
            ("@sub", 0x5C6473, 0x8D94A3), ("@faint", 0xAEB5C2, 0x4B5261),
            ("@wave", 0xAEBFE8, 0x3F5487), ("@waveNow", 0x3B63C8, 0x80A0F4),
            ("@waveFill", 0xE9EFFD, 0x232B40), ("@waveEdge", 0xA7BCE9, 0x405891),
            ("@markTone", 0xD45249, 0xFF7C72), ("@markInk", 0xFFFFFF, 0x17181C),
            ("@dim", 0x8A919E, 0x8A919E), ("@hud", 0x1C1C1E, 0x3A3A3C),
            ("@hudInk", 0xF4F5F8, 0xF4F5F8),
            ("@specLabel", 0x4A3F66, 0xE9E4F5), ("@specBg", 0xF4F1FA, 0x1B1730),
            ("@specLow", 0xC7B2E6, 0x48246B), ("@specMid", 0xC2609C, 0xB5446A),
            ("@specHot", 0xE9A93A, 0xF7C56B),
        ]
        for (token, light, dark) in colors {
            for isDark in [false, true] {
                let color = LottieRenderer.resolveColor(token: token, fallbackRGBA: [], dark: isDark)
                let rgb = try XCTUnwrap(color.components).prefix(3).map { Int(($0 * 255).rounded()) }
                let expected = isDark ? dark : light
                XCTAssertEqual(rgb, [expected >> 16, expected >> 8 & 255, expected & 255], token)
                let opacity = token == "@hud" ? (isDark ? 0.97 : 0.95) : 1
                XCTAssertEqual(color.alpha, opacity, accuracy: 0.0001, token)
            }
        }
    }

    func testUnknownTokenAndPlainColorFallback() {
        for name in [nil, "Fill 1", "@missing"] {
            let color = LottieRenderer.resolveColor(token: name, fallbackRGBA: [0.25, 0.5, 1, 0.75], dark: true)
            XCTAssertEqual(color.components, [0.25, 0.5, 1, 0.75])
        }
        let rgb = LottieRenderer.resolveColor(token: nil, fallbackRGBA: [1, 0, 0], dark: false)
        XCTAssertEqual(rgb.components, [1, 0, 0, 1])
    }

    func testOffscreenImagesReflectMotionAndScheme() throws {
        let animation = try shapes("""
            {"ty":"el","p":{"a":1,"k":[{"t":0,"s":[20,20]},{"t":20,"s":[80,40]}]},"s":{"k":[30,30]}},
            {"ty":"fl","nm":"@markTone","o":{"k":100},"c":{"k":[1,0,0,1]}}
            """)
        let start = pixels(animation), moved = pixels(animation, at: 10), dark = pixels(animation, at: 10, dark: true)
        XCTAssertEqual(start.count, 40_000)
        XCTAssertEqual(rgba(start, 20, 20), [212, 82, 73, 255])
        XCTAssertEqual(alpha(moved, 20, 20), 0)
        XCTAssertEqual(rgba(moved, 50, 30), [212, 82, 73, 255])
        XCTAssertEqual(rgba(dark, 50, 30), [255, 124, 114, 255])
        XCTAssertTrue(moved == pixels(animation, at: 10))

        let size = CGSize(width: 100, height: 100)
        func snapshot(_ frame: Double, dark: Bool = false) throws -> Data {
            let image = LottieRenderer.renderImage(animation, frame: frame, size: size, dark: dark)
            XCTAssertEqual(image.size, size)
            let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(cg.width, 200)
            XCTAssertEqual(cg.height, 200)
            return try XCTUnwrap(cg.dataProvider?.data) as Data
        }
        let hero = try snapshot(10)
        XCTAssertTrue(hero.contains { $0 > 0 })
        XCTAssertTrue(try snapshot(0) != hero)
        XCTAssertTrue(try snapshot(10, dark: true) != hero)
    }

    func testAspectFitTintOpacityAndEmptyGeometry() throws {
        let animation = try decode("""
            {"w":100,"h":50,"ip":0,"op":10,"fr":10,"layers":[{"ty":4,"shapes":[
              {"ty":"el","s":{"k":[0,20]}},{"ty":"sh","ks":{"k":{"v":[],"i":[],"o":[],"c":false}}},
              {"ty":"rc","s":{"k":[100,50]},"p":{"k":[50,25]}},
              {"ty":"fl","nm":"@waveNow","o":{"k":14}}]}]}
            """)
        let image = pixels(animation)
        XCTAssertEqual(alpha(image, 50, 24), 0)
        XCTAssertEqual(Int(alpha(image, 0, 25)), 36, accuracy: 1)
        XCTAssertEqual(alpha(image, 50, 75), 0)
        XCTAssertTrue(LottieRenderer.renderRGBA(animation, frame: 0, width: 0, height: 1, dark: false).isEmpty)
        XCTAssertFalse(pixels(animation, at: .nan).contains { $0 != 0 })
        XCTAssertFalse(pixels(animation, at: .infinity).contains { $0 != 0 })
    }

    private func checkOnboarding(_ name: String) throws {
        let path = "Lottie/\(name).json"
        let resource = Paths.resourceFileURL(path)
        // Check the checkout independently so a broken Paths lookup never turns into a skip.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/\(path)")
        if resource == nil && !FileManager.default.fileExists(atPath: source.path) {
            throw XCTSkip("\(path) has not been generated yet.")
        }
        let url = try XCTUnwrap(resource, path)
        let animation = try XCTUnwrap(LottieAnimation.load(name: name), url.path)
        XCTAssertEqual(animation.width, 320)
        XCTAssertEqual(animation.height, 140)
        XCTAssertEqual(animation.frameRate, 60)
        XCTAssertEqual(animation.duration, 3.5)
        XCTAssertTrue((0..<animation.outPoint).contains(animation.heroFrame))
        XCTAssertEqual(animation.markers.first { $0.cm == "hero" }?.tm, animation.heroFrame)
        for dark in [false, true] {
            let image = LottieRenderer.renderRGBA(animation, frame: animation.heroFrame,
                                                  width: 320, height: 140, dark: dark)
            XCTAssertEqual(image.count, 320 * 140 * 4)
            XCTAssertTrue(stride(from: 3, to: image.count, by: 4).contains { image[$0] != 0 }, name)
        }
    }

    func testOnboardingMark() throws { try checkOnboarding("onboarding-mark") }
    func testOnboardingCompare() throws { try checkOnboarding("onboarding-compare") }
    func testOnboardingSave() throws { try checkOnboarding("onboarding-save") }
    func testOnboardingStems() throws { try checkOnboarding("onboarding-stems") }
}
