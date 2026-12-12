import SwiftUI
import TGitCore

/// 包住窗口根视图：语言切换时用 `.id(tick)` 重建整棵视图树。
///
/// 视图持有的 session 都是引用类型，重建只丢视图自己的 `@State`
/// （过滤框内容、选中项这类临时的），扫描结果、日志、差异内容都在 session 里，不受影响。
///
/// SwiftUI 的取词发生在 body 求值时，不重建视图，已打开的窗口文案就不会变。
/// 同时把 locale 注入环境：`Text(date, format:)` 这类按 locale 渲染的视图跟着换语言，
/// 否则英文界面里还会出现中文日期。
struct LanguageAware<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @State private var tick = 0

    var body: some View {
        content()
            .environment(\.locale, L10n.locale)
            .id(tick)
            .onReceive(NotificationCenter.default.publisher(for: L10n.didChange)) { _ in
                tick += 1
            }
    }
}