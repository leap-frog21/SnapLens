// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SnapLens",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "SnapLens", targets: ["SnapLens"])
    ],
    targets: [
        .executableTarget(
            name: "SnapLens",
            path: "Sources/SnapLens",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
