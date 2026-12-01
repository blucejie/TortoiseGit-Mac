// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TGitCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TGitCore", targets: ["TGitCore"]),
        .library(name: "TGitKit", targets: ["TGitKit"]),
    ],
    targets: [
        .target(name: "TGitCore", path: "Sources/TGitCore"),
        .target(name: "TGitKit", dependencies: ["TGitCore"], path: "Sources/TGitKit"),
        .executableTarget(name: "tgitctl", dependencies: ["TGitCore", "TGitKit"], path: "Sources/tgitctl"),
        .testTarget(name: "TGitCoreTests", dependencies: ["TGitCore"], path: "Tests/TGitCoreTests"),
    ]
)
