// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "Abelia",
    products: [
        .library(
            name: "Abelia",
            targets: ["Abelia"]
        )
    ],
    targets: [
        .systemLibrary(name: "CRaylib", pkgConfig: "raylib"),
        .target(
            name: "Raylib",
            dependencies: ["CRaylib"]
        ),

        .target(
            name: "Abelia",
            dependencies: ["Raylib"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency")
            ],
        ),
        .executableTarget(
            name: "Playground",
            dependencies: [
                "Abelia"
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency")
            ]
        ),
        .testTarget(
            name: "abeliaTests",
            dependencies: ["Abelia"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency")
            ],
        ),
    ]
)
