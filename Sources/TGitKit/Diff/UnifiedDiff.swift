import Foundation

/// 统一 diff 模型。用于提交窗口的预览、日志窗口的补丁显示、差异窗口的全文浏览。
public struct UnifiedDiff: Sendable {
    public var files: [FileDiff]
    public var rawText: String
    /// 命令执行耗时，用于状态栏显示
    public var duration: TimeInterval

    public init(files: [FileDiff], rawText: String, duration: TimeInterval) {
        self.files = files
        self.rawText = rawText
        self.duration = duration
    }

    public static let empty = UnifiedDiff(files: [], rawText: "", duration: 0)

    public var isEmpty: Bool { files.isEmpty }
    public var totalAdded: Int { files.reduce(0) { $0 + $1.addedCount } }
    public var totalDeleted: Int { files.reduce(0) { $0 + $1.deletedCount } }
}

public struct FileDiff: Sendable, Identifiable {
    public let oldPath: String
    public let newPath: String
    public let isBinary: Bool
    public let isNew: Bool
    public let isDeleted: Bool
    public let hunks: [DiffHunk]
    /// 文件头（`diff --git` 到第一个 `@@` 之间）原样保留，用于展示索引哈希与模式变更
    public let headerLines: [String]

    public var id: String { "\(oldPath)→\(newPath)" }
    public var displayPath: String { isNew ? newPath : (isDeleted ? oldPath : newPath) }

    public var addedCount: Int {
        hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .addition }.count }
    }
    public var deletedCount: Int {
        hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .deletion }.count }
    }
    public var isRename: Bool { oldPath != newPath && !isNew && !isDeleted }
}

public struct DiffHunk: Sendable, Identifiable {
    public let header: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    /// `@@ ... @@` 之后的函数名/上下文提示
    public let section: String
    public let lines: [DiffLine]

    public var id: String { header }
}

public struct DiffLine: Sendable, Identifiable {
    public enum Kind: Sendable {
        case context
        case addition
        case deletion
        /// `\ No newline at end of file`
        case marker
    }

    public let id = UUID()
    public let kind: Kind
    /// 不含前导 `+`/`-`/空格的正文
    public let text: String
    public let oldLine: Int?
    public let newLine: Int?

    public init(kind: Kind, text: String, oldLine: Int?, newLine: Int?) {
        self.kind = kind
        self.text = text
        self.oldLine = oldLine
        self.newLine = newLine
    }
}

/// 解析 `git diff` 的统一输出。
///
/// 只处理 `--no-color` 的纯文本输出。刻意不用 `--word-diff` 或外部 diff 工具：
/// TortoiseGit 默认也是逐行统一 diff，用户在这一点上有明确的肌肉记忆。
public enum UnifiedDiffParser {

    /// CRLF 文件的行在 diff 输出里尾部会带一个 `\r`（`-`/`+` 前缀之后、行尾 `\n` 之前）。
    /// 不剥掉的话：双栏会把 `\r` 渲染成看不见的字符导致行宽算错，行内编辑保存时也会把它写进缓冲区。
    private static func stripCR(_ text: String) -> String {
        text.hasSuffix("\r") ? String(text.dropLast()) : text
    }

    public static func parse(_ text: String, duration: TimeInterval = 0) -> UnifiedDiff {
        var lines = text.components(separatedBy: "\n")
        // diff 输出必然以换行结尾，切分后最后会多出一个空串。
        // 不丢掉它，每个 hunk 末尾就会凭空多一行上下文（空文本的行号还会被算进去）。
        // 真正的空上下文行在 git 输出里是"一个空格"，不会变成空串，所以这样剪是安全的。
        if lines.last == "" { lines.removeLast() }

        var files: [FileDiff] = []

        var index = 0
        while index < lines.count {
            let line = lines[index]

            if line.hasPrefix("diff --git ") {
                let result = parseFile(lines: lines, start: index)
                if let file = result.file {
                    files.append(file)
                }
                index = result.nextIndex
                continue
            }

            // 没有 `diff --git` 头但直接给了 hunk（`git diff --no-index` 某些情形）
            if line.hasPrefix("@@") , !files.isEmpty {
                index += 1
                continue
            }
            index += 1
        }

        return UnifiedDiff(files: files, rawText: text, duration: duration)
    }

    private static func parseFile(lines: [String], start: Int) -> (file: FileDiff?, nextIndex: Int) {
        var index = start
        var oldPath = ""
        var newPath = ""
        var isBinary = false
        var isNew = false
        var isDeleted = false
        var headerLines: [String] = []
        var hunks: [DiffHunk] = []

        // 文件头
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("@@") { break }
            if line.hasPrefix("diff --git ") && index != start { break }

            headerLines.append(line)

            if line.hasPrefix("new file mode") { isNew = true }
            if line.hasPrefix("deleted file mode") { isDeleted = true }
            if line.hasPrefix("Binary files") || line.hasPrefix("GIT binary patch") { isBinary = true }

            if line.hasPrefix("--- ") {
                let value = String(line.dropFirst(4))
                oldPath = normalize(value)
            } else if line.hasPrefix("+++ ") {
                let value = String(line.dropFirst(4))
                newPath = normalize(value)
            } else if line.hasPrefix("rename from ") {
                oldPath = String(line.dropFirst("rename from ".count))
            } else if line.hasPrefix("rename to ") {
                newPath = String(line.dropFirst("rename to ".count))
            }
            index += 1
        }

        // 如果 --- / +++ 缺失（二进制或模式变更），从 diff --git 行兜底取路径
        if oldPath.isEmpty || newPath.isEmpty {
            if let first = headerLines.first, first.hasPrefix("diff --git ") {
                let rest = String(first.dropFirst("diff --git ".count))
                let parts = splitGitHeaderPaths(rest)
                if parts.count == 2 {
                    if oldPath.isEmpty { oldPath = normalize(parts[0]) }
                    if newPath.isEmpty { newPath = normalize(parts[1]) }
                }
            }
        }

        // hunk 体
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("diff --git ") { break }
            guard line.hasPrefix("@@") else {
                index += 1
                continue
            }

            let parsed = parseHunkHeader(line)
            var cursor = index + 1
            var oldLine = parsed.oldStart
            var newLine = parsed.newStart
            var body: [DiffLine] = []

            while cursor < lines.count {
                let raw = lines[cursor]
                if raw.hasPrefix("@@") || raw.hasPrefix("diff --git ") { break }

                if raw.hasPrefix("+") {
                    body.append(DiffLine(kind: .addition,
                                         text: stripCR(String(raw.dropFirst())),
                                         oldLine: nil, newLine: newLine))
                    newLine += 1
                } else if raw.hasPrefix("-") {
                    body.append(DiffLine(kind: .deletion,
                                         text: stripCR(String(raw.dropFirst())),
                                         oldLine: oldLine, newLine: nil))
                    oldLine += 1
                } else if raw.hasPrefix("\\") {
                    body.append(DiffLine(kind: .marker, text: raw, oldLine: nil, newLine: nil))
                } else {
                    // 上下文行以单个空格开头；空行在末尾可能被吃掉，按上下文处理
                    let text = raw.hasPrefix(" ") ? String(raw.dropFirst()) : raw
                    body.append(DiffLine(kind: .context, text: stripCR(text),
                                         oldLine: oldLine, newLine: newLine))
                    oldLine += 1
                    newLine += 1
                }
                cursor += 1
            }

            hunks.append(DiffHunk(header: line,
                                  oldStart: parsed.oldStart,
                                  oldCount: parsed.oldCount,
                                  newStart: parsed.newStart,
                                  newCount: parsed.newCount,
                                  section: parsed.section,
                                  lines: body))
            index = cursor
        }

        guard !oldPath.isEmpty || !newPath.isEmpty else { return (nil, index) }

        return (FileDiff(oldPath: oldPath,
                         newPath: newPath,
                         isBinary: isBinary,
                         isNew: isNew,
                         isDeleted: isDeleted,
                         hunks: hunks,
                         headerLines: headerLines),
                index)
    }

    /// `@@ -12,7 +12,9 @@ func foo()` → 数值 + 尾随上下文
    private static func parseHunkHeader(_ line: String) -> (oldStart: Int, oldCount: Int,
                                                           newStart: Int, newCount: Int, section: String) {
        var oldStart = 1, oldCount = 1, newStart = 1, newCount = 1
        var section = ""

        if let closeRange = line.range(of: "@@", range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex) {
            let inner = line[line.index(line.startIndex, offsetBy: 2)..<closeRange.lowerBound]
            section = String(line[closeRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            for token in inner.split(separator: " ") {
                if token.hasPrefix("-") {
                    let numbers = token.dropFirst().split(separator: ",")
                    oldStart = Int(numbers.first ?? "1") ?? 1
                    oldCount = numbers.count > 1 ? (Int(numbers[1]) ?? 1) : 1
                } else if token.hasPrefix("+") {
                    let numbers = token.dropFirst().split(separator: ",")
                    newStart = Int(numbers.first ?? "1") ?? 1
                    newCount = numbers.count > 1 ? (Int(numbers[1]) ?? 1) : 1
                }
            }
        }
        return (oldStart, oldCount, newStart, newCount, section)
    }

    /// `a/foo bar.txt b/foo bar.txt` → ["a/foo bar.txt", "b/foo bar.txt"]
    private static func splitGitHeaderPaths(_ rest: String) -> [String] {
        // 优先按 " b/" 切，路径里含 " b/" 的概率极低
        if let range = rest.range(of: " b/", options: .backwards) {
            return [String(rest[..<range.lowerBound]), "b/" + String(rest[range.upperBound...])]
        }
        return rest.split(separator: " ").map(String.init)
    }

    private static func normalize(_ path: String) -> String {
        var value = path
        if value == "/dev/null" { return "" }
        if value.hasPrefix("a/") || value.hasPrefix("b/") { value = String(value.dropFirst(2)) }
        // git 对含特殊字符的路径会加引号
        if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count > 1 {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }
}
