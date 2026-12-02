import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class GraphSession: ObservableObject {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var rows: [GraphRow] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var detail: UnifiedDiff = .empty
    @Published private(set) var detailLoading = false
    @Published var selected: CommitEntry?
    @Published var filter = ""
    @Published private(set) var hasMore = false
    @Published private(set) var selectedFiles: [CommitFileChange] = []
    let mergeState = DiffMergeState()

    private var loadTask: Task<Void, Never>?

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var width: CGFloat {
        CGFloat(max(rows.map(\.laneCount).max() ?? 1, 1)) * 12 + 10
    }

    var filteredRows: [GraphRow] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return rows }
        return rows.filter {
            $0.commit.subject.lowercased().contains(needle)
                || $0.commit.authorName.lowercased().contains(needle)
                || $0.commit.shortHash.hasPrefix(needle)
        }
    }

    func load() async {
        isLoading = true
        errorText = nil
        do {
            let page = try await repository.log(limit: 400)
            rows = CommitGraph.build(page.commits)
            hasMore = page.hasMore
            if selected == nil, let first = page.commits.first {
                select(first)
            }
        } catch {
            errorText = (error as? GitError)?.description ?? String(describing: error)
        }
        isLoading = false
    }

    func select(_ commit: CommitEntry) {
        selected = commit
        detailLoading = true
        detail = .empty
        selectedFiles = []
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            async let diff = try? self.repository.diff(mode: .commit(commit.hash),
                                                       options: self.mergeState.options)
            async let files = try? self.repository.files(inCommit: commit.hash)
            let (d, f) = await (diff, files)
            guard !Task.isCancelled else { return }
            self.detail = d ?? .empty
            self.mergeState.bindAndKeep(d ?? .empty)
            self.selectedFiles = f ?? []
            self.detailLoading = false
        }
    }

    /// 工具栏选项变化：git 参数变了就重新加载当前提交，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        guard let commit = selected else { return }
        Task {
            detailLoading = true
            let diff = try? await repository.diff(mode: .commit(commit.hash), options: options)
            detail = diff ?? .empty
            mergeState.bindAndKeep(diff ?? .empty)
            detailLoading = false
        }
    }

    /// 把 `%D` 的装饰串拆成可点的徽标（HEAD -> main, tag: v1.0, origin/main）。
    func decorations(_ commit: CommitEntry) -> [(text: String, isHead: Bool)] {
        guard !commit.refsRaw.isEmpty else { return [] }
        return commit.refsRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { raw in
                var text = raw
                var isHead = false
                if text.hasPrefix("HEAD -> ") {
                    text = String(text.dropFirst("HEAD -> ".count))
                    isHead = true
                } else if text == "HEAD" {
                    isHead = true
                }
                if text.hasPrefix("tag: ") { text = String(text.dropFirst(5)) }
                return (text, isHead)
            }
    }
}

struct GraphView: View {
    @ObservedObject var session: GraphSession

    var body: some View {
        DialogScaffold(icon: "point.topleft.down.curvedto.point.bottomright.up",
                       title: "版本图 — \(session.root.lastPathComponent)",
                       subtitle: session.rows.isEmpty ? "读取中…" : "\(session.rows.count) 个提交") {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    searchBar
                    Divider()
                    if let error = session.errorText {
                        EmptyHint(icon: "exclamationmark.triangle", text: "读取历史失败", detail: error)
                    } else {
                        commitList
                    }
                }
                .frame(width: 470)

                Divider()

                detailPane
            }
        } footer: {
            if session.hasMore {
                Text("仅显示最近 400 个提交")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if session.isLoading { ProgressView().controlSize(.small) }
            Button("关闭") { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 1060, minHeight: 640)
        .task { await session.load() }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            TextField("搜索提交信息、作者或哈希", text: $session.filter)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
            if !session.filter.isEmpty {
                Button {
                    session.filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var commitList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.filteredRows) { row in
                    commitRow(row)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func commitRow(_ row: GraphRow) -> some View {
        let isSelected = session.selected?.hash == row.commit.hash
        return HStack(spacing: 6) {
            GraphCell(row: row)
                .frame(width: session.width, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.commit.subject)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    ForEach(Array(session.decorations(row.commit).enumerated()), id: \.offset) { _, tag in
                        Text(tag.text)
                            .font(.system(size: 8.5, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(tag.isHead ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(tag.isHead ? Color.accentColor : Color.secondary)
                    }
                    Spacer(minLength: 0)
                }
                Text("\(row.commit.authorName) · \(row.commit.shortHash) · \(BlameView.relative(row.commit.committerDate))")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(height: 34)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { session.select(row.commit) }
        .contextMenu {
            Button("复制提交号") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.commit.hash, forType: .string)
            }
            Button("复制提交信息") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.commit.subject, forType: .string)
            }
            Divider()
            Button("查看该提交的日志") {
                DialogRouter.shared.open(verb: .log, root: session.root)
            }
            Button("拣选到当前分支…") {
                Task {
                    let repo = GitService.repository(at: session.root)
                    _ = try? await repo?.cherryPick(row.commit.hash)
                }
            }
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            if let commit = session.selected {
                VStack(alignment: .leading, spacing: 4) {
                    Text(commit.subject)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(2)
                    Text("\(commit.authorName) <\(commit.authorEmail)>")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text("\(commit.shortHash) · \(Self.dateText(commit.committerDate))"
                         + (commit.parents.count > 1 ? " · 合并提交（\(commit.parents.count) 个父提交）" : ""))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    if !commit.body.isEmpty {
                        Text(commit.body)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                    if !session.selectedFiles.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(session.selectedFiles) { file in
                                    Text("\(file.change.rawValue) \(file.path)")
                                        .font(.system(size: 9, design: .monospaced))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.10),
                                                    in: RoundedRectangle(cornerRadius: 3))
                                }
                            }
                        }
                        .frame(height: 16)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                Divider()
            }

            if session.detailLoading {
                VStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("读取差异…").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MultiFileMergeDiffView(state: session.mergeState,
                                       emptyText: session.selected == nil ? "选择左侧的提交" : "该提交没有可显示的差异",
                                       onChange: { session.optionsChanged($0) })
            }
        }
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

/// 泳道图形单元格。
///
/// 用 Canvas 而不是嵌套 ForEach 叠矩形：一屏能画几百行，
/// 每行 3~5 条竖线用 SwiftUI 视图拼会明显拖慢滚动。
struct GraphCell: View {
    let row: GraphRow

    var body: some View {
        Canvas { context, size in
            let laneWidth: CGFloat = 12
            let midY = size.height / 2
            let x: (Int) -> CGFloat = { CGFloat($0) * laneWidth + laneWidth / 2 + 2 }

            func color(_ lane: Int) -> Color {
                let c = CommitGraph.color(for: lane)
                return Color(red: c.r, green: c.g, blue: c.b)
            }

            // 上半段：本行之前存在的泳道
            for lane in row.lanesBefore.indices {
                let continues = lane < row.lanesAfter.count && row.lanesAfter[lane] == row.lanesBefore[lane]
                var path = Path()
                path.move(to: CGPoint(x: x(lane), y: 0))
                path.addLine(to: CGPoint(x: x(lane), y: continues ? size.height : midY))
                context.stroke(path, with: .color(color(lane)), lineWidth: 1.6)
            }

            // 下半段：本行之后继续的泳道
            for lane in row.lanesAfter.indices {
                let continues = lane < row.lanesBefore.count && row.lanesBefore[lane] == row.lanesAfter[lane]
                guard !continues else { continue }
                var path = Path()
                path.move(to: CGPoint(x: x(lane), y: midY))
                path.addLine(to: CGPoint(x: x(lane), y: size.height))
                context.stroke(path, with: .color(color(lane)), lineWidth: 1.6)
            }

            // 分叉线：点 → 各父提交所在泳道
            for parentLane in row.parentLanes where parentLane != row.lane {
                var path = Path()
                path.move(to: CGPoint(x: x(row.lane), y: midY))
                path.addCurve(to: CGPoint(x: x(parentLane), y: size.height),
                              control1: CGPoint(x: x(row.lane), y: midY + 8),
                              control2: CGPoint(x: x(parentLane), y: size.height - 8))
                context.stroke(path, with: .color(color(parentLane)), lineWidth: 1.4)
            }

            // 提交点
            let dot = CGRect(x: x(row.lane) - 3, y: midY - 3, width: 6, height: 6)
            context.fill(Path(ellipseIn: dot), with: .color(color(row.lane)))
            context.stroke(Path(ellipseIn: dot.insetBy(dx: -1.2, dy: -1.2)),
                           with: .color(Color(nsColor: .textBackgroundColor)), lineWidth: 1.2)
        }
    }
}
