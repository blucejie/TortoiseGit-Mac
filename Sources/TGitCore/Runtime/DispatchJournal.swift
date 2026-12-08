import Foundation

/// 菜单点击的落盘日志。
///
/// 存在的理由：FinderSync 的菜单点击发生在**扩展进程**里，而对话框开在**主 App 进程**里，
/// 中间隔着 XPC 与 LaunchServices 两道边界。任何一道断了，用户看到的都是同一个现象：
/// 「点了没反应」。而本机既不能读扩展的 `log stream`（沙盒下 `log` 命令被禁），
/// 也没有 pluginkit 枚举权限，没有日志就只能靠猜。
///
/// 所以把两端的每一步都写成文件事实：
///   扩展侧：菜单回调是否被调用 → 动作数据能否还原 → URL 是否构造成功 → 系统是否接受打开请求
///   主 App：是否收到 URL → 验签结果 → 最终打开了哪个窗口
///
/// 落点 `Library/Caches/Badge/dispatch.log`（App Group 容器内，两端都可写）。
public enum DispatchJournal {
    public static let fileName = "dispatch.log"
    /// 超过这个大小就砍掉前半部分。菜单点击频率很低，256KB 能留几千条。
    private static let maxBytes = 256 * 1024

    public static func url(in channel: SharedChannel) -> URL {
        channel.badgeCacheDirectory.appendingPathComponent(fileName)
    }

    /// 追加一行。- Parameter source: `EXT` 或 `APP`，用来区分是哪一端写的。
    public static func append(_ message: String,
                              in channel: SharedChannel,
                              source: String,
                              now: Date = Date()) {
        let line = "\(timestamp(now)) [\(source)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let target = url(in: channel)

        let fm = FileManager.default
        try? fm.createDirectory(at: target.deletingLastPathComponent(),
                                withIntermediateDirectories: true)

        if !fm.fileExists(atPath: target.path) {
            try? data.write(to: target, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
            return
        }

        // 追加写：O_APPEND 语义，两个进程同时写也不会互相截断。
        guard let handle = try? FileHandle(forWritingTo: target) else { return }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            if size > UInt64(maxBytes) {
                // 简单轮转：保留后半部分，丢弃前半部分（保留最近的记录更重要）
                let existing = try Data(contentsOf: target)
                let keep = existing.suffix(maxBytes / 2)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: keep)
                _ = try handle.seekToEnd()
            }
            try handle.write(contentsOf: data)
        } catch {
            return
        }
    }

    /// 读最近若干行，供 CLI / 设置窗口展示。
    public static func tail(_ count: Int, in channel: SharedChannel) -> [String] {
        guard let data = try? Data(contentsOf: url(in: channel)),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        return Array(lines.suffix(count))
    }

    public static func clear(in channel: SharedChannel) {
        try? FileManager.default.removeItem(at: url(in: channel))
    }

    /// DateFormatter 创建开销大；它本身线程安全，全局共用一个。
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private static func timestamp(_ date: Date) -> String {
        timestampFormatter.string(from: date)
    }
}
