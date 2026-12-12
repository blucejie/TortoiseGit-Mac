import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class ReflogSession: ObservableObject {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var entries: [ReflogEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published var selected: ReflogEntry?
    @Published private(set) var detail: UnifiedDiff = .empty
    @Published private(set) var detailLoading = false
    @Published var filter = ""
    let mergeState = DiffMergeState()

    private let actions = ActionSession()

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
        // 二进制文件要另外读两侧原始内容（见 `DiffMergeState.reloadBinary`）
        mergeState.binaryRepository = repository
    }

    var filtered: [ReflogEntry] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return entries }
        return entries.filter {
            $0.action.lowercased().contains(needle)
                || $0.shortHash.hasPrefix(needle)
                || $0.selector.lowercased().contains(needle)
        }
    }

    func load() async {
        isLoading = true
        errorText = nil
        do {
            entries = try await repository.reflogWithDates(limit: 500)
            if selected == nil, let first = entries.first { select(first) }
        } catch {
            errorText = (error as? GitError)?.description ?? String(describing: error)
        }
        isLoading = false
    }

    func select(_ entry: ReflogEntry) {
        selected = entry
        detailLoading = true
        detail = .empty
        Task { [weak self] in
            guard let self else { return }
            let diff = try? await self.repository.diff(mode: .commit(entry.hash),
                                                       options: self.mergeState.options,
                                                       contextLines: GitRepository.fullContextLines)
            self.detail = diff ?? .empty
            self.mergeState.binaryContext = .diffMode(.commit(entry.hash))
            self.mergeState.bindAndKeep(diff ?? .empty)
            self.detailLoading = false
        }
    }

    /// 工具栏选项变化：git 参数变了就重新加载当前记录，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        guard let entry = selected else { return }
        Task {
            detailLoading = true
            let diff = try? await repository.diff(mode: .commit(entry.hash), options: options,
                                                  contextLines: GitRepository.fullContextLines)
            detail = diff ?? .empty
            mergeState.binaryContext = .diffMode(.commit(entry.hash))
            mergeState.bindAndKeep(diff ?? .empty)
            detailLoading = false
        }
    }

    /// 把当前分支重置到某个 reflog 记录。
    func reset(to entry: ReflogEntry, mode: ResetMode) async -> Bool {
        let result = await actions.run(L10n.t("log.action.reset", "重置到 %@（%@）", [entry.shortHash, mode.label])) {
            let r = try await self.repository.runRawGit(["reset", mode.flag, entry.hash])
            guard r.exitCode == 0 else { throw GitError.nonZeroExit(r.exitCode, r.stderr) }
            return r.stdoutText + r.stderr
        }
        if result { await load() }
        return result
    }

    enum ResetMode: String, CaseIterable {
        case soft, mixed, hard
        var flag: String { "--\(rawValue)" }
        var label: String {
            switch self {
            case .soft: return L10n.t("reflog.mode.soft", "保留改动在暂存区")
            case .mixed: return L10n.t("reflog.mode.mixed", "保留改动在工作区")
            case .hard: return L10n.t("reflog.mode.hard", "丢弃全部改动")
            }
        }
    }
}

struct ReflogView: View {
    @ObservedObject var session: ReflogSession
    @State private var pendingReset: (ReflogEntry, ReflogSession.ResetMode)?

    var body: some View {
        DialogScaffold(icon: "clock.arrow.circlepath",
                       title: L10n.t("reflog.title", "引用日志 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("reflog.subtitle.count", "%d 条记录", [session.entries.count])) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    searchBar
                    Divider()
                    if let error = session.errorText {
                        EmptyHint(icon: "exclamationmark.triangle", text: L10n.t("reflog.error.loadFailed", "读取引用日志失败"), detail: error)
                    } else if session.entries.isEmpty {
                        EmptyHint(icon: "clock", text: L10n.t("reflog.empty.title", "还没有引用日志"),
                                  detail: L10n.t("reflog.empty.detail", "引用日志记录分支的每一次移动，包括重置、变基和切换"))
                    } else {
                        list
                    }
                }
                .frame(width: 430)
                Divider()
                detailPane
            }
        } footer: {
            if session.isLoading { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 1000, minHeight: 600)
        .task { await session.load() }
        .alert(L10n.t("log.alert.resetTitle", "重置分支？"), isPresented: Binding(
            get: { pendingReset != nil },
            set: { if !$0 { pendingReset = nil } }
        ), presenting: pendingReset) { entry, mode in
            Button(L10n.t("common.cancel", "取消"), role: .cancel) { pendingReset = nil }
            Button(L10n.t("log.alert.resetButton", "重置"), role: .destructive) {
                pendingReset = nil
                Task { _ = await session.reset(to: entry, mode: mode) }
            }
        } message: { entry, mode in
            Text(L10n.t("reflog.alert.resetMessage", "把 HEAD 重置到 %@（%@）。\n这一步可以用引用日志撤销，但工作区的改动可能丢失。", [entry.shortHash, mode.label]))
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            TextField(L10n.t("reflog.filter.placeholder", "过滤操作或提交号"), text: $session.filter)
                .textFieldStyle(.plain)
                .font(TGType.font(11))
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.filtered) { entry in
                    row(entry)
                    Divider().opacity(0.3)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ entry: ReflogEntry) -> some View {
        let isSelected = session.selected?.id == entry.id
        return HStack(spacing: 8) {
            Text(entry.shortHash)
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.action)
                    .font(TGType.font(11, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(entry.selector)
                        .font(TGType.font(9, design: .monospaced))
                    if let date = entry.date {
                        Text(GraphView.dateText(date))
                            .font(TGType.font(9))
                    }
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.select(entry) }
        .contextMenu {
            Button(L10n.t("log.menu.copyHash", "复制提交号")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.hash, forType: .string)
            }
            Divider()
            ForEach(ReflogSession.ResetMode.allCases, id: \.self) { mode in
                Button(L10n.t("reflog.menu.resetHere", "重置到此版本（%@）", [mode.label])) {
                    pendingReset = (entry, mode)
                }
            }
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            if let entry = session.selected {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.action)
                        .font(TGType.font(12, weight: .semibold))
                        .lineLimit(2)
                    Text("\(entry.selector) · \(entry.shortHash)")
                        .font(TGType.font(9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    if !entry.subject.isEmpty {
                        Text(entry.subject)
                            .font(TGType.font(10))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                Divider()
            }
            if session.detailLoading {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MultiFileMergeDiffView(state: session.mergeState,
                                       emptyText: session.selected == nil ? L10n.t("reflog.empty.selectEntry", "选择左侧的记录") : L10n.t("reflog.empty.noDiff", "该记录没有差异内容"),
                                       onChange: { session.optionsChanged($0) })
            }
        }
    }
}
