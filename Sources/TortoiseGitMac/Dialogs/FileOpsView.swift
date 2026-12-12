import AppKit
import SwiftUI
import TGitCore
import TGitKit

// MARK: - 重命名

@MainActor
final class RenameSession: DialogSession {
    let root: URL
    let originalPath: String
    private let repository: GitRepository

    @Published var newName: String
    @Published private(set) var done = false

    init(root: URL, repository: GitRepository, path: String) {
        self.root = root
        self.repository = repository
        self.originalPath = path
        self.newName = (path as NSString).lastPathComponent
    }

    var parentPath: String {
        let parent = (originalPath as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    var targetPath: String {
        parentPath.isEmpty ? newName : "\(parentPath)/\(newName)"
    }

    func rename() async {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != (originalPath as NSString).lastPathComponent else {
            notice = Message(text: L10n.t("rename.error.empty", "请输入新的名字"), isError: true)
            return
        }
        guard !name.contains("/") else {
            notice = Message(text: L10n.t("rename.error.slash", "名字里不能包含 /"), detail: L10n.t("rename.error.slashDetail", "要移动文件请用 Finder 或终端"), isError: true)
            return
        }
        let ok = await perform(L10n.t("rename.action.rename", "重命名 %@ → %@", [originalPath, targetPath])) {
            let result = try await self.repository.move(from: self.originalPath, to: self.targetPath)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            done = true
            succeed(L10n.t("rename.notice.done", "已重命名"), detail: targetPath)
        }
    }
}

struct RenameView: View {
    @ObservedObject var session: RenameSession

    var body: some View {
        DialogScaffold(icon: "character.cursor.ibeam",
                       title: L10n.t("rename.title", "重命名 — %@", [session.root.lastPathComponent]),
                       subtitle: session.originalPath) {
            VStack(alignment: .leading, spacing: 12) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                FormRow(label: L10n.t("rename.field.original", "原名称")) {
                    Text((session.originalPath as NSString).lastPathComponent)
                        .font(TGType.font(11, design: .monospaced))
                        .textSelection(.enabled)
                }
                FormRow(label: L10n.t("rename.field.new", "新名称")) {
                    TextField(L10n.t("rename.field.newPlaceholder", "新的文件名"), text: $session.newName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                        .onSubmit { Task { await session.rename() } }
                }
                if !session.parentPath.isEmpty {
                    FormRow(label: L10n.t("rename.field.location", "位置")) {
                        Text(session.parentPath)
                            .font(TGType.font(10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(L10n.t("rename.hint", "重命名走 `git mv`，一次提交就能记录为改名而不是「删除 + 新增」。"))
                    .font(TGType.font(10))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 100)
                Spacer()
            }
            .padding(.vertical, 14)
            .padding(.trailing, 14)
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("verb.rename", "重命名")) { Task { await session.rename() } }
                .keyboardShortcut(.defaultAction)
                .disabled(session.busy)
            Button(session.done ? L10n.t("rename.done", "完成") : L10n.t("common.cancel", "取消")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 560, minHeight: 340)
    }
}

// MARK: - 删除

@MainActor
final class DeleteSession: DialogSession {
    let root: URL
    let paths: [String]
    private let repository: GitRepository

    @Published var keepLocalCopy = false
    @Published private(set) var done = false

    init(root: URL, repository: GitRepository, paths: [String]) {
        self.root = root
        self.repository = repository
        self.paths = paths
    }

    func delete() async {
        let ok = await perform(L10n.t("delete.action.delete", "删除 %d 项", [paths.count])) {
            let messages = try await self.repository.deletePaths(self.paths, keepLocal: self.keepLocalCopy)
            if !messages.isEmpty {
                throw GitError.nonZeroExit(-1, messages.joined(separator: "\n"))
            }
            return self.keepLocalCopy
                ? L10n.t("delete.notice.kept", "已从索引移除，磁盘文件保留")
                : L10n.t("delete.notice.trashed", "已从索引移除并移到废纸篓")
        }
        if ok {
            done = true
            succeed(L10n.t("delete.notice.done", "已删除 %d 项", [paths.count]))
        }
    }
}

struct DeleteView: View {
    @ObservedObject var session: DeleteSession

    var body: some View {
        DialogScaffold(icon: "trash",
                       title: L10n.t("delete.title", "删除 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("delete.subtitle", "%d 项", [session.paths.count])) {
            VStack(alignment: .leading, spacing: 10) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(session.paths, id: \.self) { path in
                            HStack(spacing: 6) {
                                Image(systemName: "doc")
                                    .font(TGType.font(9.5))
                                    .foregroundStyle(.secondary)
                                Text(path)
                                    .font(TGType.font(11))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 220)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

                Toggle(L10n.t("delete.keepLocal", "只从版本控制中移除，保留磁盘文件"), isOn: $session.keepLocalCopy)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(11))

                Text(session.keepLocalCopy
                     ? L10n.t("delete.keepLocalDetail", "文件会留在磁盘上，但下一次提交会记录「删除」。之后它将成为未跟踪文件——可以再把它忽略掉。")
                     : L10n.t("delete.trashDetail", "文件会从工作区移入废纸篓，提交后这次删除会进入历史。误删可以在提交前用「还原」找回。"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .padding(14)
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("verb.delete", "删除")) { Task { await session.delete() } }
                .keyboardShortcut(.defaultAction)
                .disabled(session.busy)
            Button(session.done ? L10n.t("delete.done", "完成") : L10n.t("common.cancel", "取消")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 560, minHeight: 500)
    }
}
