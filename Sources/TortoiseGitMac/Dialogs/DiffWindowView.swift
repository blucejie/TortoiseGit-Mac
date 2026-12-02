import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 独立差异窗口：从右键菜单「与上一版本比较」等直接打开，不经过日志窗口。
///
/// `.diff` / `.diffPrevious` 走 TortoiseGitMerge 式双栏视图（`.merge`），
/// `.unified`（显示原始补丁）保留旧的单列视图（`.rawPatch`）。
@MainActor
final class DiffSession: ObservableObject {
    enum Style {
        /// 双栏对照（默认）
        case merge
        /// 原始补丁（统一格式单列）
        case rawPatch
    }

    let root: URL
    let relativePaths: [String]
    let style: Style
    @Published private(set) var diff: UnifiedDiff = .empty
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published var mode: Mode = .worktree
    let mergeState = DiffMergeState()

    enum Mode: String, CaseIterable, Identifiable {
        case worktree = "工作区 vs 上次提交"
        case staged = "暂存区 vs 上次提交"
        var id: String { rawValue }
    }

    private let repository: GitRepository
    /// 上次跑 git 时用的选项参数，用来判断选项变化要不要重跑 git
    private var lastGitArguments: [String] = []

    init(root: URL, repository: GitRepository, relativePaths: [String], style: Style = .merge) {
        self.root = root
        self.repository = repository
        self.relativePaths = relativePaths
        self.style = style
    }

    var title: String {
        if relativePaths.count == 1 { return relativePaths[0] }
        return "\(root.lastPathComponent)（\(relativePaths.count) 个文件）"
    }

    func load() async {
        isLoading = true
        errorText = nil
        // 双栏视图要铺满整个文件；「原始补丁」只要改动行，保持 -U3 的原生形态
        let contextLines = style == .merge
            ? GitRepository.fullContextLines
            : GitRepository.standardContextLines
        do {
            let gitMode: GitRepository.DiffMode = mode == .worktree ? .worktreeVsHead : .indexVsHead
            if relativePaths.count == 1 {
                let path = relativePaths[0]
                let absolute = root.appendingPathComponent(path).path
                let exists = FileManager.default.fileExists(atPath: absolute)
                if !exists && mode == .worktree {
                    diff = .empty
                    errorText = "文件已从磁盘删除，无法显示逐行差异"
                } else {
                    diff = try await repository.diff(mode: gitMode, path: path,
                                                     options: mergeState.options,
                                                     contextLines: contextLines)
                }
            } else {
                var merged: [FileDiff] = []
                var duration: TimeInterval = 0
                for path in relativePaths {
                    let part = try await repository.diff(mode: gitMode, path: path,
                                                         options: mergeState.options,
                                                         contextLines: contextLines)
                    merged.append(contentsOf: part.files)
                    duration += part.duration
                }
                diff = UnifiedDiff(files: merged, rawText: "", duration: duration)
            }
            mergeState.bindAndKeep(diff)
            lastGitArguments = mergeState.options.gitArguments
        } catch {
            errorText = String(describing: error)
        }
        isLoading = false
    }

    /// 工具栏选项变化：git 参数变了就重跑 git，否则只重算词级高亮。
    func optionsChanged(_ options: DiffOptions) {
        if options.gitArguments != lastGitArguments {
            Task { await load() }
        } else {
            mergeState.rebindInline()
        }
    }
}

struct DiffWindowView: View {
    @ObservedObject var session: DiffSession
    @ObservedObject var mergeState: DiffMergeState
    @Environment(\.dismiss) private var dismiss

    init(session: DiffSession) {
        self.session = session
        self.mergeState = session.mergeState
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(.secondary)
                Text(session.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Picker("", selection: $session.mode) {
                    ForEach(DiffSession.Mode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
                .onChange(of: session.mode) { _, _ in
                    Task { await session.load() }
                }

                if session.style == .merge {
                    DiffToolbarView(state: mergeState) { options in
                        session.optionsChanged(options)
                    }
                }

                if session.isLoading {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            Divider()

            if let errorText = session.errorText {
                VStack(spacing: 6) {
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button("重试") { Task { await session.load() } }
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                mainContent
            }

            Divider()

            HStack {
                if !session.diff.files.isEmpty {
                    Text("+\(session.diff.totalAdded)  −\(session.diff.totalDeleted)  ·  \(session.diff.files.count) 个文件")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if session.style == .merge && !mergeState.sideBySide.isEmpty {
                    Text("差异 \(mergeState.positionText)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.bar)
        }
        .frame(minWidth: 820, minHeight: 560)
        .task { await session.load() }
    }

    @ViewBuilder
    private var mainContent: some View {
        if session.style == .rawPatch {
            // 「显示原始补丁」：保留旧的单列统一格式渲染
            DiffRenderedView(diff: session.diff,
                             emptyText: session.isLoading ? "读取中…" : "没有差异")
        } else if session.mergeState.sideBySide.files.count > 1 {
            // 多文件：左侧文件列表 + 右侧双栏（TortoiseGitMerge 布局）
            HSplitView {
                DiffFileListView(files: session.mergeState.sideBySide.files,
                                  selectedID: Binding(
                                      get: { session.mergeState.selectedFileID },
                                      set: { session.mergeState.selectedFileID = $0 }))
                    .frame(minWidth: 160, idealWidth: 220, maxWidth: 420, maxHeight: .infinity)

                DiffMergeView(state: mergeState,
                              emptyText: session.isLoading ? "读取中…" : "没有差异",
                              isLoading: session.isLoading)
            }
        } else {
            DiffMergeView(state: mergeState,
                          emptyText: session.isLoading ? "读取中…" : "没有差异",
                          isLoading: session.isLoading)
        }
    }
}

/// 未实现功能的占位窗口。
///
/// 刻意做成"说清楚为什么没有"而不是弹一个空白框：
/// 用户从 TortoiseGit 迁移过来，看到某个菜单项缺失时最需要知道的是"替代做法是什么"。
struct UnavailableFeatureView: View {
    let verb: TGVerb
    let root: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "hammer")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text("「\(FeatureNaming.chinese(verb))」尚未实现")
                .font(.system(size: 13, weight: .semibold))
            if let note = FeatureNaming.note(verb) {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 30)
            }
            if let root {
                Text(root.path)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .padding(.horizontal, 20)
            }
            Button("知道了") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .frame(width: 420, height: 230)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

enum FeatureNaming {
    static func chinese(_ verb: TGVerb) -> String {
        switch verb {
        case .log: return "日志"
        case .diff, .diffPrevious, .unified: return "差异"
        case .blame: return "追溯（Blame）"
        case .revisionGraph: return "版本图"
        case .repoBrowser: return "仓库浏览器"
        case .properties: return "属性"
        case .reflog: return "引用日志"
        case .commit: return "提交"
        case .add: return "添加"
        case .revert: return "还原"
        case .resolve: return "解决冲突"
        case .clean: return "清理"
        case .rename: return "重命名"
        case .delete: return "删除"
        case .ignore: return "忽略"
        case .pull: return "拉取"
        case .push: return "推送"
        case .fetch: return "取回"
        case .sync: return "同步"
        case .switchTo: return "切换分支"
        case .branch: return "创建分支"
        case .merge: return "合并"
        case .rebase: return "变基"
        case .tag: return "打标签"
        case .stash: return "贮藏"
        case .submodule: return "子模块"
        case .createPatch: return "创建补丁"
        case .applyPatch: return "应用补丁"
        case .export: return "导出"
        case .clone: return "克隆"
        case .initRepo: return "创建仓库"
        case .addRepo: return "添加仓库"
        case .removeRepo: return "移除仓库"
        case .terminal: return "终端"
        case .refresh: return "刷新"
        case .settings: return "设置"
        case .help: return "帮助"
        case .about: return "关于"
        case .selfCheck: return "自检"
        }
    }

    static func note(_ verb: TGVerb) -> String? {
        switch verb {
        case .blame:
            return "在原生界面里显示逐行作者需要自绘代码视图。当前可先用终端执行 git blame。"
        case .revisionGraph:
            return "需要绘制提交图谱，工作量较大，安排在后续版本。日志窗口已能看合并关系。"
        case .rebase, .merge:
            return "交互式变基依赖终端交互，会用独立的逐步向导实现，而不是直接透传。"
        case .createPatch, .applyPatch:
            return "补丁流程将复用文件选择窗口，当前可先用终端 git format-patch / git am。"
        default:
            return nil
        }
    }
}
