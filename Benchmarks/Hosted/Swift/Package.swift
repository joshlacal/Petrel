// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "HostedSwiftTimeline",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "Petrel", path: "../../..")],
    targets: [
        .executableTarget(
            name: "HostedSwiftTimeline",
            dependencies: [.product(name: "Petrel", package: "Petrel")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
