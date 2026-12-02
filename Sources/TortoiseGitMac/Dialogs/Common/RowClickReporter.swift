import SwiftUI
import os.log

/// 诊断日志：Console.app 过滤 `category == "tgit.debug"` 可确认点击事件是否到达 AppKit 层。
private let clickLog = Logger(subsystem: "com.tortoisesgitmac", category: "tgit.debug")

/// 行级点击接管：左键点击（无论是否带 ⌘）一律由本视图接住，在 AppKit 层分流。
///
/// 为什么不用 `.onTapGesture` + `NSEvent.modifierFlags`：
/// 1. Ctrl+Click 被 AppKit 翻译成右键，会命中 contextMenu，tap 收不到；
/// 2. contextMenu / SwiftUI 手势层会吞掉带修饰键的 tap（实测：⌘ 点击只表现为普通选中）；
/// 3. `modifierFlags` 在 mouse-up 才能读，快速松键会漏判。
/// 此视图在 mouse-down 时刻用事件自带的 modifierFlags 判定，分流为普通点击 / ⌘ 点击。
/// 右键不受影响：hitTest 只认 leftMouseDown，右键照常走 SwiftUI 的 contextMenu。
struct RowClickReporter: NSViewRepresentable {
    var onPlainClick: () -> Void
    var onCmdClick: () -> Void

    func makeNSView(context: Context) -> ClickView {
        let view = ClickView()
        view.onPlainClick = onPlainClick
        view.onCmdClick = onCmdClick
        return view
    }

    func updateNSView(_ nsView: ClickView, context: Context) {
        nsView.onPlainClick = onPlainClick
        nsView.onCmdClick = onCmdClick
    }

    final class ClickView: NSView {
        var onPlainClick: (() -> Void)?
        var onCmdClick: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            // 无条件接管左键按下；其余事件（右键/滚轮/移动）放行给 SwiftUI。
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown else { return nil }
            return self
        }

        override func mouseDown(with event: NSEvent) {
            let hasCmd = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .contains(.command)
            clickLog.info("RowClickReporter mouseDown cmd=\(hasCmd, privacy: .public)")
            if hasCmd {
                onCmdClick?()
            } else {
                onPlainClick?()
            }
            // 不调 super：事件到此为止，避免 SwiftUI 手势重复响应
        }
    }
}
