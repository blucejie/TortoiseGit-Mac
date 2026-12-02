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
            let paneWidth = max(320, (geo.size.width - 1) / 2)
            // 正文可视宽度：栏宽减去行号列（横向滚动上限按它算）
            let textViewport = max(paneWidth - MergeRowView.lineNumberWidth, 1)
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(state.currentFile?.rows ?? []) { row in
                                MergeRowView(row: row,
                                             paneWidth: paneWidth,
                                             wrapLines: state.wrapLines,
                                             leftOffset: state.leftScroll,
                                             rightOffset: state.rightScroll,
                                             isCurrent: row.changeGroup != nil
                                                && row.changeGroup == state.currentGroup)
                                    .id(row.id)
                            }
                        }
                        .frame(minWidth: geo.size.width, alignment: .leading)
                        .padding(.bottom, 8)
                    }
                    .background(DiffScrollWheelMonitor { isLeft, delta in
                        scroll(isLeft: isLeft, by: delta, textViewport: textViewport)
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
        HStack(spacing: 0) {
            DiffPaneScrollbar(contentWidth: state.contentWidth(isLeft: true) + 12,
                              viewportWidth: textViewport,
                              offset: Binding(get: { state.leftScroll },
                                              set: { state.leftScroll = $0 }))
                .frame(width: paneWidth)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)

            DiffPaneScrollbar(contentWidth: state.contentWidth(isLeft: false) + 12,
                              viewportWidth: textViewport,
                              offset: Binding(get: { state.rightScroll },
                                              set: { state.rightScroll = $0 }))
                .frame(width: paneWidth)
        }
        .frame(height: 12)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    /// 横向滚动（滚轮/触控板）：按栏钳制到 [0, 内容宽 - 可视宽]
    private func scroll(isLeft: Bool, by delta: CGFloat, textViewport: CGFloat) {
        let maximum = max(0, state.contentWidth(isLeft: isLeft) + 12 - textViewport)
        guard maximum > 0 else { return }
        let next = state.scrollOffset(isLeft: isLeft) + delta
        state.setScrollOffset(min(max(next, 0), maximum), isLeft: isLeft)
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

/// 一行双栏内容。hunk 头与截断提示独占整行宽度。
struct MergeRowView: View {
    let row: DiffRow
    let paneWidth: CGFloat
    /// 长行是否在栏内换行；关闭时正文按内容宽度铺开，由栏裁切并随横向偏移移动
    var wrapLines: Bool = true
    var leftOffset: CGFloat = 0
    var rightOffset: CGFloat = 0
    let isCurrent: Bool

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
        }
        .background(isCurrent ? Color.accentColor.opacity(0.12) : .clear)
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
            if let cell {
                // 正文单独裁切在「行号列右侧」的区域内：不换行时正文整体左移，
                // 若不裁切会盖住行号（行号必须始终可见，与 TortoiseGitMerge 一致）
                cellContent(cell, side: side)
                    .offset(x: wrapLines ? 0 : -offset(for: side))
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

    private func offset(for side: Side) -> CGFloat {
        side == .old ? leftOffset : rightOffset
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
                DiffToolbarView(state: state, onChange: onChange)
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
                DiffToolbarView(state: state, onChange: onChange)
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
