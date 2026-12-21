// swift-tools-version: 6.0
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "Cham",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        // App-target MVI runtime (zero external dependencies)
        .library(name: "Cham", targets: ["Cham"]),
        // Test-target formal proof checker for Cham StateMachines (zero external dependencies)
        .library(name: "ChamTesting", targets: ["ChamTesting"]),
        // Optional Swift macro helpers (@CaseLenses)
        .library(name: "ChamMacros", targets: ["ChamMacros"]),

        // Standalone TLA+ & Swift formal verification engine + CLI (zero UI deps)
        .library(name: "ChamCore", targets: ["ChamCore"]),
        .library(name: "ChamTranspiler", targets: ["ChamTranspiler"]),
        .library(name: "ChamChecker", targets: ["ChamChecker"]),
        .executable(name: "cham", targets: ["ChamCLI"]),
    ],
    dependencies: [
        // Only linked by the optional `ChamMacros` product (`Cham` and `ChamTesting` remain zero-dependency).
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"603.0.0"),
    ],
    targets: [
        .target(
            name: "Cham",
            dependencies: []
        ),
        .target(
            name: "ChamTesting",
            dependencies: ["Cham", "ChamCore"]
        ),
        .target(
            name: "ChamCore",
            dependencies: []
        ),
        .target(
            name: "ChamTranspiler",
            dependencies: ["ChamCore"]
        ),
        .target(
            name: "ChamChecker",
            dependencies: ["ChamCore", "ChamTranspiler"]
        ),
        .executableTarget(
            name: "ChamCLI",
            dependencies: ["ChamCore", "ChamTranspiler", "ChamChecker"]
        ),
        .target(
            name: "ChamMacros",
            dependencies: ["Cham", "ChamMacrosPlugin"]
        ),
        .macro(
            name: "ChamMacrosPlugin",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .testTarget(
            name: "ChamMacrosTests",
            dependencies: [
                "Cham",
                "ChamMacros",
                "ChamTesting",
                // Linked directly so diagnostics can be tested by calling the macro implementation.
                "ChamMacrosPlugin",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
            ]
        ),
        .testTarget(
            name: "ChamTests",
            dependencies: ["Cham", "ChamTesting"]
        ),
        .testTarget(
            name: "ChamCoreTests",
            dependencies: ["ChamCore"]
        ),
        .testTarget(
            name: "ChamTranspilerTests",
            dependencies: ["ChamCore", "ChamTranspiler"]
        ),
        .testTarget(
            name: "ChamCheckerTests",
            dependencies: ["ChamCore", "ChamTranspiler", "ChamChecker"]
        ),
    ]
)
