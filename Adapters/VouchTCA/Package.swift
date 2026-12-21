// swift-tools-version: 6.0
import PackageDescription

/// Kept as its own package so the core `Vouch` package stays free of third-party runtime dependencies:
/// only apps that already use the Composable Architecture resolve it.
let package = Package(
    name: "VouchTCA",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "VouchTCA", targets: ["VouchTCA"]),
    ],
    dependencies: [
        .package(name: "Vouch", path: "../.."),
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture.git", from: "1.25.0"),
    ],
    targets: [
        .target(
            name: "VouchTCA",
            dependencies: [
                .product(name: "Vouch", package: "Vouch"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "VouchTCATests",
            dependencies: [
                "VouchTCA",
                .product(name: "Vouch", package: "Vouch"),
                .product(name: "VouchTesting", package: "Vouch"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
    ]
)
