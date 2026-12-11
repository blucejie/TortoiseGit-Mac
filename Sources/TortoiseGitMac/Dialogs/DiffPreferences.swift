import Foundation
import TGitKit

/// 差异选项的持久化。存 UserDefaults（JSON 编码的 `DiffOptions`），
/// 与 `git.binaryPath`、提交信息历史同风格；Finder 扩展不读它，无沙盒影响。
enum DiffPreferences {
    static let storageKey = "diff.options"

    static func load() -> DiffOptions {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return .default }
        return (try? JSONDecoder().decode(DiffOptions.self, from: data)) ?? .default
    }

    static func save(_ options: DiffOptions) {
        if let data = try? JSONEncoder().encode(options) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    // MARK: - 换行

    /// 长行是否在栏内换行。关掉后改为横向滚动（TortoiseGitMerge 的「换行」复选框）。
    /// 与 `DiffOptions` 分开存：它不影响 git 参数，只是显示方式。
    static let wrapStorageKey = "diff.wrapLines"

    static func loadWrap() -> Bool {
        UserDefaults.standard.object(forKey: wrapStorageKey) as? Bool ?? true
    }

    static func saveWrap(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: wrapStorageKey)
    }

    // MARK: - 字体与空白

    static let fontSizeKey = "diff.fontSize"
    static let tabWidthKey = "diff.tabWidth"
    static let showWhitespaceKey = "diff.showWhitespace"
    static let collapseKey = "diff.collapseUnchanged"
    static let backupKey = "diff.backupOriginal"

    /// 字体、Tab 宽度或「显示空白」变化时广播。已打开的差异窗口收到后重算行宽并重绘，
    /// 否则要等下一次交互才会用上新字号（行高已经变了，会短暂显示错位）。
    static let viewOptionsChanged = Notification.Name("TGitDiffViewOptionsChanged")

    static func loadFontSize() -> CGFloat {
        CGFloat(UserDefaults.standard.double(forKey: fontSizeKey))
            .nonZero ?? DiffTextMetrics.defaultFontSize
    }

    static func loadTabWidth() -> Int {
        let value = UserDefaults.standard.integer(forKey: tabWidthKey)
        return value == 0 ? DiffTextMetrics.defaultTabWidth : value
    }

    static func loadShowWhitespace() -> Bool {
        UserDefaults.standard.bool(forKey: showWhitespaceKey)
    }

    static func saveShowWhitespace(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: showWhitespaceKey)
        NotificationCenter.default.post(name: viewOptionsChanged, object: nil)
    }

    /// 折叠未改动段。默认关闭——默认行为是「显示文件全部内容」，
    /// 折叠是给大文件准备的可选开关（对应 TortoiseGitMerge 的 Ctrl+L）。
    static func loadCollapse() -> Bool {
        UserDefaults.standard.bool(forKey: collapseKey)
    }

    static func saveCollapse(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: collapseKey)
    }

    /// 保存前把原文件备份成 `xxx.bak`（对应 TortoiseGitMerge 的 Backup original file）
    static func loadBackupOriginal() -> Bool {
        UserDefaults.standard.bool(forKey: backupKey)
    }

    static func saveBackupOriginal(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: backupKey)
    }

    // MARK: - 二进制差异

    /// 二进制差异视图默认只铺出差异附近的字节（大文件里逐字节翻页没有意义）。
    static let binaryChangesOnlyKey = "diff.binaryChangesOnly"

    static func loadBinaryChangesOnly() -> Bool {
        UserDefaults.standard.object(forKey: binaryChangesOnlyKey) as? Bool ?? true
    }

    static func saveBinaryChangesOnly(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: binaryChangesOnlyKey)
    }

    /// 写入字体设置并立刻应用到全局度量，再广播出去。
    static func saveTypography(fontSize: CGFloat, tabWidth: Int) {
        UserDefaults.standard.set(Double(fontSize), forKey: fontSizeKey)
        UserDefaults.standard.set(tabWidth, forKey: tabWidthKey)
        DiffTextMetrics.apply(fontSize: fontSize, tabWidth: tabWidth)
        NotificationCenter.default.post(name: viewOptionsChanged, object: nil)
    }
}

private extension CGFloat {
    /// UserDefaults 里没存过时 `double(forKey:)` 返回 0，用它区分「没设置」与「设成 0」
    var nonZero: CGFloat? { self > 0 ? self : nil }
}
