// swift-tools-version: 6.0
import PackageDescription

/// Complete example features: each has a `StateMachine`, a SwiftUI screen, a UIKit screen, and proofs
/// that run against the same machine the screens use.
let package = Package(
    name: "ChamExamples",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "ChamExamples", targets: ["ChamExamples"]),
    ],
    dependencies: [
        .package(name: "Cham", path: "../.."),
    ],
    targets: [
        .target(
            name: "ChamExamples",
            dependencies: [.product(name: "Cham", package: "Cham")]
        ),
        .testTarget(
            name: "ChamExamplesTests",
            dependencies: [
                "ChamExamples",
                .product(name: "Cham", package: "Cham"),
                .product(name: "ChamTesting", package: "Cham"),
            ]
        ),
    ]
)
