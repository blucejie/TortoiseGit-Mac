import AppKit
import Foundation

/// 全局偏好。
///
/// 只放"跨仓库、跨窗口都生效"的设置：外观、扫描节流、日志分页。
/// 差异视图自己的选项在 `DiffPreferences`，仓库级开关在注册表（`RepoRef.badge`）——
/// 两处已经有归属，不往这里搬，避免同一个开关有两个真相。
enum AppPreferences {

    // MARK: - 外观

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark

        var id: String { rawValue }

        var title: String {
            switch self {
            case .system: return "跟随系统"
            case .light: return "浅色"
            case .dark: return "深色"
            }
        }

        var nsAppearance: NSAppearance? {
            switch self {
            case .system: return nil
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }
    }

    private static let appearanceKey = "tgit.appearance"

    static var appearance: Appearance {
        get {
            let raw = UserDefaults.standard.string(forKey: appearanceKey) ?? Appearance.system.rawValue
            return Appearance(rawValue: raw) ?? .system
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: appearanceKey)
            applyAppearance()
        }
    }

    /// 把偏好落到 NSApp 上。`NSAppearance` 会沿视图层级下发，SwiftUI 与 AppKit 控件都跟着变。
    static func applyAppearance() {
        NSApp?.appearance = appearance.nsAppearance
    }

    // MARK: - 扫描节流

    /// FSEvents 触发后等多久再跑 `git status`。
    ///
    /// 太短：IDE 自动保存会把整仓扫描刷成连续任务；太长：保存后角标明显迟滞。
    /// 默认 0.3 秒是实测的折中点，大仓库可以调到 1 秒以上。
    static let scanDebounceChoices: [Double] = [0.2, 0.3, 0.5, 1.0, 2.0]
    private static let scanDebounceKey = "tgit.scanDebounce"

    static var scanDebounce: Double {
        get {
            let stored = UserDefaults.standard.double(forKey: scanDebounceKey)
            return stored > 0 ? stored : 0.3
        }
        set { UserDefaults.standard.set(newValue, forKey: scanDebounceKey) }
    }

    // MARK: - 日志分页

    static let logPageSizeChoices = [100, 200, 500]
    private static let logPageSizeKey = "tgit.logPageSize"

    static var logPageSize: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: logPageSizeKey)
            return stored > 0 ? stored : 200
        }
        set { UserDefaults.standard.set(newValue, forKey: logPageSizeKey) }
    }

    // MARK: - 长任务通知

    /// 克隆 / 推送 / 拉取这类耗时操作，在窗口不在前台时发一条系统通知。
    private static let notifyLongTasksKey = "tgit.notifyLongTasks"

    static var notifyLongTasks: Bool {
        get {
            // 用 object(forKey:) 而不是 bool(forKey:)：后者把「没设过」也读成 false，
            // 会让新装用户默认收不到通知。
            guard UserDefaults.standard.object(forKey: notifyLongTasksKey) != nil else { return true }
            return UserDefaults.standard.bool(forKey: notifyLongTasksKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: notifyLongTasksKey) }
    }
}
