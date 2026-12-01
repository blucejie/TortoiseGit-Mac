import Foundation

/// 把 `git status --porcelain=v2 -z` 的输出解析成 `StatusSnapshot`。
///
/// 单独成一个类型而不是塞进 `StatusEngine`，是因为角度箭头的两套消费者
/// （Finder 角标只要状态、提交对话框要 XY 明细）需要同一份解析，避免两处实现漂移。
public enum StatusSnapshotParser {

    public static func parse(porcelainV2 data: Data,
                             root: URL,
                             duration: TimeInterval) -> StatusSnapshot {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path

        var entries: [StatusEntry] = []
        var branch: String?
        var upstream: String?
        var ahead = 0
        var behind = 0
        var headOID: String?

        let chunks = data.split(separator: UInt8(0), omittingEmptySubsequences: true)
        var index = 0

        while index < chunks.count {
            let chunk = chunks[index]
            index += 1
            guard let first = chunk.first else { continue }

            switch first {
            case UInt8(ascii: "#"):
                let header = String(decoding: chunk, as: UTF8.self)
                let body = header.dropFirst(2)   // 跳过 "# "
                if body.hasPrefix("branch.oid ") {
                    let oid = String(body.dropFirst("branch.oid ".count))
                    headOID = oid == "(initial)" ? nil : oid
                } else if body.hasPrefix("branch.head ") {
                    let name = String(body.dropFirst("branch.head ".count))
                    branch = name == "(detached)" ? nil : name
                } else if body.hasPrefix("branch.upstream ") {
                    upstream = String(body.dropFirst("branch.upstream ".count))
                } else if body.hasPrefix("branch.ab ") {
                    // 形如 "+3 -1"
                    let parts = body.dropFirst("branch.ab ".count).split(separator: " ")
                    for part in parts {
                        if part.hasPrefix("+") { ahead = Int(part.dropFirst()) ?? 0 }
                        if part.hasPrefix("-") { behind = Int(part.dropFirst()) ?? 0 }
                    }
                }

            case UInt8(ascii: "?"):
                guard let rel = field(after: 2, in: chunk) else { continue }
                entries.append(makeEntry(path: rel, x: nil, y: nil, sub: "N...",
                                         origPath: nil, kind: .untracked, rootPath: rootPath))

            case UInt8(ascii: "!"):
                guard let rel = field(after: 2, in: chunk) else { continue }
                entries.append(makeEntry(path: rel, x: nil, y: nil, sub: "N...",
                                         origPath: nil, kind: .ignored, rootPath: rootPath))

            case UInt8(ascii: "u"):
                // u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>
                guard let parts = split(chunk, limit: 10), parts.count >= 3 else { continue }
                let xy = parts[1]
                let sub = parts[2]
                guard let rel = parts.last else { continue }
                entries.append(makeEntry(path: rel, x: xy.first, y: xy.count > 1 ? xy[xy.index(after: xy.startIndex)] : nil,
                                         sub: sub, origPath: nil, kind: .unmerged, rootPath: rootPath))

            case UInt8(ascii: "1"), UInt8(ascii: "2"):
                let isRename = first == UInt8(ascii: "2")
                // 1: XY sub mH mI mW hH hI path           → 8 个空格
                // 2: XY sub mH mI mW hH hI Xscore path    → 9 个空格
                guard let parts = split(chunk, limit: isRename ? 9 : 8), parts.count >= 3 else { continue }
                let xy = parts[1]
                let sub = parts[2]
                guard let rel = parts.last else { continue }

                var origRel: String?
                if isRename {
                    // 紧随其后的一条独立 NUL 记录就是原路径
                    if index < chunks.count, let next = chunks[index].first, next != UInt8(ascii: "#") {
                        origRel = String(decoding: chunks[index], as: UTF8.self)
                        index += 1
                    }
                }

                let x = xy.first
                let y = xy.count > 1 ? xy[xy.index(after: xy.startIndex)] : nil
                entries.append(makeEntry(path: rel, x: x, y: y, sub: sub,
                                         origPath: origRel, kind: .tracked, rootPath: rootPath))

            default:
                continue
            }
        }

        // 路径排序：TortoiseGit 的列表按路径字典序，目录内文件连续，方便扫读
        entries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        return StatusSnapshot(root: root,
                              branch: branch,
                              upstream: upstream,
                              ahead: ahead,
                              behind: behind,
                              headOID: headOID,
                              entries: entries,
                              generatedAt: Date(),
                              duration: duration)
    }

    // MARK: - 辅助

    private static func makeEntry(path: String,
                                  x: Character?,
                                  y: Character?,
                                  sub: String,
                                  origPath: String?,
                                  kind: StatusEntry.Kind,
                                  rootPath: String) -> StatusEntry {
        var rel = path
        // 未跟踪目录在 porcelain 里带尾斜杠（`dir/`），去掉才能与 Finder 路径对齐
        while rel.count > 1 && rel.hasSuffix("/") { rel.removeLast() }
        let abs = rel.hasPrefix("/") ? rel
            : (rootPath.hasSuffix("/") ? rootPath + rel : rootPath + "/" + rel)
        return StatusEntry(path: rel,
                           absolutePath: abs,
                           x: x,
                           y: y,
                           sub: sub,
                           origPath: origPath,
                           kind: kind)
    }

    private static func field(after offset: Int, in chunk: Data.SubSequence) -> String? {
        guard chunk.count > offset else { return nil }
        return String(decoding: chunk.dropFirst(offset), as: UTF8.self)
    }

    /// 按空格切分前 `limit` 次，最后一段保留完整路径（路径里可能有空格）。
    private static func split(_ chunk: Data.SubSequence, limit: Int) -> [String]? {
        var fields: [String] = []
        var start = chunk.startIndex
        var splits = 0
        var cursor = chunk.startIndex
        while cursor < chunk.endIndex {
            if chunk[cursor] == UInt8(ascii: " ") && splits < limit {
                fields.append(String(decoding: chunk[start..<cursor], as: UTF8.self))
                start = chunk.index(after: cursor)
                splits += 1
            }
            cursor = chunk.index(after: cursor)
        }
        fields.append(String(decoding: chunk[start...], as: UTF8.self))
        return fields
    }
}
