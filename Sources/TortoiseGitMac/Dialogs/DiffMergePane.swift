import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 差异窗口下半部分的"合并结果"面板。
///
/// TortoiseGitMerge 的三栏其实是「我方 / 对方 / 合并结果」，结果栏是可编辑的那一栏。
/// 这里把结果栏并进差异窗口：上半部分仍然是熟悉的两栏差异（能看逐行、能折叠、能查找），
/// 下半部分按冲突块做决定并直接改结果文本——不用为了处理冲突来回切窗口。
///
/// 只在当前文件确实带冲突标记时才展开；保存走 `git add`，一次把"写盘 + 标记已解决"做完。
@MainActor
final class DiffMergePane: ObservableObject {
    @Published private(set) var path: String?
    @Published private(set) var parsed = ConflictMarkers.Parsed()
    @Published private(set) var isLoading = false
    @Published private(set) var isBinary = false
    /// 用户是否展开这个面板。有冲突时自动展开一次，之后尊重用户的收起动作。
    @Published private(set) var isVisible = false
    @Published var resultText = ""
    @Published private(set) var trailingNewline = true

    private var autoShownForPath: String?

    var hasConflicts: Bool { parsed.hasConflicts }

    var unresolvedBlocks: Int {
        parsed.blocks.filter { $0.choice == .unresolved }.count
    }

    var blocks: [ConflictMarkers.Block] { parsed.blocks }

    /// 有东西可显示（当前文件是个冲突文件，或者用户手动打开了面板）
    var canShow: Bool { path != nil }

    func setVisible(_ visible: Bool) {
        isVisible = visible && path != nil
    }

    func toggleVisibility() { setVisible(!isVisible) }

    func reset() {
        path = nil
        parsed = .init()
        resultText = ""
        isBinary = false
        isVisible = false
        autoShownForPath = nil
    }

    /// 读取当前文件的冲突内容。
    ///
    /// - Parameter force: 保存之后要重读；普通刷新时如果路径没变且选择还有效，就保留用户已做的选择。
    func load(path newPath: String, repository: GitRepository, force: Bool = false) async {
        guard !newPath.isEmpty else {
            reset()
            return
        }
        let previousPath = path
        let hadBlocks = !parsed.blocks.isEmpty
        if !force, previousPath == newPath, hadBlocks {
            // 同一份文件：不重读，免得把用户点过的选择冲掉
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let sides = try await repository.conflictSides(path: newPath)
            path = newPath
            isBinary = sides.isBinary
            let working = sides.working.isEmpty ? (sides.ours ?? "") : sides.working
            trailingNewline = working.hasSuffix("\n")
            var reparsed = ConflictMarkers.parse(working)
            // 同一路径重读时尽量保住已经点过的块（保存失败、切换比较模式都会走到这里）
            if previousPath == newPath {
                ConflictMarkers.carryChoices(from: parsed, into: &reparsed)
            }
            parsed = reparsed
            resultText = ConflictMarkers.render(parsed, blocks: parsed.blocks,
                                                trailingNewline: trailingNewline)
            if parsed.blocks.isEmpty {
                isVisible = false
            } else if autoShownForPath != newPath {
                // 每个冲突文件第一次选中时自动展开一次，之后尊重用户的收起动作
                autoShownForPath = newPath
                isVisible = true
            }
        } catch {
            reset()
        }
    }

    func choose(_ choice: ConflictMarkers.Choice, blockID: UUID) {
        guard let index = parsed.blocks.firstIndex(where: { $0.id == blockID }) else { return }
        parsed.blocks[index].choice = choice
        regenerate()
    }

    func chooseAll(_ choice: ConflictMarkers.Choice) {
        for index in parsed.blocks.indices { parsed.blocks[index].choice = choice }
        regenerate()
    }

    /// 按当前选择重写结果文本（用户手改过的内容会被覆盖，所以按钮上要说清楚）
    func regenerate() {
        resultText = ConflictMarkers.render(parsed, blocks: parsed.blocks,
                                            trailingNewline: trailingNewline)
    }

    /// 结果里还留着冲突标记时不许保存——提交了也是坏的
    var canSave: Bool {
        hasConflicts && unresolvedBlocks == 0 && !isBinary
    }
}

/// 「合并结果」面板本体：左边按块做决定，右边是可直接编辑的结果。
struct DiffMergePaneView: View {
    @ObservedObject var pane: DiffMergePane
    let onSave: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if pane.isBinary {
                EmptyHint(icon: "doc.questionmark",
                          text: L10n.t("diff.mergePane.binary.title", "二进制文件无法逐行合并"),
                          detail: L10n.t("diff.mergePane.binary.detail",
                                         "关闭这个面板，用「解决冲突」窗口整份采用我方或对方"))
            } else {
                HSplitView {
                    blockList.frame(minWidth: 200, idealWidth: 250, maxWidth: 360)
                    editor.frame(minWidth: 280)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.merge")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            Text(L10n.t("diff.mergePane.header.title", "合并结果"))
                .font(TGType.font(11, weight: .medium))
            if pane.hasConflicts {
                Text(pane.unresolvedBlocks > 0
                     ? L10n.t("diff.mergePane.header.unresolved", "%d / %d 块未决定",
                              [pane.unresolvedBlocks, pane.blocks.count])
                     : L10n.t("diff.mergePane.header.allDecided", "%d 块已全部决定",
                              [pane.blocks.count]))
                    .font(TGType.font(9.5, design: .monospaced))
                    .foregroundStyle(pane.unresolvedBlocks > 0 ? Color.orange : Color.green)
            } else {
                Text(L10n.t("diff.mergePane.header.noMarkers", "这个文件没有冲突标记"))
                    .font(TGType.font(9.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L10n.t("diff.mergePane.action.allOurs", "全部采用我方")) { pane.chooseAll(.ours) }
                .disabled(pane.blocks.isEmpty)
            Button(L10n.t("diff.mergePane.action.allTheirs", "全部采用对方")) { pane.chooseAll(.theirs) }
                .disabled(pane.blocks.isEmpty)
            Button(L10n.t("diff.mergePane.action.regenerate", "按选择重新生成")) { pane.regenerate() }
                .disabled(pane.blocks.isEmpty)
            Button(L10n.t("diff.mergePane.action.saveResolved", "保存并标记已解决")) { onSave() }
                .disabled(!pane.canSave)
                .help(L10n.t("diff.mergePane.action.saveResolved.help", "写入文件并加入索引（等价于 git add）"))
            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help(L10n.t("diff.mergePane.action.close.help", "收起合并面板（不保存）"))
            .accessibilityLabel(L10n.t("diff.mergePane.action.close", "收起合并面板"))
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var blockList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(Array(pane.blocks.enumerated()), id: \.element.id) { index, block in
                    blockCard(index: index, block: block)
                }
            }
            .padding(8)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func blockCard(index: Int, block: ConflictMarkers.Block) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("#\(index + 1)")
                    .font(TGType.font(9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(L10n.t("diff.mergePane.block.lineCounts", "我方 %d 行 / 对方 %d 行",
                            [block.oursLines, block.theirsLines]))
                    .font(TGType.font(9))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                Text(choiceLabel(block.choice))
                    .font(TGType.font(9))
                    .foregroundStyle(block.choice == .unresolved ? Color.orange : Color.green)
            }
            HStack(spacing: 4) {
                choiceButton(L10n.t("diff.mergePane.choice.ours", "我方"), .ours, block)
                choiceButton(L10n.t("diff.mergePane.choice.theirs", "对方"), .theirs, block)
                choiceButton(L10n.t("diff.mergePane.choice.both", "都要"), .both, block)
                choiceButton(L10n.t("diff.mergePane.choice.neither", "都不要"), .neither, block)
            }
            if !block.ours.isEmpty || !block.theirs.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(previewLines(block), id: \.self) { line in
                        Text(line.isEmpty ? " " : line)
                            .font(TGType.font(9, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(
            block.choice == .unresolved ? Color.orange.opacity(0.45) : Color.green.opacity(0.35)))
    }

    /// 每块只预览前三行，够看清是什么内容，又不至于把列表撑爆
    private func previewLines(_ block: ConflictMarkers.Block) -> [String] {
        let lines = block.ours.components(separatedBy: "\n") + ["⋯"] + block.theirs.components(separatedBy: "\n")
        return Array(lines.prefix(5))
    }

    private func choiceLabel(_ choice: ConflictMarkers.Choice) -> String {
        switch choice {
        case .unresolved: return L10n.t("diff.mergePane.state.unresolved", "未决定")
        case .ours: return L10n.t("diff.mergePane.state.ours", "用我方")
        case .theirs: return L10n.t("diff.mergePane.state.theirs", "用对方")
        case .both: return L10n.t("diff.mergePane.state.both", "两边都要")
        case .neither: return L10n.t("diff.mergePane.choice.neither", "都不要")
        }
    }

    private func choiceButton(_ title: String,
                              _ choice: ConflictMarkers.Choice,
                              _ block: ConflictMarkers.Block) -> some View {
        Button(title) { pane.choose(choice, blockID: block.id) }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .tint(block.choice == choice ? .accentColor : .secondary)
    }

    private var editor: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L10n.t("diff.mergePane.editor.hint", "这是将要写回文件的内容，可以直接改。"))
                    .font(TGType.font(9.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            TextEditor(text: $pane.resultText)
                .font(TGType.font(11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .textBackgroundColor))
        }
    }
}
