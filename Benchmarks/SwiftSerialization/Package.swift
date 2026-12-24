// swift-tools-version: 6.4
//
// Benchmark: SIMDSerialization vs Petrel's Foundation Codable
// path, on the same AT Protocol payloads.

import PackageDescription

let package = Package(
    name: "PetrelSerializationBench",
    // The benchmark calls the OS 26 serialization entry points directly.
    platforms: [.macOS("26"), .iOS("26")],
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
        // Same fork and version bound as the root Package.swift: a package graph can hold only one
        // package that provides the SIMDSerialization module.
        .package(
            url: "https://github.com/joshlacal/swift-serialization-simd.git",
            .upToNextMinor(from: "0.3.1")
        ),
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
                .product(name: "SIMDSerialization", package: "swift-serialization-simd"),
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
                .product(name: "PetrelCore", package: "Petrel"),
                .product(name: "SIMDSerialization", package: "swift-serialization-simd"),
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
                .product(name: "PetrelCore", package: "Petrel"),
                .product(name: "PetrelRepo", package: "Petrel"),
                .product(name: "PetrelCrypto", package: "Petrel"),
                .product(name: "PetrelFirehose", package: "Petrel"),
                .product(name: "SIMDSerialization", package: "swift-serialization-simd"),
            ],
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
    ]
)
