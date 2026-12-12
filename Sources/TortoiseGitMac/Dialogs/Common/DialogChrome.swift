import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 对话框的公共外壳。
///
/// 项目里有十几个专用窗口，每个都重复写"标题栏 + 内容 + 底栏"很容易走形；
/// 这里把三段式布局、间距、字号固化下来，各窗口只提供内容区。
struct DialogScaffold<Content: View, Footer: View>: View {
    let icon: String
    let title: String
    var subtitle: String?
    @ViewBuilder var content: () -> Content
    @ViewBuilder var footer: () -> Footer

    init(icon: String,
         title: String,
         subtitle: String? = nil,
         @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder footer: @escaping () -> Footer) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.content = content
        self.footer = footer
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(TGType.font(12, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(TGType.font(12, weight: .semibold))
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(TGType.font(10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 8) {
                footer()
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}

/// 统一的关闭动作。
///
/// 这些窗口是手工创建的 NSWindow，不是 SwiftUI 的场景，
/// 所以 `@Environment(\.dismiss)` 不保证有效，直接关 key window 最稳。
@MainActor
enum DialogClose {
    static func current() {
        if let window = NSApp.keyWindow {
            window.performClose(nil)
        } else {
            NSApp.windows.last?.performClose(nil)
        }
    }
}

/// 执行状态提示条（成功 / 失败 / 警告）。
struct DialogNoticeBar: View {
    let level: RepoSession.Notice.Level
    let text: String
    let detail: String?
    var onDismiss: (() -> Void)?

    private var tint: Color {
        switch level {
        case .success: return .green
        case .failure: return .red
        case .warning: return .orange
        case .info: return .accentColor
        }
    }

    private var icon: String {
        switch level {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .font(TGType.font(11))
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(TGType.font(11, weight: .medium))
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(TGType.font(10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(TGType.font(9, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help(L10n.t("dialog.closeHint", "关闭提示"))
                .accessibilityLabel(L10n.t("dialog.closeHint", "关闭提示"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(0.25)))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .modifier(NoticeAppearAnimation())
    }
}

/// 通知条出现时淡入 + 轻微下落。
///
/// 只动「出现」这一侧：消失由调用点的 `if let notice` 决定，八十处调用点各自包一层
/// `withAnimation` 不划算。减弱动态效果打开时直接出现，不做位移。
private struct NoticeAppearAnimation: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : -5)
            .onAppear {
                guard !reduceMotion else {
                    shown = true
                    return
                }
                withAnimation(.snappy(duration: 0.18)) { shown = true }
            }
    }
}

/// 命令输出控制台。
struct CommandConsole: View {
    let lines: [String]
    var height: CGFloat = 120

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line.isEmpty ? " " : line)
                            .font(TGType.font(10, design: .monospaced))
                            .foregroundStyle(line.hasPrefix("!") ? Color.red : Color.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(8)
            }
            .frame(height: height)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.18)))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .onChange(of: lines.count) { _, _ in
                if let last = lines.indices.last {
                    proxy.scrollTo(last, anchor: .bottom)
                }
            }
        }
    }
}

/// 表单行：左标签固定宽度，右侧任意控件。
struct FormRow<Content: View>: View {
    let label: String
    var width: CGFloat = 92
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(TGType.font(11))
                .foregroundStyle(.secondary)
                .frame(width: width, alignment: .trailing)
            content()
                .font(TGType.font(11))
        }
    }
}

/// 空状态提示。
struct EmptyHint: View {
    let icon: String
    let text: String
    var detail: String?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(TGType.font(24, weight: .light))
                .foregroundStyle(.quaternary)
            Text(text)
                .font(TGType.font(11.5))
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(TGType.font(10))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

/// 异步动作的执行状态：忙碌标记、逐行输出、最终错误。
///
/// 所有会改仓库的窗口都用它，保证「点了执行 → 看得到 git 在做什么 → 失败有原文」这个闭环。
@MainActor
final class ActionSession: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var output: [String] = []
    @Published var errorText: String?
    @Published private(set) var succeeded = false

    var isFailed: Bool { errorText != nil }

    func log(_ line: String) {
        output.append(line)
        if output.count > 500 { output.removeFirst(output.count - 500) }
    }

    /// 执行一个动作；返回是否成功。`work` 返回的字符串会作为一行输出。
    @discardableResult
    func run(_ label: String, _ work: @escaping () async throws -> String?) async -> Bool {
        guard !busy else { return false }
        busy = true
        errorText = nil
        log("▶ \(label)")
        do {
            if let text = try await work() {
                for line in text.split(separator: "\n") { log(String(line)) }
            }
            succeeded = true
            log(L10n.t("action.done", "✓ 完成"))
            busy = false
            return true
        } catch {
            let message = (error as? GitError)?.description ?? String(describing: error)
            errorText = message
            succeeded = false
            for line in message.split(separator: "\n") { log("! " + String(line)) }
            busy = false
            return false
        }
    }

    func reset() {
        output.removeAll()
        errorText = nil
        succeeded = false
        busy = false
    }
}

/// 在 Finder 里定位一个路径。
func revealInFinder(_ path: String) {
    NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: (path as NSString).deletingLastPathComponent)
}

/// 打开一个目录的 Finder 窗口，不选中任何条目。
///
/// 仓库根目录用这个而不是 `revealInFinder`：后者的效果是在父目录里选中仓库，
/// 仓库一般放在很深的路径下，用户看到的是父目录而不是仓库本身。
func openFolderInFinder(_ path: String) {
    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
}

/// 会改仓库的对话框的公共基类：忙碌状态 + 输出日志 + 结果提示。
///
/// 用继承而不是把 ActionSession 塞进每个 session：SwiftUI 不会因为子对象
/// 的 objectWillChange 而刷新父视图，嵌一个 ObservableObject 反而要多接一层监听。
@MainActor
class DialogSession: ObservableObject {
    struct Message {
        let text: String
        var detail: String?
        var isError: Bool = false
    }

    @Published private(set) var busy = false
    @Published private(set) var output: [String] = []
    @Published var notice: Message?

    func log(_ line: String) {
        for part in line.split(separator: "\n") {
            output.append(String(part))
        }
        if output.count > 400 { output.removeFirst(output.count - 400) }
    }

    @discardableResult
    func perform(_ label: String, _ work: @escaping () async throws -> String?) async -> Bool {
        guard !busy else { return false }
        busy = true
        notice = nil
        log("▶ \(label)")
        let startedAt = Date()
        LongTaskNotifier.shared.prepare()
        do {
            if let text = try await work(), !text.isEmpty { log(text) }
            log(L10n.t("action.done", "✓ 完成"))
            busy = false
            LongTaskNotifier.shared.finish(label: label, ok: true, detail: nil,
                                           duration: Date().timeIntervalSince(startedAt),
                                           context: notificationContext)
            return true
        } catch {
            let text = (error as? GitError)?.description ?? String(describing: error)
            notice = Message(text: L10n.t("action.failed", "%@失败", [label]), detail: text, isError: true)
            log("! " + text)
            busy = false
            LongTaskNotifier.shared.finish(label: label, ok: false, detail: text,
                                           duration: Date().timeIntervalSince(startedAt),
                                           context: notificationContext)
            return false
        }
    }

    /// 通知正文里的对象名（仓库 / 目标目录），子类按需要覆盖。
    var notificationContext: String? { nil }

    func succeed(_ text: String, detail: String? = nil) {
        notice = Message(text: text, detail: detail, isError: false)
    }

    func clearNotice() { notice = nil }
}

/// 需要"先选中一个文件"才能进行的操作，被从仓库根触发时的提示。
struct EmptyTargetView: View {
    let verb: TGVerb

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "cursorarrow.click")
                .font(TGType.font(24, weight: .light))
                .foregroundStyle(.quaternary)
            Text(L10n.t("action.selectFileRequired", "「%@」需要选中一个文件", [FeatureNaming.display(verb)]))
                .font(TGType.font(12, weight: .medium))
            Text(L10n.t("action.selectFileHint", "在 Finder 里右键点中某个文件再试一次。"))
                .font(TGType.font(10.5))
                .foregroundStyle(.secondary)
            Button(L10n.t("common.gotIt", "知道了")) { DialogClose.current() }
                .keyboardShortcut(.defaultAction)
                .controlSize(.small)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
