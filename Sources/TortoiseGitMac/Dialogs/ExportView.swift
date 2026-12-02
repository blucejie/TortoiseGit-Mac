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
            notice = Message(text: "读取引用失败", detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func export(to destination: URL) async {
        let revision = revision.trimmingCharacters(in: .whitespaces)
        guard !revision.isEmpty else {
            notice = Message(text: "请填写要导出的版本", isError: true)
            return
        }
        let ok = await perform("导出 \(revision) 为 \(format.label)") {
            let result = try await self.repository.exportArchive(revision: revision, to: destination, format: self.format)
            let output = result.stdoutText + result.stderr
            if result.exitCode != 0 { throw GitError.nonZeroExit(result.exitCode, output) }
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.intValue ?? 0
            return "已写入 \(GitRepository.byteText(Int64(size)))\n\(destination.path)"
        }
        if ok {
            succeed("导出完成", detail: destination.path)
            revealInFinder(destination.path)
        }
    }
}

struct ExportView: View {
    @ObservedObject var session: ExportSession

    var body: some View {
        DialogScaffold(icon: "square.and.arrow.up",
                       title: "导出 — \(session.root.lastPathComponent)",
                       subtitle: "把某个版本的完整文件树打包") {
            VStack(alignment: .leading, spacing: 12) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                FormRow(label: "版本") {
                    HStack(spacing: 6) {
                        TextField("分支、标签或提交号", text: $session.revision)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                        Menu("选择") {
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
                FormRow(label: "格式") {
                    Picker("", selection: $session.format) {
                        Text("ZIP 压缩包").tag(GitRepository.ExportFormat.zip)
                        Text("TAR 归档").tag(GitRepository.ExportFormat.tar)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }
                Text("导出的是该版本里被 git 跟踪的文件，未提交的改动不会包含在内。")
                    .font(.system(size: 10))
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
            Button("导出…") { chooseDestination() }
                .keyboardShortcut(.defaultAction)
                .disabled(session.busy)
            Button("关闭") { DialogClose.current() }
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
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await session.export(to: url) }
    }
}
