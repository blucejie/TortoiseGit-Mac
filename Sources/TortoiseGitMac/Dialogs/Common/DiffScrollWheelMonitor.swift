import AppKit
import SwiftUI

/// 关闭换行后，用触控板左右滑动（或 Shift + 滚轮）横向滚动鼠标所在的那一栏。
///
/// 为什么不给每栏套一个横向 `ScrollView`：双栏必须共用同一个纵向 LazyVStack 才能保证
/// 行行对齐，横向再包一层会让整个列表失去懒加载（整文件模式下上万行会直接卡住）。
/// 所以横向改为「共享偏移 + 事件滚动」：沿用 `CmdClickMonitor` 的窗口级本地监听，
/// 按落点判断左右栏，命中就改偏移并吞掉事件，其余事件原样放行。
struct DiffScrollWheelMonitor: NSViewRepresentable {
    /// 回调：(是否左栏, 横向增量)。钳制由视图层按几何做。
    var onScroll: (Bool, CGFloat) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.onScroll = onScroll
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.stop()
    }

    final class MonitorView: NSView {
        var onScroll: ((Bool, CGFloat) -> Void)?
        private var monitor: Any?

        /// 只是监听器，不参与命中测试，避免挡住文本选择与行点击
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() } else { start() }
        }

        private func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                return MainActor.assumeIsolated { self.handle(event) }
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window else { return event }
            let local = convert(event.locationInWindow, from: nil)
            guard bounds.contains(local) else { return event }

            var delta = event.scrollingDeltaX
            // Shift + 竖向滚轮 = 横向（只有滚轮的鼠标没有左右方向）
            if abs(delta) < 0.01, event.modifierFlags.contains(.shift) {
                delta = event.scrollingDeltaY
            }
            guard abs(delta) > 0.01 else { return event }
            if !event.hasPreciseScrollingDeltas { delta *= 18 }

            onScroll?(local.x < bounds.midX, delta)
            return nil
        }
    }
}
