import AppKit
import SwiftUI
import Foundation

/// 文件诊断日志：统一日志库在受限环境读不到，直接落盘到 /tmp 便于排查。
private enum ClickDiag {
    static let url = URL(fileURLWithPath: "/tmp/tgit-cmdclick-debug.log")

    static func write(_ text: String) {
        let stamp = { () -> String in
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss.SSS"
            return f.string(from: Date())
        }()
        let line = "[\(stamp)] \(text)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            if handle.seekToEndOfFile() > 2_000_000 { // 防无限增长
                try? FileManager.default.removeItem(at: url)
                try? line.write(to: url, atomically: true, encoding: .utf8)
                return
            }
            handle.write(line.data(using: .utf8)!)
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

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

    /// 自维护的修饰键状态：flagsChanged 事件更新。
    /// 为什么不能只信点击事件自带的 flags：某些鼠标驱动 / 远程控制工具会
    /// 合成点击事件且不带修饰键（实测 flags=0x0，连全局状态都读到 0），
    /// 但修饰键本身的 flagsChanged 事件是正常到达的，所以自己记状态。
    private var cmdHeld = false

    /// ⌘ 点击命中某一行时回调（参数为该行的提交哈希）
    var onCmdClick: ((String) -> Void)?

    func setFrame(_ frame: CGRect, for hash: String) {
        if frames.isEmpty {
            ClickDiag.write("first frame hash=\(hash.prefix(8)) frame=\(frame)")
        }
        frames[hash] = frame
    }

    func removeFrame(for hash: String) {
        frames.removeValue(forKey: hash)
    }

    /// 挂到某个窗口（由 CmdClickWindowProbe 在视图入窗时调用）
    func attach(to window: NSWindow?) {
        attachedWindow = window
        guard monitor == nil, window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                self.intercept(event)
            }
        }
        ClickDiag.write("attached window=\(String(describing: window?.frame)) monitor=\(monitor != nil)")
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        ClickDiag.write("deinit（实例被释放，可能是视图重建）")
    }

    /// 返回 nil 表示吞掉事件（不让 SwiftUI 再做普通选中）
    private func intercept(_ event: NSEvent) -> NSEvent? {
        if event.type == .flagsChanged {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            cmdHeld = flags.contains(.command)
            ClickDiag.write("flagsChanged flags=0x\(String(flags.rawValue, radix: 16)) cmdHeld=\(cmdHeld)")
            return event
        }
        guard event.type == .leftMouseDown else { return event }

        // 无条件记录每个左键点击，用于定位事件是否流经监听器
        // 注意：某些鼠标驱动/事件注入路径合成的点击事件不带修饰键（flags=0x0），
        // 所以除事件自带的 flags 外，还要读全局键盘实时状态兜底。
        let eventFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let globalFlags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCmd = eventFlags.contains(.command) || globalFlags.contains(.command) || cmdHeld
        ClickDiag.write("mouseDown winMatch=\(event.window === attachedWindow) cmd=\(hasCmd) eventFlags=0x\(String(eventFlags.rawValue, radix: 16)) globalFlags=0x\(String(globalFlags.rawValue, radix: 16)) cmdHeld=\(cmdHeld) pt=\(event.locationInWindow)")

        guard event.window === attachedWindow,
              hasCmd
        else { return event }

        // 坐标转换：locationInWindow 是 AppKit 的「左下角原点、y 向上」；
        // SwiftUI 的 .global 帧是「左上角原点（内容区）、y 向下」。必须换算，
        // 否则 contains 永远不命中（此前 ⌘ 点击失效即此原因）。
        guard let contentView = attachedWindow?.contentView else { return event }
        let inContent = contentView.convert(event.locationInWindow, from: nil)
        let point = CGPoint(x: inContent.x,
                            y: contentView.bounds.height - inContent.y)
        ClickDiag.write("⌘-click windowPt=\(event.locationInWindow) swiftUIPt=\(point) frames=\(frames.count) contentH=\(contentView.bounds.height)")
        for (hash, frame) in frames where frame.contains(point) {
            ClickDiag.write("hit row \(hash.prefix(8)) frame=\(frame)")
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
