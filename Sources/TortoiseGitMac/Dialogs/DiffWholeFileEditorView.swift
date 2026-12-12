import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 整文件编辑模式。
///
/// 与行内编辑的分工：行内编辑适合"看差异时顺手改一行"，
/// 增删行、大段重写则切到这里——右栏是普通文本编辑器（可自由增删），
/// 左栏保留基线（HEAD / 上一版本 / 所选提交）供对照，此时不再要求左右逐行对齐。
struct DiffWholeFileEditorView: View {
    @ObservedObject var session: DiffSession

    var body: some View {
        VStack(spacing: 0) {
            banner
            Divider()
            HSplitView {
                ReadOnlyNumberedTextView(lines: session.wholeFileBaselineLines,
                                         title: session.wholeFileBaselineTitle)
                    .frame(minWidth: 220, idealWidth: 420, maxWidth: .infinity)
                WholeFileTextEditor(text: $session.wholeFileText)
                    .frame(minWidth: 320, maxWidth: .infinity)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var banner: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil")
                .foregroundStyle(.secondary)
            Text(session.currentPath ?? "")
                .font(TGType.font(11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(L10n.t("diff.wholeFile.lineCount", "%d 行", [lineCount]))
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
            if session.isWholeFileLoading {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Text(L10n.t("diff.wholeFile.banner", "整文件编辑中：左右不再逐行对齐"))
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            Button(L10n.t("diff.wholeFile.discard", "放弃修改")) {
                session.exitWholeFileEditing(discard: true)
            }
            Button(L10n.t("diff.wholeFile.saveAndBack", "保存并返回差异")) {
                Task { await session.saveWholeFile() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(session.savingPath != nil)
            Button(L10n.t("diff.wholeFile.back", "返回")) {
                session.exitWholeFileEditing(discard: false)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var lineCount: Int {
        WorktreeFileCodec.splitLines(session.wholeFileText).lines.count
    }
}

/// 左栏：只读基线 + 行号（独立滚动，不参与双栏配对）。
struct ReadOnlyNumberedTextView: View {
    let lines: [String]
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(TGType.font(10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
            Divider()
            // 基线比窗口矮时双向 ScrollView 会竖直居中，用最小高度把它顶到顶部
            GeometryReader { geo in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            HStack(alignment: .top, spacing: 0) {
                                Text("\(index + 1)")
                                    .font(TGType.font(10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 42, alignment: .trailing)
                                    .padding(.trailing, 4)
                                Text(line.isEmpty ? " " : line)
                                    .font(TGType.font(11.5, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .frame(minWidth: geo.size.width,
                           minHeight: geo.size.height,
                           alignment: .topLeading)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

/// 右栏：整块文本编辑器（NSTextView）。
///
/// 用 AppKit 而不是 `TextEditor`：`TextEditor` 拿不到等宽字体基线、也关不掉自动替换，
/// 保存后很容易因为"智能引号"把代码改坏。
struct WholeFileTextEditor: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }

        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.font = DiffTextMetrics.font
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.textContainerInset = NSSize(width: 2, height: 2)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.string = text
        // 必须在赋完 string 之后再设字体：纯文本 NSTextView 的 `string` 赋值会按
        // typingAttributes 重排一遍，先设的字体就被系统默认 12pt 顶掉了。
        applyFont(to: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        // 只在外部真的改了文本时覆盖，否则会把正在输入的文本打回去
        if textView.string != text {
            textView.string = text
            applyFont(to: textView)
        }
    }

    private func applyFont(to textView: NSTextView) {
        textView.font = DiffTextMetrics.font
        textView.textColor = .textColor
        textView.typingAttributes = [.font: DiffTextMetrics.font,
                                     .foregroundColor: NSColor.textColor]
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }
}
