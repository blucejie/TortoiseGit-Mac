import Foundation

/// 一行 blame 结果。
public struct BlameLine: Identifiable, Sendable {
    /// 行号（1 起），同时作为列表 id
    public let id: Int
    public let sha: String
    public let author: String
    public let authorTime: Date?
    public let summary: String
    /// 该行所属文件（重命名后与原文件不同）
    public let fileName: String?
    public let content: String

    public var shortSha: String { String(sha.prefix(8)) }

    /// 尚未提交的行：git 用全 0 sha 表示
    public var isUncommitted: Bool {
        sha.allSatisfy { $0 == "0" }
    }
}

/// `git blame --porcelain` 的解析器。
///
/// 选择 porcelain 而不是 `--line-porcelain`：后者每行都重复作者信息，
/// 大文件输出会膨胀十几倍。porcelain 只在每个 hunk 首行给元信息，其余行只有一个头，
/// 所以这里按 sha 缓存元信息，后出现的行自己查表。
public enum BlameParser {

    public static func parse(_ text: String) -> [BlameLine] {
        struct Meta {
            var author = ""
            var time: Date?
            var summary = ""
            var fileName: String?
        }

        var cache: [String: Meta] = [:]
        var lines: [BlameLine] = []
        var pendingSha: String?
        var pendingLine = 0
        var pendingMeta: Meta?

        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)

        for raw in rawLines {
            let line = String(raw)

            if line.hasPrefix("\t") {
                // 内容行：用缓存的元信息组装
                let content = String(line.dropFirst())
                guard let sha = pendingSha else { continue }
                let meta = pendingMeta ?? cache[sha] ?? Meta()
                cache[sha] = meta
                lines.append(BlameLine(id: pendingLine,
                                       sha: sha,
                                       author: meta.author,
                                       authorTime: meta.time,
                                       summary: meta.summary,
                                       fileName: meta.fileName,
                                       content: content))
                pendingSha = nil
                pendingMeta = nil
                continue
            }

            let fields = line.split(separator: " ").map(String.init)
            if fields.count >= 3, fields[0].count >= 7, isHex(fields[0]), Int(fields[2]) != nil {
                // 头部：<sha> <orig> <final> [<group-size>]
                pendingSha = fields[0]
                pendingLine = Int(fields[2]) ?? 0
                pendingMeta = cache[fields[0]] ?? Meta()
                continue
            }

            guard pendingSha != nil, let space = line.firstIndex(of: " ") else { continue }
            let key = String(line[line.startIndex..<space])
            let value = String(line[line.index(after: space)...])
            switch key {
            case "author":
                pendingMeta?.author = value
            case "author-time":
                if let seconds = TimeInterval(value) {
                    pendingMeta?.time = Date(timeIntervalSince1970: seconds)
                }
            case "summary":
                pendingMeta?.summary = value
            case "filename":
                pendingMeta?.fileName = value
            default:
                break
            }
        }

        return lines
    }

    private static func isHex(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isHexDigit }
    }
}

/// 汇总统计，用于 blame 表头（"12 位作者 · 最近修改 3 天前"）。
public struct BlameSummary: Sendable {
    public let authors: [(name: String, count: Int)]
    public let totalLines: Int
    public let uncommittedLines: Int
    public let latest: Date?

    public static func make(from lines: [BlameLine]) -> BlameSummary {
        var counts: [String: Int] = [:]
        var latest: Date?
        var uncommitted = 0
        for line in lines {
            if line.isUncommitted { uncommitted += 1; continue }
            counts[line.author, default: 0] += 1
            if let time = line.authorTime, time > (latest ?? .distantPast) { latest = time }
        }
        let sorted = counts.sorted { $0.value > $1.value }.map { (name: $0.key, count: $0.value) }
        return BlameSummary(authors: sorted, totalLines: lines.count,
                            uncommittedLines: uncommitted, latest: latest)
    }
}
