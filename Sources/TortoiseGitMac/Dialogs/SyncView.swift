import SwiftUI
import TGitKit

/// 同步窗口。对标 TortoiseGit 的 Sync 对话框：拉取 / 拉取并合并 / 推送，带命令输出区。
@MainActor
final class SyncSession: ObservableObject {
    enum Busy: Equatable {
        case none
        case running(String)
        var isRunning: Bool { self != .none }
    }

    let root: URL
    private let repository: GitRepository

    @Published private(set) var snapshot: StatusSnapshot?
    @Published private(set) var busy: Busy = .none
    @Published private(set) var output: [OutputLine] = []
    @Published private(set) var lastResult: (ok: Bool, text: String)?

    struct OutputLine: Identifiable {
        let id = UUID()
        let time = Date()
        let text: String
        let isError: Bool
    }

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var displayName: String { root.lastPathComponent }

    func refresh() async {
        snapshot = try? await repository.status(includeIgnored: false)
    }

    func fetch() async {
        await perform("拉取远程引用（fetch）") { try await self.repository.fetch() }
    }

    func pull() async {
        await perform("拉取并合并（pull --ff-only）") { try await self.repository.pull(ffOnly: true) }
    }

    func push() async {
        await perform("推送（push）") { try await self.repository.push() }
    }

    func pushSetUpstream(branch: String) async {
        await perform("推送并设置上游（\(branch)）") {
            try await self.repository.push(branch: branch, setUpstream: true)
        }
    }

    private func perform(_ label: String, _ work: @escaping () async throws -> GitResult) async {
        guard !busy.isRunning else { return }
        busy = .running(label)
        log("▶ \(label)", error: false)
        do {
            let result = try await work()
            let combined = [result.stdoutText, result.stderr]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            for line in combined.components(separatedBy: .newlines) where !line.isEmpty {
                log("  \(line)", error: false)
            }
            let ok = result.exitCode == 0
            log(ok ? "✔ 完成（\(Int(result.duration * 1000))ms）"
                   : "✘ 退出码 \(result.exitCode)",
                error: !ok)
            lastResult = (ok, ok ? "操作完成" : result.stderr)
            busy = .none
            await refresh()
        } catch {
            log("✘ \(error)", error: true)
            lastResult = (false, String(describing: error))
            busy = .none
            await refresh()
        }
    }

    private func log(_ text: String, error: Bool) {
        output.append(OutputLine(text: text, isError: error))
        if output.count > 800 { output.removeFirst(output.count - 800) }
    }

    func clearOutput() { output.removeAll() }
}

struct SyncView: View {
    @ObservedObject var session: SyncSession
    @Environment(\.dismiss) private var dismiss
    @State private var showPushConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            actionRow
            Divider()
            outputConsole
        }
        .frame(minWidth: 720, minHeight: 460)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await session.refresh() }
        .alert("确认推送？", isPresented: $showPushConfirm) {
            Button("推送", role: .destructive) {
                Task { await session.push() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将把本地 \(session.snapshot?.branch ?? "当前分支") 的提交推送到远端。若远端有新提交，推送会被拒绝且不会覆盖。")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                Text(session.displayName)
                    .font(.system(size: 13, weight: .semibold))

                HStack(spacing: 6) {
                    chip(session.snapshot?.branch ?? "detached HEAD",
                         color: Color(red: 0.11, green: 0.55, blue: 0.24))
                    if let upstream = session.snapshot?.upstream {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                        chip(upstream, color: Color(red: 0.16, green: 0.40, blue: 0.68))
                    } else {
                        chip("未设置上游", color: .secondary)
                    }
                }

                if let snapshot = session.snapshot {
                    HStack(spacing: 10) {
                        Label("领先 \(snapshot.ahead)", systemImage: "arrow.up")
                            .foregroundStyle(snapshot.ahead > 0
                                             ? Color(red: 0.72, green: 0.16, blue: 0.19) : .secondary)
                        Label("落后 \(snapshot.behind)", systemImage: "arrow.down")
                            .foregroundStyle(snapshot.behind > 0
                                             ? Color(red: 0.11, green: 0.55, blue: 0.24) : .secondary)
                        if !snapshot.entries.filter({ $0.kind != .ignored }).isEmpty {
                            Label("\(snapshot.entries.filter { $0.kind != .ignored }.count) 个未提交变更",
                                  systemImage: "pencil")
                                .foregroundStyle(Color(red: 0.80, green: 0.48, blue: 0.10))
                        }
                    }
                    .font(.system(size: 10))
                }
            }
            Spacer()

            if session.busy.isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(busyLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
    }

    private var busyLabel: String {
        if case .running(let text) = session.busy { return text }
        return ""
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundStyle(color)
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                Task { await session.fetch() }
            } label: {
                Label("拉取引用", systemImage: "arrow.down.circle")
            }
            .disabled(session.busy.isRunning)
            .help("只更新远程跟踪分支，不改动工作区")

            Button {
                Task { await session.pull() }
            } label: {
                Label("拉取并合并", systemImage: "arrow.down.to.line")
            }
            .disabled(session.busy.isRunning)
            .help("git pull --ff-only，只允许快进合并")

            Button {
                showPushConfirm = true
            } label: {
                Label("推送", systemImage: "arrow.up.circle")
            }
            .disabled(session.busy.isRunning)
            .help("git push，使用 --force-with-lease 之外的安全推送")

            if let upstream = session.snapshot?.upstream, upstream.isEmpty,
               let branch = session.snapshot?.branch {
                Button {
                    Task { await session.pushSetUpstream(branch: branch) }
                } label: {
                    Label("推送并设置上游", systemImage: "link.badge.plus")
                }
                .disabled(session.busy.isRunning)
            }

            Spacer()

            Button {
                session.clearOutput()
            } label: {
                Label("清空输出", systemImage: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(session.output.isEmpty)

            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var outputConsole: some View {
        VStack(spacing: 0) {
            HStack {
                Text("命令输出")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let result = session.lastResult {
                    Label(result.ok ? "成功" : "失败",
                          systemImage: result.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(result.ok
                                         ? Color(red: 0.11, green: 0.55, blue: 0.24)
                                         : Color(red: 0.72, green: 0.16, blue: 0.19))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if session.output.isEmpty {
                            Text("点击上方按钮执行同步操作，命令输出会显示在这里。")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .padding(12)
                        }
                        ForEach(session.output) { line in
                            Text(line.text)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(line.isError
                                                 ? Color(red: 0.72, green: 0.16, blue: 0.19)
                                                 : .primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .onChange(of: session.output.count) { _, _ in
                    if let last = session.output.last {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }
}
