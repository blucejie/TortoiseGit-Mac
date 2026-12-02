import SwiftUI
import TGitKit

/// 双栏差异视图的工具栏：上一个/下一个差异导航 + 进度 + 三个忽略选项开关。
/// 对应 TortoiseGitMerge 工具栏的跳转按钮与「忽略空白更改」等复选框。
struct DiffToolbarView: View {
    @ObservedObject var state: DiffMergeState
    /// 选项变化回调。宿主自行决定是重跑 git 还是只重算词级高亮。
    var onChange: (DiffOptions) -> Void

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

            Toggle("空白", isOn: option(\.ignoreWhitespace))
                .help("忽略空白更改（git -w）")
            Toggle("行尾", isOn: option(\.ignoreCRAtEOL))
                .help("忽略行尾更改（CRLF/LF）")
            Toggle("大小写", isOn: option(\.ignoreCase))
                .help("忽略大小写更改")

            Divider()
                .frame(height: 14)

            Toggle("换行", isOn: Binding(
                get: { state.wrapLines },
                set: { state.setWrap($0) }
            ))
            .help("长行在栏内换行（开启）／不折断、用每栏底部横向滚动条查看（关闭）")
        }
        .controlSize(.small)
        .toggleStyle(.checkbox)
        .font(.system(size: 10.5))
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
