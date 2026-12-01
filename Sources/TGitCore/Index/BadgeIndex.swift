import Foundation

/// 一个仓库的角标索引：绝对路径哈希 → 状态。
///
/// 为什么不是 JSON/plist：
/// Finder 每次显示一个文件夹都可能对每个可见条目调一次 `requestBadgeIdentifier`，
/// 而 FinderSync 扩展被系统冷启动的预算是**毫秒级**。解析 JSON 在这个路径上不可接受，
/// 所以状态被预计算成定长记录、按哈希排序、mmap 读取，查询退化为一次二分（~1µs）。
///
/// 布局（小端）：
/// ```
/// offset 0   magic      UInt32  = 0x54474244 ("TGBD")
/// offset 4   version    UInt32  = 1
/// offset 8   count      UInt32
/// offset 12  reserved   UInt32
/// offset 16  generatedAt Double   (Unix 秒)
/// offset 24  rootHash   UInt64   (仓库根路径的哈希，用来确认索引没串仓库)
/// offset 32  entries[count] × 16 字节
///            0  pathHash UInt64
///            8  state    UInt8
///            9..15 保留（保持 8 字节对齐，方便以后加字段而不改布局）
/// ```
public enum BadgeIndexFormat {
    public static let magic: UInt32 = 0x5447_4244   // "TGBD"
    public static let version: UInt32 = 1
    public static let headerSize = 32
    public static let entrySize = 16
    public static let fileExtension = "tgbadge"

    /// FNV-1a 64。选它而不是 `hashValue`：后者每次进程启动种子不同，
    /// 主 App 写的索引扩展就读不出来了。
    public static func hash(_ string: String) -> UInt64 {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        return value
    }

    public static func fileName(forRootHash rootHash: UInt64) -> String {
        String(format: "%016llx.%@", rootHash, fileExtension)
    }
}

public struct BadgeIndexWriter {
    /// 路径 → 状态。键必须是**绝对路径**（已标准化、已解析符号链接）。
    public let entries: [String: OverlayState]
    public let repoRoot: URL
    public let generatedAt: Date

    public init(entries: [String: OverlayState], repoRoot: URL, generatedAt: Date = Date()) {
        self.entries = entries
        self.repoRoot = repoRoot
        self.generatedAt = generatedAt
    }

    public static func url(for repoRoot: URL, in channel: SharedChannel) -> URL {
        let rootHash = BadgeIndexFormat.hash(repoRoot.resolvingSymlinksInPath().standardizedFileURL.path)
        return channel.badgeCacheDirectory
            .appendingPathComponent(BadgeIndexFormat.fileName(forRootHash: rootHash))
    }

    /// 原子写入。先写临时文件再 rename —— 扩展可能正好在读，绝不能让它看到半个文件。
    @discardableResult
    public func write(into channel: SharedChannel) throws -> URL {
        let rootPath = repoRoot.resolvingSymlinksInPath().standardizedFileURL.path

        // 排序是二分查找的前提
        let sorted = entries
            .map { (BadgeIndexFormat.hash($0.key), $0.value.rawValue) }
            .sorted { $0.0 < $1.0 }

        var data = Data(capacity: BadgeIndexFormat.headerSize + sorted.count * BadgeIndexFormat.entrySize)
        data.appendLE(BadgeIndexFormat.magic)
        data.appendLE(BadgeIndexFormat.version)
        data.appendLE(UInt32(sorted.count))
        data.appendLE(UInt32(0))
        data.appendLE(generatedAt.timeIntervalSince1970)
        data.appendLE(BadgeIndexFormat.hash(rootPath))

        for (hash, state) in sorted {
            data.appendLE(hash)
            data.append(state)
            data.append(contentsOf: [UInt8](repeating: 0, count: 7))
        }

        let target = Self.url(for: repoRoot, in: channel)
        try FileManager.default.createDirectory(at: channel.badgeCacheDirectory,
                                                withIntermediateDirectories: true)
        // 直接 atomic 写：`write(options:)` 内部就是「写临时文件 → rename」，
        // 读者（扩展）永远看不到半个文件。
        // 不用 replaceItemAt —— 目标文件不存在时它会把结果留成 0 字节。
        try data.write(to: target, options: .atomic)
        return target
    }
}

/// 只读视图。扩展侧只依赖它。
public final class BadgeIndexReader {
    private let data: Data
    private let count: Int
    public let generatedAt: Date
    public let rootHash: UInt64
    public let fileURL: URL

    public init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
        guard data.count >= BadgeIndexFormat.headerSize else { return nil }
        guard data.readLE(UInt32.self, at: 0) == BadgeIndexFormat.magic else { return nil }
        guard data.readLE(UInt32.self, at: 4) == BadgeIndexFormat.version else { return nil }

        let entryCount = Int(data.readLE(UInt32.self, at: 8))
        guard data.count >= BadgeIndexFormat.headerSize + entryCount * BadgeIndexFormat.entrySize else { return nil }

        self.data = data
        self.count = entryCount
        self.generatedAt = Date(timeIntervalSince1970: data.readLE(Double.self, at: 16))
        self.rootHash = data.readLE(UInt64.self, at: 24)
        self.fileURL = url
    }

    public var entryCount: Int { count }

    public func state(forAbsolutePath path: String) -> OverlayState {
        guard count > 0 else { return .normal }
        let target = BadgeIndexFormat.hash(path)
        var low = 0
        var high = count - 1
        while low <= high {
            let mid = (low + high) / 2
            let base = BadgeIndexFormat.headerSize + mid * BadgeIndexFormat.entrySize
            let value = data.readLE(UInt64.self, at: base)
            if value == target {
                return OverlayState(rawValue: data[base + 8]) ?? .normal
            }
            if value < target { low = mid + 1 } else { high = mid - 1 }
        }
        return .normal
    }
}

// MARK: - 小端读写

private extension Data {
    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Double) {
        var v = value.bitPattern.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    /// 逐字节拼小端值。不用 `withUnsafeMutableBytes` + `copyBytes`：
    /// 在 `extension Data` 里这两个名字会被 Data 自己的实例方法遮蔽，编译不过。
    func readLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        let size = MemoryLayout<T>.size
        var value: T = 0
        for i in 0..<size {
            let byte = UInt64(self[startIndex + offset + i])
            value |= T(truncatingIfNeeded: byte << (8 * UInt64(i)))
        }
        return value
    }

    func readLE(_ type: Double.Type, at offset: Int) -> Double {
        Double(bitPattern: readLE(UInt64.self, at: offset))
    }
}
