import SwiftUI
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
            .help("上一个差异（Option+↑）")
            .keyboardShortcut(.upArrow, modifiers: .option)
            .disabled(!state.hasChanges)

            Button {
                state.nextChange()
            } label: {
                Image(systemName: "chevron.down.circle")
            }
            .help("下一个差异（Option+↓）")
            .keyboardShortcut(.downArrow, modifiers: .option)
            .disabled(!state.hasChanges)

            Text(state.positionText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .center)
                .monospacedDigit()

            Divider()
                .frame(height: 14)

            if isCompact {
                Menu {
                    Toggle("忽略空白更改", isOn: option(\.ignoreWhitespace))
                    Toggle("忽略行尾更改", isOn: option(\.ignoreCRAtEOL))
                    Toggle("忽略大小写更改", isOn: option(\.ignoreCase))
                    Divider()
                    Toggle("长行在栏内换行", isOn: wrapBinding)
                } label: {
                    Label("选项", systemImage: "slider.horizontal.3")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("差异选项：忽略空白 / 行尾 / 大小写，以及长行是否换行")
            } else {
                Toggle("空白", isOn: option(\.ignoreWhitespace))
                    .help("忽略空白更改（git -w）")
                Toggle("行尾", isOn: option(\.ignoreCRAtEOL))
                    .help("忽略行尾更改（CRLF/LF）")
                Toggle("大小写", isOn: option(\.ignoreCase))
                    .help("忽略大小写更改")

                Divider()
                    .frame(height: 14)

                Toggle("换行", isOn: wrapBinding)
                    .help("长行在栏内换行（开启）／不折断、用每栏底部横向滚动条查看（关闭）")
            }

            if let editing {
                Divider()
                    .frame(height: 14)

                Toggle("编辑", isOn: Binding(
                    get: { editing.isEnabled },
                    set: { _ in editing.onToggleEdit() }
                ))
                .help("在右栏双击某行直接修改工作树文件，⌘S 保存")
                .disabled(!editing.canEdit)

                // 「还原」「保存」底部栏已有（保存还带 ⌘S），这里只留整文件切换与重算，
                // 否则一行工具栏塞不下，复选框的文字标签会被压成空方块。
                Button {
                    editing.onToggleWholeFile()
                } label: {
                    Image(systemName: "rectangle.expand.vertical")
                }
                .help("整文件编辑：右栏变成整块编辑器，可自由增删行")
                .disabled(!editing.isEnabled)

                Button {
                    editing.onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("重新计算差异（文件被外部改动后用它刷新）")
            }
        }
        .controlSize(.small)
        .toggleStyle(.checkbox)
        .font(.system(size: 10.5))
        // 窗口变窄时优先保住工具栏（复选框的文字标签是可压缩的 Text，被挤就变空方块），
        // 让左侧文件标题先去截断。
        .layoutPriority(1)
    }

    private var wrapBinding: Binding<Bool> {
        Binding(get: { state.wrapLines }, set: { state.setWrap($0) })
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
