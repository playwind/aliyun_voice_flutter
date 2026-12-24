// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "aliyun_voice",
    platforms: [
        .iOS("12.0"),
    ],
    products: [
        .library(name: "aliyun-voice", targets: ["aliyun_voice"]),
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
    ],
    targets: [
        .binaryTarget(
            name: "nuisdk",
            path: "nuisdk.xcframework"
        ),
        .target(
            name: "aliyun_voice",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                "nuisdk",
            ],
            cSettings: [
                .headerSearchPath("include/aliyun_voice"),
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
    ]
)
