import Foundation

/// 词级行内 diff。TortoiseGitMerge 会在修改行内部用更深的色块标出
/// 具体改动的词，而不是整行涂色——这里复刻这个能力。
public enum InlineDiffer {

    public struct Options: Sendable, Equatable {
        /// 比较时忽略纯空白 token
        public var ignoreWhitespace: Bool
        /// 比较前剥离行尾 `\r`
        public var ignoreCRAtEOL: Bool
        /// 比较时忽略大小写
        public var ignoreCase: Bool

        public init(ignoreWhitespace: Bool = false, ignoreCRAtEOL: Bool = false, ignoreCase: Bool = false) {
            self.ignoreWhitespace = ignoreWhitespace
            self.ignoreCRAtEOL = ignoreCRAtEOL
            self.ignoreCase = ignoreCase
        }
    }

    /// 双栏对照结果：左右两侧各自一份 token 序列，按段对齐。
    /// `.same` 段两侧文本完全一致；`.changed` 段是需要涂深色块的部分。
    public struct InlineDiff: Sendable, Equatable {
        public let left: [InlineToken]
        public let right: [InlineToken]

        public static let empty = InlineDiff(left: [], right: [])
    }

    /// 词级 diff 的护栏：超过这些阈值的行直接整行标 `.changed`，
    /// 避免 O(n·m) 的 LCS 在超长行上卡死 UI。
    static let maxTokens = 512
    static let maxDPCells = 40_000

    public static func diff(_ old: String, _ new: String,
                            options: Options = .init()) -> InlineDiff {
        // 快速路径：规范化后完全一致就不再做 LCS
        if normalize(old, options: options) == normalize(new, options: options) {
            let tokens = old.isEmpty ? [] : [InlineToken(text: old, kind: .same)]
            let newTokens = new.isEmpty ? [] : [InlineToken(text: new, kind: .same)]
            return InlineDiff(left: tokens, right: newTokens)
        }

        var oldTokens = tokenize(old)
        var newTokens = tokenize(new)

        if oldTokens.count > maxTokens || newTokens.count > maxTokens
            || oldTokens.count * newTokens.count > maxDPCells {
            // 降级：整行标为改动，两侧都有色块但不再细分
            let left = old.isEmpty ? [] : [InlineToken(text: old, kind: .changed)]
            let right = new.isEmpty ? [] : [InlineToken(text: new, kind: .changed)]
            return InlineDiff(left: left, right: right)
        }

        // LCS DP 表
        let n = oldTokens.count
        let m = newTokens.count
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                if matches(oldTokens[i], newTokens[j], options: options) {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        // 回溯生成段序列：`(same, old, new)` 或 `(changed, old, new)`
        var segments: [(kind: InlineToken.Kind, old: String, new: String)] = []
        var i = 0
        var j = 0
        while i < n && j < m {
            if matches(oldTokens[i], newTokens[j], options: options) {
                segments.append((.same, oldTokens[i], newTokens[j]))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                segments.append((.changed, oldTokens[i], ""))
                i += 1
            } else {
                segments.append((.changed, "", newTokens[j]))
                j += 1
            }
        }
        while i < n {
            segments.append((.changed, oldTokens[i], ""))
            i += 1
        }
        while j < m {
            segments.append((.changed, "", newTokens[j]))
            j += 1
        }

        // 合并相邻同类段，减少渲染节点数量
        var left: [InlineToken] = []
        var right: [InlineToken] = []
        for segment in segments {
            if segment.kind == .same, !segment.old.isEmpty {
                append(text: segment.old, kind: .same, to: &left)
                append(text: segment.new, kind: .same, to: &right)
            } else {
                if !segment.old.isEmpty { append(text: segment.old, kind: .changed, to: &left) }
                if !segment.new.isEmpty { append(text: segment.new, kind: .changed, to: &right) }
            }
        }
        return InlineDiff(left: left, right: right)
    }

    // MARK: - 内部

    private static func append(text: String, kind: InlineToken.Kind, to tokens: inout [InlineToken]) {
        if let last = tokens.last, last.kind == kind {
            tokens[tokens.count - 1] = InlineToken(text: last.text + text, kind: kind)
        } else {
            tokens.append(InlineToken(text: text, kind: kind))
        }
    }

    /// 字母/数字/下划线连续段为一个 token，其余字符（标点、空白、符号）各自成 token。
    /// 保留原字符以便拼接回原文。
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var word: [Character] = []

        func flushWord() {
            if !word.isEmpty {
                tokens.append(String(word))
                word.removeAll(keepingCapacity: true)
            }
        }

        for ch in text {
            if ch.isLetter || ch.isNumber || ch == "_" {
                word.append(ch)
            } else {
                flushWord()
                tokens.append(String(ch))
            }
        }
        flushWord()
        return tokens
    }

    private static func matches(_ a: String, _ b: String, options: Options) -> Bool {
        if options.ignoreWhitespace, isAllWhitespace(a), isAllWhitespace(b) { return true }
        let lhs = normalize(a, options: options)
        let rhs = normalize(b, options: options)
        return lhs == rhs
    }

    private static func normalize(_ text: String, options: Options) -> String {
        var value = text
        if options.ignoreCRAtEOL, value.hasSuffix("\r") {
            value = String(value.dropLast())
        }
        if options.ignoreCase { value = value.lowercased() }
        return value
    }

    private static func isAllWhitespace(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
    }
}
