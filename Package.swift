// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LidSleep",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "LidSleep",
            path: "Sources/LidSleep"
        ),
        .testTarget(name: "LidSleepTests", dependencies: ["LidSleep"])
    ]
)
