import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class ExportSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var refs: [String] = []
    @Published var revision = "HEAD"
    @Published var format: GitRepository.ExportFormat = .zip
    @Published private(set) var isLoading = false

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    func load() async {
        isLoading = true
        do {
            let branches = try await repository.branchesDetailed()
            let tags = try await repository.tagsDetailed()
            refs = branches.map(\.name) + tags.map(\.name)
        } catch {
            notice = Message(text: L10n.t("export.error.loadRefs", "读取引用失败"), detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func export(to destination: URL) async {
        let revision = revision.trimmingCharacters(in: .whitespaces)
        guard !revision.isEmpty else {
            notice = Message(text: L10n.t("export.error.revisionRequired", "请填写要导出的版本"), isError: true)
            return
        }
        let ok = await perform(L10n.t("export.action.export", "导出 %@ 为 %@", [revision, format.label])) {
            let result = try await self.repository.exportArchive(revision: revision, to: destination, format: self.format)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.intValue ?? 0
            return L10n.t("export.notice.written", "已写入 %@\n%@", [GitRepository.byteText(Int64(size)), destination.path])
        }
        if ok {
            succeed(L10n.t("export.notice.done", "导出完成"), detail: destination.path)
            revealInFinder(destination.path)
        }
    }
}

struct ExportView: View {
    @ObservedObject var session: ExportSession

    var body: some View {
        DialogScaffold(icon: "square.and.arrow.up",
                       title: L10n.t("export.title", "导出 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("export.subtitle", "把某个版本的完整文件树打包")) {
            VStack(alignment: .leading, spacing: 12) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                FormRow(label: L10n.t("export.field.revision", "版本")) {
                    HStack(spacing: 6) {
                        TextField(L10n.t("export.field.revisionPlaceholder", "分支、标签或提交号"), text: $session.revision)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                        Menu(L10n.t("export.menu.choose", "选择")) {
                            Button("HEAD") { session.revision = "HEAD" }
                            Divider()
                            ForEach(session.refs, id: \.self) { ref in
                                Button(ref) { session.revision = ref }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 60)
                    }
                }
                FormRow(label: L10n.t("export.field.format", "格式")) {
                    Picker("", selection: $session.format) {
                        Text(L10n.t("export.format.zip", "ZIP 压缩包")).tag(GitRepository.ExportFormat.zip)
                        Text(L10n.t("export.format.tar", "TAR 归档")).tag(GitRepository.ExportFormat.tar)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }
                Text(L10n.t("export.hint", "导出的是该版本里被 git 跟踪的文件，未提交的改动不会包含在内。"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 100)
                if !session.output.isEmpty {
                    CommandConsole(lines: session.output, height: 80)
                        .padding(.leading, 100)
                }
                Spacer()
            }
            .padding(.vertical, 14)
            .padding(.trailing, 14)
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("export.action.exportDot", "导出…")) { chooseDestination() }
                .keyboardShortcut(.defaultAction)
                .disabled(session.busy)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 640, minHeight: 380)
        .task { await session.load() }
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let suffix = session.format.rawValue
        // 从日志的「导出此版本」进来时 revision 是 40 位提交号，整串塞进文件名太长；
        // 纯 hash 只取前 8 位，分支名 / 标签名原样保留（只把 / 换掉）。
        let revision = session.revision.trimmingCharacters(in: .whitespaces)
        let isHash = revision.range(of: "^[0-9a-f]{12,40}$", options: .regularExpression) != nil
        let label = isHash ? String(revision.prefix(8))
                           : revision.replacingOccurrences(of: "/", with: "-")
        panel.nameFieldStringValue = "\(session.root.lastPathComponent)-\(label).\(suffix)"
        panel.prompt = L10n.t("verb.export", "导出")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await session.export(to: url) }
    }
}
