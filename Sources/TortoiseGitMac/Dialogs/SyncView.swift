import SwiftUI
import TGitCore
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
    /// 推送面板的当前选择。打开面板前由 `preparePush()` 填好默认值。
    @Published var pushOptions = PushOptions()
    @Published private(set) var localBranches: [String] = []
    /// 推送前的体检结果：远端有没有这个分支、历史对不对得上。
    @Published private(set) var preflight: PushPreflight?

    struct OutputLine: Identifiable {
        let id = UUID()
        let time = Date()
        let text: String
        let isError: Bool
        /// 紧跟失败输出的处置建议，单独用橙色区分
        var isHint: Bool = false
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
        await perform(L10n.t("sync.remote.add", "添加远程 %@", [name])) { try await self.repository.addRemote(name: name, url: url) }
    }

    func editRemoteURL(_ remote: RemoteInfo, url: String) async {
        await perform(L10n.t("sync.remote.editURL", "修改 %@ 的 URL", [remote.name])) { try await self.repository.setRemoteURL(name: remote.name, url: url) }
    }

    func renameRemote(_ remote: RemoteInfo, to newName: String) async {
        await perform(L10n.t("sync.remote.rename", "重命名远程 %@ → %@", [remote.name, newName])) {
            try await self.repository.renameRemote(from: remote.name, to: newName)
        }
    }

    func removeRemote(_ remote: RemoteInfo) async {
        await perform(L10n.t("sync.remote.remove", "删除远程 %@", [remote.name])) { try await self.repository.removeRemote(name: remote.name) }
    }

    func pruneRemote(_ remote: RemoteInfo) async {
        await perform(L10n.t("sync.remote.prune", "清理 %@ 的过期分支引用", [remote.name])) {
            try await self.repository.pruneRemote(name: remote.name)
        }
    }

    func fetch() async {
        await perform(L10n.t("sync.action.fetch", "拉取远程引用（fetch）")) { try await self.repository.fetch() }
    }

    func pull() async {
        await perform(L10n.t("sync.action.pull", "拉取并合并（pull --ff-only）")) { try await self.repository.pull(ffOnly: true) }
    }

    func push() async {
        var options = pushOptions
        if options.sourceBranch == nil { options.sourceBranch = snapshot?.branch }
        if (options.remote ?? "").isEmpty {
            options.remote = await defaultPushRemote(for: options.sourceBranch)
        }
        pushOptions = options
        // 体检结论要带进诊断：同样是 non-fast-forward，「无共同祖先」和「只是落后」的处置相反。
        let checked = preflight
        await perform(L10n.t("sync.action.push", "推送（%@）", [options.displayCommand]),
                      hint: { Self.diagnosis(for: $0, preflight: checked) }) {
            try await self.repository.push(options: options)
        }
        await refreshPreflight()
    }

    // MARK: - 推送参数

    /// 打开推送面板前刷新事实：当前分支、本地分支列表、默认远程、上游是否存在。
    /// 默认远程的顺序：分支跟踪的远程 → origin → 唯一的那个远程。
    func preparePush() async {
        await refresh()
        let current = snapshot?.branch
        localBranches = (try? await repository.branches())?.local ?? []
        if let current, !localBranches.contains(current) { localBranches.insert(current, at: 0) }
        if localBranches.isEmpty, let current { localBranches = [current] }

        let branch = current ?? localBranches.first
        pushOptions = PushOptions(remote: await defaultPushRemote(for: branch),
                                  sourceBranch: branch,
                                  targetBranch: branch,
                                  // 没上游就默认勾上：裸 push 在无上游时必失败（fatal: ... has no upstream branch）
                                  setUpstream: snapshot?.upstream == nil,
                                  forceWithLease: false,
                                  tags: .none)
        await refreshPreflight()
    }

    /// 按当前面板选择重算体检结果。改远程 / 改远端分支名后会重新跑一次。
    func refreshPreflight() async {
        guard let remote = pushOptions.remote?.trimmingCharacters(in: .whitespaces), !remote.isEmpty else {
            preflight = nil
            return
        }
        let target = (pushOptions.targetBranch ?? "").trimmingCharacters(in: .whitespaces)
        let branch = target.isEmpty
            ? (pushOptions.sourceBranch ?? snapshot?.branch ?? "")
            : target
        guard !branch.isEmpty else { preflight = nil; return }
        preflight = await repository.pushPreflight(remote: remote, branch: branch)
    }

    /// 「远端历史和本地无关」的处置：先把远端那几条提交合进来（它的 LICENSE / README 会落到工作区），
    /// 连上历史之后再普通推送。合并出冲突就停下，留给冲突解决窗口。
    func mergeRemoteHistoryThenPush() async {
        guard let preflight else { return }
        await perform(L10n.t("sync.action.mergeUnrelated", "合并远端无关历史（%@）", [preflight.remoteRef]),
                      hint: { Self.diagnosis(for: $0) }) {
            try await self.repository.mergeUnrelatedHistories(preflight.remoteRef)
        }
        guard lastResult?.ok == true else {
            log(L10n.t("sync.log.mergeIncomplete", "提示：合并没完成（可能有冲突），先解决冲突再推送。"), error: false, hint: true)
            await refreshPreflight()
            return
        }
        pushOptions.setUpstream = true
        await push()
    }

    /// 分支没有上游时优先 origin；只有唯一远程时直接用它；多远程且分不清就留给用户选。
    private func defaultPushRemote(for branch: String?) async -> String? {
        if let branch, let tracked = await repository.trackingRemote(of: branch) { return tracked }
        let names = remotes.map(\.name)
        if names.contains("origin") { return "origin" }
        return names.count == 1 ? names.first : nil
    }

    /// 认证面板需要仓库句柄，视图拿不到，从这里造。
    func authSession(for remote: RemoteInfo) -> RemoteAuthSession {
        RemoteAuthSession(root: root, repository: repository, remote: remote)
    }

    /// 把失败输出翻译成一句「下一步怎么做」。
    ///
    /// 判定逻辑在 `PushFailureHint`（TGitKit）里，能单测；这里只把当前体检结论带上 ——
    /// 同样是 non-fast-forward，「没有共同祖先」和「只是落后」要给完全相反的建议。
    static func diagnosis(for stderr: String, preflight: PushPreflight? = nil) -> String? {
        PushFailureHint.hint(for: stderr, preflight: preflight)
    }

    private func perform(_ label: String,
                         hint: ((String) -> String?)? = nil,
                         _ work: @escaping () async throws -> GitResult) async {
        guard !busy.isRunning else { return }
        busy = .running(label)
        log("▶ \(label)", error: false)
        let startedAt = Date()
        LongTaskNotifier.shared.prepare()
        do {
            let result = try await work()
            let combined = [result.stdoutText, result.stderr]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            for line in combined.components(separatedBy: .newlines) where !line.isEmpty {
                log("  \(line)", error: false)
            }
            let ok = result.exitCode == 0
            log(ok ? L10n.t("sync.log.done", "✔ 完成（%dms）", [Int(result.duration * 1000)])
                   : L10n.t("sync.log.exitCode", "✘ 退出码 %d", [result.exitCode]),
                error: !ok)
            if !ok, let hint, let advice = hint(result.stderr) {
                log(L10n.t("sync.log.hint", "提示：%@", [advice]), error: false, hint: true)
            }
            lastResult = (ok, ok ? L10n.t("sync.result.done", "操作完成") : result.stderr)
            busy = .none
            LongTaskNotifier.shared.finish(label: label, ok: ok,
                                           detail: ok ? nil : result.stderr,
                                           duration: Date().timeIntervalSince(startedAt),
                                           context: displayName)
            await refresh()
        } catch {
            log("✘ \(error)", error: true)
            lastResult = (false, String(describing: error))
            busy = .none
            LongTaskNotifier.shared.finish(label: label, ok: false,
                                           detail: String(describing: error),
                                           duration: Date().timeIntervalSince(startedAt),
                                           context: displayName)
            await refresh()
        }
    }

    private func log(_ text: String, error: Bool, hint: Bool = false) {
        output.append(OutputLine(text: text, isError: error, isHint: hint))
        if output.count > 800 { output.removeFirst(output.count - 800) }
    }

    func clearOutput() { output.removeAll() }
}

struct SyncView: View {
    @ObservedObject var session: SyncSession
    /// 从 Finder 菜单「推送…」打开时，直接把推送参数面板弹出来。
    var opensPushOnAppear: Bool = false
    @Environment(\.dismiss) private var dismiss
    @State private var showPushSheet = false
    @State private var didAutoOpenPush = false
    @State private var showAddForm = false
    @State private var newRemoteName = ""
    @State private var newRemoteURL = ""
    @State private var editTarget: RemoteInfo?
    @State private var editURL = ""
    @State private var authSession: RemoteAuthSession?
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
        .task {
            await session.refresh()
            if opensPushOnAppear, !didAutoOpenPush {
                didAutoOpenPush = true
                await session.preparePush()
                showPushSheet = true
            }
        }
        .sheet(isPresented: $showPushSheet) {
            pushSheet
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(TGType.font(20, weight: .light))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                Text(session.displayName)
                    .font(TGType.font(13, weight: .semibold))

                HStack(spacing: 6) {
                    chip(session.snapshot?.branch ?? "detached HEAD",
                         color: Palette.addedText)
                    if let upstream = session.snapshot?.upstream {
                        Image(systemName: "arrow.right")
                            .font(TGType.font(9))
                            .foregroundStyle(.tertiary)
                        chip(upstream, color: Palette.renamedText)
                    } else {
                        chip(L10n.t("sync.header.noUpstream", "未设置上游"), color: .secondary)
                    }
                }

                if let snapshot = session.snapshot {
                    HStack(spacing: 10) {
                        Label(L10n.t("sync.header.ahead", "领先 %d", [snapshot.ahead]),
                              systemImage: "arrow.up")
                            .foregroundStyle(snapshot.ahead > 0
                                             ? Palette.deletedText : .secondary)
                        Label(L10n.t("sync.header.behind", "落后 %d", [snapshot.behind]),
                              systemImage: "arrow.down")
                            .foregroundStyle(snapshot.behind > 0
                                             ? Palette.addedText : .secondary)
                        if !snapshot.entries.filter({ $0.kind != .ignored }).isEmpty {
                            Label(L10n.t("sync.header.uncommitted", "%d 个未提交变更",
                                         [snapshot.entries.filter { $0.kind != .ignored }.count]),
                                  systemImage: "pencil")
                                .foregroundStyle(Palette.modifiedText)
                        }
                    }
                    .font(TGType.font(10))
                }
            }
            Spacer()

            if session.busy.isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(busyLabel)
                        .font(TGType.font(10.5))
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
            .font(TGType.font(10, weight: .medium))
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
                Text(L10n.t("sync.remotes.title", "远程"))
                    .font(TGType.font(10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if !session.remotes.isEmpty {
                    Text("\(session.remotes.count)")
                        .font(TGType.font(10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                // 空列表时这个按钮交给下面的空状态区，避免同一屏两个入口
                if !session.remotes.isEmpty {
                    addRemoteButton(prominent: false)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)

            if session.remotes.isEmpty {
                emptyRemotes
            } else {
                ForEach(session.remotes) { remote in
                    remoteRow(remote)
                }
            }

            if showAddForm {
                HStack(spacing: 8) {
                    TextField(L10n.t("sync.remote.addName", "名字（如 origin）"), text: $newRemoteName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    TextField(L10n.t("sync.remote.addURL", "URL（https / ssh / 本地路径）"), text: $newRemoteURL)
                        .textFieldStyle(.roundedBorder)
                    Button(L10n.t("common.ok", "确定")) {
                        Task {
                            await session.addRemote(name: newRemoteName, url: newRemoteURL)
                            showAddForm = false
                        }
                    }
                    .disabled(newRemoteName.trimmingCharacters(in: .whitespaces).isEmpty
                              || newRemoteURL.trimmingCharacters(in: .whitespaces).isEmpty
                              || session.busy.isRunning)
                    Button(L10n.t("common.cancel", "取消")) { showAddForm = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .sheet(item: $authSession) { session in
            RemoteAuthSheet(session: session)
        }
        .sheet(item: $editTarget) { remote in
            remoteEditSheet(remote)
        }
        .sheet(item: $renameTarget) { remote in
            renameSheet(remote)
        }
        .alert(L10n.t("sync.remote.removeConfirm", "删除远程 %@？", [removeTarget?.name ?? ""]),
               isPresented: Binding(
            get: { removeTarget != nil },
            set: { if !$0 { removeTarget = nil } }
        ), presenting: removeTarget) { target in
            Button(L10n.t("verb.delete", "删除"), role: .destructive) {
                Task { await session.removeRemote(target) }
            }
            Button(L10n.t("common.cancel", "取消"), role: .cancel) {}
        } message: { target in
            Text(L10n.t("sync.remote.removeConfirmMessage",
                        "只删除本地的远程配置（%@），远程仓库本身不受影响；它关联的远程跟踪分支会一并移除。",
                        [target.fetchURL]))
        }
    }

    private func beginAddingRemote() {
        newRemoteName = ""
        newRemoteURL = ""
        showAddForm = true
    }

    /// 标题行的加远程按钮。空列表时用强调样式（交给下面空状态区调），平时用普通边框样式。
    @ViewBuilder
    private func addRemoteButton(prominent: Bool) -> some View {
        if prominent {
            Button(action: beginAddingRemote) {
                addRemoteLabel
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .help(addRemoteHelp)
        } else {
            Button(action: beginAddingRemote) {
                addRemoteLabel
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(addRemoteHelp)
        }
    }

    private var addRemoteLabel: some View {
        Label(L10n.t("sync.remote.addButton", "添加远程…"), systemImage: "plus")
    }

    private var addRemoteHelp: String {
        L10n.t("sync.remote.addHelp", "把这个仓库要同步的远程地址（https / ssh / 本地路径）登记进来")
    }

    /// 没有远程时的空状态：原来只在标题行右侧挂一句灰字，新用户看不出这里能操作。
    private var emptyRemotes: some View {
        VStack(spacing: 5) {
            Image(systemName: "externaldrive.badge.plus")
                .font(TGType.font(20, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 1)
            Text(L10n.t("sync.remotes.empty.title", "还没有配置远程仓库"))
                .font(TGType.font(11.5, weight: .medium))
            Text(L10n.t("sync.remotes.empty.detail",
                        "同步、拉取、推送都要先有一个远程地址；凭据（Token / SSH 密钥）在加完之后单独设置"))
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            addRemoteButton(prominent: true)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private func remoteRow(_ remote: RemoteInfo) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            Text(remote.name)
                .font(TGType.font(11, weight: .medium))
            Text(remote.displayURL)
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            if remote.fetchURL != remote.pushURL {
                Text(L10n.t("sync.remote.splitURL", "push 与 fetch 不同"))
                    .font(TGType.font(9))
                    .foregroundStyle(.orange)
            }
            Spacer()
            // 认证是「配置」而不是「同步」，图标 + 边框把它和右边的日常动作用区分开
            Button {
                authSession = session.authSession(for: remote)
            } label: {
                Label(L10n.t("sync.remote.auth", "认证"), systemImage: "key")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.t("sync.remote.authHelp", "查看 / 设置这个远程的凭据：HTTPS 存 Token 到钥匙串，SSH 检查 ~/.ssh"))
            Button {
                Task { await session.pruneRemote(remote) }
            } label: {
                Text(L10n.t("sync.remote.fetchRefs", "拉取引用"))
            }
            .buttonStyle(.borderless)
            .font(TGType.font(10))
            .disabled(session.busy.isRunning)
            .help(L10n.t("sync.remote.fetchRefsHelp", "只从该远程取引用并清理已删除的分支"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .contextMenu {
            Button(L10n.t("sync.remote.authSettings", "认证设置…")) {
                authSession = session.authSession(for: remote)
            }
            Button(L10n.t("sync.remote.editURLMenu", "编辑 URL…")) {
                editTarget = remote
                editURL = remote.fetchURL
            }
            Button(L10n.t("sync.remote.renameMenu", "重命名…")) {
                renameTarget = remote
                renameText = remote.name
            }
            Button(L10n.t("sync.remote.pruneMenu", "清理过期分支引用")) {
                Task { await session.pruneRemote(remote) }
            }
            Divider()
            Button(L10n.t("sync.remote.removeMenu", "删除远程…"), role: .destructive) { removeTarget = remote }
        }
    }

    @ViewBuilder
    private func remoteEditSheet(_ remote: RemoteInfo) -> some View {
        VStack(spacing: 12) {
            Text(L10n.t("sync.remote.editURL", "修改 %@ 的 URL", [remote.name]))
                .font(TGType.font(12, weight: .semibold))
            TextField("URL", text: $editURL)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(L10n.t("common.cancel", "取消")) { editTarget = nil }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save", "保存")) {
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
            Text(L10n.t("sync.remote.renameTitle", "重命名远程 %@", [remote.name]))
                .font(TGType.font(12, weight: .semibold))
            TextField(L10n.t("sync.remote.renamePlaceholder", "新名字"), text: $renameText)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(L10n.t("common.cancel", "取消")) { renameTarget = nil }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("common.save", "保存")) {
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
                Label(L10n.t("sync.remote.fetchRefs", "拉取引用"), systemImage: "arrow.down.circle")
            }
            .disabled(session.busy.isRunning)
            .help(L10n.t("sync.action.fetchHelp", "只更新远程跟踪分支，不改动工作区"))

            Button {
                Task { await session.pull() }
            } label: {
                Label(L10n.t("sync.action.pullButton", "拉取并合并"), systemImage: "arrow.down.to.line")
            }
            .disabled(session.busy.isRunning)
            .help(L10n.t("sync.action.pullHelp", "git pull --ff-only，只允许快进合并"))

            Button {
                Task {
                    await session.preparePush()
                    showPushSheet = true
                }
            } label: {
                Label(L10n.t("sync.action.pushButton", "推送…"), systemImage: "arrow.up.circle")
            }
            .disabled(session.busy.isRunning)
            .help(L10n.t("sync.action.pushHelp", "选择远程 / 分支 / 上游后再推，等价于 git push 的参数设置"))

            if session.snapshot?.upstream == nil {
                Button {
                    Task {
                        await session.preparePush()
                        await session.push()
                    }
                } label: {
                    Label(L10n.t("sync.action.pushSetUpstream", "推送并设置上游"), systemImage: "link.badge.plus")
                }
                .disabled(session.busy.isRunning)
                .help(L10n.t("sync.action.pushSetUpstreamHelp", "当前分支没有上游：直接推送并把远程同名分支设为上游"))
            }

            Spacer()

            Button {
                session.clearOutput()
            } label: {
                Label(L10n.t("sync.output.clear", "清空输出"), systemImage: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(session.output.isEmpty)

            Button(L10n.t("common.close", "关闭")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - 推送参数面板

    /// 对标 TortoiseGit 的推送对话框：远程 / 分支 / 上游 / 强推 / 标签，
    /// 底部直接给出将要执行的命令，避免「点了推送才知道少了参数」。
    private var pushSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.circle")
                    .font(TGType.font(16, weight: .light))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("verb.push", "推送"))
                        .font(TGType.font(13, weight: .semibold))
                    Text(session.displayName)
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let upstream = session.snapshot?.upstream {
                    Text(L10n.t("sync.push.upstream", "上游 %@", [upstream]))
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                }
            }

            if session.snapshot?.upstream == nil {
                Label(L10n.t("sync.push.noUpstreamHint",
                             "当前分支还没有上游，第一次推送要勾上「设置上游」，否则 git 会报 has no upstream branch。"),
                      systemImage: "exclamationmark.triangle")
                    .font(TGType.font(10))
                    .foregroundStyle(Palette.modifiedText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            preflightBanner

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    fieldLabel(L10n.t("sync.push.remote", "远程"))
                    if session.remotes.isEmpty {
                        Text(L10n.t("sync.push.noRemotes", "还没有远程仓库，先在同步窗口添加"))
                            .font(TGType.font(11))
                            .foregroundStyle(.tertiary)
                    } else {
                        Picker("", selection: remoteBinding) {
                            ForEach(session.remotes) { Text($0.name).tag($0.name) }
                        }
                        .labelsHidden()
                        .frame(width: 240, alignment: .leading)
                    }
                }

                GridRow {
                    fieldLabel(L10n.t("sync.push.localBranch", "本地分支"))
                    Picker("", selection: sourceBinding) {
                        ForEach(session.localBranches, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 240, alignment: .leading)
                }

                GridRow {
                    fieldLabel(L10n.t("sync.push.remoteBranch", "远端分支"))
                    TextField(L10n.t("sync.push.targetPlaceholder", "默认与本地同名"), text: targetBinding)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle(L10n.t("sync.push.setUpstream", "设置上游（--set-upstream）"),
                       isOn: $session.pushOptions.setUpstream)
                Toggle(L10n.t("sync.push.force", "强制推送（--force-with-lease，远端未变才覆盖）"),
                       isOn: $session.pushOptions.forceWithLease)
                HStack(spacing: 8) {
                    Text(L10n.t("sync.push.tags", "标签"))
                        .font(TGType.font(11))
                    Picker("", selection: $session.pushOptions.tags) {
                        ForEach(PushOptions.Tags.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 260, alignment: .leading)
                }
            }
            .font(TGType.font(11))
            .toggleStyle(.checkbox)

            if session.pushOptions.forceWithLease {
                Label(L10n.t("sync.push.forceWarning",
                             "强制推送会用本地历史覆盖远端同名分支，别人已推的提交会丢。"),
                      systemImage: "exclamationmark.octagon")
                    .font(TGType.font(10))
                    .foregroundStyle(Palette.deletedText)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("sync.push.commandPreview", "命令预览"))
                    .font(TGType.font(10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(session.pushOptions.displayCommand)
                    .font(TGType.font(10.5, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .textBackgroundColor)))
            }

            HStack(spacing: 8) {
                if normalPushBlocked {
                    Label(L10n.t("sync.push.blocked", "这次普通推送会被拒，见上方提示"),
                          systemImage: "hand.raised.fill")
                        .font(TGType.font(10))
                        .foregroundStyle(Palette.modifiedText)
                }
                Spacer()
                Button(L10n.t("common.cancel", "取消")) { showPushSheet = false }
                    .keyboardShortcut(.cancelAction)
                if blockedByUnrelatedHistory {
                    // 明知会被拒还留着「推送」按钮，等于让用户吃一次必然的失败。
                    // 这里直接把主按钮换成唯一能成功的动作。
                    Button(L10n.t("sync.push.mergeThenPush", "合并远端历史后推送")) {
                        showPushSheet = false
                        Task { await session.mergeRemoteHistoryThenPush() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .help(L10n.t("sync.push.mergeThenPushHelp", "先 git merge --allow-unrelated-histories，连上远端历史后再推送"))
                } else {
                    Button(L10n.t("verb.push", "推送")) {
                        showPushSheet = false
                        Task { await session.push() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(normalPushBlocked)
                    .help(normalPushBlocked
                          ? L10n.t("sync.push.blockedHelp", "远端有本地没有的提交：先拉取并合并，或勾上「强制推送」")
                          : "")
                }
            }
        }
        .padding(16)
        .frame(width: 520)
        .onChange(of: session.pushOptions.remote) { _, _ in
            Task { await session.refreshPreflight() }
        }
        .onChange(of: session.pushOptions.targetBranch) { _, _ in
            Task { await session.refreshPreflight() }
        }
    }

    /// 体检已经确定这一推会被 git 拒（且用户没勾强制推送）。
    private var normalPushBlocked: Bool {
        guard let pf = session.preflight else { return false }
        return pf.blocksNormalPush && !session.pushOptions.forceWithLease
    }

    /// 阻塞原因是「没有共同祖先」：此时 pull --ff-only 也救不了，只有合并无关历史或强推。
    private var blockedByUnrelatedHistory: Bool {
        guard let pf = session.preflight, !session.pushOptions.forceWithLease else { return false }
        return pf.remoteExists && !pf.sharesHistory
    }

    /// 推送前体检的结论。只在「这一推会失败」时打扰用户，正常情况什么都不显示。
    @ViewBuilder
    private var preflightBanner: some View {
        if let pf = session.preflight {
            if pf.remoteExists && !pf.sharesHistory {
                notice(icon: "exclamationmark.triangle.fill",
                       tint: Palette.deletedText,
                       title: L10n.t("sync.preflight.unrelated.title", "远端 %@ 与本地没有共同祖先", [pf.remoteRef]),
                       detail: L10n.t("sync.preflight.unrelated.detail", "远端的 %d 个提交是另外初始化的（GitHub 建仓时生成的 LICENSE / README 之类），本地历史里没有它。普通推送会被 git 以 non-fast-forward 拒绝：合并进来能保住那些文件，强制推送则用本地历史覆盖它。", [pf.behind])) {
                    HStack(spacing: 8) {
                        Button(L10n.t("sync.push.mergeThenPush", "合并远端历史后推送")) {
                            showPushSheet = false
                            Task { await session.mergeRemoteHistoryThenPush() }
                        }
                        .buttonStyle(.borderedProminent)
                        Button(L10n.t("sync.preflight.forcePush", "改用强制推送")) {
                            session.pushOptions.forceWithLease = true
                        }
                    }
                    .controlSize(.small)
                }
            } else if pf.remoteExists && pf.sharesHistory && pf.behind > 0 {
                notice(icon: "arrow.down.circle.fill",
                       tint: Palette.modifiedText,
                       title: L10n.t("sync.preflight.behind.title", "远端比本地多 %d 个提交", [pf.behind]),
                       detail: L10n.t("sync.preflight.behind.detail", "直接推会被拒（non-fast-forward）。先关掉面板点「拉取并合并」，或者确认要覆盖远端时勾上强制推送。")) {
                    Button(L10n.t("sync.preflight.forcePush", "改用强制推送")) { session.pushOptions.forceWithLease = true }
                        .controlSize(.small)
                }
            } else if !pf.remoteExists {
                notice(icon: "plus.circle.fill",
                       tint: Palette.renamedText,
                       title: L10n.t("sync.preflight.newBranch.title", "远端还没有 %@", [pf.remoteRef]),
                       detail: L10n.t("sync.preflight.newBranch.detail", "这次推送会在远端新建这个分支。")) { EmptyView() }
            } else if pf.ahead == 0 {
                notice(icon: "checkmark.circle.fill",
                       tint: Palette.addedText,
                       title: L10n.t("sync.preflight.upToDate.title", "本地没有可推的提交"),
                       detail: L10n.t("sync.preflight.upToDate.detail", "%@ 已包含本地全部提交。", [pf.remoteRef])) { EmptyView() }
            }
        }
    }

    private func notice<Actions: View>(icon: String,
                                       tint: Color,
                                       title: String,
                                       detail: String,
                                       @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(TGType.font(11, weight: .medium))
                .foregroundStyle(tint)
            Text(detail)
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            actions()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(tint.opacity(0.25), lineWidth: 1))
    }

    private func lineColor(_ line: SyncSession.OutputLine) -> Color {
        if line.isError { return Palette.deletedText }
        if line.isHint { return Palette.modifiedText }
        return .primary
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(TGType.font(11))
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }

    private var remoteBinding: Binding<String> {
        Binding(get: { session.pushOptions.remote ?? session.remotes.first?.name ?? "" },
                set: { session.pushOptions.remote = $0 })
    }

    /// 换本地分支时，如果远端分支原本跟着本地名走，就一起改名——省掉一次手改。
    private var sourceBinding: Binding<String> {
        Binding(get: { session.pushOptions.sourceBranch ?? session.localBranches.first ?? "" },
                set: { newValue in
                    let target = session.pushOptions.targetBranch ?? ""
                    if target.isEmpty || target == session.pushOptions.sourceBranch {
                        session.pushOptions.targetBranch = newValue
                    }
                    session.pushOptions.sourceBranch = newValue
                })
    }

    private var targetBinding: Binding<String> {
        Binding(get: { session.pushOptions.targetBranch ?? "" },
                set: { session.pushOptions.targetBranch = $0 })
    }

    private var outputConsole: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.t("sync.output.title", "命令输出"))
                    .font(TGType.font(10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let result = session.lastResult {
                    Label(result.ok ? L10n.t("sync.output.success", "成功")
                                    : L10n.t("sync.output.failure", "失败"),
                          systemImage: result.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .font(TGType.font(10))
                        .foregroundStyle(result.ok
                                         ? Palette.addedText
                                         : Palette.deletedText)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if session.output.isEmpty {
                            Text(L10n.t("sync.output.empty", "点击上方按钮执行同步操作，命令输出会显示在这里。"))
                                .font(TGType.font(11))
                                .foregroundStyle(.tertiary)
                                .padding(12)
                        }
                        ForEach(session.output) { line in
                            Text(line.text)
                                .font(TGType.font(10.5, design: .monospaced))
                                .foregroundStyle(lineColor(line))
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
