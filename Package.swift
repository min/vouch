// swift-tools-version: 6.0
import CompilerPluginSupport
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
        // App-target MVI runtime (zero external dependencies)
        .library(name: "Verity", targets: ["Verity"]),
        // Test-target formal proof checker for Verity StateMachines (zero external dependencies)
        .library(name: "VerityTesting", targets: ["VerityTesting"]),
        // Optional Swift macro helpers (@CaseLenses)
        .library(name: "VerityMacros", targets: ["VerityMacros"]),

        // Standalone TLA+ & Swift formal verification engine + CLI (zero UI deps)
        .library(name: "VerityCore", targets: ["VerityCore"]),
        .library(name: "VerityTranspiler", targets: ["VerityTranspiler"]),
        .library(name: "VerityChecker", targets: ["VerityChecker"]),
        .executable(name: "verity", targets: ["VerityCLI"]),
    ],
    dependencies: [
        // Only linked by the optional `VerityMacros` product (`Verity` and `VerityTesting` remain zero-dependency).
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"603.0.0"),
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
        .target(
            name: "VerityMacros",
            dependencies: ["Verity", "VerityMacrosPlugin"]
        ),
        .macro(
            name: "VerityMacrosPlugin",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .testTarget(
            name: "VerityMacrosTests",
            dependencies: [
                "Verity",
                "VerityMacros",
                "VerityTesting",
                // Linked directly so diagnostics can be tested by calling the macro implementation.
                "VerityMacrosPlugin",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
            ]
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
