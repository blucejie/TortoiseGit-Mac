import Foundation

/// 版本图的一行。
///
/// 只保留渲染需要的形状信息，具体怎么画交给 UI——
/// 这样图形算法可以被单元测试覆盖，而不必截图比对。
public struct GraphRow: Identifiable, Sendable {
    public let id: String
    public let commit: CommitEntry
    /// 本提交所在的泳道
    public let lane: Int
    /// 本行绘制前，各泳道等待的提交 sha
    public let lanesBefore: [String]
    /// 本行绘制后（即下一行的起点）
    public let lanesAfter: [String]
    /// 本行涉及的最大泳道数
    public let laneCount: Int

    /// 本提交的父提交各自落在下一行的哪个泳道（用于画分叉线）
    public var parentLanes: [Int] {
        commit.parents.compactMap { sha in
            lanesAfter.firstIndex(of: sha)
        }
    }
}

/// 泳道分配算法。
///
/// 输入必须按拓扑顺序（`git log --date-order` 已经保证：父提交一定在子提交之后）。
/// 规则很朴素，但足以画出和 TortoiseGit 一致的效果：
/// 1. 若当前提交已在某个泳道等待，就占那条泳道（保持主线的连续性）；
/// 2. 否则新开一条泳道放在末尾（不插队，避免整张图左右乱跳）；
/// 3. 处理完把该泳道腾出，第一个父提交回填到这条泳道，其余父提交各占新泳道。
public enum CommitGraph {

    public static func build(_ commits: [CommitEntry]) -> [GraphRow] {
        var lanes: [String] = []
        var rows: [GraphRow] = []
        var maxLane = 1

        for commit in commits {
            var laneIndex = lanes.firstIndex(of: commit.hash)
            if laneIndex == nil {
                laneIndex = lanes.count
                lanes.append(commit.hash)
            }
            let lane = laneIndex!
            let before = lanes

            lanes.remove(at: lane)
            if let first = commit.parents.first, !lanes.contains(first) {
                lanes.insert(first, at: min(lane, lanes.count))
            }
            for parent in commit.parents.dropFirst() where !lanes.contains(parent) {
                lanes.append(parent)
            }

            let count = max(before.count, lanes.count, lane + 1)
            maxLane = max(maxLane, count)
            rows.append(GraphRow(id: commit.hash, commit: commit, lane: lane,
                                 lanesBefore: before, lanesAfter: lanes, laneCount: count))
        }
        // 所有行统一用同一宽度，避免每行缩进不同导致抖动
        return rows.map {
            GraphRow(id: $0.id, commit: $0.commit, lane: $0.lane,
                     lanesBefore: $0.lanesBefore, lanesAfter: $0.lanesAfter, laneCount: maxLane)
        }
    }

    /// 泳道配色。用固定调色板而不是随机色：同一个仓库反复打开颜色要一致。
    public static let palette: [(r: Double, g: Double, b: Double)] = [
        (0.24, 0.51, 0.90), (0.90, 0.45, 0.20), (0.30, 0.68, 0.38),
        (0.66, 0.36, 0.80), (0.85, 0.65, 0.13), (0.15, 0.65, 0.72),
        (0.86, 0.32, 0.46), (0.45, 0.55, 0.30),
    ]

    public static func color(for lane: Int) -> (r: Double, g: Double, b: Double) {
        palette[((lane % palette.count) + palette.count) % palette.count]
    }
}
