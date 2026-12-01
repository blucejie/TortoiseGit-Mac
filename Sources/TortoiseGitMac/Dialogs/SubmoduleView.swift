import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class SubmoduleSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var submodules: [SubmoduleEntry] = []
    @Published var selectedPath: String?
    @Published private(set) var isLoading = false

    @Published var newURL = ""
    @Published var newPath = ""
    @Published var newBranch = ""

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var selected: SubmoduleEntry? { submodules.first { $0.path == selectedPath } }

    func load() async {
        isLoading = true
        do {
            submodules = try await repository.submodules()
        } catch {
            notice = Message(text: "读取子模块失败", detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func updateAll() async {
        let ok = await perform("初始化并更新全部子模块") {
            let result = try await self.repository.updateSubmodules()
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok { succeed("子模块已更新") }
        await load()
    }

    func syncAll() async {
        let ok = await perform("同步子模块 URL") {
            let result = try await self.repository.syncSubmodules()
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed("URL 已同步") }
    }

    func add() async {
        let url = newURL.trimmingCharacters(in: .whitespaces)
        var path = newPath.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else {
            notice = Message(text: "仓库地址不能为空", isError: true)
            return
        }
        if path.isEmpty {
            // 与 git 一致：默认取仓库名去掉 .git
            path = (url as NSString).lastPathComponent.replacingOccurrences(of: ".git", with: "")
        }
        let ok = await perform("添加子模块 \(path)") {
            let result = try await self.repository.addSubmodule(url: url, path: path,
                                                                 branch: self.newBranch.isEmpty ? nil : self.newBranch)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            succeed("已添加子模块 \(path)")
            newURL = ""
            newPath = ""
            newBranch = ""
            await load()
        }
    }

    func deinitSubmodule(_ entry: SubmoduleEntry) async {
        let ok = await perform("反初始化 \(entry.path)") {
            let result = try await self.repository.deinitSubmodule(path: entry.path)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed("已反初始化（.gitmodules 里的记录保留，可随时重新初始化）") }
        await load()
    }

    /// 在 Finder 里打开子模块目录（未初始化时提示先初始化）
    func reveal(_ entry: SubmoduleEntry) {
        let url = root.appendingPathComponent(entry.path)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            notice = Message(text: "子模块目录还不存在", detail: "先点「更新全部」初始化它", isError: true)
        }
    }
}

struct SubmoduleView: View {
    @ObservedObject var session: SubmoduleSession

    var body: some View {
        DialogScaffold(icon: "shippingbox",
                       title: "子模块 — \(session.root.lastPathComponent)",
                       subtitle: "\(session.submodules.count) 个") {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                addBar
                Divider()
                if session.submodules.isEmpty {
                    EmptyHint(icon: "shippingbox", text: "没有子模块",
                              detail: "子模块把一个 git 仓库嵌在另一个仓库的子目录里")
                } else {
                    list
                }
                Divider()
                console
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button("反初始化") {
                if let entry = session.selected { Task { await session.deinitSubmodule(entry) } }
            }
            .disabled(session.selected == nil)
            Button("同步 URL") { Task { await session.syncAll() } }
                .disabled(session.submodules.isEmpty)
            Button("更新全部") { Task { await session.updateAll() } }
                .disabled(session.submodules.isEmpty)
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 820, minHeight: 580)
        .task { await session.load() }
    }

    private var addBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("仓库地址（URL 或本地路径）", text: $session.newURL)
                    .textFieldStyle(.roundedBorder)
                TextField("放到哪个子目录", text: $session.newPath)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                TextField("分支（可选）", text: $session.newBranch)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                Button("添加") { Task { await session.add() } }
                    .disabled(session.newURL.trimmingCharacters(in: .whitespaces).isEmpty || session.busy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.submodules) { entry in
                    row(entry)
                    Divider().opacity(0.3)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ entry: SubmoduleEntry) -> some View {
        let isSelected = session.selectedPath == entry.path
        let tint: Color = entry.state == " " ? .green : entry.state == "U" ? .red : .orange
        return HStack(spacing: 8) {
            Image(systemName: "shippingbox.fill")
                .font(.system(size: 10))
                .foregroundStyle(tint)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.path)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                HStack(spacing: 6) {
                    Text(entry.hash)
                        .font(.system(size: 9, design: .monospaced))
                    Text(entry.stateLabel)
                        .font(.system(size: 9))
                        .foregroundStyle(tint)
                    if !entry.describe.isEmpty {
                        Text(entry.describe).font(.system(size: 9))
                    }
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.selectedPath = entry.path }
        .onTapGesture(count: 2) { session.reveal(entry) }
        .contextMenu {
            Button("在 Finder 中打开") { session.reveal(entry) }
            Button("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.path, forType: .string)
            }
            Divider()
            Button("反初始化…") { Task { await session.deinitSubmodule(entry) } }
        }
    }

    private var console: some View {
        Group {
            if session.output.isEmpty {
                EmptyView()
            } else {
                CommandConsole(lines: session.output, height: 96)
                    .padding(10)
            }
        }
    }
}
