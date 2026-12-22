// swift-tools-version: 6.0
import Foundation
import PackageDescription

let hasLocalTests = FileManager.default.fileExists(
    atPath: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/AppUpdateKitTests")
        .path
)

var packageTargets: [Target] = [
    .target(
        name: "AppUpdateKit",
        path: "Sources/AppUpdateKit"
    ),
]
if hasLocalTests {
    packageTargets.append(
        .testTarget(
            name: "AppUpdateKitTests",
            dependencies: ["AppUpdateKit"],
            path: "Tests/AppUpdateKitTests"
        )
    )
}

let package = Package(
    name: "AppUpdateKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(
            name: "AppUpdateKit",
            targets: ["AppUpdateKit"]
        ),
    ],
    targets: packageTargets
)
