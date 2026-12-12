import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class ResolveSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var conflicts: [StatusEntry] = []
    @Published var selectedPath: String?
    @Published private(set) var parsed = ConflictMarkers.Parsed(segments: [], blocks: [])
    @Published private(set) var sides: GitRepository.ConflictSides?
    @Published private(set) var isLoading = false
    @Published var resolvedCount = 0
    @Published var viewMode: ViewMode = .blocks
    @Published var resultText = ""

    enum ViewMode: String, CaseIterable, Identifiable {
        case blocks, columns, result
        var id: String { rawValue }
        var label: String {
            switch self {
            case .blocks: return L10n.t("resolve.mode.blocks", "逐块处理")
            case .columns: return L10n.t("resolve.mode.columns", "三方对比")
            case .result: return L10n.t("resolve.mode.result", "结果预览")
            }
        }
    }

    init(root: URL, repository: GitRepository, initialPath: String?) {
        self.root = root
        self.repository = repository
        self.selectedPath = initialPath
    }

    var selected: StatusEntry? { conflicts.first { $0.path == selectedPath } }

    var unresolvedBlocks: Int {
        parsed.blocks.filter { $0.choice == .unresolved }.count
    }

    func load() async {
        isLoading = true
        do {
            let snapshot = try await repository.status(includeIgnored: false)
            conflicts = snapshot.conflicted
            if selectedPath == nil || !conflicts.contains(where: { $0.path == selectedPath }) {
                selectedPath = conflicts.first?.path
            }
            await loadCurrent()
        } catch {
            notice = Message(text: L10n.t("resolve.error.loadFailed", "读取冲突失败"), detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func loadCurrent() async {
        guard let path = selectedPath else {
            parsed = .init(segments: [], blocks: [])
            sides = nil
            resultText = ""
            return
        }
        do {
            let result = try await repository.conflictSides(path: path)
            sides = result
            let working = result.working.isEmpty ? (result.ours ?? "") : result.working
            parsed = ConflictMarkers.parse(working)
            refreshResult()
            if parsed.blocks.isEmpty, !result.isBinary {
                // 文件已被手工改好但没有标记：直接列为待保存
                notice = Message(text: L10n.t("resolve.notice.noMarkers", "这个文件已经没有冲突标记"), detail: L10n.t("resolve.notice.noMarkersDetail", "确认内容后点「标记为已解决」即可"))
            }
        } catch {
            notice = Message(text: L10n.t("resolve.error.loadContentFailed", "读取冲突内容失败"), detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
    }

    func refreshResult() {
        resultText = ConflictMarkers.render(parsed, blocks: parsed.blocks)
    }

    func choose(_ choice: ConflictMarkers.Choice, blockID: UUID) {
        guard let index = parsed.blocks.firstIndex(where: { $0.id == blockID }) else { return }
        parsed.blocks[index].choice = choice
        refreshResult()
    }

    func chooseAll(_ choice: ConflictMarkers.Choice) {
        for index in parsed.blocks.indices { parsed.blocks[index].choice = choice }
        refreshResult()
    }

    func save() async {
        guard let path = selectedPath else { return }
        if unresolvedBlocks > 0 {
            notice = Message(text: L10n.t("resolve.error.unresolvedBlocks", "还有 %d 个冲突块没有处理", [unresolvedBlocks]),
                             detail: L10n.t("resolve.error.unresolvedBlocksDetail", "保留冲突标记提交会被 git 拒绝，先把每块都选一次"), isError: true)
            return
        }
        let text = resultText
        let ok = await perform(L10n.t("resolve.action.saveAndMark", "保存并标记 %@ 为已解决", [path])) {
            let result = try await self.repository.resolveConflict(path: path, contents: text)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            resolvedCount += 1
            succeed(L10n.t("resolve.notice.resolved", "已解决 %@", [path]), detail: L10n.t("resolve.notice.resolvedDetail", "文件已写入并加入索引"))
            await load()
        }
    }

    func takeSide(_ choice: GitRepository.ConflictChoice) async {
        guard let path = selectedPath else { return }
        let ok = await perform(choice == .ours
            ? L10n.t("resolve.action.takeOursWholeFile", "对整个文件采用我方版本")
            : L10n.t("resolve.action.takeTheirsWholeFile", "对整个文件采用对方版本")) {
            let result = try await self.repository.resolveConflict(path: path, choosing: choice)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            resolvedCount += 1
            succeed(choice == .ours
                    ? L10n.t("resolve.notice.tookOurs", "已采用我方版本")
                    : L10n.t("resolve.notice.tookTheirs", "已采用对方版本"))
            await load()
        }
    }

    func select(_ path: String) async {
        selectedPath = path
        parsed = .init(segments: [], blocks: [])
        await loadCurrent()
    }

    func step(_ offset: Int) {
        guard let path = selectedPath,
              let index = conflicts.firstIndex(where: { $0.path == path }) else { return }
        let target = index + offset
        guard conflicts.indices.contains(target) else { return }
        Task { await select(conflicts[target].path) }
    }
}

struct ResolveView: View {
    @ObservedObject var session: ResolveSession

    var body: some View {
        DialogScaffold(icon: "arrow.triangle.2.circlepath",
                       title: L10n.t("resolve.title", "解决冲突 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("resolve.subtitle", "%d 个文件待解决", [session.conflicts.count])) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                if session.conflicts.isEmpty {
                    EmptyHint(icon: "checkmark.seal", text: L10n.t("resolve.empty.title", "没有冲突文件"),
                              detail: L10n.t("resolve.empty.detail", "合并或变基过程中产生的冲突都会出现在这里"))
                } else {
                    HSplitView {
                        fileList.frame(minWidth: 240, idealWidth: 280)
                        detail.frame(minWidth: 480)
                    }
                }
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            if !session.conflicts.isEmpty {
                Text(L10n.t("resolve.footer.unresolvedBlocks", "%d 个块未处理", [session.unresolvedBlocks]))
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(session.unresolvedBlocks > 0 ? Color.orange : Color.green)
            }
            Spacer()
            Button(L10n.t("resolve.action.previous", "上一个")) { session.step(-1) }
            Button(L10n.t("resolve.action.next", "下一个")) { session.step(1) }
            Button(L10n.t("resolve.action.allOurs", "全部采用我方")) { session.chooseAll(.ours) }
                .disabled(session.parsed.blocks.isEmpty)
            Button(L10n.t("resolve.action.allTheirs", "全部采用对方")) { session.chooseAll(.theirs) }
                .disabled(session.parsed.blocks.isEmpty)
            Button(L10n.t("resolve.action.saveAndResolve", "保存并标记已解决")) { Task { await session.save() } }
                .keyboardShortcut(.defaultAction)
                .disabled(session.selectedPath == nil || session.busy)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 980, minHeight: 620)
        .task { await session.load() }
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.conflicts) { entry in
                    let isSelected = session.selectedPath == entry.path
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(TGType.font(9))
                            .foregroundStyle(.orange)
                        Text(entry.path)
                            .font(TGType.font(10.5))
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { Task { await session.select(entry.path) } }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var detail: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(session.selectedPath ?? "")
                    .font(TGType.font(10.5, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Picker("", selection: $session.viewMode) {
                    ForEach(ResolveSession.ViewMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
                Button(L10n.t("resolve.action.oursWholeFile", "采用我方整个文件")) { Task { await session.takeSide(.ours) } }
                    .controlSize(.small)
                Button(L10n.t("resolve.action.theirsWholeFile", "采用对方整个文件")) { Task { await session.takeSide(.theirs) } }
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()

            if let sides = session.sides, sides.isBinary {
                EmptyHint(icon: "doc.questionmark", text: L10n.t("resolve.binary.title", "二进制文件无法逐行合并"),
                          detail: L10n.t("resolve.binary.detail", "用上面的「采用我方/对方整个文件」二选一"))
            } else {
                switch session.viewMode {
                case .blocks: blocksPane
                case .columns: columnsPane
                case .result: resultPane
                }
            }
        }
    }

    // MARK: - 逐块

    private var blocksPane: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(session.parsed.segments) { segment in
                    switch segment.kind {
                    case .text(let text):
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(text)
                                .font(TGType.font(10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4)
                        }
                    case .conflict(let index):
                        if session.parsed.blocks.indices.contains(index) {
                            blockCard(session.parsed.blocks[index])
                        }
                    }
                }
            }
            .padding(10)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func blockCard(_ block: ConflictMarkers.Block) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L10n.t("resolve.block.title", "冲突块"))
                    .font(TGType.font(9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(L10n.t("resolve.block.lineCounts", "我方 %d 行 / 对方 %d 行", [block.oursLines, block.theirsLines]))
                    .font(TGType.font(9, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer()
                choiceButton(L10n.t("resolve.choice.ours", "采用我方"), .ours, block)
                choiceButton(L10n.t("resolve.choice.theirs", "采用对方"), .theirs, block)
                choiceButton(L10n.t("resolve.choice.both", "两者都要"), .both, block)
                choiceButton(L10n.t("resolve.choice.neither", "都不要"), .neither, block)
            }

            HStack(alignment: .top, spacing: 8) {
                sideColumn(title: block.oursLabel.isEmpty ? L10n.t("resolve.side.ours", "我方") : block.oursLabel,
                           text: block.ours,
                           base: block.base,
                           tint: .blue,
                           active: block.choice == .ours || block.choice == .both)
                sideColumn(title: block.theirsLabel.isEmpty ? L10n.t("resolve.side.theirs", "对方") : block.theirsLabel,
                           text: block.theirs,
                           base: block.base,
                           tint: .purple,
                           active: block.choice == .theirs || block.choice == .both)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(
            block.choice == .unresolved ? Color.orange.opacity(0.5) : Color.green.opacity(0.4)))
    }

    private func choiceButton(_ title: String, _ choice: ConflictMarkers.Choice, _ block: ConflictMarkers.Block) -> some View {
        Button(title) { session.choose(choice, blockID: block.id) }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .tint(block.choice == choice ? .accentColor : .secondary)
    }

    private func sideColumn(title: String, text: String, base: String?, tint: Color, active: Bool) -> some View {
        let lines = text.isEmpty ? [""] : text.components(separatedBy: "\n")
        let flags = LineHighlighter.addedFlags(base: base, side: text)
        return VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(TGType.font(9, weight: .semibold))
                .foregroundStyle(active ? tint : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tint.opacity(active ? 0.14 : 0.06))
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line.isEmpty ? " " : line)
                            .font(TGType.font(10, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(flags.indices.contains(index) && flags[index]
                                        ? tint.opacity(0.12) : Color.clear)
                    }
                }
            }
            .frame(maxHeight: 160)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.2)))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    // MARK: - 三方对比

    private var columnsPane: some View {
        HStack(alignment: .top, spacing: 1) {
            readOnlyColumn(L10n.t("resolve.column.base", "基线"), session.sides?.base ?? L10n.t("resolve.column.noCommonAncestor", "（没有共同祖先）"), tint: .gray)
            readOnlyColumn(L10n.t("resolve.side.ours", "我方"), session.sides?.ours ?? "", tint: .blue)
            readOnlyColumn(L10n.t("resolve.side.theirs", "对方"), session.sides?.theirs ?? "", tint: .purple)
        }
    }

    private func readOnlyColumn(_ title: String, _ text: String, tint: Color) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(TGType.font(10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(tint.opacity(0.10))
            ScrollView([.vertical, .horizontal]) {
                Text(text.isEmpty ? L10n.t("resolve.column.empty", "（空）") : text)
                    .font(TGType.font(10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    // MARK: - 结果

    private var resultPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.t("resolve.result.hint", "这是将要写回文件的内容，可以直接改。"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("resolve.action.regenerate", "按选择重新生成")) { session.refreshResult() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            TextEditor(text: $session.resultText)
                .font(TGType.font(11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .textBackgroundColor))
        }
    }
}
