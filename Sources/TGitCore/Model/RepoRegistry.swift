import Foundation

/// 仓库注册表：告诉 Finder 扩展应该监控哪些目录。
public struct RepoRef: Codable, Sendable, Hashable, Identifiable {
    public var root: String
    public var badge: Bool
    public var lastSeenAt: Double
    /// 是否位于 File Provider 目录（iCloud/Dropbox/OneDrive），这类目录无法显示角标。
    public var isFileProvider: Bool

    public var id: String { root }

    public init(root: String, badge: Bool = true, lastSeenAt: Double = Date().timeIntervalSince1970, isFileProvider: Bool = false) {
        self.root = root
        self.badge = badge
        self.lastSeenAt = lastSeenAt
        self.isFileProvider = isFileProvider
    }
}

public struct RepoRegistry: Codable, Sendable {
    public var version: Int
    public var repos: [RepoRef]

    public init(version: Int = 1, repos: [RepoRef] = []) {
        self.version = version
        self.repos = repos
    }
}

/// 与 File Provider 目录的冲突无法绕过，必须提前识别。
public enum FileProviderDetector {
    private static let markers = [
        "/Library/Mobile Documents",   // iCloud Drive
        "/Library/CloudStorage",       // Dropbox / OneDrive / Google Drive
    ]

    public static func isFileProviderPath(_ path: String) -> Bool {
        markers.contains { path.contains($0) }
    }
}
