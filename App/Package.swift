// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Formant",
    platforms: [.macOS("26.4")],
    targets: [
        .executableTarget(name: "Formant", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
