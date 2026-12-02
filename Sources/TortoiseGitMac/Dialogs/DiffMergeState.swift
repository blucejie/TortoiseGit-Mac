import SwiftUI
import TGitKit

/// 双栏差异视图的共享导航/选项状态。
///
/// 每个宿主 session（独立差异窗口、提交对话框、日志窗口……）各持有一个实例，
/// 保证内嵌预览与独立窗口行为一致。对应 TortoiseGitMerge 的
/// 「上一个/下一个差异」导航与工具栏三个忽略选项。
@MainActor
final class DiffMergeState: ObservableObject {
    @Published var options: DiffOptions
    @Published private(set) var sideBySide: SideBySideDiff = .empty
    /// 当前差异块编号（导航落点）
    @Published var currentGroup: Int?
    /// 多文件时的当前文件
    @Published var selectedFileID: String?

    init(options: DiffOptions = DiffPreferences.load()) {
        self.options = options
    }

    // MARK: - 数据绑定

    /// 用 options 重建 side-by-side 配对并重置导航。
    /// 选项变化后的调用方负责决定是否重跑 git（见 `needsGitReload`）。
    func bind(_ diff: UnifiedDiff) {
        sideBySide = SideBySideDiff.build(from: diff, options: options)
        selectedFileID = sideBySide.files.first?.id
        currentGroup = currentFile?.firstChangeGroup
    }

    /// 只重算词级高亮（ignoreCase 只影响 token 比较，不需要重跑 git）
    func rebindInline() {
        bind(currentDiff)
    }

    /// 保留最近一次绑定的原始 diff，供 rebindInline 用
    private var currentDiff: UnifiedDiff = .empty

    /// 绑定并记住原始 diff。一般入口都走这个。
    func bindAndKeep(_ diff: UnifiedDiff) {
        currentDiff = diff
        bind(diff)
    }

    /// 新旧选项的 git 参数是否不同（决定要不要重跑 git）
    static func needsGitReload(from old: DiffOptions, to new: DiffOptions) -> Bool {
        old.gitArguments != new.gitArguments
    }

    // MARK: - 当前文件

    var currentFile: FileSideBySide? {
        sideBySide.files.first { $0.id == selectedFileID } ?? sideBySide.files.first
    }

    // MARK: - 导航

    /// 当前文件里按出现顺序排列的差异块编号
    var groups: [Int] {
        guard let file = currentFile else { return [] }
        var seen = Set<Int>()
        var list: [Int] = []
        for row in file.rows where row.kind == .changed {
            if let group = row.changeGroup, seen.insert(group).inserted {
                list.append(group)
            }
        }
        return list
    }

    var hasChanges: Bool { !groups.isEmpty }

    func nextChange() {
        let list = groups
        guard !list.isEmpty else { return }
        guard let current = currentGroup,
              let index = list.firstIndex(of: current), index + 1 < list.count else {
            currentGroup = list[0]
            return
        }
        currentGroup = list[index + 1]
    }

    func previousChange() {
        let list = groups
        guard !list.isEmpty else { return }
        guard let current = currentGroup,
              let index = list.lastIndex(of: current), index > 0 else {
            currentGroup = list[list.count - 1]
            return
        }
        currentGroup = list[index - 1]
    }

    var positionText: String {
        let list = groups
        guard !list.isEmpty else { return "无差异" }
        if let current = currentGroup, let index = list.firstIndex(of: current) {
            return "\(index + 1) / \(list.count)"
        }
        return "1 / \(list.count)"
    }
}
