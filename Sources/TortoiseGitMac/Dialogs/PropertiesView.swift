import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class PropertiesSession: ObservableObject {
    let root: URL
    let path: String
    private let repository: GitRepository

    @Published private(set) var items: [GitRepository.PropertyItem] = []
    @Published private(set) var isLoading = false

    init(root: URL, repository: GitRepository, path: String) {
        self.root = root
        self.repository = repository
        self.path = path
    }

    var title: String { (path as NSString).lastPathComponent }

    var absolutePath: String { root.appendingPathComponent(path).path }

    /// 保持 "磁盘 / 内容 / git 索引 / 最近提交 / 属性 / 忽略规则" 的固定顺序
    var groups: [(name: String, items: [GitRepository.PropertyItem])] {
        var order: [String] = []
        var map: [String: [GitRepository.PropertyItem]] = [:]
        for item in items {
            if map[item.group] == nil { order.append(item.group) }
            map[item.group, default: []].append(item)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    func load() async {
        isLoading = true
        items = await repository.properties(of: path)
        isLoading = false
    }

    func copyAll() {
        let text = groups.flatMap { group in
            group.items.map { "\(group.name).\($0.key): \($0.value)" }
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct PropertiesView: View {
    @ObservedObject var session: PropertiesSession

    var body: some View {
        DialogScaffold(icon: "info.circle",
                       title: L10n.t("properties.title", "属性 — %@", [session.title]),
                       subtitle: session.path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    ForEach(Array(session.groups.enumerated()), id: \.offset) { _, group in
                        section(group.name, group.items)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        } footer: {
            if session.isLoading { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.t("workbench.reveal.context", "在 Finder 中显示")) {
                NSWorkspace.shared.selectFile(session.absolutePath, inFileViewerRootedAtPath: session.root.path)
            }
            Button(L10n.t("properties.copyAll", "复制全部")) { session.copyAll() }
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 560, minHeight: 480)
        .task { await session.load() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: session.absolutePath))
                .resizable()
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(TGType.font(13, weight: .semibold))
                Text(session.path)
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
            Spacer()
        }
    }

    private func section(_ name: String, _ items: [GitRepository.PropertyItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name)
                .font(TGType.font(10, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .top, spacing: 10) {
                        Text(item.key)
                            .font(TGType.font(11))
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .trailing)
                        Text(item.value)
                            .font(TGType.font(11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .background(index.isMultiple(of: 2) ? Color.secondary.opacity(0.06) : Color.clear)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }
}
