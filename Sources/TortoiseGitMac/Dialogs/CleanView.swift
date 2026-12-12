import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class CleanSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published var includeIgnored = false
    @Published var includeDirectories = true
    @Published private(set) var pending: [String] = []
    @Published private(set) var isLoading = false
    @Published private(set) var cleaned = 0

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    func preview() async {
        isLoading = true
        do {
            let result = try await repository.cleanUntracked(includeIgnored: includeIgnored,
                                                             includeDirectories: includeDirectories,
                                                             dryRun: true)
            pending = result.removed
        } catch {
            notice = Message(text: L10n.t("clean.error.preview", "预演失败"), detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func run() async {
        let ok = await perform(L10n.t("clean.action.clean", "清理 %d 项未跟踪内容", [pending.count])) {
            let result = try await self.repository.cleanUntracked(includeIgnored: self.includeIgnored,
                                                                  includeDirectories: self.includeDirectories)
            let output = result.result.stdoutText + result.result.stderr
            if result.result.exitCode != 0 { throw GitError.nonZeroExit(result.result.exitCode, output) }
            return output
        }
        if ok {
            cleaned = pending.count
            succeed(L10n.t("clean.notice.done", "已清理 %d 项", [pending.count]))
            await preview()
        }
    }
}

struct CleanView: View {
    @ObservedObject var session: CleanSession
    @State private var confirming = false

    var body: some View {
        DialogScaffold(icon: "trash.slash",
                       title: L10n.t("clean.title", "清理 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("clean.subtitle", "%d 项将被删除", [session.pending.count])) {
            VStack(alignment: .leading, spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                HStack(spacing: 14) {
                    Toggle(L10n.t("clean.option.ignored", "连同已忽略文件（-x）"), isOn: $session.includeIgnored)
                        .toggleStyle(.checkbox)
                        .font(TGType.font(10.5))
                    Toggle(L10n.t("clean.option.directories", "包含目录（-d）"), isOn: $session.includeDirectories)
                        .toggleStyle(.checkbox)
                        .font(TGType.font(10.5))
                    Spacer()
                    Button(L10n.t("clean.action.refreshPreview", "重新预演")) { Task { await session.preview() } }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()

                if session.pending.isEmpty {
                    EmptyHint(icon: "checkmark.circle", text: L10n.t("clean.empty.title", "没有需要清理的内容"),
                              detail: session.includeIgnored ? nil : L10n.t("clean.empty.detail", "勾选「连同已忽略文件」可以把构建产物也一起清掉"))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(session.pending, id: \.self) { path in
                                HStack(spacing: 6) {
                                    Image(systemName: "doc")
                                        .font(TGType.font(9))
                                        .foregroundStyle(.tertiary)
                                    Text(path)
                                        .font(TGType.font(10.5, design: .monospaced))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                }
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("clean.action.cleanDot", "清理…")) { confirming = true }
                .keyboardShortcut(.defaultAction)
                .disabled(session.pending.isEmpty || session.busy)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 640, minHeight: 480)
        .task { await session.preview() }
        .onChange(of: session.includeIgnored) { _, _ in Task { await session.preview() } }
        .onChange(of: session.includeDirectories) { _, _ in Task { await session.preview() } }
        .alert(L10n.t("clean.alert.title", "确认清理？"), isPresented: $confirming) {
            Button(L10n.t("common.cancel", "取消"), role: .cancel) {}
            Button(L10n.t("verb.clean", "清理"), role: .destructive) { Task { await session.run() } }
        } message: {
            Text(L10n.t("clean.alert.message", "这 %d 项未跟踪内容会被永久删除，无法用 git 恢复。\n上面的列表就是将被删除的全部内容。", [session.pending.count]))
        }
    }
}
