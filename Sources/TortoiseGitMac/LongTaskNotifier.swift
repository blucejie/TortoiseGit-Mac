import AppKit
import TGitCore
import UserNotifications

/// 长任务结束后的系统通知。
///
/// 两个前提：耗时够久、人已经不在这个 App 里。窗口就在眼前还弹横幅只会碍事。
/// 授权在任务开始时问一次 —— 启动就弹权限框太打扰，没窗口的时候弹了也看不见。
///
/// 拿不到授权（系统里被关掉、或用命令行直接跑二进制）不影响任务本身，
/// 但要在设置页把状态说出来：静默失败比弹错通知更让人困惑。
@MainActor
final class LongTaskNotifier: ObservableObject {
    static let shared = LongTaskNotifier()

    /// 低于这个时长不发：`git status` 级别的操作通知太吵。
    static let durationThreshold: TimeInterval = 3

    @Published private(set) var status: UNAuthorizationStatus = .notDetermined

    private var didRequest = false

    private init() {}

    /// 任务开始时调用：顺手把授权问掉（此时窗口通常就在前台，权限框看得见）。
    func prepare() {
        guard AppPreferences.notifyLongTasks else { return }
        guard Bundle.main.bundleIdentifier != nil else { return }
        guard !didRequest else { return }
        didRequest = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                NSLog("TortoiseGit：通知授权失败 —— %@", error.localizedDescription)
            }
            Task { @MainActor in
                await self.refreshStatus()
                if !granted { NSLog("TortoiseGit：通知未获授权，长任务将不发通知") }
            }
        }
    }

    func refreshStatus() async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// 任务结束时调用。前台不收尾、太快不收尾，其余情况发一条。
    func finish(label: String,
                ok: Bool,
                detail: String?,
                duration: TimeInterval,
                context: String? = nil) {
        guard AppPreferences.notifyLongTasks else { return }
        guard duration >= Self.durationThreshold else { return }
        guard !NSApp.isActive else { return }
        guard Bundle.main.bundleIdentifier != nil else { return }
        // 明确被拒时不再往系统里塞：塞进去也不会显示，只会多一条无用的失败日志
        guard status != .denied else { return }

        let name = shortLabel(label)
        let content = UNMutableNotificationContent()
        content.title = ok ? L10n.t("notify.finished", "%@完成", [name])
                              : L10n.t("notify.failed", "%@失败", [name])
        var body: [String] = []
        if let context, !context.isEmpty { body.append(context) }
        body.append(L10n.t("notify.took", "耗时 %@", [Self.formatted(duration)]))
        if !ok, let detail, !detail.isEmpty {
            body.append(detail.split(separator: "\n").first.map(String.init) ?? detail)
        }
        content.body = body.joined(separator: " · ")
        content.sound = ok ? nil : .default

        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("TortoiseGit：通知发送失败 —— %@", error.localizedDescription)
            }
        }
    }

    /// 从 Finder 右键进来的动作没能执行时调用。
    ///
    /// 这种失败没有任何窗口可承载错误（对话框根本没打开），只写日志的话
    /// 用户看到的就是「点了没反应」。不受长任务开关和时长阈值限制：这是用户刚发起的动作。
    func failure(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        guard status != .denied else { NSSound.beep(); return }
        if status == .notDetermined {
            // 顺带把授权问掉；这一次的通知可能发不出去，先响一声
            NSSound.beep()
            prepare()
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        ) { error in
            if let error { NSLog("TortoiseGit：通知发送失败 —— %@", error.localizedDescription) }
        }
    }

    /// 被系统关掉时，设置页给一个直达入口。
    static func openSystemNotificationSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        if let url { NSWorkspace.shared.open(url) }
    }

    /// 「推送（git push origin main）」→「推送」：括号里是命令细节，通知标题读着累。
    private func shortLabel(_ label: String) -> String {
        var head = label
        for separator in ["（", " ("] {
            if let range = head.range(of: separator) {
                head = String(head[..<range.lowerBound])
                break
            }
        }
        return head.trimmingCharacters(in: .whitespaces)
    }

    private static func formatted(_ duration: TimeInterval) -> String {
        duration < 60
            ? L10n.t("time.seconds", "%d 秒", [Int(duration.rounded())])
            : L10n.t("time.minutesSeconds", "%d 分 %d 秒",
                     [Int(duration / 60), Int(duration.truncatingRemainder(dividingBy: 60))])
    }
}
