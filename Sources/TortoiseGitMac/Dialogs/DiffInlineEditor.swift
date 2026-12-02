import AppKit
import SwiftUI

/// 差异视图里的「单行编辑器」。
///
/// 为什么不用 SwiftUI `TextField`：它管不住内边距、基线和回车行为，
/// 而这里必须和相邻的 `Text` 行严格同高同基线（差 1pt 编辑时整行会跳）。
/// 也不需要 `TextEditor`：它多行、有内边距，还会把行高改成自己的。
///
/// 只在**正在编辑的那一行**创建一个 NSTextField，其余行仍是 `Text`——
/// 整文件模式动辄上万行，每行挂一个 NSView 会直接卡死。
struct InlineLineEditor: NSViewRepresentable {
    enum Move {
        case stay
        case next
        case previous
    }

    let text: String
    let onCommit: (String, Move) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> InlineTextField {
        let field = InlineTextField()
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = DiffTextMetrics.font
        field.textColor = .textColor
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.lineBreakMode = .byClipping
        field.delegate = field
        field.stringValue = text
        field.onCommit = onCommit
        field.onCancel = onCancel
        return field
    }

    func updateNSView(_ view: InlineTextField, context: Context) {
        view.onCommit = onCommit
        view.onCancel = onCancel
        // 用户正在输入时不要回写：SwiftUI 每次刷新都会调到这里，
        // 覆盖 stringValue 会把光标和已输入内容一起打回去。
        if view.currentEditor() == nil {
            view.stringValue = text
            focus(view)
        }
    }

    private func focus(_ view: InlineTextField) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if window.firstResponder !== view.currentEditor() {
                window.makeFirstResponder(view)
            }
            // 光标放到行尾：改行尾的几个字符时不用先按 End
            let length = (view.stringValue as NSString).length
            view.currentEditor()?.selectedRange = NSRange(location: length, length: 0)
        }
    }
}

/// Enter 提交、Tab 换行、Esc 取消的单行输入框。
final class InlineTextField: NSTextField, NSTextFieldDelegate {
    var onCommit: ((String, InlineLineEditor.Move) -> Void)?
    var onCancel: (() -> Void)?

    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onCommit?(stringValue, shift ? .stay : .next)
            return true
        case #selector(NSResponder.insertTab(_:)):
            onCommit?(stringValue, shift ? .previous : .next)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            onCommit?(stringValue, .previous)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onCancel?()
            return true
        default:
            return false
        }
    }
}
