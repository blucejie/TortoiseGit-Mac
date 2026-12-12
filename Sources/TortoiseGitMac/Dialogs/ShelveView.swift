import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class ShelveSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var shelves: [ShelfEntry] = []
    @Published var selectedName: String?
    @Published private(set) var dirtyPaths: [String] = []
    @Published var newName = ""

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var selected: ShelfEntry? { shelves.first { $0.name == selectedName } }

    func load() async {
        shelves = await repository.shelves()
        if let name = selectedName, !shelves.contains(where: { $0.name == name }) {
            selectedName = shelves.first?.name
        }
        if selectedName == nil { selectedName = shelves.first?.name }
        // 待搁置的改动：排除已忽略与未跟踪（货架只收已跟踪改动）
        if let snapshot = try? await repository.status(includeIgnored: false) {
            dirtyPaths = snapshot.entries
                .filter { $0.kind != .untracked && $0.kind != .ignored }
                .map(\.path)
        } else {
            dirtyPaths = []
        }
    }

    /// 搁置全部改动
    func shelveAll() async {
        let name = defaultShelfName()
        let ok = await perform(L10n.t("shelve.action.all", "搁置全部改动（%d 个文件）为「%@」", [dirtyPaths.count, name])) {
            _ = try await self.repository.shelve(name: name)
            return nil
        }
        if ok {
            succeed(L10n.t("shelve.notice.all", "已搁置为「%@」，工作区已恢复到上次提交的状态", [name]),
                    detail: L10n.t("shelve.notice.allDetail", "随时可以在右侧把它应用回来"))
            await load()
        }
    }

    /// 搁置选中的文件（从提交窗口的语义借来：勾选框里选过的路径）
    func shelveSelected(_ paths: [String]) async {
        let name = defaultShelfName()
        let ok = await perform(L10n.t("shelve.action.selected", "搁置 %d 个文件为「%@」", [paths.count, name])) {
            _ = try await self.repository.shelve(name: name, paths: paths)
            return nil
        }
        if ok {
            succeed(L10n.t("shelve.notice.selected", "已搁置为「%@」", [name]))
            await load()
        }
    }

    func unshelve(_ shelf: ShelfEntry) async {
        let ok = await perform(L10n.t("shelve.action.unshelve", "应用货架「%@」（%d 个文件）",
                                      [shelf.name, shelf.paths.count])) {
            let result = try await self.repository.unshelve(name: shelf.name)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stdoutText + result.stderr
        }
        if ok {
            succeed(L10n.t("shelve.notice.unshelved", "已应用「%@」", [shelf.name]),
                    detail: L10n.t("shelve.notice.unshelvedDetail",
                                   "货架保留着——应用到别的分支或确认不再需要时，再点「删除」"))
            await load()
        }
    }

    func delete(_ shelf: ShelfEntry) async {
        let ok = await perform(L10n.t("shelve.action.delete", "删除货架「%@」", [shelf.name])) {
            _ = try await self.repository.deleteShelve(name: shelf.name)
            return nil
        }
        if ok {
            succeed(L10n.t("shelve.notice.deleted", "已删除「%@」", [shelf.name]))
            await load()
        }
    }

    /// 默认名字：日期时间 + 简短后缀，重名时补序号
    private func defaultShelfName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HHmm"
        var name = formatter.string(from: Date())
        var serial = 2
        while shelves.contains(where: { $0.name == name }) {
            name += "-\(serial)"
            serial += 1
        }
        return name
    }
}

struct ShelveView: View {
    @ObservedObject var session: ShelveSession

    var body: some View {
        DialogScaffold(icon: "archivebox",
                       title: L10n.t("shelve.title", "搁置 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("shelve.subtitle", "%d 个货架 · %d 个改动文件",
                                        [session.shelves.count, session.dirtyPaths.count])) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                shelveBar
                Divider()
                if session.shelves.isEmpty && session.dirtyPaths.isEmpty {
                    EmptyHint(icon: "archivebox",
                              text: L10n.t("shelve.empty.none", "没有货架，也没有待搁置的改动"),
                              detail: L10n.t("shelve.empty.noneDetail",
                                             "搁置 = 把工作区改动存成命名补丁，文件回到上次提交的状态；比储藏更适合「这活儿先放几天」"))
                } else {
                    HSplitView {
                        list.frame(minWidth: 260, idealWidth: 320, maxWidth: 420)
                        detail.frame(minWidth: 420)
                    }
                }
                Divider()
                console
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 880, minHeight: 540)
        .task { await session.load() }
    }

    /// 搁置入口：全部，或者显示改动文件让用户挑
    private var shelveBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.down")
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                Text(session.dirtyPaths.isEmpty
                     ? L10n.t("shelve.summary.clean", "工作区没有已跟踪改动")
                     : L10n.t("shelve.summary.dirty", "工作区有 %d 个已跟踪改动",
                              [session.dirtyPaths.count]))
                    .font(TGType.font(11))
                Spacer()
                Button(L10n.t("shelve.button.all", "搁置全部改动")) { Task { await session.shelveAll() } }
                    .disabled(session.dirtyPaths.isEmpty || session.busy)
                    .help(L10n.t("shelve.help.all", "存成命名补丁并恢复文件；未跟踪文件不进货架"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !session.dirtyPaths.isEmpty {
                WrapPathChips(paths: session.dirtyPaths) { paths in
                    Task { await session.shelveSelected(paths) }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.shelves) { shelf in
                    row(shelf)
                    Divider().opacity(0.3)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ shelf: ShelfEntry) -> some View {
        let isSelected = session.selectedName == shelf.name
        return HStack(spacing: 8) {
            Image(systemName: "archivebox.fill")
                .font(TGType.font(10))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(shelf.name)
                    .font(TGType.font(11.5, weight: isSelected ? .semibold : .regular))
                Text(L10n.t("shelve.row.summary", "%@ · %d 个文件", [shelf.displayDate, shelf.paths.count]))
                    .font(TGType.font(9))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.selectedName = shelf.name }
        .contextMenu {
            Button(L10n.t("shelve.button.unshelve", "应用货架（恢复改动）")) { Task { await session.unshelve(shelf) } }
            Divider()
            Button(L10n.t("shelve.button.delete", "删除货架…"), role: .destructive) { Task { await session.delete(shelf) } }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let shelf = session.selected {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text(shelf.name)
                            .font(TGType.font(13, weight: .semibold))
                        Text(shelf.displayDate)
                            .font(TGType.font(10))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    Text(L10n.t("shelve.detail.files", "搁置的文件"))
                        .font(TGType.font(10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ForEach(shelf.paths, id: \.self) { path in
                        Text(path)
                            .font(TGType.font(10.5, design: .monospaced))
                            .textSelection(.enabled)
                    }

                    HStack(spacing: 8) {
                        Button(L10n.t("shelve.button.unshelve", "应用货架（恢复改动）")) {
                            Task { await session.unshelve(shelf) }
                        }
                        .disabled(session.busy)
                        .help(L10n.t("shelve.help.unshelve", "用 git apply --3way 恢复补丁；货架保留，可以重复应用"))
                        Button(L10n.t("shelve.button.delete", "删除货架…"), role: .destructive) {
                            Task { await session.delete(shelf) }
                        }
                        .disabled(session.busy)
                        Spacer()
                    }
                    .controlSize(.small)
                }
                .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor))
        } else {
            EmptyHint(icon: "archivebox",
                      text: L10n.t("shelve.detail.empty", "选一个货架"),
                      detail: L10n.t("shelve.detail.emptyDetail", "左边点一下，这里显示里面存了哪些文件"))
        }
    }

    private var console: some View {
        Group {
            if session.output.isEmpty {
                EmptyView()
            } else {
                CommandConsole(lines: session.output, height: 80)
                    .padding(10)
            }
        }
    }
}

/// 把一组路径折行展示，整组可点：点一下搁置这批文件
struct WrapPathChips: View {
    let paths: [String]
    let onSelect: ([String]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("shelve.chips.hint", "点一下整行就只搁置这些文件；不选就点上面的「搁置全部改动」"))
                .font(TGType.font(9))
                .foregroundStyle(.tertiary)
            FlowLayoutCompat(paths: paths, onSelect: onSelect)
        }
    }
}

/// SwiftUI 没有现成的流式布局；用简单的换行 Grid 近似（每行最多 3 个 chip）
struct FlowLayoutCompat: View {
    let paths: [String]
    let onSelect: ([String]) -> Void

    var body: some View {
        let rows = stride(from: 0, to: paths.count, by: 3).map {
            Array(paths[$0 ..< min($0 + 3, paths.count)])
        }
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(spacing: 6) {
                    ForEach(rows[rowIndex], id: \.self) { path in
                        Button {
                            onSelect(rows[rowIndex])
                        } label: {
                            Text(path)
                                .font(TGType.font(10, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.10)))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("shelve.chips.help", "搁置这一批：%@",
                                     [rows[rowIndex].joined(separator: L10n.t("shelve.listSeparator", "、"))]))
                    }
                }
            }
        }
    }
}
