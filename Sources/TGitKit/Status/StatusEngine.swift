import Foundation
import TGitCore

/// 一个仓库的扫描结果。
public struct RepoStatus: Sendable, Equatable {
    public let root: URL
    /// 文件绝对路径 → 状态（只含非 normal 的条目）
    public let fileStates: [String: OverlayState]
    /// 目录绝对路径 → 聚合后的状态（对标 TortoiseGit 的"子项已修改"递归标记）
    public let directoryStates: [String: OverlayState]
    public let generatedAt: Date
    public let duration: TimeInterval
    /// `git status` 的原始退出码，用于诊断
    public let exitCode: Int32
    /// 当前分支（分离头指针时为 nil）
    public let branch: String?
    /// 上游分支全名（`origin/main`），没设上游时为 nil
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    /// 本次是否只扫了事件涉及的路径（增量）。诊断用，不影响状态本身的含义。
    public let isIncremental: Bool

    public var totalEntries: Int { fileStates.count + directoryStates.count }

    /// 写索引时用这个：文件状态优先，目录状态补充。
    public var allStates: [String: OverlayState] {
        var merged = directoryStates
        for (path, state) in fileStates { merged[path] = state }
        return merged
    }

    public init(root: URL,
                fileStates: [String: OverlayState],
                directoryStates: [String: OverlayState],
                generatedAt: Date,
                duration: TimeInterval,
                exitCode: Int32,
                branch: String? = nil,
                upstream: String? = nil,
                ahead: Int = 0,
                behind: Int = 0,
                isIncremental: Bool = false) {
        self.root = root
        self.fileStates = fileStates
        self.directoryStates = directoryStates
        self.generatedAt = generatedAt
        self.duration = duration
        self.exitCode = exitCode
        self.branch = branch
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.isIncremental = isIncremental
    }
}

/// 状态引擎 —— 对标 TortoiseGit 的 TGitCache。
///
/// 职责单一：给定仓库根，跑一次 `git status --porcelain=v2 -z`，把输出翻译成
/// 「绝对路径 → OverlayState」，再做目录聚合。不做缓存、不做监听、不碰 UI。
public actor StatusEngine {
    private let executor: GitExecutor

    public init(executor: GitExecutor) {
        self.executor = executor
    }

    /// 扫一次仓库。
    ///
    /// `paths` 为空时是全量扫描。非空时只问 git 这些路径（FSEvents 报过来的那几个），
    /// 把结果合并进 `base`（上一次的全量结果）—— 这是大仓库不被一次保存拖住的关键。
    public func scan(root: URL,
                     includeIgnored: Bool = true,
                     untrackedAll: Bool = true,
                     paths: [String] = [],
                     base: RepoStatus? = nil) async throws -> RepoStatus {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let relative = paths.compactMap { Self.relativePath($0, rootPath: rootPath) }
        let incremental = !relative.isEmpty && base != nil

        let result = try await executor.status(in: root,
                                               includeIgnored: includeIgnored,
                                               untrackedAll: untrackedAll,
                                               paths: relative)

        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }

        var parsed = Self.parse(porcelainV2: result.stdout, rootPath: rootPath)
        if incremental, let base {
            parsed = Self.merge(fileStates: base.fileStates,
                                partial: parsed,
                                replacingPaths: paths)
        }
        let directories = Self.aggregateDirectories(fileStates: parsed, rootPath: rootPath)
        let head = Self.parseBranchHeader(result.stdout)

        return RepoStatus(root: root,
                          fileStates: parsed,
                          directoryStates: directories,
                          generatedAt: Date(),
                          duration: result.duration,
                          exitCode: result.exitCode,
                          branch: head.sawHeader ? head.branch : base?.branch,
                          upstream: head.sawHeader ? head.upstream : base?.upstream,
                          ahead: head.sawHeader ? head.ahead : (base?.ahead ?? 0),
                          behind: head.sawHeader ? head.behind : (base?.behind ?? 0),
                          isIncremental: incremental)
    }

    /// 绝对路径 → 仓库相对路径。仓库根自身返回 nil（那是全量的意思）。
    static func relativePath(_ absolute: String, rootPath: String) -> String? {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard absolute.hasPrefix(prefix) else { return nil }
        let rel = String(absolute.dropFirst(prefix.count))
        return rel.isEmpty ? nil : rel
    }

    /// 把局部扫描结果并进上一次的全量结果。
    ///
    /// 覆盖范围内（路径本身及其子项）的旧条目先全部删掉：文件被改回干净、未跟踪文件被删掉，
    /// 都只能靠「先删后填」表现出来，光靠 git 的输出是看不见"消失"的。
    static func merge(fileStates: [String: OverlayState],
                      partial: [String: OverlayState],
                      replacingPaths paths: [String]) -> [String: OverlayState] {
        guard !paths.isEmpty else { return fileStates }
        let roots = Set(paths.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 })
        var merged = fileStates
        for path in fileStates.keys where isUnder(path, roots: roots) {
            merged[path] = nil
        }
        for (path, state) in partial { merged[path] = state }
        return merged
    }

    /// 路径本身或某一级父目录落在覆盖范围里。
    private static func isUnder(_ path: String, roots: Set<String>) -> Bool {
        if roots.contains(path) { return true }
        var parent = (path as NSString).deletingLastPathComponent
        while parent.count > 1 {
            if roots.contains(parent) { return true }
            let next = (parent as NSString).deletingLastPathComponent
            if next == parent { break }
            parent = next
        }
        return false
    }

    /// 从同一份 porcelain v2 输出里取分支信息（`--branch` 已由 GitExecutor 打开）。
    ///
    /// 与 `StatusSnapshotParser` 的分支解析保持同一套规则，但这里只切 `#` 开头的头记录，
    /// 不重复解析文件条目——扫描路径对文件状态已经解析过一遍了。
    static func parseBranchHeader(_ data: Data) -> (sawHeader: Bool, branch: String?, upstream: String?, ahead: Int, behind: Int) {
        var sawHeader = false
        var branch: String?
        var upstream: String?
        var ahead = 0
        var behind = 0

        for chunk in data.split(separator: 0, omittingEmptySubsequences: true) {
            guard chunk.first == UInt8(ascii: "#") else {
                // 头记录一定排在文件记录之前，遇到第一条文件记录就可以收工
                break
            }
            sawHeader = true
            let body = String(decoding: chunk.dropFirst(2), as: UTF8.self)
            if body.hasPrefix("branch.head ") {
                let name = String(body.dropFirst("branch.head ".count))
                branch = name == "(detached)" ? nil : name
            } else if body.hasPrefix("branch.upstream ") {
                upstream = String(body.dropFirst("branch.upstream ".count))
            } else if body.hasPrefix("branch.ab ") {
                for part in body.dropFirst("branch.ab ".count).split(separator: " ") {
                    if part.hasPrefix("+") { ahead = Int(part.dropFirst()) ?? 0 }
                    if part.hasPrefix("-") { behind = Int(part.dropFirst()) ?? 0 }
                }
            }
        }
        return (sawHeader, branch, upstream, ahead, behind)
    }

    /// `git rev-parse --show-toplevel`，用于把任意子目录归到仓库根。
    public func topLevel(of directory: URL) async throws -> URL? {
        let result = try await executor.run(["rev-parse", "--show-toplevel"], in: directory, timeout: 15)
        guard result.exitCode == 0 else { return nil }
        let path = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    // MARK: - 解析

    /// 解析 `--porcelain=v2 -z`。
    ///
    /// 记录类型：
    /// - `1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>`
    /// - `2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <X><score> <path>` 后跟一条独立的重命名前路径记录
    /// - `u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>`  未合并（冲突）
    /// - `? <path>` 未跟踪
    /// - `! <path>` 已忽略
    /// - `# ...` 分支信息头（-z 下同样以 NUL 分隔）
    static func parse(porcelainV2 data: Data, rootPath: String) -> [String: OverlayState] {
        var states: [String: OverlayState] = [:]

        // 按 NUL 切分；空块是末尾残留，跳过。
        let chunks = data.split(separator: 0, omittingEmptySubsequences: true)
        var index = 0
        while index < chunks.count {
            let chunk = chunks[index]
            index += 1
            guard let first = chunk.first else { continue }

            switch first {
            case UInt8(ascii: "#"):
                continue

            case UInt8(ascii: "?"):
                guard let path = Self.path(after: 2, in: chunk) else { continue }
                states[Self.absolute(path, rootPath: rootPath)] = .unversioned

            case UInt8(ascii: "!"):
                guard let path = Self.path(after: 2, in: chunk) else { continue }
                states[Self.absolute(path, rootPath: rootPath)] = .ignored

            case UInt8(ascii: "u"):
                // 未合并：路径是最后一个字段
                guard let path = Self.lastField(in: chunk) else { continue }
                states[Self.absolute(path, rootPath: rootPath)] = .conflicted

            case UInt8(ascii: "1"), UInt8(ascii: "2"):
                guard let record = Self.splitFields(chunk, limit: first == UInt8(ascii: "1") ? 8 : 9),
                      record.count >= 3 else { continue }
                let xy = record[1]
                let sub = record[2]
                guard let path = record.last else { continue }

                // 重命名记录后面那条是原路径，需要吞掉，否则会被当成独立记录解析
                if first == UInt8(ascii: "2"), index < chunks.count {
                    index += 1
                }

                var state = Self.state(xy: xy, sub: sub)
                if state == .normal { state = .modified }
                states[Self.absolute(path, rootPath: rootPath)] = state

            default:
                continue
            }
        }

        return states
    }

    /// XY 两列 → OverlayState。X 是索引区状态，Y 是工作区状态。
    static func state(xy: String, sub: String) -> OverlayState {
        // 子模块内容有变更（S<c><m><u>，m/u 非 '.'）→ external
        if sub.count == 4, sub.hasPrefix("S") {
            let changed = sub[sub.index(sub.startIndex, offsetBy: 2)...]
            if changed.contains("M") || changed.contains("U") { return .external }
        }
        guard xy.count == 2 else { return .modified }
        let x = xy[xy.startIndex]
        let y = xy[xy.index(after: xy.startIndex)]

        // 冲突：U 出现在任意一侧，或 AA / DD
        if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") {
            return .conflicted
        }
        if x == "A" { return .added }
        if x == "D" || y == "D" { return .deleted }
        if x == "R" || x == "C" { return .modified }   // 重命名/复制：TortoiseGit 的 replaced 状态留到二期
        if x == "M" || y == "M" || x == "T" || y == "T" { return .modified }
        return .normal
    }

    /// 目录聚合：把子项里优先级最高的状态冒泡到每一级父目录。
    ///
    /// TortoiseGit 里有独立的「递归叠加」开关，这里先固定为开启——
    /// 关掉的话资源管理器里文件夹永远干净，"哪个目录里有改动"就完全看不出来了。
    static func aggregateDirectories(fileStates: [String: OverlayState],
                                     rootPath: String) -> [String: OverlayState] {
        var directories: [String: OverlayState] = [:]
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        for (path, state) in fileStates {
            guard state != .normal, state != .ignored else { continue }
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > rootPath.count, parent.hasPrefix(rootPrefix) {
                if let existing = directories[parent] {
                    directories[parent] = OverlayState.highest(existing, state)
                } else {
                    directories[parent] = state
                }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return directories
    }

    // MARK: - 字节级辅助

    private static func absolute(_ relative: String, rootPath: String) -> String {
        // 未跟踪目录/嵌套仓库在 porcelain 里带尾斜杠（`dir/`），
        // 不去掉的话哈希与 Finder 给的 URL 路径对不上，角标永远差一个。
        var rel = relative
        while rel.count > 1 && rel.hasSuffix("/") { rel.removeLast() }
        if rel.hasPrefix("/") { return rel }
        return rootPath.hasSuffix("/") ? rootPath + rel : rootPath + "/" + rel
    }

    private static func path(after offset: Int, in chunk: Data.SubSequence) -> String? {
        guard chunk.count > offset else { return nil }
        let slice = chunk.dropFirst(offset)
        return String(decoding: slice, as: UTF8.self)
    }

    private static func lastField(in chunk: Data.SubSequence) -> String? {
        guard let space = chunk.lastIndex(of: UInt8(ascii: " ")), space < chunk.endIndex else { return nil }
        return String(decoding: chunk[(space + 1)...], as: UTF8.self)
    }

    /// 按空格切分但只切前 limit 次，最后一段保留完整路径（路径里可以有空格）。
    private static func splitFields(_ chunk: Data.SubSequence, limit: Int) -> [String]? {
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
