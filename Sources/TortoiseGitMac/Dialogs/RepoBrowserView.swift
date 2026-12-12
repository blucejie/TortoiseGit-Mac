import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class RepoBrowserSession: ObservableObject {
    let root: URL
    private let repository: GitRepository

    @Published var revision = "HEAD"
    @Published private(set) var path = ""
    @Published private(set) var entries: [TreeEntry] = []
    @Published private(set) var selected: TreeEntry?
    @Published private(set) var preview: String?
    @Published private(set) var previewIsBinary = false
    @Published private(set) var previewTruncated = false
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var branches: [BranchInfo] = []
    @Published private(set) var commit: CommitEntry?

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var breadcrumbs: [(title: String, path: String)] {
        var result: [(String, String)] = [(L10n.t("repoBrowser.path.root", "仓库根"), "")]
        guard !path.isEmpty else { return result }
        var accumulated: [String] = []
        for component in path.split(separator: "/") {
            accumulated.append(String(component))
            result.append((String(component), accumulated.joined(separator: "/")))
        }
        return result
    }

    func load() async {
        isLoading = true
        errorText = nil
        do {
            if branches.isEmpty { branches = try await repository.branchesDetailed() }
            commit = try await repository.commitDetail(revision)
            entries = try await repository.tree(at: revision, path: path)
            await selectFirstFileIfAny()
        } catch {
            errorText = (error as? GitError)?.description ?? String(describing: error)
            entries = []
        }
        isLoading = false
    }

    private func selectFirstFileIfAny() async {
        guard let first = entries.first(where: { !$0.isDirectory && !$0.isSubmodule }) else {
            selected = nil
            preview = nil
            return
        }
        await select(first)
    }

    func enter(_ entry: TreeEntry) async {
        if entry.isDirectory {
            path = entry.path
            await load()
        } else {
            await select(entry)
        }
    }

    func goUp() async {
        guard !path.isEmpty else { return }
        let parent = (path as NSString).deletingLastPathComponent
        path = parent == "." ? "" : parent
        await load()
    }

    func jump(to newPath: String) async {
        path = newPath
        await load()
    }

    func select(_ entry: TreeEntry) async {
        selected = entry
        preview = nil
        previewIsBinary = entry.isSubmodule
        previewTruncated = false
        guard !entry.isDirectory else { return }
        if entry.isSubmodule {
            preview = L10n.t("repoBrowser.preview.submodule", "子模块（提交 %@）\n内容在子模块自己的仓库里。", [String(entry.objectHash.prefix(8))])
            return
        }
        do {
            if let data = try await repository.file(at: revision, path: entry.path) {
                let limit = 400_000
                let slice = data.prefix(limit)
                previewTruncated = data.count > limit
                preview = String(decoding: slice, as: UTF8.self)
            } else {
                previewIsBinary = true
                preview = L10n.t("repoBrowser.preview.binary", "二进制文件（%@），无法预览。", [GitRepository.byteText(entry.size)])
            }
        } catch {
            preview = L10n.t("repoBrowser.preview.readFailed", "读取失败：%@", [String(describing: error)])
        }
    }

    func setRevision(_ value: String) async {
        revision = value
        path = ""
        await load()
    }

    /// 把当前选中项（或当前目录）保存到磁盘。
    func export(to destination: URL) async throws {
        if let entry = selected, !entry.isDirectory, !entry.isSubmodule {
            guard let data = try await repository.file(at: revision, path: entry.path) else {
                throw GitError.launchFailed(L10n.t("repoBrowser.error.binaryExport", "这是二进制文件，请用「导出此版本」导出整棵树"))
            }
            try data.write(to: destination)
        } else if !path.isEmpty || selected?.isDirectory == true {
            let target = path.isEmpty ? selected?.path ?? "" : path
            let archive = FileManager.default.temporaryDirectory
                .appendingPathComponent("tgit-export-\(UUID().uuidString).zip")
            _ = try await repository.exportArchive(revision: "\(revision):\(target)", to: archive, format: .zip)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: archive, to: destination)
        }
    }
}

struct RepoBrowserView: View {
    @ObservedObject var session: RepoBrowserSession
    @State private var revisionField = "HEAD"

    var body: some View {
        DialogScaffold(icon: "folder.badge.gearshape",
                       title: L10n.t("repoBrowser.title", "仓库浏览器 — %@", [session.root.lastPathComponent]),
                       subtitle: session.commit.map { "\($0.shortHash) · \($0.subject)" } ?? session.revision) {
            VStack(spacing: 0) {
                toolbar
                Divider()
                breadcrumbBar
                Divider()
                if let error = session.errorText {
                    EmptyHint(icon: "exclamationmark.triangle", text: L10n.t("repoBrowser.error.loadRevision", "无法读取这个版本"), detail: error)
                } else {
                    HSplitView {
                        fileList
                            .frame(minWidth: 300, idealWidth: 380)
                        previewPane
                            .frame(minWidth: 320)
                    }
                }
            }
        } footer: {
            Text(L10n.t("repoBrowser.footer.count", "%d 项", [session.entries.count]))
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            if session.isLoading { ProgressView().controlSize(.small) }
            Button(L10n.t("repoBrowser.footer.export", "导出选中…")) { exportSelected() }
                .disabled(session.selected == nil)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 960, minHeight: 600)
        .onAppear { revisionField = session.revision }
        .task { await session.load() }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await session.goUp() }
            } label: {
                Image(systemName: "arrow.up")
            }
            .disabled(session.path.isEmpty)
            .accessibilityLabel(L10n.t("repoBrowser.toolbar.upLabel", "返回上一级目录"))
            .help(L10n.t("repoBrowser.toolbar.up", "上一级目录"))

            TextField(L10n.t("repoBrowser.toolbar.revisionPlaceholder", "提交、分支或标签"), text: $revisionField)
                .textFieldStyle(.roundedBorder)
                .font(TGType.font(11, design: .monospaced))
                .frame(width: 160)
                .onSubmit { Task { await session.setRevision(revisionField) } }

            Menu(L10n.t("repoBrowser.toolbar.common", "常用")) {
                Button("HEAD") { apply("HEAD") }
                if let current = session.branches.first(where: { $0.isCurrent }) {
                    Button(current.name) { apply(current.name) }
                }
                Divider()
                ForEach(session.branches.filter { !$0.isRemote }.prefix(20)) { branch in
                    Button(branch.name) { apply(branch.name) }
                }
            }
            .menuStyle(.borderlessButton)
            .frame(width: 70)

            Button(L10n.t("repoBrowser.toolbar.go", "转到")) { Task { await session.setRevision(revisionField) } }
                .controlSize(.small)

            Spacer()

            if let selected = session.selected {
                Text(selected.isDirectory ? L10n.t("repoBrowser.toolbar.directory", "目录") : selected.typeLabel)
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
                Button(L10n.t("repoBrowser.toolbar.copyHash", "复制对象哈希")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(selected.objectHash, forType: .string)
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func apply(_ revision: String) {
        revisionField = revision
        Task { await session.setRevision(revision) }
    }

    private var breadcrumbBar: some View {
        HStack(spacing: 4) {
            ForEach(Array(session.breadcrumbs.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(TGType.font(8))
                        .foregroundStyle(.quaternary)
                }
                Button(item.title) {
                    Task { await session.jump(to: item.path) }
                }
                .buttonStyle(.plain)
                .font(TGType.font(10.5))
                .foregroundStyle(index == session.breadcrumbs.count - 1 ? Color.primary : Color.accentColor)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.entries) { entry in
                    fileRow(entry)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func fileRow(_ entry: TreeEntry) -> some View {
        let selected = session.selected?.id == entry.id
        return HStack(spacing: 6) {
            Image(systemName: iconName(entry))
                .font(TGType.font(10))
                .foregroundStyle(entry.isDirectory ? Color.accentColor : Color.secondary)
                .frame(width: 14)
            Text(entry.name)
                .font(TGType.font(11))
                .lineLimit(1)
            Spacer(minLength: 4)
            if !entry.isDirectory {
                Text(GitRepository.byteText(entry.size))
                    .font(TGType.font(9, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(selected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { Task { await session.select(entry) } }
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            Task { await session.enter(entry) }
        })
        .contextMenu {
            if !entry.isDirectory, !entry.isSubmodule {
                Button(L10n.t("log.menu.compareWorktree", "与工作区比较")) {
                    let revision = session.commit?.hash ?? session.revision
                    DialogRouter.shared.openCompareWithWorktree(root: session.root,
                                                                relativePath: entry.path,
                                                                commit: revision)
                }
                Button(L10n.t("repoBrowser.menu.copyPath", "复制路径")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.path, forType: .string)
                }
            }
        }
    }

    private func iconName(_ entry: TreeEntry) -> String {
        if entry.isSubmodule { return "shippingbox" }
        if entry.isDirectory { return "folder" }
        return "doc.text"
    }

    private var previewPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text(session.selected?.name ?? L10n.t("repoBrowser.preview.title", "预览"))
                    .font(TGType.font(10.5, weight: .medium))
                    .lineLimit(1)
                Spacer()
                if session.previewTruncated {
                    Text(L10n.t("repoBrowser.preview.truncated", "已截断"))
                        .font(TGType.font(9))
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            Divider()
            if let preview = session.preview {
                // ScrollView 里的内容小于视口时会被居中，所以显式把内容撑到视口大小并按左上对齐
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical]) {
                        Text(preview.isEmpty ? L10n.t("repoBrowser.preview.empty", "（空文件）") : preview)
                            .font(TGType.font(10.5, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(minWidth: geo.size.width,
                                   minHeight: geo.size.height,
                                   alignment: .topLeading)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                EmptyHint(icon: "doc.text.magnifyingglass", text: L10n.t("repoBrowser.empty.selectFile", "选择一个文件查看内容"))
            }
        }
    }

    private func exportSelected() {
        guard let selected = session.selected else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = selected.isDirectory || session.path.isEmpty
            ? "\(session.root.lastPathComponent)-\(session.revision.replacingOccurrences(of: "/", with: "-")).zip"
            : selected.name
        panel.prompt = L10n.t("verb.export", "导出")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await session.export(to: url)
                revealInFinder(url.path)
            } catch {
                let alert = NSAlert()
                alert.messageText = L10n.t("repoBrowser.export.failed", "导出失败")
                alert.informativeText = String(describing: error)
                alert.runModal()
            }
        }
    }
}
