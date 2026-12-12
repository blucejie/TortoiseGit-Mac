import Foundation
import TGitCore

/// 引用日志的一条。
public struct ReflogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let hash: String
    public let shortHash: String
    /// 形如 HEAD@{3} / refs/heads/main@{1}
    public let selector: String
    public let action: String
    public let subject: String
    public let date: Date?
}

/// 仓库浏览器里的一个树节点。
public struct TreeEntry: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let isSubmodule: Bool
    public let size: Int64
    /// 100644 / 100755 / 120000 / 160000
    public let mode: String
    public let objectHash: String

    public var typeLabel: String {
        if isSubmodule { return L10n.t("props.type.submodule", "子模块") }
        if isDirectory { return L10n.t("props.type.directory", "目录") }
        if mode == "120000" { return L10n.t("props.type.symlink", "符号链接") }
        return L10n.t("props.type.file", "文件")
    }

    public var modeLabel: String {
        switch mode {
        case "100644": return "-rw-r--r--"
        case "100755": return "-rwxr-xr-x"
        case "120000": return "lrwxrwxrwx"
        case "160000": return "d---------"
        case "040000": return "drwxr-xr-x"
        default: return mode
        }
    }
}

/// 工作区状态解析、历史读取。
extension GitRepository {

    // MARK: - Blame

    /// 逐行归属。
    ///
    /// `-w` 忽略空白改动：TortoiseGit 默认开启，否则只是重排缩进就会把整段责任推给格式化的那次提交。
    public func blame(path: String, revision: String? = nil, ignoreWhitespace: Bool = true) async throws -> [BlameLine] {
        var args = ["--no-optional-locks", "-c", "core.quotepath=false", "blame",
                    "--porcelain", "--date=raw"]
        if ignoreWhitespace { args.append("-w") }
        if let revision, !revision.isEmpty { args.append(revision) }
        args += ["--", path]

        let result = try await executor.run(args, in: root, timeout: 120)
        guard result.exitCode == 0 else {
            // 未跟踪文件 git 直接报错，这里转成空结果，UI 显示"尚未提交"
            let message = result.stderr
            // 未跟踪文件、空仓库（还没有 HEAD）都拿不到归属信息，
            // 这不是错误，是"还没有历史"这个正常状态。
            let benign = ["no such path", "has only", "unknown revision",
                          "no such ref", "not a valid object name", "did not match any file"]
            if benign.contains(where: message.contains) { return [] }
            throw GitError.nonZeroExit(result.exitCode, message)
        }
        return BlameParser.parse(result.stdoutText)
    }

    // MARK: - 引用日志

    public func reflog(limit: Int = 400, ref: String? = nil) async throws -> [ReflogEntry] {
        var args = ["--no-optional-locks", "-c", "core.quotepath=false", "reflog", "show",
                    "--date=unix",
                    "--format=%H%x1f%h%x1f%gd%x1f%gs%x1f%gD"]
        args.append("-n\(limit)")
        if let ref { args.append(ref) }

        let result = try await executor.run(args, in: root, timeout: 60)
        guard result.exitCode == 0 else {
            // 空仓库没有 reflog，这不是错误
            if result.stderr.contains("does not have any commits") { return [] }
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }

        return result.stdoutText.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4 else { return nil }
            // %gd 形如 HEAD@{12}，从中剥出时间戳并不能拿到日期，
            // 所以用 %gD 里的信息只作展示，日期留空（再过 --date 也拿不到 reflog 时间）
            return ReflogEntry(hash: parts[0], shortHash: parts[1],
                               selector: parts[2], action: parts[3],
                               subject: parts.count > 4 ? parts[4] : "", date: nil)
        }
    }

    /// 带时间的 reflog（用 `--date=iso` 的另一种格式）。
    public func reflogWithDates(limit: Int = 400) async throws -> [ReflogEntry] {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "reflog", "show",
             "-n\(limit)", "--date=iso-strict", "--format=%H%x1f%h%x1f%gd%x1f%gs%x1f%gD"],
            in: root, timeout: 60)
        guard result.exitCode == 0 else {
            if result.stderr.contains("does not have any commits") { return [] }
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }
        let formatter = Self.iso8601
        return result.stdoutText.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4 else { return nil }
            // reflog 的输出里没有单独的日期列，%gd 的 selector 后面由 --date 决定格式；
            // 这里解析 "@{2026-12-01T10:00:00+08:00}" 形式的时间
            var date: Date?
            if let at = parts[2].range(of: "@{"), parts[2].hasSuffix("}") {
                let inner = String(parts[2][at.upperBound..<parts[2].index(before: parts[2].endIndex)])
                date = formatter.date(from: inner)
            }
            return ReflogEntry(hash: parts[0], shortHash: parts[1],
                               selector: parts[2], action: parts[3],
                               subject: parts.count > 4 ? parts[4] : "", date: date)
        }
    }

    // MARK: - 树浏览

    /// 列出某个提交里某个目录的内容。
    ///
    /// 用 `<rev>:<path>` 而不是 `ls-tree <rev> -- <path>`：后者在路径是目录时
    /// 只会回一行目录自身的 tree 记录，拿不到里面的文件。
    public func tree(at revision: String, path: String = "") async throws -> [TreeEntry] {
        let target = path.isEmpty ? revision : "\(revision):\(path)"
        let args = ["--no-optional-locks", "-c", "core.quotepath=false",
                    "ls-tree", "-z", "--long", target]

        let result = try await executor.run(args, in: root, timeout: 60)
        guard result.exitCode == 0 else {
            throw GitError.nonZeroExit(result.exitCode, result.stderr)
        }

        var entries: [TreeEntry] = []
        for token in String(decoding: result.stdout, as: UTF8.self).split(separator: "\u{0}") {
            // 格式：<mode> SP <type> SP <hash> SP+ <size> TAB <path>
            let text = String(token)
            guard let tab = text.firstIndex(of: "\t") else { continue }
            let meta = text[text.startIndex..<tab].split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            let fullPath = String(text[text.index(after: tab)...])
            guard meta.count >= 4 else { continue }
            let mode = meta[0]
            let type = meta[1]
            let hash = meta[2]
            let size = Int64(meta[3]) ?? 0
            let isDir = type == "tree"
            let isSubmodule = type == "commit" || mode == "160000"
            // `ls-tree <rev>:<path>` 输出的是相对该树的路径，要补回目录前缀
            let displayPath = path.isEmpty ? fullPath : "\(path)/\(fullPath)"
            entries.append(TreeEntry(id: displayPath,
                                     name: (fullPath as NSString).lastPathComponent,
                                     path: displayPath,
                                     isDirectory: isDir,
                                     isSubmodule: isSubmodule,
                                     size: size,
                                     mode: mode,
                                     objectHash: hash))
        }
        // 目录在前，同级按名字排序（Finder 一致）
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// 读取某个提交里的文件内容。二进制返回 nil。
    public func file(at revision: String, path: String) async throws -> Data? {
        let result = try await executor.run(
            ["--no-optional-locks", "show", "\(revision):\(path)"], in: root, timeout: 60)
        guard result.exitCode == 0 else { return nil }
        // 简单二进制判定：含 NUL 即视为二进制
        if result.stdout.prefix(8000).contains(0) { return nil }
        return result.stdout
    }

    /// 某个提交的元信息（作者、时间、说明），用于仓库浏览器标题栏。
    public func commitDetail(_ hash: String) async throws -> CommitEntry? {
        let result = try await executor.run(
            ["--no-optional-locks", "-c", "core.quotepath=false", "log", "-1",
             "--pretty=format:%H%x1f%h%x1f%an%x1f%ae%x1f%at%x1f%cn%x1f%ct%x1f%P%x1f%D%x1f%s%x1f%b", hash],
            in: root, timeout: 30)
        guard result.exitCode == 0 else { return nil }
        return parseLog(result.stdoutText).first
    }

    /// 当前 HEAD 的短名（分支名或短哈希），用于界面标题。
    public func headName() async -> String {
        if let result = try? await executor.run(["symbolic-ref", "--short", "-q", "HEAD"], in: root, timeout: 15),
           result.exitCode == 0 {
            let name = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        if let result = try? await executor.run(["rev-parse", "--short", "HEAD"], in: root, timeout: 15),
           result.exitCode == 0 {
            return result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "HEAD"
    }

    // MARK: - 属性

    public struct PropertyItem: Identifiable, Sendable {
        public let id = UUID()
        public let group: String
        public let key: String
        public let value: String

        public init(group: String, key: String, value: String) {
            self.group = group
            self.key = key
            self.value = value
        }
    }

    /// 收集一个路径的全部可展示属性。
    ///
    /// 保持"能拿到什么就显示什么"：拿不到的分组整块省略，而不是显示一堆 —
    /// 对未跟踪文件没必要假装有 git 对象信息。
    public func properties(of path: String) async -> [PropertyItem] {
        // 分组/字段名是给人看的，跟着界面语言走；值里的路径、哈希等保持原样
        let gDisk = L10n.t("props.group.disk", "磁盘")
        let gContent = L10n.t("props.group.content", "内容")
        let gIndex = L10n.t("props.group.index", "git 索引")
        let gLastCommit = L10n.t("props.group.lastCommit", "最近提交")
        let gAttributes = L10n.t("props.group.attributes", "属性")
        let gIgnore = L10n.t("props.group.ignore", "忽略规则")
        let kSize = L10n.t("props.key.size", "大小")
        let kModified = L10n.t("props.key.modified", "修改时间")
        let kCreated = L10n.t("props.key.created", "创建时间")
        let kPermissions = L10n.t("props.key.permissions", "权限")
        let kType = L10n.t("props.key.type", "类型")
        let kStatus = L10n.t("props.key.status", "状态")
        let kEncoding = L10n.t("props.key.encoding", "编码")
        let kLines = L10n.t("props.key.lines", "行数")
        let kCharacters = L10n.t("props.key.characters", "字符数")
        let kEntries = L10n.t("props.key.entries", "条目数")
        let kMode = L10n.t("props.key.mode", "模式")
        let kObjectHash = L10n.t("props.key.objectHash", "对象哈希")
        let kCommit = L10n.t("props.key.commit", "提交")
        let kAuthor = L10n.t("props.key.author", "作者")
        let kTime = L10n.t("props.key.time", "时间")
        let kMessage = L10n.t("props.key.message", "说明")
        let kHits = L10n.t("props.key.hits", "命中")
        var items: [PropertyItem] = []
        let absolute = root.appendingPathComponent(path).path
        let fm = FileManager.default

        // 1) 磁盘
        if let attrs = try? fm.attributesOfItem(atPath: absolute) {
            if let size = attrs[.size] as? NSNumber {
                items.append(.init(group: gDisk, key: kSize, value: Self.byteText(size.int64Value)))
            }
            if let modified = attrs[.modificationDate] as? Date {
                items.append(.init(group: gDisk, key: kModified, value: Self.dateText(modified)))
            }
            if let created = attrs[.creationDate] as? Date {
                items.append(.init(group: gDisk, key: kCreated, value: Self.dateText(created)))
            }
            if let mode = attrs[.posixPermissions] as? NSNumber {
                items.append(.init(group: gDisk, key: kPermissions, value: String(format: "%o", mode.intValue)))
            }
            if attrs[.type] as? FileAttributeType == .typeDirectory {
                items.append(.init(group: gDisk, key: kType, value: L10n.t("props.value.directory", "目录")))
            }
        } else {
            items.append(.init(group: gDisk, key: kStatus,
                                value: L10n.t("props.value.missing", "磁盘上不存在（已删除）")))
        }

        if fm.fileExists(atPath: absolute) {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: absolute), options: .mappedIfSafe) {
                if data.contains(0) {
                    items.append(.init(group: gContent, key: kEncoding,
                                value: L10n.t("props.value.binary", "二进制")))
                } else if let text = String(data: data, encoding: .utf8) {
                    let lineCount = text.isEmpty ? 0 : text.components(separatedBy: "\n").count
                    items.append(.init(group: gContent, key: kLines, value: "\(lineCount)"))
                    items.append(.init(group: gContent, key: kCharacters, value: "\(text.count)"))
                    items.append(.init(group: gContent, key: kEncoding, value: "UTF-8"))
                }
            }
        }

        // 2) git 索引。冲突文件会在索引里出现 1/2/3 三个阶段，
        //    这时候报一个阶段号只会让人困惑，直接说明"有冲突"更有用。
        if let result = try? await executor.run(["ls-files", "-s", "--", path], in: root, timeout: 30),
           result.exitCode == 0, !result.stdoutText.isEmpty {
            let entries = result.stdoutText.split(separator: "\n").compactMap { line -> (String, String, String)? in
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard let meta = parts.first else { return nil }
                let fields = meta.split(separator: " ").map(String.init)
                guard fields.count >= 3 else { return nil }
                return (fields[0], fields[1], fields[2])
            }
            let staged = entries.filter { $0.2 == "0" }
            if staged.isEmpty, !entries.isEmpty {
                let stages = Set(entries.map(\.2)).sorted().joined(separator: "/")
                items.append(.init(group: gIndex, key: kStatus,
                                value: L10n.t("props.value.conflict", "存在冲突（阶段 %@）", [stages])))
                items.append(.init(group: gIndex, key: kEntries,
                                value: L10n.t("props.value.entries", "%d 个（每个阶段一条）", [entries.count])))
            } else if let first = staged.first {
                items.append(.init(group: gIndex, key: kMode, value: first.0))
                items.append(.init(group: gIndex, key: kObjectHash, value: first.1))
            }
        }

        // 3) 最近一次提交
        if let result = try? await executor.run(
            ["-c", "core.quotepath=false", "log", "-1",
             "--format=%h%x1f%an%x1f%ad%x1f%s", "--date=iso-strict", "--", path],
            in: root, timeout: 30),
           result.exitCode == 0, !result.stdoutText.isEmpty {
            let parts = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            if parts.count >= 4 {
                items.append(.init(group: gLastCommit, key: kCommit, value: parts[0]))
                items.append(.init(group: gLastCommit, key: kAuthor, value: parts[1]))
                items.append(.init(group: gLastCommit, key: kTime, value: parts[2]))
                items.append(.init(group: gLastCommit, key: kMessage, value: parts[3]))
            }
        } else {
            items.append(.init(group: gLastCommit, key: kCommit,
                                value: L10n.t("props.value.notTracked", "（尚未纳入版本控制）")))
        }

        // 4) 属性与忽略规则。`check-attr -a` 输出 `<路径>: <属性>: <值>`
        if let result = try? await executor.run(["check-attr", "-a", "--", path], in: root, timeout: 30),
           result.exitCode == 0 {
            for line in result.stdoutText.split(separator: "\n") {
                let fields = line.components(separatedBy: ": ")
                guard fields.count >= 3 else { continue }
                let attribute = fields[fields.count - 2]
                let value = fields[fields.count - 1]
                guard !attribute.isEmpty, value != "unspecified" else { continue }
                items.append(.init(group: gAttributes, key: attribute, value: value))
            }
        }
        if let result = try? await executor.run(["check-ignore", "-v", "--", path], in: root, timeout: 30),
           result.exitCode == 0, !result.stdoutText.isEmpty {
            items.append(.init(group: gIgnore, key: kHits,
                               value: result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        return items
    }

    /// ISO8601 解析器。线程安全，模块内共用（reflog 与子模块提交都走它）。
    static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    public static func byteText(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    public static func dateText(_ date: Date) -> String {
        // DateFormatter 的 locale 决定月份名等；语言切换后要跟着换
        let formatter = Self.dateFormatter
        formatter.locale = L10n.locale
        return formatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    // MARK: - 冲突三方内容

    /// 冲突文件在索引中的三个版本。
    public struct ConflictSides: Sendable {
        public let base: String?
        public let ours: String?
        public let theirs: String?
        public let working: String
        /// 文件是否为二进制（无法做行级合并）
        public let isBinary: Bool
    }

    public func conflictSides(path: String) async throws -> ConflictSides {
        func stage(_ number: Int) async -> String? {
            guard let result = try? await executor.run(["show", ":\(number):\(path)"], in: root, timeout: 60),
                  result.exitCode == 0 else { return nil }
            if result.stdout.prefix(8000).contains(0) { return nil }
            return String(decoding: result.stdout, as: UTF8.self)
        }
        let base = await stage(1)
        let ours = await stage(2)
        let theirs = await stage(3)
        let absolute = root.appendingPathComponent(path)
        let workingData = (try? Data(contentsOf: absolute)) ?? Data()
        let isBinary = workingData.prefix(8000).contains(0)
        let working = isBinary ? "" : String(decoding: workingData, as: UTF8.self)
        return ConflictSides(base: base, ours: ours, theirs: theirs,
                             working: working, isBinary: isBinary)
    }

    /// 把冲突文件标记为已解决（写回内容并加入索引）。
    public func resolveConflict(path: String, contents: String) async throws -> GitResult {
        let absolute = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: absolute.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try contents.write(to: absolute, atomically: true, encoding: .utf8)
        return try await executor.run(["add", "--", path], in: root, timeout: 60)
    }

    /// 采用某一方。
    public enum ConflictChoice: String, Sendable {
        case ours, theirs
    }

    public func resolveConflict(path: String, choosing choice: ConflictChoice) async throws -> GitResult {
        try await executor.run(["checkout", "--\(choice.rawValue)", "--", path], in: root, timeout: 60)
    }
}
