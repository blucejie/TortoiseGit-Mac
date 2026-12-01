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
            notice = Message(text: "预演失败", detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func run() async {
        let ok = await perform("清理 \(pending.count) 项未跟踪内容") {
            let result = try await self.repository.cleanUntracked(includeIgnored: self.includeIgnored,
                                                                  includeDirectories: self.includeDirectories)
            let output = result.result.stdoutText + result.result.stderr
            if result.result.exitCode != 0 { throw GitError.nonZeroExit(result.result.exitCode, output) }
            return output
        }
        if ok {
            cleaned = pending.count
            succeed("已清理 \(pending.count) 项")
            await preview()
        }
    }
}

struct CleanView: View {
    @ObservedObject var session: CleanSession
    @State private var confirming = false

    var body: some View {
        DialogScaffold(icon: "trash.slash",
                       title: "清理 — \(session.root.lastPathComponent)",
                       subtitle: "\(session.pending.count) 项将被删除") {
            VStack(alignment: .leading, spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                HStack(spacing: 14) {
                    Toggle("连同已忽略文件（-x）", isOn: $session.includeIgnored)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10.5))
                    Toggle("包含目录（-d）", isOn: $session.includeDirectories)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10.5))
                    Spacer()
                    Button("重新预演") { Task { await session.preview() } }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()

                if session.pending.isEmpty {
                    EmptyHint(icon: "checkmark.circle", text: "没有需要清理的内容",
                              detail: session.includeIgnored ? nil : "勾选「连同已忽略文件」可以把构建产物也一起清掉")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(session.pending, id: \.self) { path in
                                HStack(spacing: 6) {
                                    Image(systemName: "doc")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.tertiary)
                                    Text(path)
                                        .font(.system(size: 10.5, design: .monospaced))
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
            Button("清理…") { confirming = true }
                .keyboardShortcut(.defaultAction)
                .disabled(session.pending.isEmpty || session.busy)
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 640, minHeight: 480)
        .task { await session.preview() }
        .onChange(of: session.includeIgnored) { _, _ in Task { await session.preview() } }
        .onChange(of: session.includeDirectories) { _, _ in Task { await session.preview() } }
        .alert("确认清理？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) { Task { await session.run() } }
        } message: {
            Text("这 \(session.pending.count) 项未跟踪内容会被永久删除，无法用 git 恢复。\n上面的列表就是将被删除的全部内容。")
        }
    }
}
