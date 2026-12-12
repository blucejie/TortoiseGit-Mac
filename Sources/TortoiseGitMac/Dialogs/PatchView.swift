import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class PatchSession: DialogSession {
    enum Mode: String, CaseIterable, Identifiable {
        case create, apply
        var id: String { rawValue }
        var label: String {
            self == .create
                ? L10n.t("verb.createPatch", "创建补丁")
                : L10n.t("verb.applyPatch", "应用补丁")
        }
    }

    enum Source: String, CaseIterable, Identifiable {
        case worktree, commit
        var id: String { rawValue }
        var label: String {
            self == .worktree
                ? L10n.t("patch.source.worktree", "工作区改动")
                : L10n.t("patch.source.commit", "某个提交（format-patch）")
        }
    }

    let root: URL
    private let repository: GitRepository
    private let workspace: GitWorkspace

    @Published var mode: Mode = .create
    @Published var source: Source = .worktree
    @Published var includeUntracked = false
    @Published private(set) var entries: [StatusEntry] = []
    @Published var selectedPaths: Set<String> = []
    @Published private(set) var commits: [CommitEntry] = []
    @Published var selectedCommit: String?
    @Published private(set) var isLoading = false

    @Published var patchFile: URL?
    @Published var threeWay = true
    @Published var checkResult: String?
    /// 「检查」是否通过。颜色用它判断，不去比对本地化后的文案。
    @Published var checkPassed = false

    init(root: URL, repository: GitRepository, workspace: GitWorkspace) {
        self.root = root
        self.repository = repository
        self.workspace = workspace
    }

    func load() async {
        isLoading = true
        do {
            switch mode {
            case .create:
                let snapshot = try await repository.status(includeIgnored: false)
                entries = snapshot.entries.filter { $0.kind != .ignored }
                if selectedPaths.isEmpty {
                    selectedPaths = Set(entries.filter { !$0.isConflicted }.map(\.path))
                }
                if commits.isEmpty {
                    commits = try await repository.log(limit: 50).commits
                    selectedCommit = commits.first?.hash
                }
            case .apply:
                break
            }
        } catch {
            notice = Message(text: L10n.t("patch.error.loadFailed", "读取仓库失败"), detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    var selectedCommitEntry: CommitEntry? { commits.first { $0.hash == selectedCommit } }

    func createPatch(to destination: URL) async {
        let ok = await perform(L10n.t("patch.action.create", "生成补丁")) {
            let data: Data
            switch self.source {
            case .worktree:
                data = try await self.repository.createPatch(paths: Array(self.selectedPaths),
                                                             includeUntracked: self.includeUntracked)
            case .commit:
                guard let hash = self.selectedCommit else { throw GitError.launchFailed(L10n.t("patch.error.noCommit", "先选择一个提交")) }
                data = try await self.repository.formatPatch(commit: hash)
            }
            guard !data.isEmpty else {
                throw GitError.launchFailed(L10n.t("patch.error.nothingToPatch", "没有可写入补丁的改动"))
            }
            try data.write(to: destination)
            return L10n.t("patch.output.written", "已写入 %@：%@", [Self.byteText(data.count), destination.path])
        }
        if ok { succeed(L10n.t("patch.notice.created", "补丁已创建"), detail: destination.path) }
    }

    func check() async {
        guard let file = patchFile else {
            notice = Message(text: L10n.t("patch.error.noFile", "先选择补丁文件"), isError: true)
            return
        }
        checkResult = nil
        checkPassed = false
        let ok = await perform(L10n.t("patch.action.check", "检查补丁能否应用")) {
            let result = try await self.workspace.checkPatch(file, in: self.root, threeWay: self.threeWay)
            return result.output
        }
        if ok {
            checkPassed = true
            checkResult = L10n.t("patch.check.ok", "可以应用")
            succeed(L10n.t("patch.notice.checkOk", "补丁可以干净地应用"))
        } else {
            checkResult = notice?.detail
        }
    }

    func apply(useMail: Bool, dryRun: Bool) async {
        guard let file = patchFile else {
            notice = Message(text: L10n.t("patch.error.noFile", "先选择补丁文件"), isError: true)
            return
        }
        let commandLabel: String
        if dryRun {
            commandLabel = useMail
                ? L10n.t("patch.action.statsMail", "git am（仅统计）")
                : L10n.t("patch.action.stats", "git apply（仅统计）")
        } else {
            commandLabel = useMail ? "git am" : "git apply"
        }
        let ok = await perform(commandLabel) {
            let result: GitResult
            if useMail {
                result = try await self.workspace.applyMailPatch(file, in: self.root, threeWay: self.threeWay)
            } else {
                result = try await self.workspace.applyPatch(file, in: self.root,
                                                             threeWay: self.threeWay, statsOnly: dryRun)
            }
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok && !dryRun {
            succeed(useMail
                ? L10n.t("patch.notice.appliedMail", "补丁已作为提交应用")
                : L10n.t("patch.notice.applied", "补丁已应用到工作区"))
        }
    }

    static func byteText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

struct PatchView: View {
    @ObservedObject var session: PatchSession

    var body: some View {
        DialogScaffold(icon: "doc.badge.plus",
                       title: L10n.t("patch.title", "补丁 — %@", [session.root.lastPathComponent]),
                       subtitle: session.mode.label) {
            VStack(spacing: 0) {
                header
                Divider()
                if session.mode == .create {
                    createBody
                } else {
                    applyBody
                }
                if !session.output.isEmpty {
                    Divider()
                    CommandConsole(lines: session.output, height: 90)
                        .padding(10)
                }
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            if session.mode == .create {
                Button(L10n.t("patch.button.create", "生成补丁…")) { exportPatch() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.busy)
            } else {
                Button(L10n.t("patch.button.check", "检查")) { Task { await session.check() } }
                    .disabled(session.patchFile == nil || session.busy)
                Button(L10n.t("patch.button.stats", "仅统计")) { Task { await session.apply(useMail: false, dryRun: true) } }
                    .disabled(session.patchFile == nil || session.busy)
                Button(L10n.t("patch.button.apply", "应用")) { Task { await session.apply(useMail: false, dryRun: false) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.patchFile == nil || session.busy)
                Button(L10n.t("patch.button.am", "作为提交应用（am）")) { Task { await session.apply(useMail: true, dryRun: false) } }
                    .disabled(session.patchFile == nil || session.busy)
            }
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 760, minHeight: 560)
        .task { await session.load() }
        .onChange(of: session.mode) { _, _ in
            Task { await session.load() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = session.notice {
                DialogNoticeBar(level: notice.isError ? .failure : .success,
                                text: notice.text, detail: notice.detail,
                                onDismiss: { session.clearNotice() })
            }
            Picker("", selection: $session.mode) {
                ForEach(PatchSession.Mode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    private var createBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            FormRow(label: L10n.t("patch.label.source", "来源")) {
                Picker("", selection: $session.source) {
                    ForEach(PatchSession.Source.allCases) { source in
                        Text(source.label).tag(source)
                    }
                }
                .labelsHidden()
                .frame(width: 240)
            }

            if session.source == .worktree {
                HStack(spacing: 10) {
                    Toggle(L10n.t("common.includeUntracked", "包含未跟踪文件"), isOn: $session.includeUntracked)
                        .toggleStyle(.checkbox)
                        .font(TGType.font(10.5))
                    Button(L10n.t("patch.button.selectAll", "全选")) {
                        session.selectedPaths = Set(session.entries.filter { !$0.isConflicted }.map(\.path))
                    }
                    .controlSize(.small)
                    Button(L10n.t("patch.button.selectNone", "全不选")) { session.selectedPaths.removeAll() }
                        .controlSize(.small)
                    Spacer()
                }
                .padding(.leading, 100)

                if session.entries.isEmpty {
                    EmptyHint(icon: "checkmark.circle", text: L10n.t("patch.empty.clean", "工作区没有改动"))
                } else {
                    list
                }
            } else {
                HStack(spacing: 8) {
                    Text(L10n.t("patch.label.commit", "提交"))
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $session.selectedCommit) {
                        ForEach(session.commits) { commit in
                            Text("\(commit.shortHash)  \(commit.subject)").tag(Optional(commit.hash))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 460)
                }
                .padding(.leading, 100)
                Text(L10n.t("patch.hint.formatPatch", "用 format-patch 生成，可以直接「作为提交应用（am）」，作者与提交信息都会保留。"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 100)
                Spacer()
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.entries) { entry in
                    HStack(spacing: 8) {
                        Toggle("", isOn: Binding(
                            get: { session.selectedPaths.contains(entry.path) },
                            set: { isOn in
                                if isOn { session.selectedPaths.insert(entry.path) }
                                else { session.selectedPaths.remove(entry.path) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(entry.isConflicted)

                        Text("\(entry.x.map(String.init) ?? "?")\(entry.y.map(String.init) ?? "?")")
                            .font(TGType.font(9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        Text(entry.path)
                            .font(TGType.font(11))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 3)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .frame(maxHeight: 320)
    }

    private var applyBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            FormRow(label: L10n.t("patch.label.file", "补丁文件")) {
                HStack(spacing: 6) {
                    Text(session.patchFile?.path ?? L10n.t("patch.placeholder.noFile", "（未选择）"))
                        .font(TGType.font(10.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 340, alignment: .leading)
                    Button(L10n.t("patch.button.choose", "选择…")) { choosePatch() }
                        .controlSize(.small)
                }
            }
            FormRow(label: L10n.t("common.options", "选项")) {
                Toggle(L10n.t("patch.option.threeWay", "三方合并（--3way），冲突时留下冲突标记"), isOn: $session.threeWay)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(10.5))
            }
            if let check = session.checkResult {
                Text(check)
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(session.checkPassed ? Color.green : Color.red)
                    .padding(.leading, 100)
                    .textSelection(.enabled)
            }
            Text(L10n.t("patch.hint.applyModes", "「应用」把改动写进工作区，不产生提交；「作为提交应用」对应 git am，适合 format-patch 生成的补丁。"))
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
                .padding(.leading, 100)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func choosePatch() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.init(filenameExtension: "patch") ?? .data,
                                     .init(filenameExtension: "diff") ?? .data,
                                     .plainText]
        panel.prompt = L10n.t("patch.panel.choosePrompt", "选择补丁")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        session.patchFile = url
        session.checkResult = nil
        session.checkPassed = false
    }

    private func exportPatch() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(session.root.lastPathComponent)-\(Self.timestamp()).patch"
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("patch.panel.savePrompt", "保存补丁")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await session.createPatch(to: url) }
    }

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter.string(from: Date())
    }
}
