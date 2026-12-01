import Foundation

/// 共享数据通道的落点。三级降级，运行时探测，不写死。
public enum SharedChannelTier: String, Sendable {
    /// 首选：App Group 容器（Team ID 前缀，无需 provisioning profile）
    case appGroup
    /// 次选：Application Scripts（非沙盒 App 可写，沙盒扩展天然只读）
    case applicationScripts
    /// 兜底：主 App 私有目录（扩展读不到，角标不可用，但 App 功能完整）
    case appSupport
    /// 完全不可用
    case none
}

/// 主 App 与 Finder 扩展之间唯一的数据通道。
///
/// 设计要点：
/// - App Group 是首选，但 macOS 15+ 对非沙盒 App 写 Group Container 加了 SIP/TCC 保护，
///   实测有人被静默拒绝，所以必须在**真实签名进程**里探测可写性，不能只判断路径存在。
/// - 探测失败自动降级，绝不 crash。
public struct SharedChannel: Sendable {
    public static let appGroupID = "Q22C5PBSYP.com.suchen.tortoisegit"
    public static let appBundleID = "com.suchen.tortoisegit.mac"
    public static let extensionBundleID = "com.suchen.tortoisegit.mac.finderext"
    public static let urlScheme = "tortoisegit"

    public let tier: SharedChannelTier
    public let root: URL

    public var preferencesDirectory: URL {
        root.appendingPathComponent("Library/Preferences", isDirectory: true)
    }

    public var badgeCacheDirectory: URL {
        root.appendingPathComponent("Library/Caches/Badge", isDirectory: true)
    }

    public var registryFile: URL { preferencesDirectory.appendingPathComponent("repos.json") }
    public var settingsFile: URL { preferencesDirectory.appendingPathComponent("settings.json") }
    public var linkKeyFile: URL { preferencesDirectory.appendingPathComponent("link.key") }

    /// 扩展能否读到该通道（决定角标是否可能工作）。
    public var isVisibleToExtension: Bool { tier == .appGroup || tier == .applicationScripts }

    // MARK: - 解析

    public static func resolve() -> SharedChannel {
        let fm = FileManager.default

        // 1) App Group
        if let container = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            if probe(container) != .unusable {
                ensureDirectories(container)
                return SharedChannel(tier: .appGroup, root: container)
            }
        }

        // 2) Application Scripts（两个 bundle id 都试一遍）
        let home = fm.homeDirectoryForCurrentUser
        for bundleID in [appBundleID, extensionBundleID] {
            let url = home
                .appendingPathComponent("Library/Application Scripts", isDirectory: true)
                .appendingPathComponent(bundleID, isDirectory: true)
            // Application Scripts 允许「只读可用」，所以放宽到 readable
            if probe(url) != .unusable {
                ensureDirectories(url)
                return SharedChannel(tier: .applicationScripts, root: url)
            }
        }

        // 3) 私有兜底
        let fallback = home
            .appendingPathComponent("Library/Application Support/TortoiseGitMac", isDirectory: true)
        ensureDirectories(fallback)
        return SharedChannel(tier: .appSupport, root: fallback)
    }

    public enum ProbeResult: String, Sendable {
        case writable
        case readableOnly
        case unusable
    }

    /// 真实写入探测：写一个临时文件再删掉。只读探测：尝试列目录。
    public static func probe(_ url: URL) -> ProbeResult {
        let fm = FileManager.default
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)

        let marker = url.appendingPathComponent(".probe-\(UUID().uuidString)")
        do {
            try Data("probe".utf8).write(to: marker, options: .atomic)
            try? fm.removeItem(at: marker)
            return .writable
        } catch {
            let readable = (try? fm.contentsOfDirectory(atPath: url.path)) != nil
            return readable ? .readableOnly : .unusable
        }
    }

    private static func ensureDirectories(_ root: URL) {
        let fm = FileManager.default
        for sub in ["Library/Preferences", "Library/Caches/Badge"] {
            try? fm.createDirectory(at: root.appendingPathComponent(sub, isDirectory: true),
                                    withIntermediateDirectories: true)
        }
    }

    // MARK: - 读写

    public func readData(_ url: URL) -> Data? {
        try? Data(contentsOf: url)
    }

    public func writeData(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // atomic 写 = 临时文件 + rename，读者看到的永远是完整内容。
        // 别用 replaceItemAt：目标不存在时它会把文件留成 0 字节。
        try data.write(to: url, options: .atomic)
    }

    public func readRegistry() -> RepoRegistry {
        guard let data = readData(registryFile),
              let registry = try? JSONDecoder().decode(RepoRegistry.self, from: data) else {
            return RepoRegistry()
        }
        return registry
    }

    public func writeRegistry(_ registry: RepoRegistry) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeData(try encoder.encode(registry), to: registryFile)
    }
}
