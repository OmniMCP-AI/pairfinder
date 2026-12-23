// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacShellSpike",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "PaneNavigation"),
        .target(name: "QuickLookPreview"),
        .executableTarget(name: "MacShellSpike", dependencies: ["PaneNavigation", "QuickLookPreview"]),
        .testTarget(name: "MacShellSpikeTests", dependencies: ["MacShellSpike"]),
        .testTarget(name: "PaneNavigationTests", dependencies: ["PaneNavigation"]),
        .executableTarget(name: "HarnessFixture", path: "Tests/HarnessFixture")
    ]
)
