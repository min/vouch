// swift-tools-version: 6.0
import PackageDescription

/// Complete example features: each has a `StateMachine`, a SwiftUI screen, a UIKit screen, and proofs
/// that run against the same machine the screens use.
let package = Package(
    name: "VerityExamples",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "VerityExamples", targets: ["VerityExamples"]),
    ],
    dependencies: [
        .package(name: "Verity", path: "../.."),
    ],
    targets: [
        .target(
            name: "VerityExamples",
            dependencies: [.product(name: "Verity", package: "Verity")]
        ),
        .testTarget(
            name: "VerityExamplesTests",
            dependencies: [
                "VerityExamples",
                .product(name: "Verity", package: "Verity"),
                .product(name: "VerityTesting", package: "Verity"),
            ]
        ),
    ]
)
