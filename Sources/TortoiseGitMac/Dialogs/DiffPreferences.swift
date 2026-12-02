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
}
