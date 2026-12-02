import SwiftUI
import TGitKit

/// TortoiseGitMerge 式双栏差异视图：左边旧文件、右边新文件，各带行号，
/// 修改行内部用更深的色块标出具体改动的词，当前差异块整行高亮。
///
/// 布局：单一 ScrollView + 每行 HStack(左栏 | 分隔线 | 右栏)，
/// 纵向天然对齐，不需要同步两个 ScrollView 的偏移；两栏共用一次水平滚动。
struct DiffMergeView: View {
    @ObservedObject var state: DiffMergeState
    var emptyText = "没有可显示的差异"
    var isLoading = false
    /// 传入即开启右栏行内编辑（只读宿主不传）
    var inlineEdit: InlineEditContext? = nil

    var body: some View {
        if state.sideBySide.isEmpty {
            EmptyStateView(text: emptyText,
                           systemImage: "equal.circle",
                           detail: isLoading ? "读取中…" : nil)
        } else {
            content
        }
    }

    private var content: some View {
        GeometryReader { geo in
            // 下限只防「宽度为 0 时除出负数」；不能设大——多文件窗口左侧还有文件列表，
            // 两栏各要 320 的话窗口一窄就会把右栏顶出可视区（内容直接被裁掉）。
            let paneWidth = max(140, (geo.size.width - 1) / 2)
            // 正文可视宽度：栏宽减去行号列（横向滚动上限按它算）
            let textViewport = max(paneWidth - MergeRowView.lineNumberWidth, 1)
            // 内容比可视区矮时双向 ScrollView 会把内容竖直居中（看着像"悬在半空"），
            // 把内容最小高度顶到可视高度，就始终从顶部开始排。
            let viewportHeight = max(geo.size.height - (state.wrapLines ? 0 : 12), 1)
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(state.currentFile?.rows ?? []) { row in
                                MergeRowView(row: row,
                                             paneWidth: paneWidth,
                                             wrapLines: state.wrapLines,
                                             horizontalOffset: state.horizontalOffset,
                                             isCurrent: row.changeGroup != nil
                                                && row.changeGroup == state.currentGroup,
                                             inlineEdit: inlineEdit)
                                    .id(row.id)
                            }
                        }
                        .frame(minWidth: geo.size.width, alignment: .leading)
                        .frame(minHeight: viewportHeight, alignment: .top)
                        .padding(.bottom, 8)
                    }
                    .background(DiffScrollWheelMonitor { _, delta in
                        scroll(by: delta, textViewport: textViewport)
                    })
                    .onChange(of: state.currentGroup) { _, group in
                        scrollToCurrentGroup(group, proxy: proxy)
                    }
                    .onChange(of: state.selectedFileID) { _, _ in
                        // 切换文件后跳回顶部并定位到该文件第一个差异块
                        if let group = state.currentFile?.firstChangeGroup {
                            state.currentGroup = group
                            scrollToCurrentGroup(group, proxy: proxy)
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
        .background(Color(nsColor: .textBackgroundColor))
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

    private func scrollToCurrentGroup(_ group: Int?, proxy: ScrollViewProxy) {
        guard let group, let file = state.currentFile,
              let row = file.rows.first(where: { $0.changeGroup == group }) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            proxy.scrollTo(row.id, anchor: .top)
        }
    }
}

// MARK: - 单行

/// 右栏行内编辑的上下文（只读宿主不传，行为和以前完全一致）。
struct InlineEditContext {
    var isEnabled: Bool
    /// 正在编辑的工作树行号（1-based）；nil = 没在编辑
    var editingLine: Int?
    /// 已改动但还没保存的行：行号（1-based）→ 新文本
    var overrides: [Int: String]
    var onBegin: (Int, String) -> Void
    var onCommit: (Int, String, InlineLineEditor.Move) -> Void
    var onCancel: () -> Void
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
            .font(.system(size: 10.5, design: .monospaced))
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
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .frame(width: paneWidth * 2, alignment: .center)
            .padding(.vertical, 6)
    }

    private var pairRow: some View {
        HStack(alignment: .top, spacing: 0) {
            pane(row.left, side: .old)
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
            pane(row.right, side: .new)
        }        .background(isCurrent ? Color.accentColor.opacity(0.12) : .clear)
        .overlay(alignment: .leading) {
            if isCurrent {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 2)
            }
        }
    }

    // MARK: - 栏

    private enum Side { case old, new }

    private func pane(_ cell: SideCell?, side: Side) -> some View {
        HStack(alignment: .top, spacing: 0) {
            lineNumber(cell, side: side)
                // 未保存的改动标记画在行号槽里：窗口拉得再宽也紧贴内容，不会飘到右边缘
                .overlay(alignment: .leading) {
                    if side == .new, let config = inlineEdit, config.isEnabled,
                       let newLine = cell?.line.newLine,
                       config.overrides[newLine] != nil {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 5, height: 5)
                            .offset(x: -1)
                            .help("此行的修改尚未保存")
                    }
                }
            if let cell {
                // 正文单独裁切在「行号列右侧」的区域内：不换行时正文整体左移，
                // 若不裁切会盖住行号（行号必须始终可见，与 TortoiseGitMerge 一致）
                Group {
                    if side == .new, let config = inlineEdit, config.isEnabled,
                       let line = cell.line.newLine,
                       cell.displayKind == .added || cell.displayKind == .context {
                        inlineEditableText(cell: cell, line: line, config: config)
                    } else {
                        cellContent(cell, side: side)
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
            plainText(override)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { config.onBegin(line, override) }
                .contextMenu {
                    Button("编辑此行") { config.onBegin(line, override) }
                }
        } else {
            cellContent(cell, side: .new)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { config.onBegin(line, cell.line.text) }
                .contextMenu {
                    Button("编辑此行") { config.onBegin(line, cell.line.text) }
                }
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
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: Self.lineNumberWidth - 4, alignment: .trailing)
            .padding(.trailing, 4)
    }

    // MARK: - 正文

    @ViewBuilder
    private func cellContent(_ cell: SideCell, side: Side) -> some View {
        if cell.displayKind == .context {
            plainText(cell.line.text)
        } else if cell.inlineTokens.isEmpty {
            // 单侧行（纯删/纯增）：整行涂色
            plainText(cell.line.text)
        } else {
            tokenText(cell.inlineTokens, isDeletedSide: side == .old)
        }
    }

    /// 行文本。换行开：栏内折行；换行关：单行铺开，由栏裁切 + 横向偏移。
    private func plainText(_ text: String) -> some View {
        styledText(Text(text.isEmpty ? " " : text))
    }

    /// 词级高亮：`.changed` 段涂更深色块，其余保持原色。
    private func tokenText(_ tokens: [InlineToken], isDeletedSide: Bool) -> some View {
        styledText(tokensText(tokens, isDeletedSide: isDeletedSide))
    }

    private func styledText(_ text: Text) -> some View {
        Group {
            if wrapLines {
                text
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // 不换行：按内容真实宽度铺开，超出部分由 pane 的 clipped() 裁掉
                text
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.trailing, 12)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .textSelection(.enabled)
    }

    private func tokensText(_ tokens: [InlineToken], isDeletedSide: Bool) -> Text {
        var attributed = AttributedString()
        for token in tokens {
            var piece = AttributedString(token.text.isEmpty ? " " : token.text)
            if token.kind == .changed {
                piece.backgroundColor = isDeletedSide ? DiffTheme.inlineDeleted : DiffTheme.inlineAdded
            }
            attributed += piece
        }
        return Text(attributed)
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
                .font(.system(size: 11))
                .foregroundStyle(DiffTheme.iconColor(for: file.file))

            Text(file.file.displayPath)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if file.file.addedCount > 0 {
                Text("+\(file.file.addedCount)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DiffTheme.addedText)
            }
            if file.file.deletedCount > 0 {
                Text("-\(file.file.deletedCount)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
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
