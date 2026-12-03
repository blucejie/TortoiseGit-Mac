import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// Blame 窗口的视图模型。
@MainActor
final class BlameSession: ObservableObject {
    let root: URL
    let path: String
    @Published private(set) var lines: [BlameLine] = []
    @Published private(set) var summary: BlameSummary = BlameSummary.make(from: [])
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var revisionLabel = "工作区"
    @Published var filter = ""
    @Published var selectedLine: BlameLine?

    private let repository: GitRepository
    private var revision: String?

    init(root: URL, repository: GitRepository, path: String, revision: String? = nil) {
        self.root = root
        self.repository = repository
        self.path = path
        self.revision = revision
        self.revisionLabel = revision ?? "工作区"
    }

    var displayName: String { (path as NSString).lastPathComponent }

    var filtered: [BlameLine] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return lines }
        return lines.filter {
            $0.author.lowercased().contains(needle)
                || $0.content.lowercased().contains(needle)
                || $0.shortSha.hasPrefix(needle)
        }
    }

    func load() async {
        isLoading = true
        errorText = nil
        do {
            let result = try await repository.blame(path: path, revision: revision)
            lines = result
            summary = .make(from: result)
            if result.isEmpty {
                errorText = "这个文件还没有逐行归属信息（可能尚未提交）"
            }
        } catch {
            errorText = (error as? GitError)?.description ?? String(describing: error)
        }
        isLoading = false
    }

    /// 作者色的稳定映射：同名同色，且不受行序影响。
    func color(for author: String) -> Color {
        var hash: UInt64 = 5381
        for byte in author.utf8 { hash = (hash &* 33) &+ UInt64(byte) }
        let lane = Int(hash % UInt64(CommitGraph.palette.count))
        let c = CommitGraph.palette[lane]
        return Palette.lane(c.r, c.g, c.b)
    }

    func showCommit(_ line: BlameLine) {
        guard !line.isUncommitted else { return }
        DialogRouter.shared.open(verb: .log, root: root, paths: [])
    }

    func copyLine(_ line: BlameLine) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(line.content, forType: .string)
    }
}

struct BlameView: View {
    @ObservedObject var session: BlameSession

    var body: some View {
        DialogScaffold(icon: "text.magnifyingglass",
                       title: "逐行归属 — \(session.displayName)",
                       subtitle: summaryText) {
            VStack(spacing: 0) {
                toolbar
                Divider()
                if let error = session.errorText, session.lines.isEmpty {
                    EmptyHint(icon: "questionmark.text.page", text: error,
                              detail: "可以先用「提交」把这个文件纳入版本控制")
                } else {
                    lineList
                }
                if let error = session.errorText, !session.lines.isEmpty {
                    Text(error)
                        .font(TGType.font(10))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
            }
        } footer: {
            Text("\(session.lines.count) 行 · \(session.summary.authors.count) 位作者")
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
            if let selected = session.selectedLine {
                Text("第 \(selected.id) 行 · \(selected.shortSha)")
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if session.isLoading { ProgressView().controlSize(.small) }
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 820, minHeight: 560)
        .task { await session.load() }
    }

    private var summaryText: String {
        guard !session.lines.isEmpty else { return "读取中…" }
        var parts = ["\(session.lines.count) 行"]
        if let top = session.summary.authors.first {
            parts.append("主要作者 \(top.name) \(top.count) 行")
        }
        if let latest = session.summary.latest {
            parts.append("最近修改 \(Self.relative(latest))")
        }
        if session.summary.uncommittedLines > 0 {
            parts.append("\(session.summary.uncommittedLines) 行未提交")
        }
        return parts.joined(separator: " · ")
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            TextField("按作者、内容或提交号过滤", text: $session.filter)
                .textFieldStyle(.plain)
                .font(TGType.font(11))
                .frame(width: 220)
            if !session.filter.isEmpty {
                Button {
                    session.filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(TGType.font(10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("清除过滤条件")
                .accessibilityLabel("清除过滤条件")
            }
            Spacer()
            Text(session.revisionLabel)
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
            Button("在编辑器中打开") {
                NSWorkspace.shared.open(session.root.appendingPathComponent(session.path))
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var lineList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(session.filtered) { line in
                    row(line)
                    Divider().opacity(0.25)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ line: BlameLine) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text("\(line.id)")
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 46, alignment: .trailing)
                .padding(.trailing, 6)

            Rectangle()
                .fill(line.isUncommitted ? Color.orange : session.color(for: line.author))
                .frame(width: 3)
                .padding(.trailing, 6)

            VStack(alignment: .leading, spacing: 1) {
                Text(line.isUncommitted ? "未提交" : line.author)
                    .font(TGType.font(9.5, weight: .medium))
                    .foregroundStyle(line.isUncommitted ? Color.orange : session.color(for: line.author))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text(line.isUncommitted ? "—" : line.shortSha)
                    .font(TGType.font(8.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(width: 108, alignment: .leading)

            // 一行一条，不折行：折行会让行号与内容错位，
            // 而且 fixedSize(vertical:) 在滚动列表里会把左侧固定列挤扁。
            Text(line.content.isEmpty ? " " : line.content)
                .font(TGType.font(11.5, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 30)
        .padding(.vertical, 2)
        .background(session.selectedLine?.id == line.id ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.selectedLine = line }
        .contextMenu {
            Button("复制这一行") { session.copyLine(line) }
            if !line.isUncommitted {
                Button("显示提交 \(line.shortSha) 的差异") { session.showCommit(line) }
                Button("复制提交号") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(line.sha, forType: .string)
                }
            }
        }
    }

    static func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
