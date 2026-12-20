// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AfterTake",
    platforms: [.macOS(.v15), .iOS(.v17)],
    products: [
        .library(name: "AfterTakeCore", targets: ["AfterTakeCore"]),
        .executable(name: "AfterTake", targets: ["AfterTake"]),
    ],
    dependencies: [
        // Sparkle 2 (MIT): the Mac app's update checks. Only the AfterTake executable links it (macOS only);
        // AfterTakeCore and the iOS app never depend on it.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0"),
    ],
    targets: [
        .target(name: "CTinySoundFont", path: "Sources/CTinySoundFont", publicHeadersPath: "include"),
        .target(
            name: "CFFTConvolver",
            path: "Sources/CFFTConvolver",
            publicHeadersPath: "include",
            cxxSettings: [.define("AUDIOFFT_APPLE_ACCELERATE")],
            linkerSettings: [.linkedFramework("Accelerate")]
        ),
        .target(
            name: "AfterTakeCore",
            path: "Sources/AfterTakeCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "AfterTake",
            dependencies: [
                "AfterTakeCore", "CTinySoundFont", "CFFTConvolver",
                .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
            ],
            path: "Sources/AfterTake",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "AfterTakeTests",
            dependencies: ["AfterTakeCore", "AfterTake"],
            path: "Tests/AfterTakeTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
