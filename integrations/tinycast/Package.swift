// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "PinshotTinycast",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "PinshotTinycastAdapter", targets: ["PinshotTinycastAdapter"]),
        .executable(name: "pinshot", targets: ["PinshotExtension"]),
        .executable(name: "PinshotPacker", targets: ["PinshotPacker"]),
    ],
    dependencies: [
        .package(name: "tinycast-extensions", path: "../../../tinycast-extensions"),
    ],
    targets: [
        .target(
            name: "PinshotTinycastAdapter",
            dependencies: [.product(name: "TinycastExtRuntime", package: "tinycast-extensions")]
        ),
        .executableTarget(name: "PinshotExtension", dependencies: ["PinshotTinycastAdapter"]),
        .executableTarget(
            name: "PinshotPacker",
            dependencies: [.product(name: "TinycastExtRuntime", package: "tinycast-extensions")]
        ),
        .testTarget(
            name: "PinshotTinycastAdapterTests",
            dependencies: ["PinshotTinycastAdapter"]
        ),
    ]
)
