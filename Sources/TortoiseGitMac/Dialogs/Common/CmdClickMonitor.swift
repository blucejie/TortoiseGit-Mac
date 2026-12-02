import AppKit
import SwiftUI
import os.log

/// 诊断日志：Console.app 过滤 `category == "tgit.debug"` 可确认点击事件是否到达。
private let clickLog = Logger(subsystem: "com.tortoisesgitmac", category: "tgit.debug")

/// ⌘-点击监听器：在事件分发前截获带 ⌘ 的左键点击，按注册的行帧定位到提交。
///
/// 为什么不用行内 NSViewRepresentable 的 hitTest：
/// SwiftUI 的 hosting 层会在带手势（onTapGesture / contextMenu / contentShape）的区域
/// 提前认领事件，行内覆盖的 NSView 根本收不到 mouseDown（实测：⌘ 点击表现为普通选中）。
/// 所以改为「窗口级本地监听器 + 每行注册自己的窗口坐标帧」——事件先经过这里，
/// 命中某行的帧就回调并吞掉事件，否则原样放行给 SwiftUI。
///
/// 每个使用方（日志窗口 / 版本图窗口）各自持有一个实例，互不干扰。
@MainActor
final class CmdClickMonitor {
    private weak var attachedWindow: NSWindow?
    private var monitor: Any?
    private(set) var frames: [String: CGRect] = [:]

    /// ⌘ 点击命中某一行时回调（参数为该行的提交哈希）
    var onCmdClick: ((String) -> Void)?

    func setFrame(_ frame: CGRect, for hash: String) {
        frames[hash] = frame
    }

    func removeFrame(for hash: String) {
        frames.removeValue(forKey: hash)
    }

    /// 挂到某个窗口（由 CmdClickWindowProbe 在视图入窗时调用）
    func attach(to window: NSWindow?) {
        attachedWindow = window
        guard monitor == nil, window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                self.intercept(event)
            }
        }
        clickLog.notice("CmdClickMonitor attached to \(String(describing: window?.frame), privacy: .public)")
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    /// 返回 nil 表示吞掉事件（不让 SwiftUI 再做普通选中）
    private func intercept(_ event: NSEvent) -> NSEvent? {
        guard event.type == .leftMouseDown,
              event.window === attachedWindow,
              event.modifierFlags
                  .intersection(.deviceIndependentFlagsMask)
                  .contains(.command)
        else { return event }

        // 坐标转换：locationInWindow 是 AppKit 的「左下角原点、y 向上」；
        // SwiftUI 的 .global 帧是「左上角原点（内容区）、y 向下」。必须换算，
        // 否则 contains 永远不命中（此前 ⌘ 点击失效即此原因）。
        guard let contentView = attachedWindow?.contentView else { return event }
        let inContent = contentView.convert(event.locationInWindow, from: nil)
        let point = CGPoint(x: inContent.x,
                            y: contentView.bounds.height - inContent.y)
        clickLog.notice("CmdClickMonitor ⌘-click at \(String(describing: point), privacy: .public), frames=\(self.frames.count, privacy: .public)")
        for (hash, frame) in frames where frame.contains(point) {
            clickLog.notice("CmdClickMonitor hit row \(hash.prefix(8), privacy: .public)")
            onCmdClick?(hash)
            return nil
        }
        return event
    }
}

// MARK: - SwiftUI 桥接

/// 行帧登记：放在提交行的 background 里，行出现/移动/消失时更新注册表。
struct CmdClickFrameReader: View {
    let hash: String
    let monitor: CmdClickMonitor

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear {
                    monitor.setFrame(geo.frame(in: .global), for: hash)
                }
                .onChange(of: geo.frame(in: .global)) { _, new in
                    monitor.setFrame(new, for: hash)
                }
                .onDisappear {
                    monitor.removeFrame(for: hash)
                }
        }
    }
}

/// 窗口探针：把承载视图的 NSWindow 报告给 CmdClickMonitor（参考 DashboardWindowProbe 的写法）。
struct CmdClickWindowProbe: NSViewRepresentable {
    let monitor: CmdClickMonitor

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.monitor = monitor
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.monitor = monitor
    }

    final class ProbeView: NSView {
        weak var monitor: CmdClickMonitor?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            MainActor.assumeIsolated {
                monitor?.attach(to: window)
            }
        }
    }
}
