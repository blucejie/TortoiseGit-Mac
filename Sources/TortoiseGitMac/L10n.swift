import Foundation
import SwiftUI

/// 取词入口。
///
/// 用「key + 中文兜底」而不是裸 key：漏配的语言直接显示中文原文，
/// 不会在界面上出现 `workbench.empty.title` 这种东西。
///
/// 不走 `Bundle.main.localizedString`：bundle 的语言表在启动时按 `AppleLanguages`
/// 选定，运行时改不了、切语言只能重启。这里自己按设置加载对应 `.lproj` 子 bundle，
/// 所以切换立即生效。
///
/// 表放在 `Contents/Resources/<lang>.lproj/Localizable.strings`（见 scripts/build-app.sh）。
enum L10n {

    /// 语言切换后广播，视图收到后重建取词。
    static let didChange = Notification.Name("tgit.l10nDidChange")

    static func t(_ key: String, _ fallback: String) -> String {
        let value = bundle.localizedString(forKey: key, value: fallback, table: nil)
        return value.isEmpty ? fallback : value
    }

    /// 带参数的取词。`arguments` 走 `String(format:)`，占位符用 %d / %@。
    static func t(_ key: String, _ fallback: String, _ arguments: [CVarArg]) -> String {
        String(format: t(key, fallback), arguments: arguments)
    }

    /// 清掉缓存的子 bundle 并广播。设置里切换语言时调用。
    static func refresh() {
        bundlesLock.lock()
        bundles.removeAll()
        bundlesLock.unlock()
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    // MARK: - 私有

    private static let bundlesLock = NSLock()
    private static var bundles: [String: Bundle] = [:]

    /// 当前语言对应的取词 bundle。
    /// `system` 直接用 Bundle.main（它自己按系统语言解析）；
    /// 指定语言则显式加载该语言的 .lproj，绕开启动时的语言选择。
    private static var bundle: Bundle {
        let language = AppPreferences.language
        if language == .system { return .main }
        bundlesLock.lock()
        defer { bundlesLock.unlock() }
        if let cached = bundles[language.rawValue] { return cached }
        // .lproj 目录名是 Apple 语言码（zh-Hans / en），与枚举 rawValue 一致
        guard let path = Bundle.main.path(forResource: language.rawValue,
                                          ofType: "lproj"),
              let sub = Bundle(path: path) else {
            return .main
        }
        bundles[language.rawValue] = sub
        return sub
    }
}

/// 包住窗口根视图：语言切换时用 `.id(tick)` 重建整棵视图树。
///
/// 视图持有的 session 都是引用类型，重建只丢视图自己的 `@State`
/// （过滤框内容、选中项这类临时的），扫描结果、日志、差异内容都在 session 里，不受影响。
///
/// SwiftUI 的取词发生在 body 求值时，不重建视图，已打开的窗口文案就不会变。
struct LanguageAware<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @State private var tick = 0

    var body: some View {
        content()
            .id(tick)
            .onReceive(NotificationCenter.default.publisher(for: L10n.didChange)) { _ in
                tick += 1
            }
    }
}
