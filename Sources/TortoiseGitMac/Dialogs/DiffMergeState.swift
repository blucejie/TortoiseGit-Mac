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
    @Published var selectedFileID: String? {
        didSet {
            guard oldValue != selectedFileID else { return }
            // 换文件后横向位置没有意义（每栏内容宽度都变了）
            horizontalOffset = 0
            measureContentWidths()
        }
    }

    /// 长行是否在栏内换行。关掉后每栏底部出现横向滚动条（对应 TortoiseGitMerge 的「换行」）。
    @Published private(set) var wrapLines: Bool = DiffPreferences.loadWrap()
    /// 关闭换行时两栏**共用**的横向偏移（点）。
    ///
    /// 两栏是同一份文件的左右版本，比较时看的是「同一列」的字符；
    /// 各自独立滚动会让两栏滑到不同位置、上下对不上，所以偏移只有一份：
    /// 拖任一条滚动条、在任一栏横向滚动，两栏正文一起移动。
    @Published var horizontalOffset: CGFloat = 0
    /// 两栏正文的最大宽度（点），关闭换行时才有意义
    @Published private(set) var leftContentWidth: CGFloat = 0
    @Published private(set) var rightContentWidth: CGFloat = 0

    init(options: DiffOptions = DiffPreferences.load()) {
        self.options = options
    }

    // MARK: - 数据绑定

    /// 用 options 重建 side-by-side 配对并重置导航。
    /// 选项变化后的调用方负责决定是否重跑 git（见 `needsGitReload`）。
    ///
    /// - Parameter preservingFile: 多文件窗口保存/刷新后保持当前选中的文件，避免跳回第一个。
    func bind(_ diff: UnifiedDiff, preservingFile id: String? = nil) {
        sideBySide = SideBySideDiff.build(from: diff, options: options)
        let preserved = id.flatMap { target in sideBySide.files.first { $0.id == target }?.id }
        selectedFileID = preserved ?? sideBySide.files.first?.id
        currentGroup = currentFile?.firstChangeGroup
        measureContentWidths()
    }

    /// 只重算词级高亮（ignoreCase 只影响 token 比较，不需要重跑 git）
    func rebindInline() {
        bind(currentDiff)
    }

    /// 保留最近一次绑定的原始 diff，供 rebindInline 用
    private var currentDiff: UnifiedDiff = .empty

    /// 绑定并记住原始 diff。一般入口都走这个。
    func bindAndKeep(_ diff: UnifiedDiff, preservingFile id: String? = nil) {
        currentDiff = diff
        bind(diff, preservingFile: id)
    }

    /// 新旧选项的 git 参数是否不同（决定要不要重跑 git）
    static func needsGitReload(from old: DiffOptions, to new: DiffOptions) -> Bool {
        old.gitArguments != new.gitArguments
    }

    // MARK: - 换行 / 横向滚动

    /// 切换「换行」。关闭后长行不折断，改用每栏底部的横向滚动条查看剩余内容。
    func setWrap(_ value: Bool) {
        guard wrapLines != value else { return }
        wrapLines = value
        DiffPreferences.saveWrap(value)
        horizontalOffset = 0
        measureContentWidths()
    }

    /// 横向可滚动的内容宽度：取两栏中较长的一栏，
    /// 这样两栏都能滚到各自行尾（较短的一栏滚完后留白，不影响阅读）。
    var horizontalContentWidth: CGFloat {
        max(leftContentWidth, rightContentWidth)
    }

    /// 只有关闭换行时才需要量宽度；打开换行时清零，避免残留值让滚动条误显示。
    private func measureContentWidths() {
        guard !wrapLines, let file = currentFile else {
            leftContentWidth = 0
            rightContentWidth = 0
            return
        }
        leftContentWidth = DiffTextMetrics.maxWidth(of: file.rows.compactMap { $0.left?.line.text })
        rightContentWidth = DiffTextMetrics.maxWidth(of: file.rows.compactMap { $0.right?.line.text })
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
