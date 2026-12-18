// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Verity",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        // App-target MVI runtime (zero parser/transpiler/model-checker overhead)
        .library(name: "Verity", targets: ["Verity"]),
        // Test-target formal proof checker for Verity StateMachines
        .library(name: "VerityTesting", targets: ["VerityTesting"]),

        // Standalone TLA+ & Swift formal verification engine + CLI (zero UI deps)
        .library(name: "VerityCore", targets: ["VerityCore"]),
        .library(name: "VerityTranspiler", targets: ["VerityTranspiler"]),
        .library(name: "VerityChecker", targets: ["VerityChecker"]),
        .executable(name: "verity", targets: ["VerityCLI"]),
    ],
    targets: [
        .target(
            name: "Verity",
            dependencies: []
        ),
        .target(
            name: "VerityTesting",
            dependencies: ["Verity", "VerityCore"]
        ),
        .target(
            name: "VerityCore",
            dependencies: []
        ),
        .target(
            name: "VerityTranspiler",
            dependencies: ["VerityCore"]
        ),
        .target(
            name: "VerityChecker",
            dependencies: ["VerityCore", "VerityTranspiler"]
        ),
        .executableTarget(
            name: "VerityCLI",
            dependencies: ["VerityCore", "VerityTranspiler", "VerityChecker"]
        ),
        .testTarget(
            name: "VerityTests",
            dependencies: ["Verity", "VerityTesting"]
        ),
        .testTarget(
            name: "VerityCoreTests",
            dependencies: ["VerityCore"]
        ),
        .testTarget(
            name: "VerityTranspilerTests",
            dependencies: ["VerityCore", "VerityTranspiler"]
        ),
        .testTarget(
            name: "VerityCheckerTests",
            dependencies: ["VerityCore", "VerityTranspiler", "VerityChecker"]
        ),
    ]
)
