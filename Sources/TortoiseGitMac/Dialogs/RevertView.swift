import SwiftUI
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
        .alert("确认还原？", isPresented: $confirm) {
            Button("还原", role: .destructive) {
                Task {
                    await session.discardSelected()
                    if session.notice?.level == .success { dismiss() }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    private var confirmMessage: String {
        let targets = session.checkedEntries
        let untracked = targets.filter { $0.kind == .untracked }.count
        var text = "将还原 \(targets.count) 个文件到上次提交的状态，改动会永久丢失。"
        if untracked > 0 {
            text += "\n其中 \(untracked) 个未跟踪文件会被直接删除。"
        }
        return text
    }

    private var banner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color(red: 0.80, green: 0.48, blue: 0.10))
            VStack(alignment: .leading, spacing: 3) {
                Text("还原会永久丢弃改动")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("已提交的内容不受影响。未跟踪文件会被删除，已暂存的新文件会被移出版本控制。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(14)
        .background(Color(red: 0.80, green: 0.48, blue: 0.10).opacity(0.08))
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button("全选") { session.checkAll(true) }
                Button("全不选") { session.checkAll(false) }
                Spacer()
                Text("已勾选 \(session.checked.count) 个")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if session.entries.filter({ $0.kind != .ignored && !$0.isConflicted }).isEmpty {
                EmptyStateView(text: "没有可还原的改动",
                               systemImage: "checkmark.seal",
                               detail: "工作区干净，或只剩冲突文件（请用「解决冲突」）")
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
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            Text(entry.statusText)
                                .font(.system(size: 9.5))
                                .foregroundStyle(entry.isConflicted
                                                 ? Color(red: 0.72, green: 0.16, blue: 0.19) : .secondary)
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
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            } else if let notice = session.notice {
                Text(notice.text)
                    .font(.system(size: 10.5))
                    .foregroundStyle(notice.level == .failure
                                     ? Color(red: 0.72, green: 0.16, blue: 0.19) : .secondary)
            }
            Spacer()
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("还原所选") { confirm = true }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.72, green: 0.16, blue: 0.19))
                .disabled(session.phase.isBusy || session.checked.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.bar)
    }
}
