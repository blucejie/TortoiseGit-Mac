import SwiftUI
import TGitKit

/// 统一 diff 的渲染视图。
///
/// 三处复用：提交窗口的预览、日志窗口的补丁、独立差异窗口。
/// 刻意不用 `TextEditor`：它无法给单行加背景色，也做不出双列行号。
struct DiffRenderedView: View {
    let diff: UnifiedDiff
    var showsFileHeaders = true
    var emptyText = "没有可显示的差异"

    @State private var collapsed: Set<String> = []

    var body: some View {
        if diff.files.isEmpty {
            EmptyStateView(text: emptyText,
                           systemImage: "equal.circle",
                           detail: diff.rawText.isEmpty ? nil : "git 没有输出差异内容")
        } else {
            // 双向 ScrollView 会把「宽度小于视口」的内容居中显示，纵向 diff 通常很窄，
            // 结果内容会飘在窗口中间。用 GeometryReader 把最小宽度钉到视口宽度并强制左对齐。
            GeometryReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(diff.files) { file in
                            if showsFileHeaders {
                                fileHeader(file)
                            }
                            if !collapsed.contains(file.id) {
                                if file.isBinary {
                                    binaryRow
                                } else {
                                    ForEach(file.hunks) { hunk in
                                        hunkHeader(hunk)
                                        ForEach(hunk.lines) { line in
                                            DiffLineRow(line: line)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .frame(minWidth: proxy.size.width, alignment: .leading)
                    .padding(.bottom, 8)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private func fileHeader(_ file: FileDiff) -> some View {
        HStack(spacing: 6) {
            Image(systemName: collapsed.contains(file.id) ? "chevron.right" : "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 10)

            Image(systemName: iconName(for: file))
                .font(.system(size: 11))
                .foregroundStyle(iconColor(for: file))

            Text(file.displayPath)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)

            if file.isRename {
                Text("← \(file.oldPath)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if file.addedCount > 0 {
                Text("+\(file.addedCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.11, green: 0.55, blue: 0.24))
            }
            if file.deletedCount > 0 {
                Text("-\(file.deletedCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.72, green: 0.16, blue: 0.19))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .underPageBackgroundColor))
        .overlay(alignment: .bottom) {
            Divider().opacity(0.5)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if collapsed.contains(file.id) { collapsed.remove(file.id) }
            else { collapsed.insert(file.id) }
        }
    }

    private func hunkHeader(_ hunk: DiffHunk) -> some View {
        HStack(spacing: 8) {
            Text(hunk.header)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Color(red: 0.29, green: 0.36, blue: 0.52))
            if !hunk.section.isEmpty {
                Text(hunk.section)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(red: 0.29, green: 0.36, blue: 0.52).opacity(0.10))
    }

    private var binaryRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.zipper")
                .foregroundStyle(.secondary)
            Text("二进制文件，无法显示逐行差异")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func iconName(for file: FileDiff) -> String {
        if file.isNew { return "plus.circle.fill" }
        if file.isDeleted { return "minus.circle.fill" }
        if file.isRename { return "arrow.right.circle.fill" }
        return "pencil.circle.fill"
    }

    private func iconColor(for file: FileDiff) -> Color {
        if file.isNew { return Color(red: 0.11, green: 0.55, blue: 0.24) }
        if file.isDeleted { return Color(red: 0.72, green: 0.16, blue: 0.19) }
        if file.isRename { return Color(red: 0.16, green: 0.40, blue: 0.68) }
        return Color(red: 0.80, green: 0.48, blue: 0.10)
    }
}

/// 单行 diff。行号列固定宽度，等宽字体，保证竖直对齐。
struct DiffLineRow: View {
    let line: DiffLine

    private var background: Color {
        switch line.kind {
        case .addition: return Color(red: 0.13, green: 0.60, blue: 0.28).opacity(0.14)
        case .deletion: return Color(red: 0.78, green: 0.20, blue: 0.22).opacity(0.13)
        case .context: return .clear
        case .marker: return Color.secondary.opacity(0.06)
        }
    }

    private var marker: String {
        switch line.kind {
        case .addition: return "+"
        case .deletion: return "−"
        case .context: return " "
        case .marker: return "\\"
        }
    }

    private var markerColor: Color {
        switch line.kind {
        case .addition: return Color(red: 0.13, green: 0.60, blue: 0.28)
        case .deletion: return Color(red: 0.78, green: 0.20, blue: 0.22)
        default: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            lineNumber(line.oldLine)
            lineNumber(line.newLine)
            Text(marker)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(markerColor)
                .frame(width: 14, alignment: .center)
            Text(line.text.isEmpty ? " " : line.text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 12)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 0.5)
        .background(background)
    }

    private func lineNumber(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: 38, alignment: .trailing)
            .padding(.trailing, 4)
    }
}

/// 空状态占位。多处复用，避免每个窗口各写一套。
struct EmptyStateView: View {
    let text: String
    var systemImage = "tray"
    var detail: String?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}
