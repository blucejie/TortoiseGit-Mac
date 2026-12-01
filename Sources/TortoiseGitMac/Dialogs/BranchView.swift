import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 分支窗口：切换、新建、删除、重命名、设置上游。
///
/// 把「切换/检出」和「创建分支」合成一个窗口不是偷懒：TortoiseGit 里这两个动作
/// 90% 的时间连在一起用（建一个新分支然后切过去），分两个窗口反而要来回切。
@MainActor
final class BranchSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var branches: [BranchInfo] = []
    @Published private(set) var current: String?
    @Published private(set) var syncState: (ahead: Int, behind: Int)?
    @Published var selectedName: String?
    @Published var isLoading = false

    // 新建
    @Published var newName = ""
    @Published var newStartPoint = ""
    @Published var checkoutAfterCreate = true

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var localBranches: [BranchInfo] { branches.filter { !$0.isRemote } }
    var remoteBranches: [BranchInfo] { branches.filter(\.isRemote) }

    var selected: BranchInfo? {
        branches.first { $0.fullName == selectedName }
    }

    var startPointOptions: [String] {
        ["HEAD"] + branches.filter { !$0.isRemote }.map(\.name)
            + branches.filter(\.isRemote).map(\.name)
    }

    func load() async {
        isLoading = true
        do {
            branches = try await repository.branchesDetailed()
            current = await repository.currentBranch()
            syncState = await repository.aheadBehind()
            if selectedName == nil {
                selectedName = branches.first(where: \.isCurrent)?.fullName
            }
        } catch {
            notice = Message(text: "读取分支失败", detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func checkout(_ branch: BranchInfo) async {
        // 远程分支不能直接 checkout（会进分离头），要建同名本地分支跟踪它
        if branch.isRemote {
            let localName = branch.name.split(separator: "/").dropFirst().joined(separator: "/")
            guard !localName.isEmpty else { return }
            _ = await perform("从 \(branch.name) 创建本地分支 \(localName) 并切换") {
                let result = try await self.repository.runRawGit(["checkout", "-b", localName, "--track", branch.name], timeout: 180)
                guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
                return result.stderr
            }
        } else {
            _ = await perform("切换到 \(branch.name)") {
                let result = try await self.repository.checkout(reference: branch.name, detachIfCommit: false)
                guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
                return result.stderr
            }
        }
        await load()
    }

    func create() async {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            notice = Message(text: "分支名不能为空", isError: true)
            return
        }
        guard isValidBranchName(name) else {
            notice = Message(text: "分支名不合法", detail: "不能包含空格、~ ^ : ? * [ \\ 或以 / 结尾", isError: true)
            return
        }
        let start = newStartPoint.isEmpty ? "HEAD" : newStartPoint
        let ok = await perform("创建分支 \(name)（起点 \(start)）") {
            let result = try await self.repository.createBranch(name, at: start, checkout: self.checkoutAfterCreate)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok {
            succeed("已创建分支 \(name)", detail: checkoutAfterCreate ? "并已切换过去" : nil)
            newName = ""
            newStartPoint = ""
            await load()
        }
    }

    func delete(_ branch: BranchInfo, force: Bool) async {
        let ok = await perform("删除分支 \(branch.name)") {
            let result = try await self.repository.deleteBranch(branch.name, force: force)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed("已删除分支 \(branch.name)"); await load() }
    }

    func rename(_ branch: BranchInfo, to newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != branch.name else { return }
        let ok = await perform("重命名 \(branch.name) → \(trimmed)") {
            let result = try await self.repository.renameBranch(from: branch.name, to: trimmed)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed("已重命名"); await load() }
    }

    func setUpstream(_ branch: BranchInfo, upstream: String) async {
        let ok = await perform("设置 \(branch.name) 的上游为 \(upstream)") {
            let result = try await self.repository.setUpstream(branch: branch.name, upstream: upstream)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed("上游已设置"); await load() }
    }

    private func isValidBranchName(_ name: String) -> Bool {
        let forbidden = CharacterSet(charactersIn: " ~^:?*[\\")
        return name.rangeOfCharacter(from: forbidden) == nil && !name.hasSuffix("/") && !name.contains("..")
    }
}

struct BranchView: View {
    @ObservedObject var session: BranchSession
    @State private var showCreate = true
    @State private var renaming: BranchInfo?
    @State private var renameText = ""
    @State private var pendingDelete: BranchInfo?

    var body: some View {
        DialogScaffold(icon: "arrow.triangle.branch",
                       title: "分支 — \(session.root.lastPathComponent)",
                       subtitle: subtitle) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                createBar
                Divider()
                list
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Text(session.current.map { "当前：\($0)" } ?? "分离 HEAD")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Spacer()
            Button("删除") {
                if let branch = session.selected, !branch.isCurrent, !branch.isRemote {
                    pendingDelete = branch
                }
            }
            .disabled(session.selected == nil || session.selected?.isCurrent == true || session.selected?.isRemote == true)
            Button("重命名…") {
                if let branch = session.selected {
                    renaming = branch
                    renameText = branch.name
                }
            }
            .disabled(session.selected == nil || session.selected?.isRemote == true)
            Button("切换") {
                if let branch = session.selected { Task { await session.checkout(branch) } }
            }
            .disabled(session.selected == nil || session.selected?.isCurrent == true)
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 760, minHeight: 560)
        .task { await session.load() }
        .alert("删除分支？", isPresented: Binding(get: { pendingDelete != nil },
                                                  set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { branch in
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("删除", role: .destructive) {
                pendingDelete = nil
                Task { await session.delete(branch, force: false) }
            }
        } message: { branch in
            Text("分支 \(branch.name) 会被删除。如果它还有未合并的提交，git 会拒绝——那说明这些提交会丢，需要强制删除。")
        }
        .sheet(item: $renaming) { branch in
            VStack(alignment: .leading, spacing: 12) {
                Text("重命名分支").font(.system(size: 12, weight: .semibold))
                TextField("新名称", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                HStack {
                    Spacer()
                    Button("取消") { renaming = nil }
                    Button("重命名") {
                        let target = branch
                        renaming = nil
                        Task { await session.rename(target, to: renameText) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(width: 300)
        }
    }

    private var subtitle: String {
        var parts = ["\(session.branches.count) 个分支"]
        if let sync = session.syncState {
            parts.append("领先 \(sync.ahead) / 落后 \(sync.behind)")
        }
        return parts.joined(separator: " · ")
    }

    private var createBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("新分支名称", text: $session.newName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .onSubmit { Task { await session.create() } }
                Text("起点")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Picker("", selection: $session.newStartPoint) {
                    Text("HEAD（当前）").tag("")
                    ForEach(session.startPointOptions.dropFirst(), id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
                .frame(width: 190)
                Toggle("创建后切换", isOn: $session.checkoutAfterCreate)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10.5))
                Button("创建") { Task { await session.create() } }
                    .disabled(session.newName.trimmingCharacters(in: .whitespaces).isEmpty || session.busy)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                sectionHeader("本地分支")
                ForEach(session.localBranches) { branch in
                    row(branch)
                }
                if !session.remoteBranches.isEmpty {
                    sectionHeader("远程分支")
                    ForEach(session.remoteBranches) { branch in
                        row(branch)
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.07))
    }

    private func row(_ branch: BranchInfo) -> some View {
        let isSelected = session.selectedName == branch.fullName
        return HStack(spacing: 8) {
            Image(systemName: branch.isCurrent ? "arrow.right.circle.fill"
                  : branch.isRemote ? "cloud" : "arrow.triangle.branch")
                .font(.system(size: 10))
                .foregroundStyle(branch.isCurrent ? Color.accentColor : Color.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(branch.name)
                        .font(.system(size: 11.5, weight: branch.isCurrent ? .semibold : .regular))
                    if branch.isCurrent, let sync = session.syncState {
                        if sync.ahead > 0 {
                            Text("↑\(sync.ahead)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.orange)
                        }
                        if sync.behind > 0 {
                            Text("↓\(sync.behind)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.blue)
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text(branch.shortHash)
                        .font(.system(size: 9, design: .monospaced))
                    if let upstream = branch.upstream {
                        Text("→ \(upstream)")
                            .font(.system(size: 9))
                    }
                    Text(branch.subject)
                        .font(.system(size: 9))
                        .lineLimit(1)
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if let date = branch.lastCommitDate {
                Text(BlameView.relative(date))
                    .font(.system(size: 9))
                    .foregroundStyle(.quaternary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.selectedName = branch.fullName }
        .onTapGesture(count: 2) {
            session.selectedName = branch.fullName
            Task { await session.checkout(branch) }
        }
        .contextMenu {
            Button("切换到此分支") { Task { await session.checkout(branch) } }
                .disabled(branch.isCurrent)
            if !branch.isRemote {
                if let current = session.current {
                    Button("把 \(current) 合并到此分支…") {
                        DialogRouter.shared.open(verb: .merge, root: session.root)
                    }
                    .disabled(true)
                }
                Button("与当前分支比较") {
                    DialogRouter.shared.open(verb: .log, root: session.root)
                }
            }
            Divider()
            Button("复制分支名") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch.name, forType: .string)
            }
        }
    }
}
