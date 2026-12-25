// swift-tools-version: 5.9

import PackageDescription

/// llama.cpp's own prebuilt framework. It runs the cleanup models that people download.
let package = Package(
    name: "Llama",
    platforms: [
        .macOS("15.0"),
    ],
    products: [
        .library(name: "llama", targets: ["llama"]),
    ],
    targets: [
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b13706/llama-b13706-xcframework.zip",
            checksum: "aad9c23e872cc8aaafe8e1d863e5bb71cdfdab5a0cbc6e84cf4234fb4449ec2d"
        ),
    ]
)
