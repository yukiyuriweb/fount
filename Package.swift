// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "Fount",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(name: "Fount", path: "Sources/Fount")
    ],
    swiftLanguageModes: [.v5]
)
