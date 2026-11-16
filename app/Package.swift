// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AfterTake",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "AfterTake",
            path: "Sources/AfterTake",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "AfterTakeTests",
            dependencies: ["AfterTake"],
            path: "Tests/AfterTakeTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
