// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "LazyRoom",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "LazyRoom",
            path: "Sources/LazyRoom",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
