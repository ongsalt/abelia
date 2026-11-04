// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import CompilerPluginSupport
import Foundation
import PackageDescription

var linkerSettings: [LinkerSetting] = []
#if os(Windows)
    // dxgi shit
    linkerSettings.append(.linkedLibrary("dcomp"))
    linkerSettings.append(.linkedLibrary("dxgi"))
    linkerSettings.append(.linkedLibrary("d3d12"))
#endif

let package = Package(
    name: "graphics-101",
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax", from: "602.0.0"),
        .package(url: "https://github.com/ongsalt/SwiftWayland", branch: "master"),
        .package(url: "https://github.com/ongsalt/abelia-signals.git", branch: "main"),
        .package(
            url: "https://github.com/ongsalt/SwiftWayland", branch: "master", traits: ["XDG", "WP"]),
        .package(url: "https://github.com/ongsalt/swift-skia", branch: "main"),

    ],
    targets: [
        .target(name: "CSTBImage"),
        .target(
            name: "CVulkan",
        ),
        .target(
            name: "CHarfbuzz",
            cxxSettings: [
                .headerSearchPath("../../Vendors/harfbuzz/src"),
                .define("HB_HAS_GPU"),
            ]
        ),

        .target(
            name: "AbeliaShared",
            dependencies: [],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
                .enableExperimentalFeature("Lifetimes"),
            ],
        ),

        .target(
            name: "CAbeliaPlatforms",
        ),
        .target(
            name: "AbeliaPlatforms",
            dependencies: [
                "AbeliaShared",
                .product(name: "WaylandClient", package: "SwiftWayland"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
                .enableExperimentalFeature("Lifetimes"),
            ],
        ),

        .executableTarget(
            name: "AbeliaSceneGraph",
            dependencies: [
                "CVulkan",
                .product(name: "WaylandClient", package: "SwiftWayland"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
                .enableExperimentalFeature("Lifetimes"),
            ],
            // exclude: [
            //     "Resources/"
            // ],
            // resources: [
            //     .copy("Generated/Resources")
            // ],
        ),

        .executableTarget(
            name: "Playground",
            dependencies: [
                "AbeliaSceneGraph"
            ],
        ),

    ],
    swiftLanguageModes: [.v6],
    cLanguageStandard: .c2x,
    cxxLanguageStandard: .cxx17,
)
