// swift-tools-version: 6.4
//
// Benchmark: swift-serialization (NewCodable) vs Petrel's Foundation Codable
// path, on the same AT Protocol payloads. Separate package so Petrel itself
// keeps its Swift 6.1 / iOS 18 / macOS 15 floor.

import PackageDescription

let package = Package(
    name: "PetrelSerializationBench",
    // swift-serialization 0.0.1 declares Apple OS 27 as its minimum.
    platforms: [.macOS("27"), .iOS("27")],
    products: [
        .library(
            name: "NewCodableEngine",
            targets: ["NewCodableEngine"]
        ),
        .library(
            name: "DarwinMallocCount",
            targets: ["DarwinMallocCount"]
        ),
    ],
    dependencies: [
        .package(name: "Petrel", path: "../.."),
        .package(name: "swift-serialization", path: "../../../swift-serialization-fork"),
    ],
    targets: [
        .target(
            name: "DarwinMallocCount",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PetrelNewCodableModels",
            dependencies: [
                .product(name: "Petrel", package: "Petrel"),
                .product(name: "NewCodable", package: "swift-serialization"),
            ],
            swiftSettings: [
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
        .target(
            name: "NewCodableEngine",
            dependencies: [
                "DarwinMallocCount",
                "PetrelNewCodableModels",
                .product(name: "Petrel", package: "Petrel"),
                .product(name: "NewCodable", package: "swift-serialization"),
            ],
            swiftSettings: [
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
        .executableTarget(
            name: "SerializationBench",
            dependencies: [
                "DarwinMallocCount",
                "NewCodableEngine",
                "PetrelNewCodableModels",
                .product(name: "Petrel", package: "Petrel"),
                .product(name: "NewCodable", package: "swift-serialization"),
            ],
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
    ]
)
