// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "JingCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "JingCore", targets: ["JingCore"])],
    targets: [
        .target(name: "JingCore"),
        .executableTarget(name: "jing-plan", dependencies: ["JingCore"], path: "Sources/JingCLI"),
        .testTarget(name: "JingCoreTests", dependencies: ["JingCore"])
    ]
)
