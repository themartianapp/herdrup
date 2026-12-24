// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "Hammer",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "Hammer", targets: ["Hammer"]),
    ],
    targets: [
        .target(name: "Hammer"),
    ],
    swiftLanguageModes: [.v6]
)
