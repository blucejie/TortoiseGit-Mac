import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// TortoiseGitMerge 式双栏差异视图：左边旧文件、右边新文件，各带行号，
/// 修改行内部用更深的色块标出具体改动的词，当前差异块整行高亮。
///
/// 布局：单一 ScrollView + 每行 HStack(左栏 | 分隔线 | 右栏)，
/// 纵向天然对齐，不需要同步两个 ScrollView 的偏移；两栏共用一次水平滚动。
struct DiffMergeView: View {
    @ObservedObject var state: DiffMergeState
    var emptyText = L10n.t("log.empty.noDiff", "没有可显示的差异")
    var isLoading = false
    /// 传入即开启右栏行内编辑（只读宿主不传）
    var inlineEdit: InlineEditContext? = nil
    /// 查找栏输入框的焦点（⌘F / 双击取词时自动聚焦）
    @FocusState private var findFocused: Bool

    var body: some View {
        if state.sideBySide.isEmpty {
            EmptyStateView(text: emptyText,
                           systemImage: "equal.circle",
                           detail: isLoading ? L10n.t("diff.merge.loading", "读取中…") : nil)
        } else if state.currentFileIsBinary {
            // 二进制文件没有逐行差异：换成按偏移逐字节对照的视图
            BinaryDiffView(state: state)
        } else {
            content
        }
    }

    /// 滚动坐标空间的名字，`DiffScrollMetricsProbe` 靠它算偏移
    static let scrollSpace = "diffScroll"

    private var content: some View {
        GeometryReader { geo in
            let locatorWidth = DiffLocatorBar.width
            // 下限只防「宽度为 0 时除出负数」；不能设大——多文件窗口左侧还有文件列表，
            // 两栏各要 320 的话窗口一窄就会把右栏顶出可视区（内容直接被裁掉）。
            let paneWidth = max(140, (geo.size.width - locatorWidth - 1) / 2)
            // 正文可视宽度：栏宽减去行号列（横向滚动上限按它算）
            let textViewport = max(paneWidth - MergeRowView.lineNumberWidth, 1)
            // 内容比可视区矮时双向 ScrollView 会把内容竖直居中（看着像"悬在半空"），
            // 把内容最小高度顶到可视高度，就始终从顶部开始排。
            let viewportHeight = max(geo.size.height - (state.wrapLines ? 0 : 12), 1)

            HStack(spacing: 0) {
                DiffLocatorBar(state: state, tracker: state.scrollTracker)

                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(state.displayRows) { item in
                                    switch item {
                                    case .row(let row):
                                        MergeRowView(row: row,
                                                     paneWidth: paneWidth,
                                                     wrapLines: state.wrapLines,
                                                     horizontalOffset: state.horizontalOffset,
                                                     isCurrent: row.changeGroup != nil
                                                        && row.changeGroup == state.currentGroup,
                                                     inlineEdit: inlineEdit,
                                                     showsWhitespace: state.showsWhitespace,
                                                     typographyRevision: state.typographyRevision,
                                                     highlightText: state.highlightText,
                                                     highlightCurrent: state.isCurrentMatch(row.id),
                                                     onHighlightWord: state.highlightWord)
                                            .id(row.id)

                                    case .collapsed(let run):
                                        DiffCollapsedRowView(count: run.count) {
                                            state.toggleCollapseRun(run.id)
                                        }
                                        .id(run.id)
                                    }
                                }
                            }
                            .frame(minWidth: geo.size.width - locatorWidth, alignment: .leading)
                            .frame(minHeight: viewportHeight, alignment: .top)
                            .padding(.bottom, 8)
                            .background(DiffScrollMetricsProbe { offsetY, contentHeight in
                                state.scrollTracker.update(offsetY: offsetY,
                                                           viewport: viewportHeight,
                                                           content: contentHeight)
                            })
                        }
                        .coordinateSpace(name: Self.scrollSpace)
                        .background(DiffScrollWheelMonitor { _, delta in
                            scroll(by: delta, textViewport: textViewport)
                        })
                        // 换行开着时每栏底部已有自己的横向滚动条，这里再冒出一条系统横向滚动条
                        // 会白占一行高度（内容宽度恰好等于视口时也会出现，是 ScrollView 的边界行为）
                        .scrollIndicators(scrollIndicators, axes: .horizontal)
                        .onAppear {
                            // 打开窗口时可能已经有待执行的定位（例如带着查找词进来的）
                            guard let request = state.scrollRequest else { return }
                            DispatchQueue.main.async {
                                proxy.scrollTo(request.rowID, anchor: .top)
                            }
                        }
                        .onChange(of: state.scrollRequest) { _, request in
                            guard let request else { return }
                            // 折叠刚展开时新行还没布局，等一拍再滚，否则 scrollTo 找不到目标
                            DispatchQueue.main.async {
                                if request.animated {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        proxy.scrollTo(request.rowID, anchor: .center)
                                    }
                                } else {
                                    proxy.scrollTo(request.rowID, anchor: .top)
                                }
                            }
                        }
                        .onChange(of: state.selectedFileID) { _, _ in
                            // 切换文件后定位到该文件第一个差异块。
                            // 走统一滚动通道（异步一拍），新建的 LazyVStack 还没布局，
                            // 直接 proxy.scrollTo 会找不到目标行。
                            if let group = state.currentFile?.firstChangeGroup {
                                state.currentGroup = group
                                state.scroll(toGroup: group)
                            }
                        }
                        .onChange(of: inlineEdit?.editingLine) { _, line in
                            // 进入编辑后把该行滚到可视区中间（LazyVStack 里被回收就点不到输入框了）
                            guard let line, let file = state.currentFile,
                                  let row = file.rows.first(where: { $0.right?.line.newLine == line })
                            else { return }
                            withAnimation(.easeInOut(duration: 0.1)) {
                                proxy.scrollTo(row.id, anchor: .center)
                            }
                        }
                    }

                    // 关闭换行时，每栏底部一条横向滚动条（钉在可视区底部，不随内容滚动）
                    if !state.wrapLines {
                        scrollbarRow(paneWidth: paneWidth, textViewport: textViewport)
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .topTrailing) {
            if state.isFindVisible {
                findBar
                    .padding(8)
            }
        }
        .background(shortcutButtons)
        .onReceive(NotificationCenter.default.publisher(for: DiffPreferences.viewOptionsChanged)) { _ in
            state.refreshViewOptions()
        }
    }

    // MARK: - 查找栏

    private var findBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)

            TextField(L10n.t("diff.merge.find.placeholder", "查找"), text: Binding(
                get: { state.findQuery },
                set: { state.setFindQuery($0) }
            ))
            .textFieldStyle(.roundedBorder)
            .font(TGType.font(11))
            .frame(width: 170)
            .focused($findFocused)
            .onSubmit { state.nextMatch() }

            Text(state.matchSummary)
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 46, alignment: .leading)
                .monospacedDigit()

            Button { state.previousMatch() } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(state.findMatchRowIDs.isEmpty)
            .help(L10n.t("diff.merge.find.previousHelp", "上一个匹配（⇧↩）"))
            .accessibilityLabel(L10n.t("diff.merge.find.previous", "上一个匹配"))

            Button { state.nextMatch() } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(state.findMatchRowIDs.isEmpty)
            .help(L10n.t("diff.merge.find.nextHelp", "下一个匹配（↩）"))
            .accessibilityLabel(L10n.t("diff.merge.find.next", "下一个匹配"))

            Button { state.closeFind() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help(L10n.t("diff.merge.find.closeHelp", "关闭查找（Esc）"))
            .accessibilityLabel(L10n.t("diff.merge.find.close", "关闭查找"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .onAppear { findFocused = true }
        .onExitCommand { state.closeFind() }
    }

    /// 零尺寸的快捷键宿主：窗口里没有菜单栏命令，靠这几个隐形按钮挂 ⌘F / ⌘G / ⌘L / ⌘T
    private var shortcutButtons: some View {
        ZStack {
            Button("") { state.isFindVisible = true }.keyboardShortcut("f", modifiers: .command)
            Button("") { jumpToLine() }.keyboardShortcut("g", modifiers: .command)
            Button("") { state.toggleCollapse() }.keyboardShortcut("l", modifiers: .command)
            Button("") { state.toggleWhitespace() }.keyboardShortcut("t", modifiers: .command)
            Button("") {
                if let group = state.currentGroup { inlineEdit?.onToggleMark?(group) }
            }
            .keyboardShortcut("m", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    /// ⌘G：弹一个输入框跳到指定行（对应 TortoiseGitMerge 的 Go to line）
    private func jumpToLine() {
        guard let file = state.currentFile, !file.rows.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = L10n.t("diff.merge.goto.title", "跳转到行")
        alert.informativeText = L10n.t("diff.merge.goto.message", "输入行号（按当前显示的一侧计算）")
        alert.addButton(withTitle: L10n.t("diff.merge.goto.button", "跳转"))
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        field.placeholderString = L10n.t("diff.merge.goto.placeholder", "行号")
        field.alignment = .right
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn,
              let line = Int(field.stringValue.trimmingCharacters(in: .whitespaces)),
              line > 0 else { return }

        // 优先右栏（新文件）的行号，找不到再退到左栏
        let target = file.rows.first(where: { $0.right?.line.newLine == line })
            ?? file.rows.first(where: { $0.left?.line.oldLine == line })
        guard let target else {
            NSSound.beep()
            return
        }
        state.requestScroll(toRowID: target.id, animated: true)
    }

    /// 换行开着时藏掉系统的横向滚动条（每栏底部已有自己的横向滚动条，
    /// 而内容宽度恰好等于视口时系统也会冒出一条，白占一行高度）
    private var scrollIndicators: ScrollIndicatorVisibility {
        state.wrapLines ? .never : .automatic
    }

    private func scrollbarRow(paneWidth: CGFloat, textViewport: CGFloat) -> some View {
        // 两栏共用一份偏移，所以两条滚动条的滑块位置、轨道比例完全一致：
        // 拖任一条，另一条同步跟着走，两栏正文也就一起移动。
        let sharedContentWidth = state.horizontalContentWidth + 12
        let sharedOffset = Binding(get: { state.horizontalOffset },
                                  set: { state.horizontalOffset = $0 })
        return HStack(spacing: 0) {
            DiffPaneScrollbar(contentWidth: sharedContentWidth,
                              viewportWidth: textViewport,
                              offset: sharedOffset)
                .frame(width: paneWidth)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)

            DiffPaneScrollbar(contentWidth: sharedContentWidth,
                              viewportWidth: textViewport,
                              offset: sharedOffset)
                .frame(width: paneWidth)
        }
        .frame(height: 12)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    /// 横向滚动（滚轮/触控板）：两栏同步，钳制到 [0, 内容宽 - 可视宽]
    private func scroll(by delta: CGFloat, textViewport: CGFloat) {
        let maximum = max(0, state.horizontalContentWidth + 12 - textViewport)
        guard maximum > 0 else { return }
        state.horizontalOffset = min(max(state.horizontalOffset + delta, 0), maximum)
    }
}

// MARK: - 单行

/// 右栏行内编辑的上下文（只读宿主不传，行为和以前完全一致）。
struct InlineEditContext {
    /// 挂块菜单、允许块级采用。只要文件能以文本方式写回就为真，
    /// 不要求先勾「编辑」——否则用户根本找不到块操作。
    var isEnabled: Bool
    /// 允许双击进编辑、允许「编辑此行」。这就是工具栏上的「编辑」开关。
    var lineEditingEnabled: Bool = true
    /// 正在编辑的工作树行号（1-based）；nil = 没在编辑
    var editingLine: Int?
    /// 已改动但还没保存的行：行号（1-based）→ 新文本
    var overrides: [Int: String]
    /// 已标记的变更块
    var markedGroups: Set<Int> = []
    var onBegin: (Int, String) -> Void
    var onCommit: (Int, String, InlineLineEditor.Move) -> Void
    var onCancel: () -> Void
    var onTakeBlock: ((Int, BlockTake) -> Void)? = nil
    var onToggleMark: ((Int) -> Void)? = nil
    var onApplyMarked: (() -> Void)? = nil
    /// 鼠标在某一块上按下时把「当前块」挪过去（只改高亮，不滚动）
    var onSelectBlock: ((Int) -> Void)? = nil
    /// 右键菜单顶部的块说明（第 n/N 块 · 旧 x–y 行 → 新 x–y 行）
    var blockTitle: ((Int) -> String)? = nil

    /// 当前行所属的变更块是否被标记
    func isMarked(_ group: Int?) -> Bool {
        guard let group else { return false }
        return markedGroups.contains(group)
    }
}

/// 一行双栏内容。hunk 头与截断提示独占整行宽度。
struct MergeRowView: View {
    let row: DiffRow
    let paneWidth: CGFloat
    /// 长行是否在栏内换行；关闭时正文按内容宽度铺开，由栏裁切并随横向偏移移动
    var wrapLines: Bool = true
    /// 两栏共用的横向偏移（点）：两栏永远看同一列字符
    var horizontalOffset: CGFloat = 0
    let isCurrent: Bool
    var inlineEdit: InlineEditContext? = nil
    /// 把空格/制表符画成可见标记
    var showsWhitespace = false
    /// 字号/Tab 宽度版本号：值变化即触发整行重绘（静态度量 SwiftUI 感知不到）
    var typographyRevision = 0
    /// 要高亮的文本（查找词或双击取到的词）
    var highlightText: String? = nil
    /// 本行是不是「当前命中」的那一个
    var highlightCurrent = false
    /// 双击取词的回调（只读宿主也会传，双击即可全文高亮）
    var onHighlightWord: ((String) -> Void)? = nil

    /// 行号列宽度（含右侧间距）。横向滚动上限要靠它算，避免两头对不上。
    static let lineNumberWidth: CGFloat = 42

    var body: some View {
        switch row.kind {
        case .hunkHeader:
            hunkHeader
        case .marker:
            markerRow
        case .context, .changed:
            pairRow
        }
    }

    private var hunkHeader: some View {
        Text(row.header ?? "")
            .font(TGType.font(10.5, design: .monospaced))
            .foregroundStyle(DiffTheme.hunkHeaderText)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .frame(width: paneWidth * 2, alignment: .leading)
            .padding(.vertical, 2)
            .background(DiffTheme.hunkHeaderBackground)
    }

    private var markerRow: some View {
        Text(row.header ?? "")
            .font(TGType.font(10.5))
            .foregroundStyle(.secondary)
            .frame(width: paneWidth * 2, alignment: .center)
            .padding(.vertical, 6)
    }

    @ViewBuilder
    private var pairRow: some View {
        if let config = inlineEdit, config.isEnabled, let group = row.changeGroup {
            pairRowContent
                .contentShape(Rectangle())
                // 单击任意变更行 = 选中它所在的整块（不滚动）。
                // 用 simultaneousGesture 才不抢右栏双击进编辑的手势。
                .simultaneousGesture(TapGesture(count: 1).onEnded {
                    config.onSelectBlock?(group)
                })
                .contextMenu { rowMenu(group: group, config: config) }
        } else {
            // 只读宿主不挂空的 contextMenu：那会把系统默认的「拷贝」菜单顶掉
            pairRowContent
        }
    }

    private var pairRowContent: some View {
        HStack(alignment: .top, spacing: 0) {
            pane(row.left, side: .old)
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
            pane(row.right, side: .new)
        }
        .background(rowBackground)
        // 「当前块」要一眼看出来：行背景会被新增/删除色盖住，
        // 所以再在最上层罩一层很淡的 accent（8%），跨两栏连成一片。
        .overlay {
            if isCurrent {
                Color.accentColor.opacity(0.08)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .leading) {
            if isMarked {
                Rectangle()
                    .fill(Color.blue)
                    .frame(width: 3)
            } else if isCurrent {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 2)
            }
        }
    }

    private var isMarked: Bool {
        inlineEdit?.isMarked(row.changeGroup) ?? false
    }

    private var rowBackground: Color {
        if isMarked { return Color.blue.opacity(0.07) }
        return isCurrent ? Color.accentColor.opacity(0.12) : .clear
    }

    /// 变更块的右键菜单：逐块采用 / 标记 / 编辑此行。
    /// 菜单顶部标明「第几块、对应两侧哪些行」——右键只认块不认文本选择，
    /// 不写清楚用户没法确认要改的是哪一块。
    @ViewBuilder
    private func rowMenu(group: Int, config: InlineEditContext) -> some View {
        if let title = config.blockTitle?(group), !title.isEmpty {
            Section {
                blockMenuItems(group: group, config: config)
            } header: {
                Text(title)
            }
        } else {
            blockMenuItems(group: group, config: config)
        }
    }

    @ViewBuilder
    private func blockMenuItems(group: Int, config: InlineEditContext) -> some View {
        Button(config.isMarked(group)
               ? L10n.t("diff.merge.mark.unmark", "取消标记此块")
               : L10n.t("diff.merge.mark.mark", "标记此块（⌘M）")) {
            config.onToggleMark?(group)
        }

        Divider()

        Button(BlockTake.left.label) { config.onTakeBlock?(group, .left) }
        Button(BlockTake.bothLeftFirst.label) { config.onTakeBlock?(group, .bothLeftFirst) }
        Button(BlockTake.bothRightFirst.label) { config.onTakeBlock?(group, .bothRightFirst) }

        if config.markedGroups.count > 1 {
            Divider()
            Button(L10n.t("diff.merge.mark.applyAll", "把 %d 个标记块都改用旧版本",
                          [config.markedGroups.count])) {
                config.onApplyMarked?()
            }
        }

        if config.lineEditingEnabled,
           let cell = editableCell,
           cell.displayKind == .added || cell.displayKind == .context,
           let line = cell.line.newLine {
            Divider()
            Button(L10n.t("diff.merge.editLine", "编辑此行")) { config.onBegin(line, cell.line.text) }
        }
    }

    /// 这一行在右栏（工作树）里对应的可编辑单元格
    private var editableCell: SideCell? {
        guard let cell = row.right, cell.line.newLine != nil else { return nil }
        return cell
    }

    // MARK: - 栏

    private enum Side { case old, new }

    private func pane(_ cell: SideCell?, side: Side) -> some View {
        HStack(alignment: .top, spacing: 0) {
            lineNumber(cell, side: side)
                // 「只有空白变化」的白圈画在左栏行号槽里（TortoiseGitMerge 画在视图最左缘），
                // 与右栏的橙点分处两侧，互不遮挡
                .overlay(alignment: .leading) {
                    if side == .old, row.whitespaceOnly {
                        Circle()
                            .fill(Color(nsColor: .textBackgroundColor))
                            .overlay(Circle().stroke(Color(nsColor: .tertiaryLabelColor), lineWidth: 1))
                            .frame(width: 7, height: 7)
                            // 行号槽最左缘有 1pt 内缩，再往右让 4pt 才不会贴在窗口边上被裁一半
                            .padding(.leading, 4)
                            .help(L10n.t("diff.merge.whitespaceOnly.help", "这一行只有空白变化（缩进 / 制表符 / 行尾空格）"))
                    }
                }
                // 未保存的改动标记画在行号槽里：窗口拉得再宽也紧贴内容，不会飘到右边缘
                .overlay(alignment: .leading) {
                    if side == .new, let config = inlineEdit, config.lineEditingEnabled,
                       let newLine = cell?.line.newLine,
                       config.overrides[newLine] != nil {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 5, height: 5)
                            .offset(x: -1)
                            .help(L10n.t("diff.merge.unsavedLine.help", "此行的修改尚未保存"))
                    }
                }
            if let cell {
                // 正文单独裁切在「行号列右侧」的区域内：不换行时正文整体左移，
                // 若不裁切会盖住行号（行号必须始终可见，与 TortoiseGitMerge 一致）
                Group {
                    if side == .new, let config = inlineEdit, config.lineEditingEnabled,
                       let line = cell.line.newLine,
                       cell.displayKind == .added || cell.displayKind == .context {
                        inlineEditableText(cell: cell, line: line, config: config)
                    } else {
                        cellContent(cell, side: side)
                            // 双击取词：TortoiseGitMerge 双击一个词会高亮全文所有出现。
                            // 换行时列位置会被折行打断，算不准字符下标，所以只在「不换行」时开放。
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2, coordinateSpace: .local) { location in
                                guard let onHighlightWord, !wrapLines,
                                      let word = word(atX: location.x, in: cell.line.text)
                                else { return }
                                onHighlightWord(word)
                            }
                    }
                }
                .offset(x: wrapLines ? 0 : -horizontalOffset)
                .frame(width: max(paneWidth - Self.lineNumberWidth, 1), alignment: .leading)
                .clipped()
            } else {
                // 配对行缺失的一侧：灰色空格填充（保持两栏行高一致）
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: paneWidth, alignment: .leading)
        // 对侧换行后本侧只有一行时，背景要铺满整行，否则行内会出现断续的色块
        .frame(maxHeight: .infinity, alignment: .top)
        // 兜底：极端长串（无可断行点）也不能画到隔壁栏去
        .clipped()
        .background(background(for: cell))
    }

    /// 右栏可编辑行的渲染：编辑态给输入框，改过的行给纯文本 + 橙点，其余保持原样。
    ///
    /// 只开放「工作树里真实存在的行」（`displayKind` 是 context/added 且 `newLine` 有值）：
    /// 纯删除行在右栏并不存在，改成什么都会让行号对不上。
    @ViewBuilder
    private func inlineEditableText(cell: SideCell, line: Int,
                                    config: InlineEditContext) -> some View {
        let override = config.overrides[line]
        if config.editingLine == line {
            InlineLineEditor(text: override ?? cell.line.text,
                             onCommit: { text, move in config.onCommit(line, text, move) },
                             onCancel: { config.onCancel() })
                .frame(height: DiffTextMetrics.lineHeight)
        } else if let override {
            // 右键菜单统一挂在整行上（见 `rowMenu`），这里只留双击进入编辑
            plainText(override)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { config.onBegin(line, override) }
        } else {
            cellContent(cell, side: .new)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { config.onBegin(line, cell.line.text) }
        }
    }

    private func background(for cell: SideCell?) -> Color {
        guard let cell else { return DiffTheme.emptyCellFill }
        switch cell.displayKind {
        case .deleted: return DiffTheme.deletedBackground
        case .added: return DiffTheme.addedBackground
        case .context, .empty: return .clear
        }
    }

    private func lineNumber(_ cell: SideCell?, side: Side) -> some View {
        let value: Int? = {
            guard let cell else { return nil }
            return side == .old ? cell.line.oldLine : cell.line.newLine
        }()
        return Text(value.map(String.init) ?? "")
            .font(TGType.font(10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: Self.lineNumberWidth - 4, alignment: .trailing)
            .padding(.trailing, 4)
    }

    // MARK: - 正文

    /// 正文一律走 `AttributedString`：显示空白时要给标记单独上色，
    /// 词级高亮要整段上底色，两者必须在同一份富文本里叠加。
    private func cellContent(_ cell: SideCell, side: Side) -> some View {
        styledText(attributedContent(cell, side: side))
    }

    private func attributedContent(_ cell: SideCell, side: Side) -> AttributedString {
        // 上下文行与单侧行（纯删/纯增）没有 token，整行一个样式
        if cell.displayKind == .context || cell.inlineTokens.isEmpty {
            return run(cell.line.text, background: nil)
        }
        var attributed = AttributedString()
        for token in cell.inlineTokens {
            let background = token.kind == .changed
                ? (side == .old ? DiffTheme.inlineDeleted : DiffTheme.inlineAdded)
                : nil
            attributed += run(token.text, background: background)
        }
        return attributed
    }

    /// 一段文本转富文本：空行留一个空格撑住行高；开启显示空白时把空格/制表符换成标记；
    /// 命中查找词的部分再叠一层高亮底色。
    private func run(_ text: String, background: Color?) -> AttributedString {
        if text.isEmpty {
            var blank = AttributedString(" ")
            if let background { blank.backgroundColor = background }
            return blank
        }

        // 先按查找词切分原文，再做空白可视化。
        // 顺序不能反：显示空白时空格已经被换成「·」，含空格的查找词就再也匹配不上了。
        var attributed = AttributedString()
        for piece in highlightPieces(text) {
            let segments = showsWhitespace
                ? DiffTextMetrics.whitespaceSegments(piece.text)
                : [(piece: piece.text, isMarker: false)]

            for segment in segments {
                var run = AttributedString(segment.piece)
                if let background { run.backgroundColor = background }
                if segment.isMarker { run.foregroundColor = DiffTheme.whitespaceMarker }
                if piece.isHighlight {
                    run.backgroundColor = highlightCurrent
                        ? DiffTheme.findHighlightCurrent
                        : DiffTheme.findHighlight
                }
                attributed += run
            }
        }
        return attributed
    }

    /// 把一段文本按查找词切成「普通 / 命中」若干段。用 `range(of:options:)` 直接在原串上找，
    /// 这样返回的区间一定与原文下标对齐（先 lowercased 再找会因为个别字符长度变化而错位）。
    private func highlightPieces(_ text: String) -> [(text: String, isHighlight: Bool)] {
        guard let needle = highlightText, !needle.isEmpty else { return [(text, false)] }
        var result: [(String, Bool)] = []
        var cursor = text.startIndex
        while cursor < text.endIndex,
              let found = text.range(of: needle, options: .caseInsensitive, range: cursor..<text.endIndex) {
            if cursor < found.lowerBound {
                result.append((String(text[cursor..<found.lowerBound]), false))
            }
            result.append((String(text[found]), true))
            cursor = found.upperBound
        }
        if cursor < text.endIndex {
            result.append((String(text[cursor...]), false))
        }
        return result.isEmpty ? [(text, false)] : result
    }

    /// 按横向坐标反推双击位置落在哪个词上。
    ///
    /// 只用列宽累加来计算字符下标：等宽字体下每个半角字符宽度一致，CJK 两列，
    /// 制表符补到下一个制表位——与渲染时的排版规则一致，所以不需要再做命中测试。
    private func word(atX x: CGFloat, in text: String) -> String? {
        guard x >= 0, DiffTextMetrics.advance > 0 else { return nil }
        let targetColumn = Int(x / DiffTextMetrics.advance)
        let characters = Array(text)

        var column = 0
        var index = 0
        while index < characters.count {
            let width = columns(of: characters[index])
            if targetColumn < column + width { break }
            column += width
            index += 1
        }
        guard index < characters.count else { return nil }

        func isWordCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_"
        }
        guard isWordCharacter(characters[index]) else { return nil }

        var start = index
        while start > 0, isWordCharacter(characters[start - 1]) { start -= 1 }
        var end = index
        while end + 1 < characters.count, isWordCharacter(characters[end + 1]) { end += 1 }
        return String(characters[start...end])
    }

    /// 单个字符占几列（与 `DiffTextMetrics.columns(of:)` 同一套规则）
    private func columns(of character: Character) -> Int {
        if character == "\t" { return DiffTextMetrics.tabWidth }
        if let scalar = character.unicodeScalars.first, scalar.value >= 0x2E80 { return 2 }
        return 1
    }

    /// 行文本。换行开：栏内折行；换行关：单行铺开，由栏裁切 + 横向偏移。
    private func plainText(_ text: String) -> some View {
        styledText(run(text, background: nil))
    }

    private func styledText(_ text: AttributedString) -> some View {
        Group {
            if wrapLines {
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // 不换行：按内容真实宽度铺开，超出部分由 pane 的 clipped() 裁掉
                Text(text)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.trailing, 12)
            }
        }
        .font(.system(size: DiffTextMetrics.fontSize, design: .monospaced))
        .textSelection(.enabled)
    }
}

// MARK: - 文件列表

/// 多文件差异的文件列表（TortoiseGitMerge 顶部列表的双栏版放左侧）。
struct DiffFileListView: View {
    let files: [FileSideBySide]
    @Binding var selectedID: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(files) { file in
                    row(file)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ file: FileSideBySide) -> some View {
        let isSelected = (selectedID ?? files.first?.id) == file.id
        return HStack(spacing: 6) {
            Image(systemName: DiffTheme.iconName(for: file.file))
                .font(TGType.font(11))
                .foregroundStyle(DiffTheme.iconColor(for: file.file))

            Text(file.file.displayPath)
                .font(TGType.font(11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if file.file.addedCount > 0 {
                Text("+\(file.file.addedCount)")
                    .font(TGType.font(9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DiffTheme.addedText)
            }
            if file.file.deletedCount > 0 {
                Text("-\(file.file.deletedCount)")
                    .font(TGType.font(9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DiffTheme.deletedText)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(isSelected ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.18) : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedID = file.id
        }
    }
}

// MARK: - 内嵌面板

/// 内嵌双栏差异面板（带迷你工具栏）。
/// 供提交预览、日志窗口、版本图、引用日志、储藏预览等单文件场景复用，
/// 保证所有入口与独立差异窗口的观感和交互一致。
struct EmbeddedMergeDiffView: View {
    @ObservedObject var state: DiffMergeState
    var emptyText: String
    var onChange: (DiffOptions) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                DiffToolbarView(state: state, onChange: onChange, isCompact: true)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Color(nsColor: .underPageBackgroundColor))

            Divider()

            DiffMergeView(state: state, emptyText: emptyText)
        }
    }
}

/// 多文件双栏差异面板（迷你工具栏 + 文件列表 + 双栏视图）。
/// 供版本图、引用日志等多文件提交差异场景复用。
struct MultiFileMergeDiffView: View {
    @ObservedObject var state: DiffMergeState
    var emptyText: String
    var onChange: (DiffOptions) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                DiffToolbarView(state: state, onChange: onChange, isCompact: true)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Color(nsColor: .underPageBackgroundColor))

            Divider()

            HSplitView {
                DiffFileListView(files: state.sideBySide.files,
                                  selectedID: Binding(
                                      get: { state.selectedFileID },
                                      set: { state.selectedFileID = $0 }))
                    .frame(minWidth: 140, idealWidth: 190, maxWidth: 380, maxHeight: .infinity)

                DiffMergeView(state: state, emptyText: emptyText)
            }
        }
    }
}
