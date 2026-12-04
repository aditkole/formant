// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "spike",
    platforms: [.macOS("26.4")],
    targets: [
        .executableTarget(name: "spike", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
