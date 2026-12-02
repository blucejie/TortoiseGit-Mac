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
    @Published private(set) var remotes: [RemoteInfo] = []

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
        remotes = (try? await repository.remotes()) ?? []
    }

    // MARK: - 远程管理

    func addRemote(name: String, url: String) async {
        await perform("添加远程 \(name)") { try await self.repository.addRemote(name: name, url: url) }
    }

    func editRemoteURL(_ remote: RemoteInfo, url: String) async {
        await perform("修改 \(remote.name) 的 URL") { try await self.repository.setRemoteURL(name: remote.name, url: url) }
    }

    func renameRemote(_ remote: RemoteInfo, to newName: String) async {
        await perform("重命名远程 \(remote.name) → \(newName)") {
            try await self.repository.renameRemote(from: remote.name, to: newName)
        }
    }

    func removeRemote(_ remote: RemoteInfo) async {
        await perform("删除远程 \(remote.name)") { try await self.repository.removeRemote(name: remote.name) }
    }

    func pruneRemote(_ remote: RemoteInfo) async {
        await perform("清理 \(remote.name) 的过期分支引用") {
            try await self.repository.pruneRemote(name: remote.name)
        }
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
    @State private var showAddForm = false
    @State private var newRemoteName = ""
    @State private var newRemoteURL = ""
    @State private var editTarget: RemoteInfo?
    @State private var editURL = ""
    @State private var renameTarget: RemoteInfo?
    @State private var renameText = ""
    @State private var removeTarget: RemoteInfo?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            remotesSection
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

    /// 远程管理条：TortoiseGit 把远程配置藏在 Settings 里，这里直接放在同步窗口，
    /// 因为添加 / 换 URL / 清理过期引用都是围绕「同步」这个动作的。
    private var remotesSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("远程")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if session.remotes.isEmpty {
                    Text("还没有配置任何远程仓库")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button {
                    showAddForm = true
                    newRemoteName = ""
                    newRemoteURL = ""
                } label: {
                    Label("添加远程…", systemImage: "plus.circle")
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)

            ForEach(session.remotes) { remote in
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(remote.name)
                        .font(.system(size: 11, weight: .medium))
                    Text(remote.displayURL)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if remote.fetchURL != remote.pushURL {
                        Text("push 与 fetch 不同")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Button("拉取引用") {
                        Task { await session.pruneRemote(remote) }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
                    .disabled(session.busy.isRunning)
                    .help("只从该远程取引用并清理已删除的分支")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
                .contextMenu {
                    Button("编辑 URL…") {
                        editTarget = remote
                        editURL = remote.fetchURL
                    }
                    Button("重命名…") {
                        renameTarget = remote
                        renameText = remote.name
                    }
                    Button("清理过期分支引用") {
                        Task { await session.pruneRemote(remote) }
                    }
                    Divider()
                    Button("删除远程…", role: .destructive) { removeTarget = remote }
                }
            }

            if showAddForm {
                HStack(spacing: 8) {
                    TextField("名字（如 origin）", text: $newRemoteName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    TextField("URL（https / ssh / 本地路径）", text: $newRemoteURL)
                        .textFieldStyle(.roundedBorder)
                    Button("确定") {
                        Task {
                            await session.addRemote(name: newRemoteName, url: newRemoteURL)
                            showAddForm = false
                        }
                    }
                    .disabled(newRemoteName.trimmingCharacters(in: .whitespaces).isEmpty
                              || newRemoteURL.trimmingCharacters(in: .whitespaces).isEmpty
                              || session.busy.isRunning)
                    Button("取消") { showAddForm = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .sheet(item: $editTarget) { remote in
            remoteEditSheet(remote)
        }
        .sheet(item: $renameTarget) { remote in
            renameSheet(remote)
        }
        .alert("删除远程 \(removeTarget?.name ?? "")？", isPresented: Binding(
            get: { removeTarget != nil },
            set: { if !$0 { removeTarget = nil } }
        ), presenting: removeTarget) { target in
            Button("删除", role: .destructive) {
                Task { await session.removeRemote(target) }
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("只删除本地的远程配置（\(target.fetchURL)），远程仓库本身不受影响；它关联的远程跟踪分支会一并移除。")
        }
    }

    @ViewBuilder
    private func remoteEditSheet(_ remote: RemoteInfo) -> some View {
        VStack(spacing: 12) {
            Text("修改 \(remote.name) 的 URL")
                .font(.system(size: 12, weight: .semibold))
            TextField("URL", text: $editURL)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { editTarget = nil }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    Task {
                        await session.editRemoteURL(remote, url: editURL)
                        editTarget = nil
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    @ViewBuilder
    private func renameSheet(_ remote: RemoteInfo) -> some View {
        VStack(spacing: 12) {
            Text("重命名远程 \(remote.name)")
                .font(.system(size: 12, weight: .semibold))
            TextField("新名字", text: $renameText)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { renameTarget = nil }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    Task {
                        await session.renameRemote(remote, to: renameText)
                        renameTarget = nil
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 400)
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
