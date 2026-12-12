import SwiftUI
import TGitCore
import TGitKit

/// 双栏差异视图的工具栏：上一个/下一个差异导航 + 进度 + 三个忽略选项开关。
/// 对应 TortoiseGitMerge 工具栏的跳转按钮与「忽略空白更改」等复选框。
struct DiffToolbarView: View {
    @ObservedObject var state: DiffMergeState
    /// 选项变化回调。宿主自行决定是重跑 git 还是只重算词级高亮。
    var onChange: (DiffOptions) -> Void
    /// 编辑控件。只有可写工作树的独立差异窗口传值，只读宿主传 nil（外观与以前完全一致）。
    var editing: EditingControls? = nil
    /// 紧凑模式：嵌在别的窗口里（日志/版本图的预览面板）时宽度只有 300 多点，
    /// 五个带文字的复选框放不下会被压成两行或挤没，改成收进一个「选项」菜单。
    var isCompact = false

    /// 编辑相关的控件状态与动作。
    ///
    /// 只保留「开关编辑 / 整文件编辑 / 重算差异」这三件事——保存与还原在窗口底部栏，
    /// 工具栏再放一遍会挤掉复选框的文字标签。
    struct EditingControls {
        var isEnabled: Bool
        var canEdit: Bool
        var onToggleEdit: () -> Void
        var onToggleWholeFile: () -> Void
        var onRefresh: () -> Void
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                state.previousChange()
            } label: {
                Image(systemName: "chevron.up.circle")
            }
            .help(L10n.t("diff.toolbar.previous.help", "上一个差异（Option+↑）"))
            .accessibilityLabel(L10n.t("diff.toolbar.previous", "上一个差异"))
            .keyboardShortcut(.upArrow, modifiers: .option)
            .disabled(!state.hasChanges)

            Button {
                state.nextChange()
            } label: {
                Image(systemName: "chevron.down.circle")
            }
            .help(L10n.t("diff.toolbar.next.help", "下一个差异（Option+↓）"))
            .accessibilityLabel(L10n.t("diff.toolbar.next", "下一个差异"))
            .keyboardShortcut(.downArrow, modifiers: .option)
            .disabled(!state.hasChanges)

            Text(state.positionText)
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .center)
                .monospacedDigit()

            Divider()
                .frame(height: 14)

            if isCompact {
                Menu {
                    Toggle(L10n.t("settings.diff.ignoreWhitespace", "忽略空白更改"), isOn: option(\.ignoreWhitespace))
                    Toggle(L10n.t("diff.toolbar.ignoreEOL", "忽略行尾更改"), isOn: option(\.ignoreCRAtEOL))
                    Toggle(L10n.t("settings.diff.ignoreCase", "忽略大小写更改"), isOn: option(\.ignoreCase))
                    Divider()
                    Toggle(L10n.t("diff.toolbar.wrapLong", "长行在栏内换行"), isOn: wrapBinding)
                    Toggle(L10n.t("diff.toolbar.showWhitespace", "显示空白字符"), isOn: whitespaceBinding)
                    Toggle(L10n.t("diff.toolbar.collapse", "折叠未改动段"), isOn: collapseBinding)
                    Divider()
                    Button(L10n.t("diff.toolbar.find", "查找…")) { state.isFindVisible = true }
                } label: {
                    Label(L10n.t("diff.toolbar.options", "选项"), systemImage: "slider.horizontal.3")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L10n.t("diff.toolbar.options.help",
                             "差异选项：忽略空白 / 行尾 / 大小写，长行换行，显示空白字符"))
            } else {
                Toggle(L10n.t("diff.toolbar.whitespace", "空白"), isOn: option(\.ignoreWhitespace))
                    .help(L10n.t("diff.toolbar.whitespace.help", "忽略空白更改（git -w）"))
                Toggle(L10n.t("diff.toolbar.eol", "行尾"), isOn: option(\.ignoreCRAtEOL))
                    .help(L10n.t("diff.toolbar.eol.help", "忽略行尾更改（CRLF/LF）"))
                Toggle(L10n.t("diff.toolbar.case", "大小写"), isOn: option(\.ignoreCase))
                    .help(L10n.t("settings.diff.ignoreCase", "忽略大小写更改"))

                Divider()
                    .frame(height: 14)

                Toggle(L10n.t("diff.toolbar.wrap", "换行"), isOn: wrapBinding)
                    .help(L10n.t("diff.toolbar.wrap.help",
                                 "长行在栏内换行（开启）／不折断、用每栏底部横向滚动条查看（关闭）"))

                // 图标按钮而不是又一个复选框：一行已经五个复选框，再加文字标签会被挤没
                Button {
                    state.toggleWhitespace()
                } label: {
                    Image(systemName: "paragraph")
                        .foregroundStyle(state.showsWhitespace ? Color.accentColor : Color.secondary)
                }
                .help(L10n.t("diff.toolbar.showWhitespace.help", "显示空白字符（⌘T）：空格画成 · 、制表符画成 →"))
                .accessibilityLabel(L10n.t("diff.toolbar.showWhitespace", "显示空白字符"))

                Button {
                    state.toggleCollapse()
                } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .foregroundStyle(state.collapseUnchanged ? Color.accentColor : Color.secondary)
                }
                .help(L10n.t("diff.toolbar.collapse.help",
                             "折叠未改动段（⌘L）：长段未改动内容折成一行，点一下展开"))
                .accessibilityLabel(L10n.t("diff.toolbar.collapse", "折叠未改动段"))

                Button {
                    state.isFindVisible = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .help(L10n.t("diff.toolbar.find.help",
                             "查找（⌘F）：输入即搜，↩ 下一个；双击某行文字也可直接高亮全文该词"))
                .accessibilityLabel(L10n.t("diff.toolbar.find.label", "查找"))
            }

            if let editing {
                Divider()
                    .frame(height: 14)

                Toggle(L10n.t("diff.toolbar.edit", "编辑"), isOn: Binding(
                    get: { editing.isEnabled },
                    set: { _ in editing.onToggleEdit() }
                ))
                .help(L10n.t("diff.toolbar.edit.help", "在右栏双击某行直接修改工作树文件，⌘S 保存"))
                .disabled(!editing.canEdit)

                // 「还原」「保存」底部栏已有（保存还带 ⌘S），这里只留整文件切换与重算，
                // 否则一行工具栏塞不下，复选框的文字标签会被压成空方块。
                Button {
                    editing.onToggleWholeFile()
                } label: {
                    Image(systemName: "rectangle.expand.vertical")
                }
                .help(L10n.t("diff.toolbar.wholeFile.help", "整文件编辑：右栏变成整块编辑器，可自由增删行"))
                .accessibilityLabel(L10n.t("diff.toolbar.wholeFile", "整文件编辑"))
                .disabled(!editing.isEnabled)

                Button {
                    editing.onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(L10n.t("diff.toolbar.recompute.help", "重新计算差异（文件被外部改动后用它刷新）"))
                .accessibilityLabel(L10n.t("diff.toolbar.recompute", "重新计算差异"))
            }
        }
        .controlSize(.small)
        .toggleStyle(.checkbox)
        .font(TGType.font(10.5))
        // 窗口变窄时优先保住工具栏（复选框的文字标签是可压缩的 Text，被挤就变空方块），
        // 让左侧文件标题先去截断。
        .layoutPriority(1)
    }

    private var wrapBinding: Binding<Bool> {
        Binding(get: { state.wrapLines }, set: { state.setWrap($0) })
    }

    private var whitespaceBinding: Binding<Bool> {
        Binding(get: { state.showsWhitespace }, set: { state.setShowWhitespace($0) })
    }

    private var collapseBinding: Binding<Bool> {
        Binding(get: { state.collapseUnchanged }, set: { state.setCollapse($0) })
    }

    private func option(_ keyPath: WritableKeyPath<DiffOptions, Bool>) -> Binding<Bool> {
        Binding(
            get: { state.options[keyPath: keyPath] },
            set: { newValue in
                state.options[keyPath: keyPath] = newValue
                DiffPreferences.save(state.options)
                onChange(state.options)
            }
        )
    }
}
