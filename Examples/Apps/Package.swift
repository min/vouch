// swift-tools-version: 6.0
import PackageDescription

/// Complete example features: each has a `StateMachine`, a SwiftUI screen, a UIKit screen, and proofs
/// that run against the same machine the screens use.
let package = Package(
    name: "VouchExamples",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "VouchExamples", targets: ["VouchExamples"]),
    ],
    dependencies: [
        .package(name: "Vouch", path: "../.."),
    ],
    targets: [
        .target(
            name: "VouchExamples",
            dependencies: [.product(name: "Vouch", package: "Vouch")]
        ),
        .testTarget(
            name: "VouchExamplesTests",
            dependencies: [
                "VouchExamples",
                .product(name: "Vouch", package: "Vouch"),
                .product(name: "VouchTesting", package: "Vouch"),
            ]
        ),
    ]
)
