import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class CloneSession: DialogSession {
    @Published var url = ""
    @Published var destination: URL?
    @Published var branch = ""
    @Published var depthText = ""
    @Published var recursive = true
    @Published var bare = false
    @Published private(set) var clonedPath: String?

    private let workspace: GitWorkspace

    init(workspace: GitWorkspace) {
        self.workspace = workspace
    }

    var canClone: Bool {
        !url.trimmingCharacters(in: .whitespaces).isEmpty && destination != nil && !busy
    }

    override var notificationContext: String? { destination?.lastPathComponent }

    /// 从 URL 推测目标目录名，填进保存面板。
    func suggestedName() -> String {
        var name = url.trimmingCharacters(in: .whitespaces)
        while name.hasSuffix("/") { name.removeLast() }
        name = (name as NSString).lastPathComponent
        if name.hasSuffix(".git") { name = String(name.dropLast(4)) }
        return name.isEmpty ? "repository" : name
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("clone.panel.prompt", "选择父目录")
        panel.message = L10n.t("clone.panel.message", "克隆出来的仓库会放在这里")
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        destination = parent.appendingPathComponent(suggestedName(), isDirectory: true)
    }

    func clone() async {
        guard let destination else { return }
        var request = GitWorkspace.CloneRequest(url: url.trimmingCharacters(in: .whitespaces),
                                               destination: destination)
        request.branch = branch.isEmpty ? nil : branch
        request.depth = Int(depthText)
        request.recursiveSubmodules = recursive
        request.bare = bare

        let ok = await perform(L10n.t("clone.action.clone", "克隆 %@", [request.url])) {
            let result = try await self.workspace.clone(request)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            return output
        }
        if ok {
            clonedPath = destination.path
            succeed(L10n.t("clone.notice.done", "克隆完成"), detail: destination.path)
            AppModel.shared.registerRepo(destination)
        }
    }

    func openCloned() {
        guard let clonedPath else { return }
        if let repository = GitService.repository(at: URL(fileURLWithPath: clonedPath)) {
            _ = repository
            DialogRouter.shared.open(verb: .log, root: URL(fileURLWithPath: clonedPath))
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: clonedPath))
    }
}

struct CloneView: View {
    @ObservedObject var session: CloneSession

    var body: some View {
        DialogScaffold(icon: "square.and.arrow.down.on.square",
                       title: L10n.t("window.clone", "克隆仓库"),
                       subtitle: session.clonedPath == nil
                           ? L10n.t("clone.subtitle", "从远程或本地路径创建一个新仓库")
                           : L10n.t("clone.subtitle.done", "已完成")) {
            VStack(alignment: .leading, spacing: 10) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                FormRow(label: L10n.t("clone.field.url", "仓库地址")) {
                    TextField(L10n.t("clone.field.urlPlaceholder", "https:// 或 git@ 或本地路径"), text: $session.url)
                        .textFieldStyle(.roundedBorder)
                }
                FormRow(label: L10n.t("clone.field.destination", "克隆到")) {
                    HStack(spacing: 6) {
                        Text(session.destination?.path ?? L10n.t("clone.field.noDestination", "（未选择）"))
                            .font(TGType.font(10.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 360, alignment: .leading)
                        Button(L10n.t("clone.action.browse", "浏览…")) { session.chooseDestination() }
                            .controlSize(.small)
                    }
                }
                FormRow(label: L10n.t("clone.field.branch", "分支")) {
                    HStack(spacing: 8) {
                        TextField(L10n.t("clone.field.branchPlaceholder", "留空则用远程默认分支"), text: $session.branch)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 200)
                        Text(L10n.t("clone.field.depth", "深度"))
                            .font(TGType.font(10.5))
                            .foregroundStyle(.secondary)
                        TextField(L10n.t("clone.field.depthPlaceholder", "完整"), text: $session.depthText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                    }
                }
                FormRow(label: L10n.t("clone.field.options", "选项")) {
                    HStack(spacing: 14) {
                        Toggle(L10n.t("clone.option.submodules", "同时初始化子模块"), isOn: $session.recursive)
                            .toggleStyle(.checkbox)
                        Toggle(L10n.t("clone.option.bare", "裸仓库（--bare）"), isOn: $session.bare)
                            .toggleStyle(.checkbox)
                        Spacer()
                    }
                }
                if !session.output.isEmpty {
                    CommandConsole(lines: session.output, height: 90)
                        .padding(.leading, 100)
                }
                Spacer()
            }
            .padding(.vertical, 14)
            .padding(.trailing, 14)
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            if session.clonedPath != nil {
                Button(L10n.t("workbench.action.reveal", "在 Finder 中打开")) { session.openCloned() }
            }
            Button(L10n.t("verb.clone", "克隆")) { Task { await session.clone() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!session.canClone)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 720, minHeight: 460)
    }
}
