import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class TagSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var tags: [TagInfo] = []
    @Published private(set) var branches: [BranchInfo] = []
    @Published var selectedName: String?
    @Published var isLoading = false

    @Published var newName = ""
    @Published var newMessage = ""
    @Published var target = ""
    @Published var pushAfterCreate = false
    @Published var forceCreate = false

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var selected: TagInfo? { tags.first { $0.name == selectedName } }

    var targetOptions: [String] {
        ["HEAD"] + branches.filter { !$0.isRemote }.map(\.name)
    }

    func load() async {
        isLoading = true
        do {
            tags = try await repository.tagsDetailed()
            if branches.isEmpty { branches = try await repository.branchesDetailed() }
        } catch {
            notice = Message(text: L10n.t("tag.error.loadFailed", "读取标签失败"),
                             detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func create() async {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            notice = Message(text: L10n.t("tag.error.nameEmpty", "标签名不能为空"), isError: true)
            return
        }
        let reference = target.isEmpty ? "HEAD" : target
        let ok = await perform(L10n.t("tag.action.create", "创建标签 %@", [name])) {
            let result = try await self.repository.createTag(name,
                                                             message: self.newMessage.trimmingCharacters(in: .whitespacesAndNewlines),
                                                             at: reference,
                                                             force: self.forceCreate)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        guard ok else { return }

        if pushAfterCreate {
            _ = await perform(L10n.t("tag.action.push", "推送标签 %@", [name])) {
                let result = try await self.repository.pushTag(name)
                guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
                return result.stderr
            }
        }
        succeed(L10n.t("tag.notice.created", "已创建标签 %@", [name]),
                detail: L10n.t("tag.notice.createdDetail", "指向 %@", [reference]))
        newName = ""
        newMessage = ""
        await load()
    }

    func delete(_ tag: TagInfo, alsoRemote: Bool) async {
        let ok = await perform(L10n.t("tag.action.delete", "删除标签 %@", [tag.name])) {
            let result = try await self.repository.deleteTag(tag.name)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok {
            if alsoRemote {
                _ = await perform(L10n.t("tag.action.deleteRemote", "删除远程标签 %@", [tag.name])) {
                    let result = try await self.repository.runRawGit(["push", "origin", "--delete", tag.name], timeout: 300)
                    guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
                    return result.stderr
                }
            }
            succeed(L10n.t("tag.notice.deleted", "已删除标签 %@", [tag.name]))
            await load()
        }
    }

    func push(_ tag: TagInfo) async {
        let ok = await perform(L10n.t("tag.action.push", "推送标签 %@", [tag.name])) {
            let result = try await self.repository.pushTag(tag.name)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stderr
        }
        if ok { succeed(L10n.t("tag.notice.pushed", "已推送 %@", [tag.name])) }
    }
}

struct TagView: View {
    @ObservedObject var session: TagSession
    @State private var pendingDelete: TagInfo?

    var body: some View {
        DialogScaffold(icon: "tag",
                       title: L10n.t("tag.title", "标签 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("tag.subtitle.count", "%d 个标签", [session.tags.count])) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                createForm
                Divider()
                if session.tags.isEmpty {
                    EmptyHint(icon: "tag.slash",
                              text: L10n.t("tag.empty.title", "还没有标签"),
                              detail: L10n.t("tag.empty.detail", "标签用来给重要提交起个固定的名字，比如 v1.0.0"))
                } else {
                    list
                }
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("tag.button.push", "推送到远程")) {
                if let tag = session.selected { Task { await session.push(tag) } }
            }
            .disabled(session.selected == nil)
            Button(L10n.t("verb.delete", "删除")) { pendingDelete = session.selected }
                .disabled(session.selected == nil)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 780, minHeight: 560)
        .task { await session.load() }
        .alert(L10n.t("tag.alert.deleteTitle", "删除标签？"), isPresented: Binding(get: { pendingDelete != nil },
                                                  set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { tag in
            Button(L10n.t("common.cancel", "取消"), role: .cancel) { pendingDelete = nil }
            Button(L10n.t("tag.alert.deleteLocal", "仅删除本地"), role: .destructive) {
                pendingDelete = nil
                Task { await session.delete(tag, alsoRemote: false) }
            }
            Button(L10n.t("tag.alert.deleteBoth", "同时删除远程"), role: .destructive) {
                pendingDelete = nil
                Task { await session.delete(tag, alsoRemote: true) }
            }
        } message: { tag in
            Text(L10n.t("tag.alert.deleteMessage",
                        "标签 %@ 指向 %@。删除远程标签会影响其他人，请确认没有发布流程依赖它。",
                        [tag.name, tag.shortHash]))
        }
    }

    private var createForm: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                TextField(L10n.t("tag.create.placeholder", "标签名，例如 v1.0.0"), text: $session.newName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                Text(L10n.t("tag.create.target", "指向"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                Picker("", selection: $session.target) {
                    Text(L10n.t("tag.create.headCurrent", "HEAD（当前）")).tag("")
                    ForEach(session.targetOptions.dropFirst(), id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
                Toggle(L10n.t("tag.create.pushAfter", "创建后推送"), isOn: $session.pushAfterCreate)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(10.5))
                Toggle(L10n.t("tag.create.force", "允许覆盖同名"), isOn: $session.forceCreate)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(10.5))
                Spacer()
                Button(L10n.t("common.create", "创建")) { Task { await session.create() } }
                    .disabled(session.newName.trimmingCharacters(in: .whitespaces).isEmpty || session.busy)
            }
            HStack(spacing: 8) {
                Text(L10n.t("tag.create.message", "说明"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
                TextField(L10n.t("tag.create.messagePlaceholder",
                                 "留空则创建轻量标签；填写后创建带说明的附注标签"),
                          text: $session.newMessage)
                    .textFieldStyle(.roundedBorder)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.tags) { tag in
                    row(tag)
                    Divider().opacity(0.3)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ tag: TagInfo) -> some View {
        let isSelected = session.selectedName == tag.name
        return HStack(spacing: 8) {
            Image(systemName: tag.isAnnotated ? "tag.fill" : "tag")
                .font(TGType.font(10))
                .foregroundStyle(tag.isAnnotated ? Color.accentColor : Color.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(tag.name)
                        .font(TGType.font(11.5, weight: isSelected ? .semibold : .regular))
                    if tag.isAnnotated {
                        Text(L10n.t("log.tag.annotated", "附注"))
                            .font(TGType.font(8.5))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                HStack(spacing: 6) {
                    Text(tag.shortHash).font(TGType.font(9, design: .monospaced))
                    Text(tag.subject).font(TGType.font(9)).lineLimit(1)
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if let date = tag.date {
                Text(GraphView.dateText(date))
                    .font(TGType.font(9))
                    .foregroundStyle(.quaternary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.selectedName = tag.name }
        .contextMenu {
            Button(L10n.t("tag.menu.pushToOrigin", "推送到 origin")) { Task { await session.push(tag) } }
            Button(L10n.t("tag.menu.copyName", "复制标签名")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(tag.name, forType: .string)
            }
            Divider()
            Button(L10n.t("tag.menu.delete", "删除…")) { pendingDelete = tag }
        }
    }
}
