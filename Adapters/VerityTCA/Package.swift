// swift-tools-version: 6.0
import PackageDescription

/// Kept as its own package so the core `Verity` package stays free of third-party runtime dependencies:
/// only apps that already use the Composable Architecture resolve it.
let package = Package(
    name: "VerityTCA",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "VerityTCA", targets: ["VerityTCA"]),
    ],
    dependencies: [
        .package(name: "Verity", path: "../.."),
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture.git", from: "1.25.0"),
    ],
    targets: [
        .target(
            name: "VerityTCA",
            dependencies: [
                .product(name: "Verity", package: "Verity"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "VerityTCATests",
            dependencies: [
                "VerityTCA",
                .product(name: "Verity", package: "Verity"),
                .product(name: "VerityTesting", package: "Verity"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
    ]
)
