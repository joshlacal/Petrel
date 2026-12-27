// swift-tools-version: 6.2
import PackageDescription

// Swift port of the Lexicon code generator in `generator/` (Python). It is its own
// package so neither Petrel nor its consumers ever resolve swift-syntax or the
// generator's dependencies through it.
let package = Package(
    name: "PetrelSwiftGenerator",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "petrel-gen-swift", targets: ["petrel-gen-swift"]),
    ],
    dependencies: [
        .package(url: "https://github.com/joshlacal/swift-serialization-simd.git", .upToNextMinor(from: "0.2.1")),
        .package(url: "https://github.com/swiftlang/swift-syntax", "604.0.0" ..< "605.0.0"),
    ],
    targets: [
        .target(
            name: "PetrelGenModel",
            dependencies: [
                .product(name: "SIMDSerialization", package: "swift-serialization-simd"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PetrelGenTemplate",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PetrelGenSwift",
            dependencies: [
                "PetrelGenModel",
                "PetrelGenTemplate",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
            ],
            resources: [
                .embedInCode("Resources/ATProtoClientGeneratedMain.swift.txt"),
                .embedInCode("Resources/Petrel020Compatibility.swift.txt"),
                .copy("Resources/Templates"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "petrel-gen-swift",
            dependencies: ["PetrelGenModel", "PetrelGenSwift", "PetrelGenTemplate"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PetrelGenModelTests",
            dependencies: ["PetrelGenModel", "PetrelGenSwift", "PetrelGenTemplate"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
