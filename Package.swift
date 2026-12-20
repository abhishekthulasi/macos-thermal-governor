// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "macos-thermal-governor",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(
            name: "macos-thermal-governor",
            targets: ["macos-thermal-governor"]
        ),
    ],
    targets: [
        .target(
            name: "GovernorCore"
        ),
        .executableTarget(
            name: "macos-thermal-governor",
            dependencies: ["GovernorCore"]
        ),
        .testTarget(
            name: "GovernorCoreTests",
            dependencies: ["GovernorCore"]
        ),
    ]
)