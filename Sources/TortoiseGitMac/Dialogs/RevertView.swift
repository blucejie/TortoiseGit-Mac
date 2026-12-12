import SwiftUI
import TGitCore
import TGitKit

/// 还原窗口。对标 TortoiseGit 的 Revert 对话框：勾选要放弃改动的文件，一次性还原。
///
/// 危险操作，所以刻意做成"必须勾选 + 二次确认"，不做一键全还原。
struct RevertView: View {
    @ObservedObject var session: RepoSession
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false

    var body: some View {
        VStack(spacing: 0) {
            banner
            Divider()
            list
            Divider()
            footer
        }
        .frame(minWidth: 620, minHeight: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await session.reload() }
        .alert(L10n.t("revert.alert.title", "确认还原？"), isPresented: $confirm) {
            Button(L10n.t("verb.revert", "还原"), role: .destructive) {
                Task {
                    await session.discardSelected()
                    if session.notice?.level == .success { dismiss() }
                }
            }
            Button(L10n.t("common.cancel", "取消"), role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    private var confirmMessage: String {
        let targets = session.checkedEntries
        let untracked = targets.filter { $0.kind == .untracked }.count
        var text = L10n.t("revert.alert.message", "将还原 %d 个文件到上次提交的状态，改动会永久丢失。", [targets.count])
        if untracked > 0 {
            text += L10n.t("revert.alert.messageUntracked", "\n其中 %d 个未跟踪文件会被直接删除。", [untracked])
        }
        return text
    }

    private var banner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(TGType.font(18))
                .foregroundStyle(Palette.modifiedText)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("revert.banner.title", "还原会永久丢弃改动"))
                    .font(TGType.font(12.5, weight: .semibold))
                Text(L10n.t("revert.banner.detail", "已提交的内容不受影响。未跟踪文件会被删除，已暂存的新文件会被移出版本控制。"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(14)
        .background(Palette.modifiedText.opacity(0.08))
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button(L10n.t("revert.action.checkAll", "全选")) { session.checkAll(true) }
                Button(L10n.t("revert.action.uncheckAll", "全不选")) { session.checkAll(false) }
                Spacer()
                Text(L10n.t("revert.checked", "已勾选 %d 个", [session.checked.count]))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if session.entries.filter({ $0.kind != .ignored && !$0.isConflicted }).isEmpty {
                EmptyStateView(text: L10n.t("revert.empty.title", "没有可还原的改动"),
                               systemImage: "checkmark.seal",
                               detail: L10n.t("revert.empty.detail", "工作区干净，或只剩冲突文件（请用「解决冲突」）"))
            } else {
                List {
                    ForEach(session.entries.filter { $0.kind != .ignored }) { entry in
                        HStack(spacing: 7) {
                            Toggle(isOn: Binding(
                                get: { session.checked.contains(entry.absolutePath) },
                                set: { session.setChecked($0, for: entry) }
                            )) {
                                EmptyView()
                            }
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .disabled(entry.isConflicted)

                            Image(nsImage: session.icon(for: entry))
                                .resizable()
                                .frame(width: 15, height: 15)

                            Text(entry.path)
                                .font(TGType.font(11.5))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            Text(entry.statusText)
                                .font(TGType.font(9.5))
                                .foregroundStyle(entry.isConflicted
                                                 ? Palette.deletedText : .secondary)
                        }
                        .padding(.vertical, 1)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var footer: some View {
        HStack {
            if session.phase.isBusy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(session.phase.label)
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                }
            } else if let notice = session.notice {
                Text(notice.text)
                    .font(TGType.font(10.5))
                    .foregroundStyle(notice.level == .failure
                                     ? Palette.deletedText : .secondary)
            }
            Spacer()
            Button(L10n.t("common.close", "关闭")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L10n.t("revert.action.revertSelected", "还原所选")) { confirm = true }
                .buttonStyle(.borderedProminent)
                .tint(Palette.deletedText)
                .disabled(session.phase.isBusy || session.checked.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.bar)
    }
}
