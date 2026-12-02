import Foundation

/// 两提交对比的选择决策：⌘ 点击某个提交时应该做什么。
///
/// 纯函数、无 UI 依赖，供 LogSession 消费、TGitCoreTests 覆盖。
public enum ComparisonPlan: Equatable {
    /// 目标已是当前副选 → 退出对比
    case exit
    /// 没有主选 → 把目标设为主选（对比前的第一击）
    case becomePrimary
    /// 已有主选且目标不同 → 目标设为副选，进入/切换对比
    case becomeSecondary
    /// 目标已是主选 → 轻提示引导点另一个提交（不能静默吞掉）
    case alreadyPrimary
}

public enum CommitComparison {
    /// 根据「当前副选 / 当前主选 / 被点击目标」三个哈希，决定对比模式的下一个动作。
    /// - Parameters:
    ///   - comparisonHash: 当前对比副选哈希（nil = 非对比模式）
    ///   - selectedHash: 当前主选哈希（可能为 nil，例如窗口刚打开还没自动选中）
    ///   - target: 被点击提交的哈希
    public static func plan(comparisonHash: String?, selectedHash: String?, target: String) -> ComparisonPlan {
        if comparisonHash == target { return .exit }
        if selectedHash == target { return .alreadyPrimary }
        if selectedHash == nil { return .becomePrimary }
        return .becomeSecondary
    }
}
