import Foundation
import TGitCore

/// 子模块里某个提交的可读信息。
///
/// 子模块的差异与普通文件完全不同：`git diff` 只会给两行 `Subproject commit …`，
/// 真正的内容要进子模块仓库里问。所以这里单独做一个"取某个 hash 的说明牌"的动作，
/// 拿不到（子模块没初始化、对象没取回）时**不报错**，只是把 `isAvailable` 置 false，
/// 让界面退化成"只有 hash 可比"的形态——这正是 TortoiseGit 里显示"未知"的那种情况。
public struct SubmoduleCommit: Sendable, Equatable {
    public let hash: String
    public let shortHash: String
    public let subject: String
    public let author: String
    public let date: Date?
    /// 分支 / 标签描述（`git describe --all` 的结果，取不到时为空）
    public let describe: String
    public let isAvailable: Bool

    public init(hash: String,
                shortHash: String,
                subject: String,
                author: String,
                date: Date?,
                describe: String,
                isAvailable: Bool) {
        self.hash = hash
        self.shortHash = shortHash
        self.subject = subject
        self.author = author
        self.date = date
        self.describe = describe
        self.isAvailable = isAvailable
    }

    /// 对象读不到时的占位（hash 仍然照实显示）
    public static func placeholder(hash: String) -> SubmoduleCommit {
        SubmoduleCommit(hash: hash,
                        shortHash: String(hash.prefix(7)),
                        subject: "",
                        author: "",
                        date: nil,
                        describe: "",
                        isAvailable: false)
    }

    public var displayTitle: String {
        isAvailable ? subject
            : L10n.t("submodule.diff.missingCommit", "（子模块里没有这个提交，先更新子模块）")
    }

    /// `git describe --all` 的输出带命名空间前缀（`tags/v1.0` / `heads/main`），
    /// 界面上直接显示反而不像标签名；`--always` 在无标签时会回退成一个短 hash，
    /// 那和左边已经显示的短 hash 重复，干脆丢掉。
    public var describeLabel: String {
        guard isAvailable, !describe.isEmpty else { return "" }
        var label = describe
        for prefix in ["tags/", "heads/", "remotes/"] where label.hasPrefix(prefix) {
            label.removeFirst(prefix.count)
            break
        }
        if label == shortHash || (label.count >= 7 && hash.hasPrefix(label)) { return "" }
        return label
    }
}

/// 子模块两个提交之间的变化类型。
///
/// 判定顺序有讲究：先看"有没有"（新增/删除），再看"是不是同一个"，
/// 然后用祖先关系区分快进与回退，只有当两个提交毫无祖先关系（或对象不可读）时
/// 才退化成比时间——这与 TortoiseGit 的判定一致，也是唯一不会误报的顺序。
public enum SubmoduleChangeKind: String, Sendable, CaseIterable {
    case fastForward
    case rewind
    case newerCommit
    case olderCommit
    case sameCommit
    case newSubmodule
    case deletedSubmodule
    case diverged
    case unknown

    public var label: String {
        switch self {
        case .fastForward: return L10n.t("submodule.kind.fastForward", "快进")
        case .rewind: return L10n.t("submodule.kind.rewind", "回退")
        case .newerCommit: return L10n.t("submodule.kind.newerCommit", "较新的提交")
        case .olderCommit: return L10n.t("submodule.kind.olderCommit", "较旧的提交")
        case .sameCommit: return L10n.t("submodule.kind.sameCommit", "同一个提交")
        case .newSubmodule: return L10n.t("submodule.kind.newSubmodule", "新增子模块")
        case .deletedSubmodule: return L10n.t("submodule.kind.deletedSubmodule", "删除子模块")
        case .diverged: return L10n.t("submodule.kind.diverged", "两侧都已前进（分叉）")
        case .unknown: return L10n.t("submodule.kind.unknown", "未知")
        }
    }

    /// 纯函数形式的判定，便于单测覆盖所有分支。
    ///
    /// - Parameters:
    ///   - from: 基准一侧的提交（nil = 该侧没有这个子模块）
    ///   - to: 目标一侧的提交（nil = 已删除）
    ///   - isAncestor: `(a, b) -> a 是否为 b 的祖先`；对象不可读时返回 nil
    ///   - fromDate/toDate: 提交时间，祖先关系不可用时的兜底比较
    public static func classify(from: String?,
                                to: String?,
                                isAncestor: ((String, String) -> Bool?)? = nil,
                                fromDate: Date? = nil,
                                toDate: Date? = nil) -> SubmoduleChangeKind {
        switch (from, to) {
        case (nil, nil):
            return .unknown
        case (_, nil):
            return .deletedSubmodule
        case (nil, _):
            return .newSubmodule
        case let (from?, to?):
            if from == to { return .sameCommit }
            if let isAncestor {
                if isAncestor(from, to) == true { return .fastForward }
                if isAncestor(to, from) == true { return .rewind }
            }
            if let fromDate, let toDate, fromDate != toDate {
                return toDate > fromDate ? .newerCommit : .olderCommit
            }
            // 两个对象都能读到、却互不为祖先 ⇒ 子模块被 reset 到了另一条线上
            if isAncestor != nil, isAncestor?(from, to) != nil { return .diverged }
            return .unknown
        }
    }
}

/// 一次子模块比较的完整结果。
public struct SubmoduleDiff: Sendable {
    public let path: String
    /// 基准一侧的说明（"索引" / "HEAD" / 某个 hash）
    public let fromLabel: String
    public let toLabel: String
    public let from: SubmoduleCommit?
    public let to: SubmoduleCommit?
    public let kind: SubmoduleChangeKind
    /// 子模块工作区有未提交改动（对应 TortoiseGit 里"脏工作区"的高亮）
    public let isDirty: Bool
    /// from→to 之间的提交数，只有快进/回退时才算得出来
    public let commitCount: Int?

    public init(path: String,
                fromLabel: String,
                toLabel: String,
                from: SubmoduleCommit?,
                to: SubmoduleCommit?,
                kind: SubmoduleChangeKind,
                isDirty: Bool,
                commitCount: Int?) {
        self.path = path
        self.fromLabel = fromLabel
        self.toLabel = toLabel
        self.from = from
        self.to = to
        self.kind = kind
        self.isDirty = isDirty
        self.commitCount = commitCount
    }

    /// 「快进（落后 3 个提交）」这类一句话结论
    public var summary: String {
        switch kind {
        case .fastForward:
            if let count = commitCount, count > 0 {
                return L10n.t("submodule.summary.fastForward", "快进（当前落后 %d 个提交）", [count])
            }
            return L10n.t("submodule.kind.fastForward", "快进")
        case .rewind:
            if let count = commitCount, count > 0 {
                return L10n.t("submodule.summary.rewind", "回退（当前领先 %d 个提交）", [count])
            }
            return L10n.t("submodule.kind.rewind", "回退")
        case .sameCommit:
            return L10n.t("submodule.kind.sameCommit", "同一个提交")
        default:
            return kind.label
        }
    }
}

extension GitRepository {

    // MARK: - 单侧信息

    /// 子模块仓库的本地路径（未初始化时目录可能不存在）
    private func submoduleURL(_ path: String) -> URL {
        root.appendingPathComponent(path)
    }

    /// 子模块是否可用（目录里有一个能用的 .git）
    private func submoduleRepositoryExists(_ path: String) async -> Bool {
        let url = submoduleURL(path)
        guard let result = try? await executor.run(["rev-parse", "--git-dir"], in: url, timeout: 15) else {
            return false
        }
        return result.exitCode == 0
    }

    /// 读取子模块里某个提交的说明牌。读不到时返回 nil，由调用方决定是否用占位。
    public func submoduleCommit(path: String, hash: String) async -> SubmoduleCommit? {
        let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = submoduleURL(path)
        // %H 完整 hash / %h 短 hash / %s 主题 / %an 作者 / %aI 严格 ISO 时间
        let format = "%H%x1f%h%x1f%s%x1f%an%x1f%aI"
        guard let result = try? await executor.run(["log", "-1", "--format=\(format)", trimmed, "--"],
                                                   in: url, timeout: 30),
              result.exitCode == 0 else { return nil }
        let fields = result.stdoutText
            .trimmingCharacters(in: .newlines)
            .components(separatedBy: "\u{1f}")
        guard fields.count >= 5 else { return nil }

        var describe = ""
        if let described = try? await executor.run(["describe", "--all", "--always", trimmed],
                                                   in: url, timeout: 20),
           described.exitCode == 0 {
            describe = described.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let formatter = Self.iso8601
        return SubmoduleCommit(hash: fields[0],
                               shortHash: fields[1],
                               subject: fields[2],
                               author: fields[3],
                               date: formatter.date(from: fields[4]),
                               describe: describe,
                               isAvailable: true)
    }

    /// 子模块工作区是否有未提交改动（含未跟踪文件）
    public func submoduleWorktreeIsDirty(path: String) async -> Bool {
        guard await submoduleRepositoryExists(path) else { return false }
        guard let result = try? await executor.run(["status", "--porcelain"],
                                                   in: submoduleURL(path), timeout: 30),
              result.exitCode == 0 else { return false }
        return !result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 主仓库里记录的某个版本下，该子模块指向的提交。
    ///
    /// - Parameter revision: `":"` 表示索引，其余按 tree-ish 解析（`HEAD` / hash / 分支名）
    public func submoduleRecordedHash(path: String, revision: String) async -> String? {
        let spec = revision == ":" ? ":\(path)" : "\(revision):\(path)"
        guard let result = try? await executor.run(["rev-parse", "--verify", spec], in: root, timeout: 20),
              result.exitCode == 0 else { return nil }
        let hash = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return hash.isEmpty ? nil : hash
    }

    /// 子模块当前检出的提交（`git submodule status` 里的那个）
    public func submoduleCheckedOutHash(path: String) async -> String? {
        guard await submoduleRepositoryExists(path) else { return nil }
        guard let result = try? await executor.run(["rev-parse", "HEAD"], in: submoduleURL(path), timeout: 20),
              result.exitCode == 0 else { return nil }
        let hash = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return hash.isEmpty ? nil : hash
    }

    // MARK: - 比较

    /// 比较子模块在两个版本之间的提交，判定快进 / 回退 / 新增 / 删除等变化类型。
    ///
    /// - Parameters:
    ///   - from: 基准版本（`":"` 为索引、`"HEAD"` 或任意 tree-ish）
    ///   - to: 目标版本；传 `nil` 表示"子模块当前检出的提交"
    public func submoduleDiff(path: String,
                              from: String = ":",
                              to: String? = nil) async -> SubmoduleDiff {
        let fromHash = await submoduleRecordedHash(path: path, revision: from)
        let toHash: String?
        if let to {
            toHash = await submoduleRecordedHash(path: path, revision: to)
        } else {
            toHash = await submoduleCheckedOutHash(path: path)
        }

        // 读不到时用占位，保证界面上 hash 不会凭空消失（未初始化的子模块就是这样）
        var fromCommit: SubmoduleCommit?
        if let fromHash {
            fromCommit = await submoduleCommit(path: path, hash: fromHash) ?? .placeholder(hash: fromHash)
        }
        var toCommit: SubmoduleCommit?
        if let toHash {
            toCommit = await submoduleCommit(path: path, hash: toHash) ?? .placeholder(hash: toHash)
        }

        // 祖先关系只有两个对象都读得到时才问得出结果；
        // 同步闭包里没法 await，所以两个方向各查一次，再交给纯函数分类器。
        var ancestorLookup: ((String, String) -> Bool?)?
        if let fromHash, let toHash, fromHash != toHash,
           await submoduleRepositoryExists(path),
           fromCommit?.isAvailable == true, toCommit?.isAvailable == true {
            let forward = await isAncestorCommit(path: path, ancestor: fromHash, descendant: toHash)
            let backward = await isAncestorCommit(path: path, ancestor: toHash, descendant: fromHash)
            ancestorLookup = { a, b in
                if a == fromHash, b == toHash { return forward }
                if a == toHash, b == fromHash { return backward }
                return nil
            }
        }

        let kind = SubmoduleChangeKind.classify(from: fromHash,
                                                to: toHash,
                                                isAncestor: ancestorLookup,
                                                fromDate: fromCommit?.date,
                                                toDate: toCommit?.date)

        var commitCount: Int?
        if kind == .fastForward || kind == .rewind,
           let fromHash, let toHash {
            let range = kind == .fastForward ? "\(fromHash)..\(toHash)" : "\(toHash)..\(fromHash)"
            if let counted = try? await executor.run(["rev-list", "--count", range],
                                                     in: submoduleURL(path), timeout: 30),
               counted.exitCode == 0 {
                commitCount = Int(counted.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        return SubmoduleDiff(path: path,
                             fromLabel: from == ":" ? L10n.t("submodule.diff.index", "索引") : from,
                             toLabel: to ?? L10n.t("submodule.diff.currentCheckout", "当前检出"),
                             from: fromCommit,
                             to: toCommit,
                             kind: kind,
                             isDirty: await submoduleWorktreeIsDirty(path: path),
                             commitCount: commitCount)
    }

    /// `git merge-base --is-ancestor`（退出码 0 = 是祖先，1 = 不是，其余 = 对象不可用）
    private func isAncestorCommit(path: String, ancestor: String, descendant: String) async -> Bool? {
        guard let result = try? await executor.run(["merge-base", "--is-ancestor", ancestor, descendant],
                                                   in: submoduleURL(path), timeout: 30) else { return nil }
        switch result.exitCode {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }
}
