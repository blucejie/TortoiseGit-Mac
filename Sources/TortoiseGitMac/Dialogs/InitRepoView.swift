import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class InitSession: DialogSession {
    @Published var directory: URL?
    @Published var initialBranch = "main"
    @Published var createGitignore = false
    @Published private(set) var created: URL?

    private let workspace: GitWorkspace

    init(workspace: GitWorkspace, suggested: URL?) {
        self.workspace = workspace
        self.directory = suggested
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("init.panel.prompt", "在此创建仓库")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        directory = url
        initialBranch = "main"
    }

    func run() async {
        guard let directory else { return }
        let ok = await perform(L10n.t("init.action.create", "在 %@ 创建仓库", [directory.lastPathComponent])) {
            let result = try await self.workspace.initialize(at: directory, initialBranch: self.initialBranch)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }

            if self.createGitignore {
                let ignoreURL = directory.appendingPathComponent(".gitignore")
                if !FileManager.default.fileExists(atPath: ignoreURL.path) {
                    let content = """
                    # macOS
                    .DS_Store

                    # Xcode
                    build/
                    DerivedData/
                    *.xcuserstate
                    """
                    try content.write(to: ignoreURL, atomically: true, encoding: .utf8)
                }
            }
            return output
        }
        if ok {
            created = directory
            succeed(L10n.t("init.notice.done", "仓库已创建"), detail: directory.path)
            AppModel.shared.registerRepo(directory)
        }
    }
}

struct InitRepoView: View {
    @ObservedObject var session: InitSession

    var body: some View {
        DialogScaffold(icon: "plus.square.on.square",
                       title: L10n.t("window.init", "创建仓库"),
                       subtitle: session.directory?.lastPathComponent ?? L10n.t("init.subtitle.choose", "选择一个目录")) {
            VStack(alignment: .leading, spacing: 12) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                FormRow(label: L10n.t("init.field.directory", "目录")) {
                    HStack(spacing: 6) {
                        Text(session.directory?.path ?? L10n.t("init.field.noDirectory", "（未选择）"))
                            .font(TGType.font(10.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 360, alignment: .leading)
                        Button(L10n.t("init.action.browse", "浏览…")) { session.choose() }
                            .controlSize(.small)
                    }
                }
                FormRow(label: L10n.t("init.field.initialBranch", "初始分支")) {
                    TextField("main", text: $session.initialBranch)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                }
                FormRow(label: L10n.t("init.field.options", "选项")) {
                    Toggle(L10n.t("init.option.gitignore", "顺便生成 .gitignore（macOS / Xcode 常用项）"), isOn: $session.createGitignore)
                        .toggleStyle(.checkbox)
                }
                Text(L10n.t("init.hint", "如果目录里已经有 .git，这个操作会是空转——git 不会破坏现有仓库。"))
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
            if let created = session.created {
                Button(L10n.t("init.action.openRepo", "打开该仓库")) {
                    DialogRouter.shared.open(verb: .log, root: created)
                }
            }
            Button(L10n.t("common.create", "创建")) { Task { await session.run() } }
                .keyboardShortcut(.defaultAction)
                .disabled(session.directory == nil || session.busy)
            Button(session.created == nil ? L10n.t("common.cancel", "取消") : L10n.t("init.done", "完成")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 620, minHeight: 340)
    }
}
