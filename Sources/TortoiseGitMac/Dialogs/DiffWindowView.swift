import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 独立差异窗口：三种比较目标共用（工作区↔HEAD / 工作区↔上一版本 / 提交↔工作区）。
///
/// 会话模型见 `DiffSession`；本视图只负责布局与工具栏。
struct DiffWindowView: View {
    @ObservedObject var session: DiffSession
    @ObservedObject var mergeState: DiffMergeState
    /// 单独观察：合并面板的展开/收起只会重画用到它的那几处，
    /// 不会把整棵差异视图卷进来（否则每点一个冲突块都要重建整个双栏）
    @ObservedObject var mergePane: DiffMergePane
    @Environment(\.dismiss) private var dismiss
    @Environment(\.undoManager) private var undoManager

    init(session: DiffSession) {
        self.session = session
        self.mergeState = session.mergeState
        self.mergePane = session.mergePane
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(.secondary)
                Text(session.title)
                    .font(TGType.font(11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(session.title)

                Spacer()

                if session.isLoading {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 7)
            .padding(.bottom, session.style == .merge ? 3 : 7)

            // 选项单独一行：模式选择器 + 视图开关加起来比窗口还宽，
            // 挤在一行里文件名会被压成「app.t…EAD)」这种读不出东西的样子。
            if session.style == .merge {
                HStack(spacing: 8) {
                    // 「暂存区 vs HEAD」只对工作区比较有意义，其余目标左侧是固定版本
                    if session.showsModePicker {
                        Picker("", selection: $session.mode) {
                            ForEach(DiffSession.Mode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 236)
                        .onChange(of: session.mode) { _, _ in
                            Task { await session.load() }
                        }
                    }

                    DiffToolbarView(state: mergeState,
                                    onChange: { options in session.optionsChanged(options) },
                                    editing: editingControls)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }

            Divider()

            if let errorText = session.errorText {
                VStack(spacing: 6) {
                    Text(errorText)
                        .font(TGType.font(11))
                        .foregroundStyle(.secondary)
                    Button(L10n.t("diff.error.retry", "重试")) { Task { await session.load() } }
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                if let notice = session.noticeText {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                        Text(notice)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color(nsColor: .controlBackgroundColor))
                    Divider()
                }
                mainContent
            }

            Divider()

            HStack {
                if mergeState.currentFileIsBinary {
                    // 二进制文件没有行数增减与「第几块」，底部改报字节数与差异数
                    Text((mergeState.binaryDiff?.shortSummary ?? L10n.t("diff.footer.binary", "二进制"))
                         + (session.diff.files.count > 1
                            ? L10n.t("diff.footer.fileCount", "  ·  %d 个文件", [session.diff.files.count])
                            : ""))
                        .font(TGType.font(10, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    if !session.diff.files.isEmpty {
                        Text(L10n.t("diff.footer.summary", "+%d  −%d  ·  %d 个文件",
                                    [session.diff.totalAdded, session.diff.totalDeleted, session.diff.files.count]))
                            .font(TGType.font(10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if session.style == .merge && !mergeState.sideBySide.isEmpty {
                        Text(L10n.t("diff.footer.position", "差异 %@", [mergeState.positionText]))
                            .font(TGType.font(10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                if session.hasUnsavedChanges {
                    Text(L10n.t("diff.footer.unsaved", "● 未保存"))
                        .font(TGType.font(10, weight: .medium))
                        .foregroundStyle(.orange)
                }
                if let notice = session.editingNotice {
                    Text(notice)
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()

                if session.style == .merge && session.canEditCurrentFile {
                    // 块操作在 TortoiseGit 里只有右键一条路，用鼠标未必找得到；
                    // 这里再给一个底部菜单，作用的永远是「当前块」（左缘有高亮条的那块）。
                    blockMenu
                }

                if mergePane.canShow {
                    Button {
                        mergePane.toggleVisibility()
                    } label: {
                        Label(L10n.t("diff.footer.mergeResult", "合并结果"), systemImage: "arrow.triangle.merge")
                    }
                    .tint(mergePane.isVisible ? .accentColor : .secondary)
                    .help(L10n.t("diff.footer.mergeResult.help",
                                 "在窗口下半部分按冲突块决定内容，直接产出合并结果（⌥⌘M）"))
                    .keyboardShortcut("m", modifiers: [.command, .option])
                }

                if session.allowsWorktreeEditing && session.style == .merge {
                    Button(L10n.t("verb.revert", "还原")) {
                        Task { await session.revertCurrentFileEdits() }
                    }
                    .disabled(!session.hasUnsavedChanges)
                    .help(L10n.t("diff.footer.revert.help", "放弃未保存的修改，从磁盘重新读取"))

                    Button(L10n.t("common.save", "保存")) {
                        Task { await session.saveCurrentFile() }
                    }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!session.hasUnsavedChanges || session.savingPath != nil)
                    .help(L10n.t("diff.footer.save.help", "保存当前文件（⌘S）"))

                    Button(L10n.t("diff.footer.saveAs", "另存为…")) { session.saveAs() }
                        .disabled(session.currentPath == nil)
                        .help(L10n.t("diff.footer.saveAs.help",
                                     "把当前缓冲另存到别处，不动工作区文件（编码与行尾沿用原文件）"))

                    Button(L10n.t("diff.footer.exportPatch", "导出补丁")) { session.exportPatch() }
                        .help(L10n.t("diff.footer.exportPatch.help",
                                     "把当前文件的改动导出成 .patch（与当前忽略选项、上下文行数一致）"))
                }

                Button(L10n.t("common.close", "关闭")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.bar)
        }
        .frame(minWidth: 820, minHeight: 560)
        .background(WindowReader { session.hostWindow = $0 })
        .task { await session.load() }
        .onAppear { session.undoManager = undoManager }
        .onChange(of: undoManager) { _, manager in session.undoManager = manager }
        .onChange(of: mergeState.selectedFileID) { _, _ in session.fileSelectionChanged() }
        .alert(L10n.t("diff.alert.externalChange.title", "文件已被其他程序修改"), isPresented: conflictBinding) {
            Button(L10n.t("diff.alert.externalChange.overwrite", "覆盖保存")) { Task { await session.saveCurrentFile(force: true) } }
            Button(L10n.t("diff.alert.externalChange.reload", "重新加载")) { Task { await session.revertCurrentFileEdits() } }
            Button(L10n.t("common.cancel", "取消"), role: .cancel) { session.externalConflictPath = nil }
        } message: {
            Text(L10n.t("diff.alert.externalChange.message",
                        "保存前发现磁盘上的内容已经变了。覆盖会丢掉别的程序的修改；重新加载则放弃这里的编辑。"))
        }
        .alert(L10n.t("diff.alert.cannotEdit.title", "无法编辑"), isPresented: editingNoticeBinding) {
            Button(L10n.t("common.gotIt", "知道了")) { session.clearEditingError() }
        } message: {
            Text(session.editingError ?? "")
        }
    }

    private var editingControls: DiffToolbarView.EditingControls? {
        guard session.style == .merge else { return nil }
        return DiffToolbarView.EditingControls(
            isEnabled: session.isEditingEnabled,
            canEdit: session.canEditCurrentFile,
            onToggleEdit: { session.toggleEditing() },
            onToggleWholeFile: { session.toggleWholeFileEditing() },
            onRefresh: { Task { await session.load() } }
        )
    }

    /// 底部「块」菜单：作用于当前块（单击某块或按 ⌥↑/⌥↓ 切换当前块）
    private var blockMenu: some View {
        Menu {
            if let group = mergeState.currentGroup, mergeState.hasChanges {
                Section(mergeState.blockTitle(group)) {
                    Button(BlockTake.left.label) {
                        session.takeBlock(group: group, mode: .left)
                    }
                    Button(BlockTake.bothLeftFirst.label) {
                        session.takeBlock(group: group, mode: .bothLeftFirst)
                    }
                    Button(BlockTake.bothRightFirst.label) {
                        session.takeBlock(group: group, mode: .bothRightFirst)
                    }
                    Divider()
                    Button(session.markedGroups.contains(group)
                           ? L10n.t("diff.block.unmark", "取消标记此块")
                           : L10n.t("diff.block.mark", "标记此块（⌘M）")) {
                        session.toggleMark(group: group)
                    }
                }
                if session.markedGroups.count > 1 {
                    Divider()
                    Button(L10n.t("diff.block.applyMarked", "把 %d 个标记块都改用旧版本", [session.markedGroups.count])) {
                        session.applyMarkedBlocks()
                    }
                }
            } else {
                Text(L10n.t("diff.block.empty", "没有可操作的变更块"))
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "square.split.2x1")
                Text(L10n.t("diff.block.label", "块"))
                Image(systemName: "chevron.down")
                    .font(TGType.font(7, weight: .semibold))
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.bordered)
        .fixedSize()
        .help(L10n.t("diff.block.help",
                     "对当前块（左缘有蓝条的那一块）操作：采用左栏 / 两边都要 / 标记；也可以直接右键某一变更块"))
    }

    private var conflictBinding: Binding<Bool> {
        Binding(get: { session.externalConflictPath != nil },
                set: { if !$0 { session.externalConflictPath = nil } })
    }

    private var editingNoticeBinding: Binding<Bool> {
        Binding(get: { session.editingError != nil },
                set: { if !$0 { session.clearEditingError() } })
    }

    @ViewBuilder
    private var mainContent: some View {
        if mergePane.isVisible, mergePane.canShow {
            // 三栏合并：上面照旧看逐行差异，下面按冲突块产出结果（分隔条可拖）
            VSplitView {
                diffContent.frame(minHeight: 180)
                DiffMergePaneView(pane: mergePane,
                                  onSave: { Task { await session.saveMergedFile() } },
                                  onClose: { mergePane.setVisible(false) })
                    .frame(minHeight: 120, idealHeight: 200, maxHeight: 420)
            }
        } else {
            diffContent
        }
    }

    @ViewBuilder
    private var diffContent: some View {
        if session.style == .rawPatch {
            // 「显示原始补丁」：保留旧的单列统一格式渲染
            DiffRenderedView(diff: session.diff,
                             emptyText: session.isLoading ? L10n.t("diff.loading", "读取中…") : L10n.t("diff.empty", "没有差异"))
        } else if session.isWholeFileEditing {
            DiffWholeFileEditorView(session: session)
        } else if session.mergeState.sideBySide.files.count > 1 {
            // 多文件：左侧文件列表 + 右侧双栏（TortoiseGitMerge 布局）
            HSplitView {
                DiffFileListView(files: session.mergeState.sideBySide.files,
                                  selectedID: Binding(
                                      get: { session.mergeState.selectedFileID },
                                      set: { session.mergeState.selectedFileID = $0 }))
                    .frame(minWidth: 160, idealWidth: 220, maxWidth: 320, maxHeight: .infinity)

                DiffMergeView(state: mergeState,
                              emptyText: session.isLoading ? L10n.t("diff.loading", "读取中…") : L10n.t("diff.empty", "没有差异"),
                              isLoading: session.isLoading,
                              inlineEdit: session.inlineEditContext)
            }
        } else {
            DiffMergeView(state: mergeState,
                          emptyText: session.isLoading ? L10n.t("diff.loading", "读取中…") : L10n.t("diff.empty", "没有差异"),
                          isLoading: session.isLoading,
                          inlineEdit: session.inlineEditContext)
        }
    }
}

/// 拿到 SwiftUI 视图所在的 NSWindow（"保存并关闭"需要它来关窗）。
private struct WindowReader: NSViewRepresentable {
    var onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onWindow(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onWindow(nsView.window) }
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
                .font(TGType.font(26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(L10n.t("action.notImplemented", "「%@」尚未实现", [FeatureNaming.display(verb)]))
                .font(TGType.font(13, weight: .semibold))
            if let note = FeatureNaming.note(verb) {
                Text(note)
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 30)
            }
            if let root {
                Text(root.path)
                    .font(TGType.font(9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .padding(.horizontal, 20)
            }
            Button(L10n.t("common.gotIt", "知道了")) { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .frame(width: 420, height: 230)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

enum FeatureNaming {
    /// 动词的显示名。窗口标题、占位提示、诊断日志都用它，必须本地化。
    static func display(_ verb: TGVerb) -> String {
        switch verb {
        case .log: return L10n.t("verb.log", "日志")
        case .diff, .diffPrevious, .unified: return L10n.t("verb.diff", "差异")
        case .compareWithWorktree: return L10n.t("verb.compareWithWorktree", "与工作区比较")
        case .blame: return L10n.t("verb.blame", "追溯（Blame）")
        case .revisionGraph: return L10n.t("verb.revisionGraph", "版本图")
        case .repoBrowser: return L10n.t("verb.repoBrowser", "仓库浏览器")
        case .properties: return L10n.t("verb.properties", "属性")
        case .reflog: return L10n.t("verb.reflog", "引用日志")
        case .commit: return L10n.t("verb.commit", "提交")
        case .add: return L10n.t("verb.add", "添加")
        case .revert: return L10n.t("verb.revert", "还原")
        case .resolve: return L10n.t("verb.resolve", "解决冲突")
        case .clean: return L10n.t("verb.clean", "清理")
        case .rename: return L10n.t("verb.rename", "重命名")
        case .delete: return L10n.t("verb.delete", "删除")
        case .ignore: return L10n.t("verb.ignore", "忽略")
        case .pull: return L10n.t("verb.pull", "拉取")
        case .push: return L10n.t("verb.push", "推送")
        case .fetch: return L10n.t("verb.fetch", "取回")
        case .sync: return L10n.t("verb.sync", "同步")
        case .switchTo: return L10n.t("verb.switchTo", "切换分支")
        case .branch: return L10n.t("verb.branch", "创建分支")
        case .merge: return L10n.t("verb.merge", "合并")
        case .rebase: return L10n.t("verb.rebase", "变基")
        case .tag: return L10n.t("verb.tag", "打标签")
        case .stash: return L10n.t("verb.stash", "贮藏")
        case .shelve: return L10n.t("verb.shelve", "搁置")
        case .bisect: return L10n.t("verb.bisect", "二分查找")
        case .submodule: return L10n.t("verb.submodule", "子模块")
        case .createPatch: return L10n.t("verb.createPatch", "创建补丁")
        case .applyPatch: return L10n.t("verb.applyPatch", "应用补丁")
        case .export: return L10n.t("verb.export", "导出")
        case .clone: return L10n.t("verb.clone", "克隆")
        case .initRepo: return L10n.t("verb.initRepo", "创建仓库")
        case .addRepo: return L10n.t("verb.addRepo", "添加仓库")
        case .removeRepo: return L10n.t("verb.removeRepo", "移除仓库")
        case .terminal: return L10n.t("verb.terminal", "终端")
        case .refresh: return L10n.t("verb.refresh", "刷新")
        case .settings: return L10n.t("verb.settings", "设置")
        case .help: return L10n.t("verb.help", "帮助")
        case .about: return L10n.t("verb.about", "关于")
        case .selfCheck: return L10n.t("verb.selfCheck", "自检")
        }
    }

    /// 占位窗口里只在动词真的没有窗口时才显示。
    /// 早年 blame / 版本图 / 变基 / 补丁都落在这里，现在都有真实窗口了，
    /// 对应的「为什么没有」说明已随实现删除——别在这里堆过时的解释。
    static func note(_ verb: TGVerb) -> String? {
        nil
    }
}
