import Foundation

/// 取词入口。
///
/// 用「key + 中文兜底」而不是裸 key：漏配的语言直接显示中文原文，
/// 不会在界面上出现 `workbench.empty.title` 这种东西。
///
/// 表放在 `Contents/Resources/<lang>.lproj/Localizable.strings`（见 scripts/build-app.sh），
/// 查的是 `Bundle.main` —— 主 App 就是 bundle 本身，不需要 SwiftPM 资源包。
enum L10n {

    static func t(_ key: String, _ fallback: String) -> String {
        let value = Bundle.main.localizedString(forKey: key, value: fallback, table: nil)
        return value.isEmpty ? fallback : value
    }

    /// 带参数的取词。`arguments` 走 `String(format:)`，占位符用 %d / %@。
    static func t(_ key: String, _ fallback: String, _ arguments: [CVarArg]) -> String {
        String(format: t(key, fallback), arguments: arguments)
    }
}
