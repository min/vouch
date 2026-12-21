// swift-tools-version: 6.0
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "Vouch",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        // App-target MVI runtime (zero external dependencies)
        .library(name: "Vouch", targets: ["Vouch"]),
        // Test-target formal proof checker for Vouch StateMachines (zero external dependencies)
        .library(name: "VouchTesting", targets: ["VouchTesting"]),
        // Optional Swift macro helpers (@CaseLenses)
        .library(name: "VouchMacros", targets: ["VouchMacros"]),

        // Standalone TLA+ & Swift formal verification engine + CLI (zero UI deps)
        .library(name: "VouchCore", targets: ["VouchCore"]),
        .library(name: "VouchTranspiler", targets: ["VouchTranspiler"]),
        .library(name: "VouchChecker", targets: ["VouchChecker"]),
        .executable(name: "vouch", targets: ["VouchCLI"]),
    ],
    dependencies: [
        // Only linked by the optional `VouchMacros` product (`Vouch` and `VouchTesting` remain zero-dependency).
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"603.0.0"),
    ],
    targets: [
        .target(
            name: "Vouch",
            dependencies: []
        ),
        .target(
            name: "VouchTesting",
            dependencies: ["Vouch", "VouchCore"]
        ),
        .target(
            name: "VouchCore",
            dependencies: []
        ),
        .target(
            name: "VouchTranspiler",
            dependencies: ["VouchCore"]
        ),
        .target(
            name: "VouchChecker",
            dependencies: ["VouchCore", "VouchTranspiler"]
        ),
        .executableTarget(
            name: "VouchCLI",
            dependencies: ["VouchCore", "VouchTranspiler", "VouchChecker"]
        ),
        .target(
            name: "VouchMacros",
            dependencies: ["Vouch", "VouchMacrosPlugin"]
        ),
        .macro(
            name: "VouchMacrosPlugin",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .testTarget(
            name: "VouchMacrosTests",
            dependencies: [
                "Vouch",
                "VouchMacros",
                "VouchTesting",
                // Linked directly so diagnostics can be tested by calling the macro implementation.
                "VouchMacrosPlugin",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
            ]
        ),
        .testTarget(
            name: "VouchTests",
            dependencies: ["Vouch", "VouchTesting"]
        ),
        .testTarget(
            name: "VouchCoreTests",
            dependencies: ["VouchCore"]
        ),
        .testTarget(
            name: "VouchTranspilerTests",
            dependencies: ["VouchCore", "VouchTranspiler"]
        ),
        .testTarget(
            name: "VouchCheckerTests",
            dependencies: ["VouchCore", "VouchTranspiler", "VouchChecker"]
        ),
    ]
)
