// swift-tools-version: 5.9
import PackageDescription

/// 整个产品用 SwiftPM 驱动：App、Finder 扩展都是 executableTarget，
/// 由 scripts/build-app.sh 组装成 .app / .appex 并签名。
///
/// 为什么不用 Xcode 工程：新增文件完全不需要改配置（SPM 按目录 glob），
/// 构建可脚本化、可 CI，且零外部依赖。代价是没有 Xcode 图形调试器。
let package = Package(
    name: "TortoiseGitMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TortoiseGitMac", targets: ["TortoiseGitMac"]),
        .executable(name: "TortoiseGitFinderExt", targets: ["TortoiseGitFinderExt"]),
        .executable(name: "tgitctl", targets: ["tgitctl"]),
        .library(name: "TGitCore", targets: ["TGitCore"]),
        .library(name: "TGitKit", targets: ["TGitKit"]),
    ],
    targets: [
        // 纯模型与解析层：App 与扩展都链接，不含 Process，无副作用
        .target(name: "TGitCore", path: "Sources/TGitCore"),

        // 引擎层：仅主 App 链接（会 fork/exec git）
        .target(name: "TGitKit", dependencies: ["TGitCore"], path: "Sources/TGitKit"),

        // 主 App（不沙盒）
        .executableTarget(
            name: "TortoiseGitMac",
            dependencies: ["TGitCore", "TGitKit"],
            path: "Sources/TortoiseGitMac"
        ),

        // FinderSync 扩展（沙盒）
        // 进程入口不是普通 main，而是 Foundation 的 NSExtensionMain：
        // 它负责建立 XPC 监听、按 NSExtensionPrincipalClass 实例化 FinderSync。
        // Xcode 里对应 LD_ENTRY_POINT = NSExtensionMain，这里在 main.swift 里显式转发。
        .executableTarget(
            name: "TortoiseGitFinderExt",
            dependencies: ["TGitCore"],
            path: "Sources/TortoiseGitFinderExt"
        ),

        // 调试 CLI
        .executableTarget(
            name: "tgitctl",
            dependencies: ["TGitCore", "TGitKit"],
            path: "Sources/tgitctl"
        ),

        .testTarget(name: "TGitCoreTests", dependencies: ["TGitCore"], path: "Tests/TGitCoreTests"),
        .testTarget(name: "TGitKitTests", dependencies: ["TGitKit", "TGitCore"], path: "Tests/TGitKitTests"),
    ]
)
