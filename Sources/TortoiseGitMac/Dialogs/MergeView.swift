import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class MergeSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var current = ""
    @Published private(set) var candidates: [String] = []
    @Published var source = ""
    @Published private(set) var incoming: [CommitEntry] = []
    @Published private(set) var incomingFiles = 0
    @Published private(set) var isLoading = false
    @Published private(set) var operation: String?
    @Published private(set) var conflicted: [String] = []

    @Published var noFastForward = true
    @Published var squash = false
    @Published var customMessage = ""

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var canMerge: Bool { !source.isEmpty && !busy }

    func load() async {
        isLoading = true
        current = await repository.currentBranch() ?? "（分离 HEAD）"
        operation = await repository.operationInProgress()
        do {
            let branches = try await repository.branchesDetailed()
            let tags = try await repository.tagsDetailed()
            candidates = branches.filter { !$0.isCurrent }.map(\.name) + tags.map(\.name)
            if source.isEmpty, let first = candidates.first { source = first }
            await refreshPreview()
            let status = try await repository.status(includeIgnored: false)
            conflicted = status.conflicted.map(\.path)
        } catch {
            notice = Message(text: "读取仓库状态失败", detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func refreshPreview() async {
        guard !source.isEmpty else { incoming = []; incomingFiles = 0; return }
        let page = try? await repository.log(limit: 100, branch: "HEAD..\(source)")
        incoming = page?.commits ?? []
        if let entry = incoming.first {
            incomingFiles = (try? await repository.files(inCommit: entry.hash).count) ?? 0
        } else {
            incomingFiles = 0
        }
    }

    func merge() async {
        let message = customMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = await perform("把 \(source) 合并到 \(current)") {
            let result = try await self.repository.merge(self.source,
                                                         noFastForward: self.noFastForward,
                                                         squash: self.squash,
                                                         message: message.isEmpty ? nil : message)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 {
                throw GitError.nonZeroExit(result.exitCode, output)
            }
            return output
        }
        await load()
        if ok {
            succeed("合并完成", detail: incoming.isEmpty ? "已经是最新的（快进合并）" : "合并了 \(incoming.count) 个提交")
        } else if let notice, notice.detail?.contains("CONFLICT") == true || !conflicted.isEmpty {
            self.notice = Message(text: "合并产生冲突，需要先解决",
                                  detail: conflicted.joined(separator: "\n"),
                                  isError: true)
        }
    }

    func abort() async {
        let ok = await perform("中止合并") {
            let result = try await self.repository.mergeAbort()
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed("已中止合并，回到合并前的状态") }
        await load()
    }
}

struct MergeView: View {
    @ObservedObject var session: MergeSession

    var body: some View {
        DialogScaffold(icon: "arrow.triangle.merge",
                       title: "合并 — \(session.current)",
                       subtitle: "\(session.root.lastPathComponent)") {
            VStack(alignment: .leading, spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                if let operation = session.operation {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("仓库正处于「\(operation)」中断状态，先完成或中止它才能继续。")
                            .font(.system(size: 10.5))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                form
                Divider()
                previewList
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            if session.operation == "合并" {
                Button("中止合并") { Task { await session.abort() } }
                    .disabled(session.busy)
            }
            if !session.conflicted.isEmpty {
                Button("解决冲突…") {
                    DialogRouter.shared.open(verb: .resolve, root: session.root)
                }
            }
            Button("合并") { Task { await session.merge() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!session.canMerge)
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 760, minHeight: 560)
        .task { await session.load() }
        .onChange(of: session.source) { _, _ in
            Task { await session.refreshPreview() }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            FormRow(label: "合并来源") {
                HStack(spacing: 6) {
                    Picker("", selection: $session.source) {
                        if session.candidates.isEmpty {
                            Text("没有可合并的分支").tag("")
                        }
                        ForEach(session.candidates, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 260)
                    if session.isLoading { ProgressView().controlSize(.small) }
                }
            }
            FormRow(label: "选项") {
                HStack(spacing: 14) {
                    Toggle("总是创建合并提交（--no-ff）", isOn: $session.noFastForward)
                        .toggleStyle(.checkbox)
                        .disabled(session.squash)
                    Toggle("压缩为单个提交（--squash）", isOn: $session.squash)
                        .toggleStyle(.checkbox)
                    Spacer()
                }
            }
            FormRow(label: "提交信息") {
                TextField("留空则使用 git 默认的合并信息", text: $session.customMessage)
                    .textFieldStyle(.roundedBorder)
                    .disabled(session.squash)
            }
            HStack(spacing: 6) {
                Text("把 \(session.source.isEmpty ? "…" : session.source) 合并进 \(session.current)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(session.incoming.count) 个提交")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private var previewList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("将要合并的提交")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.07))

            if session.incoming.isEmpty {
                EmptyHint(icon: "checkmark.circle", text: "没有需要合并的提交",
                          detail: "目标分支已经包含在 \(session.current) 里了")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(session.incoming) { commit in
                            HStack(spacing: 8) {
                                Text(commit.shortHash)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 60, alignment: .leading)
                                Text(commit.subject)
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(commit.authorName)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 3)
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }
}
