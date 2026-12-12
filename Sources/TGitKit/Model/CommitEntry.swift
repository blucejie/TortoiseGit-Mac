import Foundation
import TGitCore

/// 一条提交记录。
public struct CommitEntry: Sendable, Hashable, Identifiable {
    public let hash: String
    public let shortHash: String
    public let authorName: String
    public let authorEmail: String
    public let authorDate: Date
    public let committerName: String
    public let committerDate: Date
    /// 父提交哈希，合并提交会有两个以上
    public let parents: [String]
    /// `%D` 原样输出的引用串，如 `HEAD -> main, origin/main, tag: v1.0`
    public let refsRaw: String
    public let subject: String
    public let body: String

    public var id: String { hash }
    public var isMerge: Bool { parents.count > 1 }

    /// 解析 `%D` 成标签数组
    public var refs: [String] {
        refsRaw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 短哈希（确保 8 位以上，便于肉眼比对）
    public var displayHash: String { String(hash.prefix(8)) }

    public var authorInitial: String {
        String(authorName.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
    }
}

/// 提交里一个变更文件的条目，来自 `--name-status`。
public struct CommitFileChange: Sendable, Hashable, Identifiable {
    public enum Change: String, Sendable {
        case added = "A"
        case modified = "M"
        case deleted = "D"
        case renamed = "R"
        case copied = "C"
        case typeChanged = "T"
    }

    public let change: Change
    public let path: String
    public let origPath: String?

    public var id: String { "\(change.rawValue):\(path)" }

    public var statusText: String {
        switch change {
        case .added: return L10n.t("state.commit.added", "新增")
        case .modified: return L10n.t("state.commit.modified", "修改")
        case .deleted: return L10n.t("state.commit.deleted", "删除")
        case .renamed: return L10n.t("state.commit.renamed", "重命名")
        case .copied: return L10n.t("state.commit.copied", "复制")
        case .typeChanged: return L10n.t("state.commit.typeChanged", "类型变更")
        }
    }
}

/// `git log` 的读取结果，带分页游标。
public struct LogPage: Sendable {
    public let commits: [CommitEntry]
    public let hasMore: Bool
}
