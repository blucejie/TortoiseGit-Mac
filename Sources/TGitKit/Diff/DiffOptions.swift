import Foundation

/// 差异显示选项。对应 Windows TortoiseGitMerge 工具栏上的
/// 「忽略空白更改 / 忽略行尾更改 / 忽略大小写更改」三个开关。
///
/// `ignoreWhitespace` 与 `ignoreCRAtEOL` 直接作为 git 参数生效；
/// `ignoreCase` 是 git diff 不支持的（实测传 `--ignore-case` 退出码 255），
/// 只在词级行内高亮（`InlineDiffer`）的比较层实现。
public struct DiffOptions: Sendable, Equatable, Codable {
    /// 忽略所有空白变化（git `-w`）
    public var ignoreWhitespace: Bool
    /// 忽略行尾 CR 变化（git `--ignore-cr-at-eol`，CRLF/LF 混用仓库很需要）
    public var ignoreCRAtEOL: Bool
    /// 忽略大小写变化。只在词级高亮层生效，不改变变更行的判定。
    public var ignoreCase: Bool

    public init(ignoreWhitespace: Bool = false, ignoreCRAtEOL: Bool = false, ignoreCase: Bool = false) {
        self.ignoreWhitespace = ignoreWhitespace
        self.ignoreCRAtEOL = ignoreCRAtEOL
        self.ignoreCase = ignoreCase
    }

    /// 缺字段时按默认值补齐，保证旧版本持久化数据能读回来
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ignoreWhitespace = try container.decodeIfPresent(Bool.self, forKey: .ignoreWhitespace) ?? false
        self.ignoreCRAtEOL = try container.decodeIfPresent(Bool.self, forKey: .ignoreCRAtEOL) ?? false
        self.ignoreCase = try container.decodeIfPresent(Bool.self, forKey: .ignoreCase) ?? false
    }

    public static let `default` = DiffOptions()

    /// 只返回 git 能接受的参数；`ignoreCase` 刻意不在这里。
    public var gitArguments: [String] {
        var args: [String] = []
        if ignoreWhitespace { args.append("-w") }
        if ignoreCRAtEOL { args.append("--ignore-cr-at-eol") }
        return args
    }

    /// 词级比较时使用的选项视图（全部三项都参与）。
    public var inlineComparisonOptions: InlineDiffer.Options {
        InlineDiffer.Options(ignoreWhitespace: ignoreWhitespace,
                             ignoreCRAtEOL: ignoreCRAtEOL,
                             ignoreCase: ignoreCase)
    }
}
