import SwiftUI
import TGitCore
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
            expandedCollapses.removeAll()
            rebuildDisplayRows()
            measureContentWidths()
            rebuildFindMatches()
            reloadBinary()
        }
    }

    // MARK: - 二进制文件

    /// 二进制文件两侧内容的取法。宿主在绑定 diff 之前按自己的比较模式设置；
    /// 没有设置时二进制文件只显示标题，不逐字节比较。
    var binaryContext: BinaryDiffContext?
    weak var binaryRepository: GitRepository?
    /// 当前文件的逐字节比较结果（不是二进制文件、或还没读完时为 nil）
    @Published private(set) var binaryDiff: BinaryDiffModel?
    @Published private(set) var isBinaryLoading = false
    /// 读取失败的原因
    @Published private(set) var binaryErrorText: String?
    /// 每次重新读取加一，过期的读取结果据此丢弃
    private var binaryToken = 0

    /// 当前选中的文件是二进制文件（没有逐行差异可显示）
    var currentFileIsBinary: Bool { currentFile?.file.isBinary == true }

    /// 重新读取当前二进制文件的两侧内容。切换文件、重新绑定 diff 时都会走到这里。
    func reloadBinary() {
        binaryToken += 1
        let token = binaryToken
        binaryDiff = nil
        binaryErrorText = nil
        guard currentFileIsBinary,
              let context = binaryContext,
              let repository = binaryRepository,
              let file = currentFile?.file else {
            isBinaryLoading = false
            return
        }
        isBinaryLoading = true
        Task { [weak self] in
            do {
                let model = try await repository.loadBinaryDiff(for: file, context: context)
                guard let self, self.binaryToken == token else { return }
                self.binaryDiff = model
                self.isBinaryLoading = false
            } catch {
                guard let self, self.binaryToken == token else { return }
                self.binaryErrorText = String(describing: error)
                self.isBinaryLoading = false
            }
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

    /// 是否把空格/制表符画成可见标记（对应 TortoiseGitMerge 的 Ctrl+T）
    @Published private(set) var showsWhitespace: Bool = DiffPreferences.loadShowWhitespace()
    /// 字号/Tab 宽度变化的版本号。
    ///
    /// `DiffTextMetrics` 是静态的，SwiftUI 感知不到它的变化；把这个计数作为
    /// `MergeRowView` 的入参，值一变所有行就会重绘，同时也能拿到真实依赖关系。
    @Published private(set) var typographyRevision: Int = 0

    // MARK: - 折叠

    /// 是否折叠长段未改动行（对应 TortoiseGitMerge 的 Ctrl+L）。
    /// 默认关闭：默认行为是显示文件全部内容。
    @Published private(set) var collapseUnchanged: Bool = DiffPreferences.loadCollapse()
    /// 压平后的显示项（含折叠占位行）
    @Published private(set) var displayRows: [DiffDisplayItem] = []
    /// 已展开的折叠段 id
    private var expandedCollapses: Set<String> = []
    /// 查找/跳转需要落到折叠段里时，临时把折叠全部展开；
    /// 用户再点一次「折叠」开关就恢复
    @Published private(set) var collapseSuspended = false

    // MARK: - 查找 / 高亮

    /// 查找栏是否显示
    @Published var isFindVisible = false
    @Published var findQuery = ""
    /// 当前要高亮的文本（查找词或双击选中的词）
    @Published private(set) var highlightText: String?
    /// 命中行的 rowID，按文件顺序
    @Published private(set) var findMatchRowIDs: [String] = []
    /// 当前命中序号（0 起）
    @Published private(set) var findIndex = 0

    // MARK: - 滚动位置（定位条用）

    /// 滚动位置单独放在一个小的可观察对象里：如果塞进本类，每一帧滚动都会
    /// 触发整个差异视图重算 body，几万行时明显掉帧。定位条只观察它。
    let scrollTracker = DiffScrollTracker()

    /// 请求滚动到某一行。用递增 token 保证「连续两次滚到同一行」也能触发。
    struct ScrollRequest: Equatable {
        let rowID: String
        let token: Int
        let animated: Bool
    }
    @Published private(set) var scrollRequest: ScrollRequest?
    private var scrollToken = 0

    init(options: DiffOptions = DiffPreferences.load()) {
        self.options = options
        // 每个差异视图创建时对齐一次全局度量，保证行内编辑器与正文同字体
        DiffTextMetrics.apply(fontSize: DiffPreferences.loadFontSize(),
                              tabWidth: DiffPreferences.loadTabWidth())
    }

    /// 设置界面改了字号 / Tab 宽度 / 显示空白后由视图层调用。
    func refreshViewOptions() {
        DiffTextMetrics.apply(fontSize: DiffPreferences.loadFontSize(),
                              tabWidth: DiffPreferences.loadTabWidth())
        showsWhitespace = DiffPreferences.loadShowWhitespace()
        typographyRevision &+= 1
        // 字号变了，最宽行的点数也变了，横向滚动范围要重算
        measureContentWidths()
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
        expandedCollapses.removeAll()
        rebuildDisplayRows()
        measureContentWidths()
        reloadBinary()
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

    /// 切换「显示空白字符」。开启后空格画成 `·`、制表符画成 `→`，
    /// 排查缩进与行尾空格造成的「假改动」时用（对应 TortoiseGitMerge 的 Ctrl+T）。
    func setShowWhitespace(_ value: Bool) {
        guard showsWhitespace != value else { return }
        showsWhitespace = value
        DiffPreferences.saveShowWhitespace(value)
    }

    func toggleWhitespace() {
        setShowWhitespace(!showsWhitespace)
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

    // MARK: - 折叠

    func setCollapse(_ value: Bool) {
        guard collapseUnchanged != value || collapseSuspended else { return }
        collapseUnchanged = value
        collapseSuspended = false
        DiffPreferences.saveCollapse(value)
        rebuildDisplayRows()
    }

    func toggleCollapse() {
        setCollapse(!collapseUnchanged)
    }

    func toggleCollapseRun(_ id: String) {
        if expandedCollapses.contains(id) {
            expandedCollapses.remove(id)
        } else {
            expandedCollapses.insert(id)
        }
        rebuildDisplayRows()
    }

    private func rebuildDisplayRows() {
        guard let file = currentFile else {
            displayRows = []
            return
        }
        displayRows = DiffDisplayItem.makeDisplayRows(file: file,
                                                      collapsed: collapseUnchanged && !collapseSuspended,
                                                      expanded: expandedCollapses)
    }

    // MARK: - 查找 / 高亮

    /// 查找栏输入变化
    func setFindQuery(_ query: String) {
        findQuery = query
        highlightText = query.isEmpty ? nil : query
        rebuildFindMatches()
    }

    /// 双击某个词：高亮全文所有出现（对应 TortoiseGitMerge 的双击取词）
    func highlightWord(_ word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        highlightText = trimmed
        findQuery = trimmed
        rebuildFindMatches()
    }

    func clearHighlight() {
        highlightText = nil
        findQuery = ""
        findMatchRowIDs = []
        findIndex = 0
    }

    func closeFind() {
        isFindVisible = false
        clearHighlight()
    }

    private func rebuildFindMatches() {
        guard let file = currentFile, let needle = highlightText?.lowercased(), !needle.isEmpty else {
            findMatchRowIDs = []
            findIndex = 0
            return
        }
        // 只按可见行建立命中（折叠段里的行跳不过去，也没有显示的必要）
        var ids: [String] = []
        for row in file.rows {
            guard row.kind == .context || row.kind == .changed else { continue }
            let hit = row.left?.line.text.lowercased().contains(needle) == true
                || row.right?.line.text.lowercased().contains(needle) == true
            if hit { ids.append(row.id) }
        }
        findMatchRowIDs = ids
        findIndex = 0
        if let first = ids.first {
            requestScroll(toRowID: first, animated: false)
        }
    }

    var matchSummary: String {
        guard !findMatchRowIDs.isEmpty else {
            return (highlightText?.isEmpty == false) ? L10n.t("diff.merge.find.noResults", "无结果") : ""
        }
        return "\(min(findIndex + 1, findMatchRowIDs.count)) / \(findMatchRowIDs.count)"
    }

    func nextMatch() {
        guard !findMatchRowIDs.isEmpty else { return }
        findIndex = (findIndex + 1) % findMatchRowIDs.count
        requestScroll(toRowID: findMatchRowIDs[findIndex], animated: true)
    }

    func previousMatch() {
        guard !findMatchRowIDs.isEmpty else { return }
        findIndex = (findIndex - 1 + findMatchRowIDs.count) % findMatchRowIDs.count
        requestScroll(toRowID: findMatchRowIDs[findIndex], animated: true)
    }

    /// 某一行是不是当前选中的命中（渲染时加深底色）
    func isCurrentMatch(_ rowID: String) -> Bool {
        findMatchRowIDs.indices.contains(findIndex) && findMatchRowIDs[findIndex] == rowID
    }

    // MARK: - 定位条 / 滚动

    func requestScroll(toRowID rowID: String, animated: Bool) {
        // 目标行被折叠起来时先全部展开，否则 scrollTo 找不到它（查找命中会静默失效）
        if collapseUnchanged, !collapseSuspended,
           !displayRows.contains(where: { $0.id == rowID }),
           currentFile?.rows.contains(where: { $0.id == rowID }) == true {
            collapseSuspended = true
            rebuildDisplayRows()
        }
        scrollToken &+= 1
        scrollRequest = ScrollRequest(rowID: rowID, token: scrollToken, animated: animated)
    }

    /// 按定位条上的比例跳转：0 = 文件顶部，1 = 底部
    func scroll(toFraction fraction: Double) {
        guard !displayRows.isEmpty else { return }
        let clamped = min(max(fraction, 0), 1)
        let index = min(Int((Double(displayRows.count - 1) * clamped).rounded()),
                        displayRows.count - 1)
        requestScroll(toRowID: displayRows[index].id, animated: false)
    }

    /// 每个差异块在定位条上的位置（0...1）
    var changeMarkFractions: [Double] {
        guard !displayRows.isEmpty else { return [] }
        var marks: [Double] = []
        var lastGroup: Int?
        for (index, item) in displayRows.enumerated() {
            guard case .row(let row) = item, let group = row.changeGroup else { continue }
            guard group != lastGroup else { continue }
            lastGroup = group
            marks.append(Double(index) / Double(max(displayRows.count - 1, 1)))
        }
        return marks
    }

    /// 把某个差异块滚到可见位置
    func scroll(toGroup group: Int) {
        guard let row = currentFile?.rows.first(where: { $0.changeGroup == group }) else { return }
        requestScroll(toRowID: row.id, animated: true)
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
            moveTo(group: list[0])
            return
        }
        moveTo(group: list[index + 1])
    }

    func previousChange() {
        let list = groups
        guard !list.isEmpty else { return }
        guard let current = currentGroup,
              let index = list.lastIndex(of: current), index > 0 else {
            moveTo(group: list[list.count - 1])
            return
        }
        moveTo(group: list[index - 1])
    }

    /// 选中某个变更块（只是把「当前块」挪过去，不滚动）。
    /// 鼠标在这一块上按下时用它，让左缘高亮立刻跟着走——
    /// 否则用户看不出右键菜单要动的是哪一块。
    func select(group: Int?) {
        guard let group, group != currentGroup else { return }
        currentGroup = group
    }

    /// 导航时既选中又滚过去。滚动放在这里而不是监听 `currentGroup`，
    /// 是为了让「点一下就选中」不会顺手把视图滚走。
    private func moveTo(group: Int) {
        currentGroup = group
        scroll(toGroup: group)
    }

    /// 右键菜单顶部的块说明：「第 3/7 块 · 旧 12–14 行 → 新 12–13 行」
    func blockTitle(_ group: Int) -> String {
        let list = groups
        let index = list.firstIndex(of: group).map { $0 + 1 } ?? 0
        guard let file = currentFile else {
            return L10n.t("diff.merge.blockTitle.single", "第 %d 块", [index])
        }
        var oldLines: [Int] = []
        var newLines: [Int] = []
        for row in file.rows where row.changeGroup == group {
            if let line = row.left?.line.oldLine { oldLines.append(line) }
            if let line = row.right?.line.newLine { newLines.append(line) }
        }
        let old = Self.lineRangeText(oldLines, prefix: L10n.t("diff.merge.side.old", "旧"))
        let `new` = Self.lineRangeText(newLines, prefix: L10n.t("diff.merge.side.new", "新"))
        let sides = [old, `new`].compactMap { $0 }.joined(separator: " → ")
        return sides.isEmpty
            ? L10n.t("diff.merge.blockTitle.range", "第 %d/%d 块", [index, list.count])
            : L10n.t("diff.merge.blockTitle.detail", "第 %d/%d 块 · %@", [index, list.count, sides])
    }

    private static func lineRangeText(_ lines: [Int], prefix: String) -> String? {
        guard let low = lines.min(), let high = lines.max() else { return nil }
        return low == high
            ? L10n.t("diff.merge.lineRange.single", "%@ %d 行", [prefix, low])
            : L10n.t("diff.merge.lineRange.multi", "%@ %d–%d 行", [prefix, low, high])
    }

    var positionText: String {
        let list = groups
        guard !list.isEmpty else { return L10n.t("diff.view.noChanges", "无差异") }
        if let current = currentGroup, let index = list.firstIndex(of: current) {
            return "\(index + 1) / \(list.count)"
        }
        return "1 / \(list.count)"
    }
}
