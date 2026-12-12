import Foundation
import TGitCore

/// 仓库当前停留的「中断中操作」。
///
/// 以前这里返回中文代号（"合并"/"变基"…），窗口既拿它做比较又拿它显示——
/// 界面语言一变，逻辑和文案就缠在一起。改成枚举：rawValue 是稳定身份，
/// 显示走 `displayName`。
public enum GitOperation: String, Sendable, CaseIterable {
    case rebase
    case merge
    case cherryPick
    case revert

    public var displayName: String {
        switch self {
        case .rebase: return L10n.t("log.operation.rebase", "变基")
        case .merge: return L10n.t("log.operation.merge", "合并")
        case .cherryPick: return L10n.t("log.operation.cherryPick", "拣选")
        case .revert: return L10n.t("log.operation.revert", "还原提交")
        }
    }
}
