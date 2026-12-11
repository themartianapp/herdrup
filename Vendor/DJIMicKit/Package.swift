// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "DJIMicKit",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "DJIMicKit",
            targets: ["DJIMicKit"]
        ),
        .library(
            name: "DJIMicProtocol",
            targets: ["DJIMicProtocol"]
        ),
    ],
    targets: [
        .target(
            name: "DJIMicProtocol"
        ),
        .target(
            name: "DJIMicKit",
            dependencies: ["DJIMicProtocol"]
        ),
        .testTarget(
            name: "DJIMicProtocolTests",
            dependencies: ["DJIMicProtocol", "DJIMicKit"],
            resources: [
                .copy("Fixtures/dji-mic3-ble-capture-20261211.log")
            ]
        ),
    ]
)
