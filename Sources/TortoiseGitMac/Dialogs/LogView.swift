import SwiftUI
import TGitKit

/// 日志窗口的视图模型：分页拉取提交、选中后取文件列表与补丁。
@MainActor
final class LogSession: ObservableObject {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var commits: [CommitEntry] = []
    @Published private(set) var hasMore = false
    @Published var selectedHash: String?
    @Published private(set) var changes: [CommitFileChange] = []
    @Published var selectedPath: String?
    @Published private(set) var diff: UnifiedDiff = .empty
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published var filter = ""
    @Published var pathFilter: String?

    private let pageSize = 200
    private var loadTask: Task<Void, Never>?

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    var visibleCommits: [CommitEntry] {
        let keyword = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !keyword.isEmpty else { return commits }
        return commits.filter {
            $0.subject.lowercased().contains(keyword)
                || $0.authorName.lowercased().contains(keyword)
                || $0.hash.hasPrefix(keyword)
                || $0.refs.contains { $0.lowercased().contains(keyword) }
        }
    }

    var selectedCommit: CommitEntry? {
        commits.first { $0.hash == selectedHash }
    }

    func reload() async {
        isLoading = true
        errorText = nil
        do {
            let page = try await repository.log(limit: pageSize, skip: 0, path: pathFilter)
            commits = page.commits
            hasMore = page.hasMore
            if let first = commits.first, selectedHash == nil {
                await select(commit: first)
            }
        } catch {
            errorText = String(describing: error)
        }
        isLoading = false
    }

    func loadMoreIfNeeded(current: CommitEntry) async {
        guard hasMore, !isLoading else { return }
        // 距离末尾 20 条时预取下一页
        guard let index = commits.firstIndex(where: { $0.hash == current.hash }),
              index >= commits.count - 20 else { return }
        isLoading = true
        do {
            let page = try await repository.log(limit: pageSize, skip: commits.count, path: pathFilter)
            let known = Set(commits.map(\.hash))
            commits.append(contentsOf: page.commits.filter { !known.contains($0.hash) })
            hasMore = page.hasMore
        } catch {
            errorText = String(describing: error)
        }
        isLoading = false
    }

    func select(commit: CommitEntry) async {
        guard selectedHash != commit.hash else { return }
        selectedHash = commit.hash
        changes = []
        diff = .empty
        selectedPath = nil
        do {
            let files = try await repository.files(inCommit: commit.hash)
            changes = files
            if let first = files.first {
                await select(file: first, in: commit.hash)
            }
        } catch {
            errorText = String(describing: error)
        }
    }

    func select(file: CommitFileChange, in hash: String) async {
        selectedPath = file.path
        loadTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await repository.diff(mode: .commitFile(hash, file.path))
                guard !Task.isCancelled else { return }
                diff = result
            } catch {
                guard !Task.isCancelled else { return }
                diff = .empty
                errorText = String(describing: error)
            }
        }
        loadTask = task
    }
}

struct LogView: View {
    @ObservedObject var session: LogSession

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                commitList
                    .frame(minWidth: 320, idealWidth: 400)
                detailPane
                    .frame(minWidth: 420)
            }
        }
        .frame(minWidth: 980, minHeight: 600)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await session.reload() }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await session.reload() }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .disabled(session.isLoading)

            TextField("过滤提交信息 / 作者 / 哈希", text: $session.filter)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)

            if let pathFilter = session.pathFilter {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 10))
                    Text((pathFilter as NSString).lastPathComponent)
                        .font(.system(size: 10.5))
                    Button {
                        session.pathFilter = nil
                        Task { await session.reload() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 9))
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            }

            Spacer()

            if session.isLoading {
                ProgressView().controlSize(.small)
            }
            Text("\(session.commits.count) 个提交")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var commitList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let errorText = session.errorText, session.commits.isEmpty {
                    EmptyStateView(text: "读取日志失败",
                                   systemImage: "exclamationmark.triangle",
                                   detail: errorText)
                        .frame(height: 200)
                }
                ForEach(session.visibleCommits) { commit in
                    CommitRow(commit: commit,
                              isSelected: session.selectedHash == commit.hash,
                              isMergeChild: commit.isMerge)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            Task { await session.select(commit: commit) }
                        }
                        .task {
                            await session.loadMoreIfNeeded(current: commit)
                        }
                    Divider().opacity(0.4)
                }
                if session.hasMore {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("载入更多…").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 10)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var detailPane: some View {
        VSplitView {
            commitInfo
                .frame(minHeight: 110, idealHeight: 150)
            HSplitView {
                changedFiles
                    .frame(minWidth: 200, idealWidth: 240)
                DiffRenderedView(diff: session.diff,
                                 showsFileHeaders: false,
                                 emptyText: session.selectedPath == nil ? "选择文件查看补丁" : "没有可显示的差异")
                    .frame(minWidth: 280)
            }
        }
    }

    @ViewBuilder
    private var commitInfo: some View {
        if let commit = session.selectedCommit {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: commit.isMerge ? "arrow.triangle.merge" : "circle.fill")
                        .font(.system(size: commit.isMerge ? 11 : 7))
                        .foregroundStyle(commit.isMerge ? Color(red: 0.45, green: 0.28, blue: 0.62) : .secondary)
                        .padding(.top, 3)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(commit.subject)
                            .font(.system(size: 13, weight: .semibold))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)

                        if !commit.body.isEmpty {
                            Text(commit.body)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .lineLimit(6)
                        }
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    Label(commit.authorName, systemImage: "person")
                    Label(DateFormat.absolute(commit.authorDate), systemImage: "clock")
                    Label(commit.displayHash, systemImage: "number")
                    if commit.parents.count > 1 {
                        Label("合并 \(commit.parents.count) 个父提交", systemImage: "arrow.triangle.branch")
                    }
                    Spacer()
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)

                if !commit.refs.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(commit.refs, id: \.self) { ref in
                            Text(ref)
                                .font(.system(size: 9.5, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(refColor(ref).opacity(0.16)))
                                .foregroundStyle(refColor(ref))
                        }
                        Spacer()
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor))
        } else {
            EmptyStateView(text: "未选择提交", systemImage: "clock")
        }
    }

    private var changedFiles: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text("变更文件")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("(\(session.changes.count))")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(session.changes) { change in
                        HStack(spacing: 6) {
                            Text(badgeLetter(change.change))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(badgeColor(change.change))
                                .frame(width: 12)
                            Text((change.path as NSString).lastPathComponent)
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(session.selectedPath == change.path
                                    ? Color.accentColor.opacity(0.16) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let hash = session.selectedHash {
                                Task { await session.select(file: change, in: hash) }
                            }
                        }
                        .help(change.path)
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private func badgeLetter(_ change: CommitFileChange.Change) -> String {
        switch change {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .typeChanged: return "T"
        }
    }

    private func badgeColor(_ change: CommitFileChange.Change) -> Color {
        switch change {
        case .added: return Color(red: 0.11, green: 0.55, blue: 0.24)
        case .deleted: return Color(red: 0.72, green: 0.16, blue: 0.19)
        case .renamed, .copied: return Color(red: 0.16, green: 0.40, blue: 0.68)
        default: return Color(red: 0.80, green: 0.48, blue: 0.10)
        }
    }

    private func refColor(_ ref: String) -> Color {
        if ref.hasPrefix("HEAD") { return Color(red: 0.72, green: 0.16, blue: 0.19) }
        if ref.hasPrefix("tag:") { return Color(red: 0.80, green: 0.48, blue: 0.10) }
        if ref.contains("/") { return Color(red: 0.16, green: 0.40, blue: 0.68) }
        return Color(red: 0.11, green: 0.55, blue: 0.24)
    }
}

private struct CommitRow: View {
    let commit: CommitEntry
    let isSelected: Bool
    let isMergeChild: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            VStack(spacing: 0) {
                Image(systemName: isMergeChild ? "arrow.triangle.merge" : "circle.fill")
                    .font(.system(size: isMergeChild ? 10 : 6))
                    .foregroundStyle(isMergeChild
                                     ? Color(red: 0.45, green: 0.28, blue: 0.62)
                                     : Color.secondary.opacity(0.6))
                    .frame(height: 14)
                Rectangle()
                    .fill(Color.secondary.opacity(0.16))
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
            }
            .frame(width: 12)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    ForEach(commit.refs.prefix(3), id: \.self) { ref in
                        Text(ref)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(refColor(ref).opacity(0.18)))
                            .foregroundStyle(refColor(ref))
                            .lineLimit(1)
                    }
                    Text(commit.subject)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    Text(commit.displayHash)
                        .font(.system(size: 9.5, design: .monospaced))
                    Text(commit.authorName)
                        .font(.system(size: 9.5))
                        .lineLimit(1)
                    Text(DateFormat.relative(commit.authorDate))
                        .font(.system(size: 9.5))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
    }

    private func refColor(_ ref: String) -> Color {
        if ref.hasPrefix("HEAD") { return Color(red: 0.72, green: 0.16, blue: 0.19) }
        if ref.hasPrefix("tag:") { return Color(red: 0.80, green: 0.48, blue: 0.10) }
        if ref.contains("/") { return Color(red: 0.16, green: 0.40, blue: 0.68) }
        return Color(red: 0.11, green: 0.55, blue: 0.24)
    }
}

enum DateFormat {
    static func relative(_ date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60 { return "刚刚" }
        if interval < 3600 { return "\(Int(interval / 60)) 分钟前" }
        if interval < 86_400 { return "\(Int(interval / 3600)) 小时前" }
        if interval < 86_400 * 30 { return "\(Int(interval / 86_400)) 天前" }
        return absolute(date)
    }

    static func absolute(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
