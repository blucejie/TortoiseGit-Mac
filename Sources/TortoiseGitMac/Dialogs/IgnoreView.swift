import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class IgnoreSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var entries: [StatusEntry] = []
    @Published var selectedPaths: Set<String> = []
    @Published var pattern = ""
    @Published var useCustomPattern = false
    @Published private(set) var isLoading = false
    @Published private(set) var gitignoreContent = ""

    init(root: URL, repository: GitRepository, preselect: [String] = []) {
        self.root = root
        self.repository = repository
        self.selectedPaths = Set(preselect)
    }

    var selectedEntries: [StatusEntry] { entries.filter { selectedPaths.contains($0.path) } }

    /// 默认规则：单个文件用 `/路径`，同类扩展名可改成 `*.ext`。
    var suggestedPattern: String {
        guard let first = selectedEntries.first else { return "" }
        if selectedEntries.count == 1 {
            return "/" + first.path
        }
        let extensions = Set(selectedEntries.map { ($0.path as NSString).pathExtension }).filter { !$0.isEmpty }
        if extensions.count == 1, let ext = extensions.first {
            return "*.\(ext)"
        }
        return "/" + ((first.path as NSString).deletingLastPathComponent)
    }

    func load() async {
        isLoading = true
        do {
            let snapshot = try await repository.status(includeIgnored: false)
            // 只列未跟踪与已修改：已忽略的再点忽略没有意义
            entries = snapshot.entries.filter { $0.kind == .untracked || $0.kind == .tracked }
            gitignoreContent = (try? String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8)) ?? ""
            if !useCustomPattern { pattern = suggestedPattern }
        } catch {
            notice = Message(text: L10n.t("ignore.error.loadFailed", "读取状态失败"), detail: (error as? GitError)?.description ?? "\(error)", isError: true)
        }
        isLoading = false
    }

    func apply() async {
        guard !selectedEntries.isEmpty else {
            notice = Message(text: L10n.t("ignore.error.selectFirst", "先选择要忽略的文件"), isError: true)
            return
        }
        let rule = useCustomPattern ? pattern.trimmingCharacters(in: .whitespaces) : nil
        let ok = await perform(L10n.t("ignore.action.apply", "写入 .gitignore（%d 项）", [selectedEntries.count])) {
            let messages = try await self.repository.ignore(entries: self.selectedEntries, pattern: rule)
            if !messages.isEmpty {
                throw GitError.nonZeroExit(-1, messages.joined(separator: "\n"))
            }
            return L10n.t("ignore.notice.rule", "规则：%@", [rule ?? self.suggestedPattern])
        }
        if ok {
            succeed(L10n.t("ignore.notice.done", "已忽略 %d 项", [selectedEntries.count]))
            // 提交窗口等其他仓库窗口据此重新读状态，否则被忽略的文件还留在列表里
            NotificationCenter.default.post(name: .tgitIgnoreRulesChanged, object: root)
            await load()
        }
    }
}

extension Notification.Name {
    /// `.gitignore` 被本 App 改写；`object` 是仓库根 URL。
    static let tgitIgnoreRulesChanged = Notification.Name("tgit.ignoreRulesChanged")
}

struct IgnoreView: View {
    @ObservedObject var session: IgnoreSession

    var body: some View {
        DialogScaffold(icon: "eye.slash",
                       title: L10n.t("ignore.title", "忽略 — %@", [session.root.lastPathComponent]),
                       subtitle: L10n.t("ignore.subtitle", "写入 .gitignore")) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                controls
                Divider()
                if session.entries.isEmpty {
                    EmptyHint(icon: "checkmark.circle", text: L10n.t("ignore.empty", "没有可忽略的条目"))
                } else {
                    list
                }
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Text(L10n.t("ignore.selected", "%d 项已选", [session.selectedPaths.count]))
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
            Spacer()
            Button(L10n.t("verb.ignore", "忽略")) { Task { await session.apply() } }
                .keyboardShortcut(.defaultAction)
                .disabled(session.selectedPaths.isEmpty || session.busy)
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 720, minHeight: 540)
        .task { await session.load() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle(L10n.t("ignore.option.custom", "使用自定义规则"), isOn: $session.useCustomPattern)
                    .toggleStyle(.checkbox)
                    .font(TGType.font(10.5))
                TextField(session.suggestedPattern.isEmpty
                              ? L10n.t("ignore.field.patternPlaceholder", "/路径")
                              : session.suggestedPattern,
                          text: $session.pattern)
                    .textFieldStyle(.roundedBorder)
                    .font(TGType.font(11, design: .monospaced))
                    .frame(width: 240)
                    .disabled(!session.useCustomPattern)
                if !session.useCustomPattern && !session.suggestedPattern.isEmpty {
                    Text(L10n.t("ignore.preview", "将写入：%@", [session.suggestedPattern]))
                        .font(TGType.font(9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            Text(L10n.t("ignore.hint", "已跟踪的文件即使写了规则也不会生效，所以「忽略」会同时把它们从索引里移除（磁盘文件保留）。"))
                .font(TGType.font(9.5))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(session.entries) { entry in
                    row(entry)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func row(_ entry: StatusEntry) -> some View {
        let isOn = session.selectedPaths.contains(entry.path)
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { session.selectedPaths.contains(entry.path) },
                set: { value in
                    if value { session.selectedPaths.insert(entry.path) }
                    else { session.selectedPaths.remove(entry.path) }
                    if !session.useCustomPattern { session.pattern = session.suggestedPattern }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()

            Image(systemName: entry.kind == .untracked ? "questionmark.square.dashed" : "doc.text")
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            Text(entry.path)
                .font(TGType.font(11))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(entry.statusText)
                .font(TGType.font(9.5))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .background(isOn ? Color.accentColor.opacity(0.08) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if isOn { session.selectedPaths.remove(entry.path) }
            else { session.selectedPaths.insert(entry.path) }
            if !session.useCustomPattern { session.pattern = session.suggestedPattern }
        }
    }
}
