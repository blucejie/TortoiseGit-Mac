import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class StashSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var stashes: [StashEntry] = []
    @Published var selectedIndex: Int?
    @Published private(set) var preview: UnifiedDiff = .empty
    @Published private(set) var isLoading = false
    @Published private(set) var detailLoading = false
    let mergeState = DiffMergeState()
    private var lastGitArguments: [String] = []

    @Published var newMessage = ""
    @Published var includeUntracked = true
    @Published var keepIndex = false

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
        // 二进制文件要另外读两侧原始内容（见 `DiffMergeState.reloadBinary`）
        mergeState.binaryRepository = repository
    }

    var selected: StashEntry? { stashes.first { $0.index == selectedIndex } }

    func load() async {
        isLoading = true
        do {
            stashes = try await repository.stashes()
            if let index = selectedIndex, !stashes.contains(where: { $0.index == index }) {
                selectedIndex = stashes.first?.index
            }
            if selectedIndex == nil { selectedIndex = stashes.first?.index }
            await loadPreview()
        } catch {
            notice = Message(text: "读取储藏失败", detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func loadPreview() async {
        guard let index = selectedIndex else { preview = .empty; mergeState.bindAndKeep(.empty); return }
        detailLoading = true
        let diff = (try? await repository.stashDiff(index: index,
                                                    options: mergeState.options,
                                                    contextLines: GitRepository.fullContextLines)) ?? .empty
        preview = diff
        mergeState.binaryContext = .diffMode(.range("stash@{\(index)}^", "stash@{\(index)}"))
        mergeState.bindAndKeep(diff)
        lastGitArguments = mergeState.options.gitArguments
        detailLoading = false
    }

    /// 工具栏选项变化：git 参数变了就重新加载储藏补丁，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        if options.gitArguments != lastGitArguments {
            Task { await loadPreview() }
        } else {
            mergeState.rebindInline()
        }
    }

    func push() async {
        let message = newMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = await perform("储藏当前改动") {
            let result = try await self.repository.stashPush(message: message.isEmpty ? nil : message,
                                                             includeUntracked: self.includeUntracked,
                                                             keepIndex: self.keepIndex)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            succeed("已储藏", detail: message.isEmpty ? nil : message)
            newMessage = ""
            await load()
        }
    }

    func apply(_ stash: StashEntry, pop: Bool) async {
        let ok = await perform("\(pop ? "弹出" : "应用")储藏 #\(stash.index)") {
            let result = try await self.repository.stashApply(index: stash.index, pop: pop)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            succeed(pop ? "已弹出（工作区已恢复，储藏条目已删除）" : "已应用（储藏条目仍保留）")
            await load()
        }
    }

    func drop(_ stash: StashEntry) async {
        let ok = await perform("删除储藏 #\(stash.index)") {
            let result = try await self.repository.stashDrop(index: stash.index)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed("已删除储藏 #\(stash.index)"); await load() }
    }
}

struct StashView: View {
    @ObservedObject var session: StashSession
    @State private var pendingDrop: StashEntry?

    var body: some View {
        DialogScaffold(icon: "tray.and.arrow.down",
                       title: "储藏 — \(session.root.lastPathComponent)",
                       subtitle: "\(session.stashes.count) 条储藏") {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                pushBar
                Divider()
                HSplitView {
                    list.frame(minWidth: 300, idealWidth: 340)
                    previewPane.frame(minWidth: 320)
                }
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button("删除") { pendingDrop = session.selected }
                .disabled(session.selected == nil)
            Button("应用") {
                if let stash = session.selected { Task { await session.apply(stash, pop: false) } }
            }
            .disabled(session.selected == nil)
            Button("弹出") {
                if let stash = session.selected { Task { await session.apply(stash, pop: true) } }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(session.selected == nil)
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 900, minHeight: 580)
        .task { await session.load() }
        .alert("删除这条储藏？", isPresented: Binding(get: { pendingDrop != nil },
                                                     set: { if !$0 { pendingDrop = nil } }),
               presenting: pendingDrop) { stash in
            Button("取消", role: .cancel) { pendingDrop = nil }
            Button("删除", role: .destructive) {
                pendingDrop = nil
                Task { await session.drop(stash) }
            }
        } message: { stash in
            Text("储藏 #\(stash.index) 的内容会被永久丢弃。\n如果拿不准，先「应用」看看。")
        }
    }

    private var pushBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                TextField("储藏说明（可留空）", text: $session.newMessage)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                Toggle("包含未跟踪文件", isOn: $session.includeUntracked)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(10.5))
                Toggle("保留暂存区", isOn: $session.keepIndex)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(10.5))
                Spacer()
                Button("储藏当前改动") { Task { await session.push() } }
                    .disabled(session.busy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var list: some View {
        VStack(spacing: 0) {
            if session.stashes.isEmpty {
                EmptyHint(icon: "tray", text: "没有储藏",
                          detail: "储藏用来临时收起未提交的改动，稍后再取回来")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(session.stashes) { stash in
                            row(stash)
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    private func row(_ stash: StashEntry) -> some View {
        let isSelected = session.selectedIndex == stash.index
        return HStack(spacing: 8) {
            Text("\(stash.index)")
                .font(TGType.font(9, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 16, alignment: .trailing)
            Image(systemName: "tray.full")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(stash.message)
                    .font(TGType.font(11, weight: isSelected ? .semibold : .regular))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(stash.selector).font(TGType.font(9, design: .monospaced))
                    if !stash.branch.isEmpty {
                        Text("分支 \(stash.branch)").font(TGType.font(9))
                    }
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            session.selectedIndex = stash.index
            Task { await session.loadPreview() }
        }
        .contextMenu {
            Button("应用") { Task { await session.apply(stash, pop: false) } }
            Button("弹出") { Task { await session.apply(stash, pop: true) } }
            Divider()
            Button("删除…") { pendingDrop = stash }
        }
    }

    private var previewPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text(session.selected?.message ?? "选择一条储藏")
                    .font(TGType.font(10.5, weight: .medium))
                    .lineLimit(1)
                Spacer()
                if session.detailLoading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            Divider()
            MultiFileMergeDiffView(state: session.mergeState,
                                   emptyText: session.selected == nil ? "选择左侧的储藏查看内容" : "这条储藏没有差异",
                                   onChange: { session.optionsChanged($0) })
        }
    }
}
