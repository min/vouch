// swift-tools-version: 6.0
import PackageDescription

/// Kept as its own package so the core `Cham` package stays free of third-party runtime dependencies:
/// only apps that already use the Composable Architecture resolve it.
let package = Package(
    name: "ChamTCA",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "ChamTCA", targets: ["ChamTCA"]),
    ],
    dependencies: [
        .package(name: "Cham", path: "../.."),
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture.git", from: "1.25.0"),
    ],
    targets: [
        .target(
            name: "ChamTCA",
            dependencies: [
                .product(name: "Cham", package: "Cham"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "ChamTCATests",
            dependencies: [
                "ChamTCA",
                .product(name: "Cham", package: "Cham"),
                .product(name: "ChamTesting", package: "Cham"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
    ]
)
