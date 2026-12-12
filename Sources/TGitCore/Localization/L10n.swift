import Foundation
import os

/// 取词入口。App、Finder 扩展、引擎层共用这一份实现。
///
/// 用「key + 中文兜底」而不是裸 key：漏配的语言直接显示中文原文，
/// 不会在界面上出现 `workbench.empty.title` 这种东西。
///
/// 不走 `Bundle.main.localizedString` 的系统语言选择：bundle 的语言表在启动时按
/// `AppleLanguages` 选定，运行时改不了、切语言只能重启。这里自己按设置加载对应
/// `.lproj` 子 bundle，所以切换立即生效。
///
/// 表放在 `Contents/Resources/<lang>.lproj/Localizable.strings`（见 scripts/build-app.sh），
/// Finder 扩展的 `.appex` 里也有一份（扩展进程的 Bundle.main 是 appex）。
public enum L10n {

    /// 语言切换后广播，视图收到后重建取词。
    public static let didChange = Notification.Name("tgit.l10nDidChange")

    /// 语言偏好的 UserDefaults 键。App 存在自己的域里，并往 App Group 域镜像一份给扩展。
    public static let defaultsKey = "tgit.language"

    // MARK: - 取词

    public static func t(_ key: String, _ fallback: String) -> String {
        let value = bundle.localizedString(forKey: key, value: fallback, table: nil)
        return value.isEmpty ? fallback : value
    }

    /// 带参数的取词。`arguments` 走 `String(format:)`，占位符用 %d / %@ / %.0f。
    public static func t(_ key: String, _ fallback: String, _ arguments: [CVarArg]) -> String {
        String(format: t(key, fallback), arguments: arguments)
    }

    // MARK: - 语言

    /// 当前语言码（`zh-Hans` / `en`），nil 表示跟随系统。
    public static var languageCode: String? {
        snapshot.withLockUnchecked { $0.languageCode }
    }

    /// 给 SwiftUI `.environment(\.locale, ...)` 与 DateFormatter 用的 locale。
    public static var locale: Locale {
        guard let code = languageCode else { return .current }
        return Locale(identifier: code)
    }

    /// 切换语言。语言没变时直接返回，避免无谓的通知与视图重建。
    public static func setLanguage(_ code: String?) {
        let changed: Bool = snapshot.withLockUnchecked { state in
            guard state.languageCode != code else { return false }
            state = Snapshot(languageCode: code, bundle: resolveBundle(code))
            return true
        }
        guard changed else { return }
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// 清掉缓存的子 bundle 并广播。设置里切换语言、或测试里改表后调用。
    public static func refresh() {
        snapshot.withLockUnchecked { state in
            state = Snapshot(languageCode: state.languageCode,
                              bundle: resolveBundle(state.languageCode))
        }
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    // MARK: - 私有

    private struct Snapshot {
        var languageCode: String?
        var bundle: Bundle
    }

    /// 读多写少：取词发生在每次视图求值，用 unfair lock 的临界区只做一次指针读取。
    private static let snapshot = OSAllocatedUnfairLock(
        initialState: Snapshot(languageCode: nil, bundle: .main)
    )

    private static var bundle: Bundle {
        snapshot.withLockUnchecked { $0.bundle }
    }

    /// `system`（nil）直接用 Bundle.main（它自己按系统语言解析）；
    /// 指定语言则显式加载该语言的 .lproj，绕开启动时的语言选择。
    /// .lproj 目录名是 Apple 语言码（zh-Hans / en），与设置里存的 rawValue 一致。
    private static func resolveBundle(_ code: String?) -> Bundle {
        guard let code else { return .main }
        guard let path = Bundle.main.path(forResource: code, ofType: "lproj"),
              let sub = Bundle(path: path) else {
            return .main
        }
        return sub
    }
}