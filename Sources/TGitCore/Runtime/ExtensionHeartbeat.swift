import Foundation

/// Finder 扩展每次被系统加载时写下的"我活着"凭据。
///
/// 存在的理由：这台机器上 `pluginkit -m` 被系统禁用（返回
/// `unauthorized discovery flag (PKDiscoverAll)`），截屏权限又不在手上，
/// 于是"扩展到底有没有被 Finder 拉起来"没有可观测信号。
///
/// 心跳文件把这件事变成可读的文件事实：
///   文件出现 + startedAt 是刚才  → 扩展进程被拉起了
///   文件里 repoCount 非 0        → 沙盒扩展能读 App Group（V2 的真实证据）
///   文件时间戳随菜单点击变化      → 菜单回调链路通
///
/// 落点固定在 `Library/Caches/Badge/heartbeat.json`（App Group 容器内），
/// 主 App 从外部直接读，不经过任何 IPC。
public struct ExtensionHeartbeat: Codable, Sendable {
    /// 写入时刻
    public var startedAt: Date
    /// 扩展进程 pid
    public var pid: Int32
    /// 解析到的共享通道层级
    public var tier: String
    /// 通道根路径
    public var channelRoot: String
    /// 从注册表读到的仓库数（>0 证明沙盒侧能读 App Group）
    public var repoCount: Int
    /// 成功注册的角标种类数
    public var badgeCount: Int
    /// 是否读到了签名密钥
    public var hasSigningKey: Bool
    /// 自检按钮被点过几次（用来验证菜单回调）
    public var selfCheckCount: Int
    /// 扩展 bundle 版本
    public var bundleVersion: String
    /// 系统实际使用的 principal class 名（能反查 Info.plist 是否配对）
    public var principalClass: String

    public init(startedAt: Date = Date(),
                pid: Int32 = 0,
                tier: String = "",
                channelRoot: String = "",
                repoCount: Int = 0,
                badgeCount: Int = 0,
                hasSigningKey: Bool = false,
                selfCheckCount: Int = 0,
                bundleVersion: String = "",
                principalClass: String = "") {
        self.startedAt = startedAt
        self.pid = pid
        self.tier = tier
        self.channelRoot = channelRoot
        self.repoCount = repoCount
        self.badgeCount = badgeCount
        self.hasSigningKey = hasSigningKey
        self.selfCheckCount = selfCheckCount
        self.bundleVersion = bundleVersion
        self.principalClass = principalClass
    }

    /// 距写入已过去多少秒（主 App 用它判断"扩展是否还活着"）。
    public func age(now: Date = Date()) -> TimeInterval {
        now.timeIntervalSince(startedAt)
    }

    /// 判定标准：60 秒内写过，视为存活。
    public func isFresh(now: Date = Date()) -> Bool {
        age(now: now) < 60
    }
}

public enum ExtensionHeartbeatFile {
    public static let fileName = "heartbeat.json"

    public static func url(in channel: SharedChannel) -> URL {
        channel.badgeCacheDirectory.appendingPathComponent(fileName)
    }

    public static func read(in channel: SharedChannel) -> ExtensionHeartbeat? {
        guard let data = channel.readData(url(in: channel)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ExtensionHeartbeat.self, from: data)
    }

    public static func write(_ heartbeat: ExtensionHeartbeat, in channel: SharedChannel) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(heartbeat) else { return }
        try? channel.writeData(data, to: url(in: channel))
    }
}
