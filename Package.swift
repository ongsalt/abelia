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
    dependencies: [
        .package(url: "https://github.com/ongsalt/swift-skia.git", exact: "0.1.0"),
        .package(
            url: "https://github.com/ongsalt/SwiftWayland.git",
            exact: "0.1.0",
            traits: ["CLIENT", "XDG", "WP"]
        ),
    ],
    targets: [
        .target(
            name: "CVolk",
            cSettings: [
                .define("VK_NO_PROTOTYPES"),
                .define("VK_USE_PLATFORM_WAYLAND_KHR", .when(platforms: [.linux])),
            ],
            linkerSettings: [
                .linkedLibrary("dl", .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "CLinuxSys"
        ),
        .target(
            name: "Abelia",
            dependencies: [
                "CVolk",
                .target(name: "CLinuxSys", condition: .when(platforms: [.linux])),
                .product(name: "Skia", package: "swift-skia"),
                .product(
                    name: "WaylandClient",
                    package: "SwiftWayland",
                    condition: .when(platforms: [.linux])
                ),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
        .executableTarget(
            name: "Playground",
            dependencies: [
                "Abelia",
                .product(name: "Skia", package: "swift-skia"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
        .testTarget(
            name: "abeliaTests",
            dependencies: ["Abelia"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),
    ]
)
