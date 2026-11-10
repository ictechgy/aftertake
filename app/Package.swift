// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SongStudio",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "SongStudio",
            path: "Sources/SongStudio",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SongStudioTests",
            dependencies: ["SongStudio"],
            path: "Tests/SongStudioTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
