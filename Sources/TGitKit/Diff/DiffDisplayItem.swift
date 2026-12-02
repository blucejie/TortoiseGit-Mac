import Foundation
import TGitKit

/// 差异视图的一行显示项：普通差异行，或一段被折叠起来的未改动行。
///
/// 折叠发生在显示层而不是 `SideBySideDiff` 里：折叠段展开/收起不该触发
/// 重新配对、也不该改变行号，`DiffRow` 保持原样，行号永远对应文件里的真实行。
public enum DiffDisplayItem: Identifiable, Sendable {
    case row(DiffRow)
    case collapsed(CollapsedRun)

    /// 一段被折叠的未改动行
    public struct CollapsedRun: Identifiable, Equatable, Sendable {
        public let id: String
        /// 被折叠的行数
        public let count: Int
        /// 段内第一行的 rowID（展开时用它定位，保证滚动位置不跳）
        public let anchorRowID: String
    }

    public var id: String {
        switch self {
        case .row(let row): return row.id
        case .collapsed(let run): return run.id
        }
    }
}

// MARK: - 折叠计算

extension DiffDisplayItem {
    /// 每段未改动区域两头各保留几行（TortoiseGitMerge 也是保留少量上下文）
    public static let keptContextLines = 3
    /// 少于这个行数的未改动段不值得折叠（折完只剩一行提示，反而更难读）
    public static let collapseThreshold = keptContextLines * 2 + 2

    /// 把整份行列表按折叠规则压成显示项。
    ///
    /// - Parameters:
    ///   - collapsed: 关闭时原样返回，等同「显示全部内容」
    ///   - expanded: 已经展开过的折叠段 id 集合
    public static func makeDisplayRows(file: FileSideBySide,
                                collapsed: Bool,
                                expanded: Set<String>) -> [DiffDisplayItem] {
        let rows = file.rows
        guard collapsed else { return rows.map { .row($0) } }

        var items: [DiffDisplayItem] = []
        var index = 0

        while index < rows.count {
            guard rows[index].kind == .context else {
                items.append(.row(rows[index]))
                index += 1
                continue
            }

            // 找出一整段连续的上下文行
            var end = index
            while end + 1 < rows.count, rows[end + 1].kind == .context {
                end += 1
            }

            let segment = Array(rows[index...end])
            if segment.count < collapseThreshold {
                items.append(contentsOf: segment.map { .row($0) })
                index = end + 1
                continue
            }

            // 段首/段尾紧贴文件边界时，那一头不需要保留上下文。
            // 注意首行通常是 hunk 头（不是上下文行），所以「文件开头」是 index <= 1。
            let isAtStart = index == 0 || (index == 1 && rows[0].kind == .hunkHeader)
            let isAtEnd = end == rows.count - 1
            let keepTop = isAtStart ? 0 : min(keptContextLines, segment.count)
            let keepBottom = isAtEnd ? 0 : min(keptContextLines, segment.count - keepTop)

            let middle = segment[(keepTop)..<(segment.count - keepBottom)]

            for row in segment[..<keepTop] { items.append(.row(row)) }

            if !middle.isEmpty {
                let runID = "collapse-\(middle.first!.id)"
                if expanded.contains(runID) {
                    items.append(contentsOf: middle.map { .row($0) })
                } else {
                    items.append(.collapsed(CollapsedRun(id: runID,
                                                         count: middle.count,
                                                         anchorRowID: middle.first!.id)))
                }
            }

            for row in segment[(segment.count - keepBottom)...] { items.append(.row(row)) }
            index = end + 1
        }

        return items
    }
}
