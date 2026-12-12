import SwiftUI
import TGitCore
import TGitKit

/// 提交窗口。布局对齐 TortoiseGit：上方提交信息、左中文件列表、右中差异预览、底部操作条。
struct CommitView: View {
    @ObservedObject var session: RepoSession
    @Environment(\.dismiss) private var dismiss

    @State private var message = ""
    @State private var amend = false
    @State private var signOff = false
    @State private var showDiscardConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            messagePane
            Divider()
            HSplitView {
                filePane
                    .frame(minWidth: 280, idealWidth: 340)
                previewPane
                    .frame(minWidth: 320)
            }
            Divider()
            actionBar
        }
        .frame(minWidth: 900, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await session.reload(selectFirst: true) }
        .alert(L10n.t("commit.alert.discardTitle", "确认放弃这些改动？"), isPresented: $showDiscardConfirm) {
            Button(L10n.t("commit.alert.discardButton", "放弃改动"), role: .destructive) {
                Task { await session.discardSelected() }
            }
            Button(L10n.t("common.cancel", "取消"), role: .cancel) {}
        } message: {
            Text(L10n.t("commit.alert.discardMessage",
                        "将还原 %d 个文件到上次提交的状态。此操作不可撤销，未跟踪文件会被删除。",
                        [session.checkedEntries.count]))
        }
        .overlay(alignment: .top) { noticeBanner }
        .onReceive(NotificationCenter.default.publisher(for: .tgitIgnoreRulesChanged)) { _ in
            // 「忽略」规则面板写入 .gitignore 后，这里要跟着重读状态
            Task { await session.reload() }
        }
    }

    // MARK: - 提交信息

    private var messagePane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L10n.t("commit.message.title", "提交信息"))
                    .font(TGType.font(11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    let history = CommitMessageHistory.recent()
                    if history.isEmpty {
                        Text(L10n.t("commit.message.noHistory", "没有历史记录"))
                    } else {
                        ForEach(history, id: \.self) { item in
                            Button(item.components(separatedBy: .newlines).first ?? item) {
                                message = item
                            }
                        }
                    }
                } label: {
                    Label(L10n.t("commit.message.recent", "最近使用"), systemImage: "clock.arrow.circlepath")
                        .font(TGType.font(11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            TextEditor(text: $message)
                .font(TGType.font(12.5))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color(nsColor: .separatorColor))
                }
                .frame(height: 96)

            HStack(spacing: 14) {
                Toggle(L10n.t("commit.message.amend", "修补上次提交（amend）"), isOn: $amend)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(11))
                Toggle(L10n.t("commit.message.signOff", "添加 Signed-off-by"), isOn: $signOff)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(11))
                Spacer()
                Text(L10n.t("commit.message.hint", "首行为摘要，空行之后为正文"))
                    .font(TGType.font(10))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(12)
    }

    // MARK: - 文件列表

    private var filePane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    session.checkAll(true)
                } label: {
                    Image(systemName: "checkmark.square")
                }
                .help(L10n.t("commit.files.selectAll", "全选"))
                .accessibilityLabel(L10n.t("commit.files.selectAll", "全选"))
                Button {
                    session.checkAll(false)
                } label: {
                    Image(systemName: "square")
                }
                .help(L10n.t("commit.files.selectNone", "全不选"))
                .accessibilityLabel(L10n.t("commit.files.selectNone", "全不选"))
                Spacer()
                Text(L10n.t("commit.files.checked",
                            "%d / %d 已勾选",
                            [session.checked.count,
                             session.entries.filter { $0.kind != .ignored && !$0.isConflicted }.count]))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                Toggle(isOn: $session.includeIgnored) {
                    Text(L10n.t("commit.files.showIgnored", "显示忽略")).font(TGType.font(10.5))
                }
                .toggleStyle(.checkbox)
                .onChange(of: session.includeIgnored) { _, _ in
                    Task { await session.reload() }
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            if session.entries.filter({ $0.kind != .ignored }).isEmpty {
                EmptyStateView(text: L10n.t("workbench.clean.title", "工作区干净"),
                               systemImage: "checkmark.seal",
                               detail: L10n.t("commit.empty.detail", "没有需要提交的改动"))
            } else {
                List(selection: $session.selection) {
                    ForEach(session.groups) { group in
                        Section {
                            ForEach(group.entries) { entry in
                                fileRow(entry)
                                    .tag(entry.absolutePath)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(group.title)
                                Text("(\(group.entries.count))")
                                    .foregroundStyle(.tertiary)
                                Spacer()
                            }
                            .font(TGType.font(10.5, weight: .semibold))
                        }
                    }
                }
                .listStyle(.sidebar)
                .onChange(of: session.selection) { _, newValue in
                    guard let path = newValue.first,
                          let entry = session.entries.first(where: { $0.absolutePath == path }) else {
                        session.clearPreview()
                        return
                    }
                    Task { await session.select(entry: entry) }
                }
            }
        }
    }

    private func fileRow(_ entry: StatusEntry) -> some View {
        HStack(spacing: 7) {
            Toggle(isOn: Binding(
                get: { session.checked.contains(entry.absolutePath) },
                set: { session.setChecked($0, for: entry) }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(entry.kind == .ignored)

            Image(nsImage: session.icon(for: entry))
                .resizable()
                .frame(width: 15, height: 15)

            VStack(alignment: .leading, spacing: 1) {
                Text((entry.path as NSString).lastPathComponent)
                    .font(TGType.font(11.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if entry.path.contains("/") {
                    Text((entry.path as NSString).deletingLastPathComponent)
                        .font(TGType.font(9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 6)

            Text(entry.statusText)
                .font(TGType.font(9.5))
                .foregroundStyle(statusColor(entry))
                .lineLimit(1)
        }
        .padding(.vertical, 1)
        .contextMenu {
            Button(L10n.t("commit.menu.reveal", "在 Finder 中显示")) { session.revealInFinder(entry) }
            Button(L10n.t("commit.menu.openDefault", "用默认程序打开")) { session.openInEditor(entry) }
            Divider()
            if entry.kind == .untracked || entry.hasWorktreeChange {
                Button(L10n.t("commit.menu.stageFile", "暂存此文件")) {
                    session.setChecked(true, for: entry)
                    Task { await session.stageSelected() }
                }
            }
            if entry.hasIndexChange {
                Button(L10n.t("commit.menu.unstageFile", "取消暂存此文件")) {
                    session.setChecked(true, for: entry)
                    Task { await session.unstageSelected() }
                }
            }
            if session.canIgnore(entry) {
                Divider()
                Menu(L10n.t("commit.menu.addToIgnore", "添加到忽略列表")) {
                    Button("/\(entry.path)") {
                        Task { await session.ignore([entry]) }
                    }
                    if let wildcard = session.ignoreWildcard(for: entry) {
                        Button(wildcard) {
                            Task { await session.ignore([entry], pattern: wildcard) }
                        }
                    }
                    Divider()
                    Button(L10n.t("commit.menu.customRule", "自定义规则…")) { session.openIgnoreDialog(for: [entry]) }
                }
            }
        }
    }

    private func statusColor(_ entry: StatusEntry) -> Color {
        switch entry.overlayState {
        case .conflicted: return Palette.deletedText
        case .deleted: return Palette.deletedText
        case .added: return Palette.addedText
        case .unversioned: return Palette.renamedText
        case .ignored: return .secondary
        case .external: return Palette.mergedText
        default: return Palette.modifiedText
        }
    }

    // MARK: - 预览

    private var previewPane: some View {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                    Text(session.previewTitle.isEmpty ? L10n.t("commit.preview.title", "差异预览") : session.previewTitle)
                        .font(TGType.font(11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if !session.preview.files.isEmpty {
                        Text("+\(session.preview.totalAdded) −\(session.preview.totalDeleted)")
                            .font(TGType.font(10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider()

                EmbeddedMergeDiffView(state: session.mergeState,
                                      emptyText: session.previewTitle.isEmpty
                                          ? L10n.t("commit.preview.emptySelect", "选择左侧文件查看差异")
                                          : L10n.t("commit.preview.noLineDiff", "该文件没有逐行差异"),
                                      onChange: { session.optionsChanged($0) })
            }
    }

    // MARK: - 底部操作条

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await session.stageSelected() }
            } label: {
                Label(L10n.t("commit.action.stageSelected", "暂存所选"), systemImage: "plus.square.on.square")
            }
            .disabled(session.phase.isBusy)

            Button {
                Task { await session.unstageSelected() }
            } label: {
                Label(L10n.t("commit.action.unstage", "取消暂存"), systemImage: "minus.square")
            }
            .disabled(session.phase.isBusy)

            Button {
                showDiscardConfirm = true
            } label: {
                Label(L10n.t("verb.revert", "还原"), systemImage: "arrow.uturn.backward")
            }
            .disabled(session.phase.isBusy)

            Menu {
                Button(L10n.t("commit.menu.ignoreByPath", "按文件路径忽略")) {
                    Task { await session.ignore(session.checkedEntries) }
                }
                Button(L10n.t("commit.menu.customRule", "自定义规则…")) {
                    session.openIgnoreDialog(for: session.checkedEntries)
                }
            } label: {
                Label(L10n.t("commit.action.ignoreSelected", "忽略所选"), systemImage: "eye.slash")
            }
            .disabled(session.phase.isBusy || !session.checkedEntries.contains(where: session.canIgnore))
            .help(L10n.t("commit.action.ignoreHelp", "把勾选的文件写进 .gitignore；已跟踪的文件会同时取消跟踪（磁盘文件保留）"))

            if session.phase.isBusy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(session.phase.label)
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 6)
            }

            Spacer()

            if let snapshot = session.snapshot {
                Text("\(snapshot.branch ?? "detached") · \(branchState(snapshot))")
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
            }

            Button(L10n.t("common.close", "关闭")) { dismiss() }
                .keyboardShortcut(.cancelAction)

            Button {
                Task {
                    let ok = await session.commit(message: message,
                                                  amend: amend,
                                                  signOff: signOff)
                    if ok {
                        CommitMessageHistory.remember(message)
                        message = ""
                        amend = false
                    }
                }
            } label: {
                Text(amend ? L10n.t("commit.button.amend", "修补提交") : L10n.t("verb.commit", "提交"))
                    .frame(minWidth: 62)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(session.phase.isBusy || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .controlSize(.regular)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private func branchState(_ snapshot: StatusSnapshot) -> String {
        if snapshot.ahead == 0 && snapshot.behind == 0 { return L10n.t("commit.branch.synced", "与上游同步") }
        var parts: [String] = []
        if snapshot.ahead > 0 { parts.append(L10n.t("commit.branch.ahead", "领先 %d", [snapshot.ahead])) }
        if snapshot.behind > 0 { parts.append(L10n.t("commit.branch.behind", "落后 %d", [snapshot.behind])) }
        return parts.joined(separator: L10n.t("commit.branch.separator", "，"))
    }

    // MARK: - 通知条

    @ViewBuilder
    private var noticeBanner: some View {
        if let notice = session.notice {
            HStack(spacing: 8) {
                Image(systemName: iconName(notice.level))
                    .foregroundStyle(iconColor(notice.level))
                VStack(alignment: .leading, spacing: 1) {
                    Text(notice.text)
                        .font(TGType.font(11.5, weight: .medium))
                    if let detail = notice.detail, !detail.isEmpty {
                        Text(detail)
                            .font(TGType.font(10))
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer()
                Button {
                    session.dismissNotice()
                } label: {
                    Image(systemName: "xmark")
                        .font(TGType.font(9, weight: .bold))
                }
                .buttonStyle(.borderless)
                .help(L10n.t("dialog.closeHint", "关闭提示"))
                .accessibilityLabel(L10n.t("dialog.closeHint", "关闭提示"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial)
            .overlay(alignment: .bottom) { Divider() }
            .transition(.move(edge: .top).combined(with: .opacity))
            .padding(.top, 0)
        }
    }

    private func iconName(_ level: RepoSession.Notice.Level) -> String {
        switch level {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        }
    }

    private func iconColor(_ level: RepoSession.Notice.Level) -> Color {
        switch level {
        case .info: return .accentColor
        case .success: return Palette.addedText
        case .warning: return Palette.modifiedText
        case .failure: return Palette.deletedText
        }
    }
}

/// 提交信息历史，存在 UserDefaults 里，最多 30 条。
enum CommitMessageHistory {
    private static let key = "commitMessageHistory"
    private static let limit = 30

    static func recent() -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func remember(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var items = recent().filter { $0 != trimmed }
        items.insert(trimmed, at: 0)
        if items.count > limit { items.removeLast(items.count - limit) }
        UserDefaults.standard.set(items, forKey: key)
    }
}
