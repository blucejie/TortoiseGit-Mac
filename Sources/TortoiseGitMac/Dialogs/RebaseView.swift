import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class RebaseSession: DialogSession {
    enum Mode: String, CaseIterable, Identifiable {
        case plain, interactive
        var id: String { rawValue }
        var label: String { self == .plain ? "普通变基" : "交互式变基" }
    }

    let root: URL
    private let repository: GitRepository

    @Published private(set) var current = ""
    @Published private(set) var candidatesRefs: [String] = []
    @Published var base = ""
    @Published private(set) var steps: [RebaseStep] = []
    @Published var mode: Mode = .plain
    @Published private(set) var operation: String?
    @Published private(set) var isLoading = false
    @Published private(set) var commitCount = 0

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var canRun: Bool { !base.isEmpty && !busy }

    func load() async {
        isLoading = true
        current = await repository.currentBranch() ?? "（分离 HEAD）"
        operation = await repository.operationInProgress()
        do {
            let branches = try await repository.branchesDetailed()
            let tags = try await repository.tagsDetailed()
            candidatesRefs = branches.filter { !$0.isCurrent }.map(\.name) + tags.map(\.name)
            if base.isEmpty, let upstream = branches.first(where: \.isCurrent)?.upstream {
                base = upstream
            } else if base.isEmpty, let first = candidatesRefs.first {
                base = first
            }
            await loadSteps()
        } catch {
            notice = Message(text: "读取仓库状态失败", detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func loadSteps() async {
        guard !base.isEmpty else { steps = []; commitCount = 0; return }
        let list = (try? await repository.rebaseCandidates(base: base)) ?? []
        steps = list
        commitCount = list.count
    }

    func run() async {
        if mode == .plain {
            let ok = await perform("把 \(current) 变基到 \(base)") {
                let result = try await self.repository.rebase(onto: self.base)
                let output = result.stdoutText + result.stderr
                if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
                return output
            }
            await finish(ok: ok)
        } else {
            guard steps.contains(where: { $0.action != .drop }) else {
                notice = Message(text: "至少要保留一个提交", isError: true)
                return
            }
            let ok = await perform("交互式变基（\(steps.count) 个提交）") {
                let result = try await self.repository.interactiveRebase(base: self.base, steps: self.steps)
                let output = result.stdoutText + result.stderr
                if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
                return output
            }
            await finish(ok: ok)
        }
    }

    private func finish(ok: Bool) async {
        operation = await repository.operationInProgress()
        commitCount = 0
        if ok { succeed("变基完成") }
    }

    func continueRebase() async {
        let ok = await perform("继续变基") {
            let result = try await self.repository.rebaseContinue()
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        operation = await repository.operationInProgress()
        if ok { succeed("变基已继续并完成") }
    }

    func abort() async {
        let ok = await perform("中止变基") {
            let result = try await self.repository.rebaseAbort()
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        operation = await repository.operationInProgress()
        if ok { succeed("已中止变基") }
    }

    func skip() async {
        let ok = await perform("跳过当前提交") {
            let result = try await self.repository.rebaseSkip()
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        operation = await repository.operationInProgress()
        if ok { succeed("已跳过") }
    }

    func move(_ step: RebaseStep, offset: Int) {
        guard let index = steps.firstIndex(where: { $0.id == step.id }) else { return }
        let target = index + offset
        guard steps.indices.contains(target) else { return }
        steps.swapAt(index, target)
    }

    func setAction(_ action: RebaseStep.Action, for step: RebaseStep) {
        guard let index = steps.firstIndex(where: { $0.id == step.id }) else { return }
        steps[index].action = action
        if action == .reword, steps[index].newMessage.isEmpty {
            steps[index].newMessage = steps[index].subject
        }
    }

    func setMessage(_ message: String, for step: RebaseStep) {
        guard let index = steps.firstIndex(where: { $0.id == step.id }) else { return }
        steps[index].newMessage = message
    }
}

struct RebaseView: View {
    @ObservedObject var session: RebaseSession

    var body: some View {
        DialogScaffold(icon: "arrow.triangle.branch",
                       title: "变基 — \(session.current)",
                       subtitle: session.operation.map { "当前处于\($0)中断状态" } ?? "\(session.commitCount) 个提交将被重放") {
            VStack(alignment: .leading, spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                form
                Divider()
                if session.mode == .interactive {
                    stepList
                } else {
                    explanation
                }
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            if session.operation == "变基" {
                Button("跳过") { Task { await session.skip() } }
                Button("中止变基") { Task { await session.abort() } }
                Button("继续") { Task { await session.continueRebase() } }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("开始变基") { Task { await session.run() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!session.canRun)
            }
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 820, minHeight: 600)
        .task { await session.load() }
        .onChange(of: session.base) { _, _ in
            Task { await session.loadSteps() }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            FormRow(label: "变基到") {
                HStack(spacing: 6) {
                    Picker("", selection: $session.base) {
                        if session.candidatesRefs.isEmpty {
                            Text("没有其他分支").tag("")
                        }
                        ForEach(session.candidatesRefs, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    if session.isLoading { ProgressView().controlSize(.small) }
                }
            }
            FormRow(label: "模式") {
                Picker("", selection: $session.mode) {
                    ForEach(RebaseSession.Mode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }
            if session.mode == .interactive {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(TGType.font(9.5))
                        .foregroundStyle(.secondary)
                    Text("从旧到新排列。压缩会把提交并入上一条，丢弃会彻底不重放它。")
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.commitCount == 0 {
                EmptyHint(icon: "checkmark.circle", text: "没有需要变基的提交",
                          detail: "\(session.current) 已经在 \(session.base) 之上了")
            } else {
                Text("把 \(session.current) 上的 \(session.commitCount) 个提交重新播放到 \(session.base) 之上。")
                    .font(TGType.font(11.5))
                Text("变基会改写提交历史。如果这些提交已经推送到远程，其他人拉取时会遇到麻烦——除非这个分支只有你一个人在用，否则优先用「合并」。")
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var stepList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(session.steps.enumerated()), id: \.element.id) { index, step in
                    HStack(spacing: 6) {
                        Text("\(index + 1)")
                            .font(TGType.font(9, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .frame(width: 20, alignment: .trailing)

                        Menu {
                            ForEach(RebaseStep.Action.allCases, id: \.self) { action in
                                Button(action.label) { session.setAction(action, for: step) }
                            }
                        } label: {
                            Text(step.action.label)
                                .font(TGType.font(9.5, weight: .medium))
                                .frame(width: 68)
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 78)

                        Text(step.hash)
                            .font(TGType.font(9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .leading)

                        if step.action == .reword {
                            TextField("新的提交信息", text: Binding(
                                get: { step.newMessage },
                                set: { session.setMessage($0, for: step) }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(TGType.font(10.5))
                        } else {
                            Text(step.subject)
                                .font(TGType.font(11))
                                .strikethrough(step.action == .drop)
                                .foregroundStyle(step.action == .drop ? Color.secondary : Color.primary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)

                        Button {
                            session.move(step, offset: -1)
                        } label: {
                            Image(systemName: "chevron.up").font(TGType.font(8))
                        }
                        .buttonStyle(.plain)
                        .help("上移一行")
                        .accessibilityLabel("上移")
                        .disabled(index == 0)
                        Button {
                            session.move(step, offset: 1)
                        } label: {
                            Image(systemName: "chevron.down").font(TGType.font(8))
                        }
                        .buttonStyle(.plain)
                        .disabled(index == session.steps.count - 1)
                        .help("下移一行")
                        .accessibilityLabel("下移")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    Divider().opacity(0.25)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}
