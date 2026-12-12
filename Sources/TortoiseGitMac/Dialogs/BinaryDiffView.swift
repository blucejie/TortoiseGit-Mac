import AppKit
import SwiftUI
import TGitCore
import TGitKit

/// 二进制文件的差异视图。
///
/// 二进制文件没有「行」，这里按**偏移**对照：两侧第 N 个字节并排显示（十六进制 + ASCII），
/// 不同的字节高亮。计算见 `BinaryDiffModel`；本视图只负责铺排。
///
/// 图像文件默认直接看图（改了什么一眼就能看出来），也可以切回十六进制。
struct BinaryDiffView: View {
    @ObservedObject var state: DiffMergeState

    /// 图像文件：false = 看图，true = 看十六进制
    @State private var showsHex = false
    /// 只铺出差异附近的字节（与文本差异的「折叠未改动段」同一个思路）
    @State private var showsChangesOnly = DiffPreferences.loadBinaryChangesOnly()
    @State private var items: [HexItem] = []
    @State private var changeRows: [Int] = []
    /// 当前落点在 `changeRows` 里的下标
    @State private var currentChange = 0
    @State private var leftImage: NSImage?
    @State private var rightImage: NSImage?
    @State private var jumpText = ""
    /// 请求滚到某一行。递增 token 让「连续跳到同一行」也能触发。
    @State private var scrollTarget: ScrollTarget?

    private var model: BinaryDiffModel? { state.binaryDiff }

    private var isImage: Bool {
        guard let model else { return false }
        return model.leftInfo?.category == .image || model.rightInfo?.category == .image
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()

            if let model {
                summary(model)
                Divider()
                if isImage, !showsHex {
                    imageContent(model)
                } else {
                    BinaryHexScrollView(model: model, items: items, scrollTarget: scrollTarget)
                }
            } else if state.isBinaryLoading {
                EmptyStateView(text: L10n.t("diff.binary.loading", "正在读取二进制内容…"),
                               systemImage: "doc.zipper")
            } else if let errorText = state.binaryErrorText {
                EmptyStateView(text: L10n.t("diff.binary.loadFailed", "无法读取二进制内容"),
                               systemImage: "exclamationmark.triangle", detail: errorText)
            } else {
                EmptyStateView(text: L10n.t("diff.binary.notLineDiff", "二进制文件，无法显示逐行差异"),
                               systemImage: "doc.zipper")
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: state.binaryDiff) {
            // 首次出现与内容变化时都重建：差异行、图像缓存都要跟着换
            if let model { rebuild(model) }
        }
        .onChange(of: showsChangesOnly) { _, value in
            DiffPreferences.saveBinaryChangesOnly(value)
            if let model { items = Self.items(model, onlyChanged: value) }
        }
    }

    // MARK: - 工具栏

    private var controls: some View {
        HStack(spacing: 8) {
            Button { jump(by: -1) } label: {
                Image(systemName: "chevron.up.circle")
            }
            .help(L10n.t("diff.binary.previousChange", "上一处差异"))
            .accessibilityLabel(L10n.t("diff.binary.previousChange", "上一处差异"))
            .keyboardShortcut(.upArrow, modifiers: .option)
            .disabled(changeRows.count < 2)

            Button { jump(by: 1) } label: {
                Image(systemName: "chevron.down.circle")
            }
            .help(L10n.t("diff.binary.nextChange", "下一处差异"))
            .accessibilityLabel(L10n.t("diff.binary.nextChange", "下一处差异"))
            .keyboardShortcut(.downArrow, modifiers: .option)
            .disabled(changeRows.isEmpty)

            Text(positionText)
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .center)
                .monospacedDigit()

            if isImage {
                Divider().frame(height: 14)

                Picker("", selection: $showsHex) {
                    Text(L10n.t("diff.binary.viewMode.image", "图像")).tag(false)
                    Text(L10n.t("diff.binary.viewMode.hex", "十六进制")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
                .help(L10n.t("diff.binary.viewMode.help", "图像文件可以直接看图，也可以切回逐字节对照"))
            }

            Spacer(minLength: 0)

            Toggle(L10n.t("diff.binary.changesOnly", "仅显示差异处"), isOn: $showsChangesOnly)
                .help(L10n.t("diff.binary.changesOnly.help", "只铺出有差异的字节及其前后两行，其余以「已省略」占位"))

            TextField(L10n.t("diff.binary.offset.placeholder", "偏移：0x1A 或十进制"), text: $jumpText)
                .textFieldStyle(.roundedBorder)
                .font(TGType.font(10.5, design: .monospaced))
                .frame(width: 150)
                .onSubmit { jumpToOffset() }
                .help(L10n.t("diff.binary.offset.placeholderHelp", "输入字节偏移后按回车跳转"))
        }
        .controlSize(.small)
        .toggleStyle(.checkbox)
        .font(TGType.font(10.5))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private var positionText: String {
        guard let model else { return "" }
        if model.isIdentical { return L10n.t("diff.view.noChanges", "无差异") }
        guard !changeRows.isEmpty else { return L10n.t("diff.view.noChanges", "无差异") }
        return "\(currentChange + 1) / \(changeRows.count)"
    }

    private func jump(by step: Int) {
        guard !changeRows.isEmpty else { return }
        let count = changeRows.count
        let next = count == 1 ? 0 : ((currentChange + step) % count + count) % count
        currentChange = next
        // 差异行本身一定在「仅显示差异处」的范围内，不需要切回完整视图
        scrollTo(row: changeRows[next])
    }

    private func jumpToOffset() {
        guard let model else { return }
        let trimmed = jumpText.trimmingCharacters(in: .whitespaces)
        let offset: Int?
        if trimmed.lowercased().hasPrefix("0x") {
            offset = Int(trimmed.dropFirst(2), radix: 16)
        } else if trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: "abcdefABCDEF")) != nil {
            offset = Int(trimmed, radix: 16)
        } else {
            offset = Int(trimmed)
        }
        guard let offset, offset >= 0, offset < model.maxByteCount else {
            NSSound.beep()
            return
        }
        guard offset < BinaryDiffModel.maxDisplayBytes else {
            jumpText = L10n.t("diff.binary.offsetTooLarge", "超过 %@ 的部分不铺出",
                              [ByteCountFormatter.string(fromByteCount: Int64(BinaryDiffModel.maxDisplayBytes),
                                                         countStyle: .file)])
            return
        }
        // 任意偏移不一定在「仅显示差异处」的范围内
        showsChangesOnly = false
        scrollTo(row: offset / BinaryDiffModel.bytesPerRow)
    }

    private func scrollTo(row: Int) {
        scrollTarget = ScrollTarget(row: row, token: (scrollTarget?.token ?? 0) &+ 1)
    }

    // MARK: - 数据准备

    private func rebuild(_ model: BinaryDiffModel) {
        leftImage = decodeImage(model, side: .old)
        rightImage = decodeImage(model, side: .new)
        changeRows = model.changeRows
        currentChange = 0
        items = Self.items(model, onlyChanged: showsChangesOnly)
        if showsChangesOnly, let first = changeRows.first {
            scrollTo(row: first)
        }
    }

    private func decodeImage(_ model: BinaryDiffModel, side: BinaryDiffModel.Side) -> NSImage? {
        let info = side == .old ? model.leftInfo : model.rightInfo
        let bytes = side == .old ? model.leftBytes : model.rightBytes
        guard let info, info.category == .image, let bytes else { return nil }
        // 解码图像要在主线程做，几百 MB 的图会把界面卡死，这里直接放弃预览
        guard bytes.count <= 64 * 1024 * 1024 else { return nil }
        return NSImage(data: Data(bytes))
    }

    /// 把文件铺成显示项。「仅显示差异处」时每处差异前后各留两行，其余以「已省略」占位。
    fileprivate static func items(_ model: BinaryDiffModel, onlyChanged: Bool) -> [HexItem] {
        let total = model.rowCount
        guard total > 0 else { return [] }
        let bytesPerRow = BinaryDiffModel.bytesPerRow
        // 一次最多铺这么多行（十六进制没有折叠，几万行足够覆盖任何一个屏幕）
        let limit = 20_000

        func skipped(from row: Int, to end: Int) -> HexItem {
            .skipped(offset: row * bytesPerRow, count: (end - row) * bytesPerRow)
        }

        guard onlyChanged, !model.isIdentical else {
            let shown = min(total, limit)
            var items = (0..<shown).map { HexItem.row(offset: $0 * bytesPerRow) }
            if shown < total { items.append(skipped(from: shown, to: total)) }
            return items
        }

        var keep = [Bool](repeating: false, count: total)
        for row in 0..<total where model.rowHasChanges(row) {
            for nearby in max(0, row - 2)...min(total - 1, row + 2) { keep[nearby] = true }
        }

        var items: [HexItem] = []
        var emitted = 0
        var cursor = 0
        while cursor < total {
            if !keep[cursor] {
                let start = cursor
                while cursor < total, !keep[cursor] { cursor += 1 }
                items.append(skipped(from: start, to: cursor))
                continue
            }
            let start = cursor
            while cursor < total, keep[cursor] { cursor += 1 }
            for row in start..<cursor {
                if emitted == limit {
                    items.append(skipped(from: row, to: total))
                    return items
                }
                items.append(.row(offset: row * bytesPerRow))
                emitted += 1
            }
        }
        return items
    }

    // MARK: - 概要

    private func summary(_ model: BinaryDiffModel) -> some View {
        VStack(spacing: 7) {
            HStack(alignment: .top, spacing: 0) {
                infoColumn(title: L10n.t("diff.binary.summary.oldTitle", "旧版本（左）"),
                           info: model.leftInfo, exists: model.hasBytes(on: .old))
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1)
                infoColumn(title: L10n.t("diff.binary.summary.newTitle", "新版本（右）"),
                           info: model.rightInfo, exists: model.hasBytes(on: .new))
            }
            .fixedSize(horizontal: false, vertical: true)

            Text(model.summary)
                .font(TGType.font(10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func infoColumn(title: String, info: BinaryFileInfo?, exists: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(TGType.font(10, weight: .medium))
                .foregroundStyle(.secondary)
            if exists, let info {
                Text(info.sizeText)
                    .font(TGType.font(11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                Text(info.label)
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.t("diff.binary.info.absent", "（不存在）"))
                    .font(TGType.font(11.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }

    // MARK: - 图像

    private func imageContent(_ model: BinaryDiffModel) -> some View {
        ScrollView([.vertical, .horizontal]) {
            HStack(alignment: .top, spacing: 0) {
                imagePane(title: L10n.t("diff.binary.image.oldTitle", "旧版本"),
                          image: leftImage, info: model.leftInfo, exists: model.hasBytes(on: .old))
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1)
                imagePane(title: L10n.t("diff.binary.image.newTitle", "新版本"),
                          image: rightImage, info: model.rightInfo, exists: model.hasBytes(on: .new))
            }
            .frame(minWidth: 640, alignment: .top)
            .padding(.vertical, 12)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func imagePane(title: String, image: NSImage?, info: BinaryFileInfo?, exists: Bool) -> some View {
        VStack(spacing: 6) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .frame(maxHeight: 420)
                    .accessibilityLabel(L10n.t("diff.binary.image.accessibilityLabel", "%@图像", [title]))
                if let representation = image.representations.first {
                    Text(L10n.t("diff.binary.image.pixelSize", "%d × %d 像素",
                                [representation.pixelsWide, representation.pixelsHigh]))
                        .font(TGType.font(10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } else {
                Text(exists
                     ? L10n.t("diff.binary.image.unpreviewable", "无法预览这个格式，请切换到十六进制查看")
                     : L10n.t("diff.binary.image.absent", "该版本中不存在"))
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .padding(12)
    }
}

// MARK: - 滚动

fileprivate struct ScrollTarget: Equatable {
    let row: Int
    let token: Int
}

/// 十六进制对照的滚动区域。单独拆出来是为了持有 `ScrollViewReader`：
/// 「上一处 / 下一处」与偏移跳转都通过 `scrollTarget` 落到某一行。
fileprivate struct BinaryHexScrollView: View {
    let model: BinaryDiffModel
    let items: [HexItem]
    let scrollTarget: ScrollTarget?

    var body: some View {
        GeometryReader { geo in
            // 和文本差异同一套骨架：窗口对半分给两栏，1pt 分隔线落在正中。
            // 栏宽再窄也不能把十六进制 + ASCII 切掉，那时候转而横向滚动。
            let paneWidth = max(BinaryHexRowView.minPaneWidth, (geo.size.width - 1) / 2)
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            switch item {
                            case .row(let offset):
                                BinaryHexRowView(model: model, offset: offset, paneWidth: paneWidth)
                                    .id(item.id)
                            case .skipped(let offset, let count):
                                BinarySkippedRowView(offset: offset, count: count)
                                    .id(item.id)
                            }
                        }
                    }
                    // 内容比可视区矮时双向 ScrollView 会把它竖直居中，把最小高度顶到可视高度
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                    .padding(.bottom, 8)
                }
                .onAppear { performScroll(proxy) }
                .onChange(of: scrollTarget) { _, _ in performScroll(proxy) }
            }
        }
    }

    private func performScroll(_ proxy: ScrollViewProxy) {
        guard let target = scrollTarget else { return }
        // LazyVStack 里还没布局的行 scrollTo 找不到，等一拍再滚
        DispatchQueue.main.async {
            proxy.scrollTo("r\(target.row * BinaryDiffModel.bytesPerRow)", anchor: .top)
        }
    }
}

/// 十六进制视图里的一项：一行字节，或一段被省略的字节。
fileprivate enum HexItem: Identifiable {
    case row(offset: Int)
    case skipped(offset: Int, count: Int)

    var id: String {
        switch self {
        case .row(let offset): return "r\(offset)"
        case .skipped(let offset, _): return "s\(offset)"
        }
    }
}

// MARK: - 单行

/// 一行 8 个字节的对照：左栏 = 偏移 + 旧侧（十六进制 + ASCII），右栏 = 偏移 + 新侧。
/// 两栏等宽、各占窗口一半，分隔线在正中——和文本差异的 `MergeRowView` 同一套骨架。
private struct BinaryHexRowView: View {
    let model: BinaryDiffModel
    let offset: Int
    let paneWidth: CGFloat

    private static let bytesPerRow = BinaryDiffModel.bytesPerRow
    /// 偏移列宽度（8 位十六进制 + 右留白），与文本差异的行号列同理，内嵌在每一栏里
    private static let offsetWidth: CGFloat = 68

    /// 窗口再窄也要放得下一栏的内容：偏移列 + 8 字节（每字节 3 列十六进制）+ ASCII + 间距
    static var minPaneWidth: CGFloat {
        offsetWidth + DiffTextMetrics.advance * CGFloat(bytesPerRow * 4) + 28
    }

    private var monoFont: Font {
        .system(size: DiffTextMetrics.fontSize, design: .monospaced)
    }

    var body: some View {
        HStack(spacing: 0) {
            pane(.old, highlight: DiffTheme.inlineDeleted)
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
            pane(.new, highlight: DiffTheme.inlineAdded)
        }
        .frame(height: DiffTextMetrics.lineHeight)
    }

    private func pane(_ side: BinaryDiffModel.Side, highlight: Color) -> some View {
        HStack(spacing: 0) {
            Text(String(format: "%08X", offset))
                .font(TGType.font(10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: Self.offsetWidth - 10, alignment: .trailing)
                .padding(.trailing, 10)
                .help(L10n.t("diff.binary.offset.help", "字节偏移：%d", [offset]))

            HStack(spacing: 0) {
                Text(hexText(side, highlight: highlight))
                    .fixedSize(horizontal: true, vertical: false)
                Text(asciiText(side, highlight: highlight))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.leading, 8)
            }
            .font(monoFont)
            .foregroundStyle(.primary)
            .textSelection(.enabled)
        }
        .frame(width: paneWidth, alignment: .leading)
        .clipped()
    }

    /// 十六进制列。每个字节一段富文本，有差异的单独上底色——
    /// 用一个 `Text` 承载整行，避免每行堆出几十个 `Text` 视图。
    private func hexText(_ side: BinaryDiffModel.Side, highlight: Color) -> AttributedString {
        var result = AttributedString()
        for index in 0..<Self.bytesPerRow {
            guard let byte = model.byte(side, at: offset + index) else {
                result += AttributedString("   ")
                continue
            }
            var piece = AttributedString(String(format: "%02X ", byte))
            if model.isChanged(side, at: offset + index) { piece.backgroundColor = highlight }
            result += piece
        }
        return result
    }

    /// ASCII 列。可打印字符原样显示，其余（控制字符、高位字节）画成中点。
    private func asciiText(_ side: BinaryDiffModel.Side, highlight: Color) -> AttributedString {
        var result = AttributedString()
        for index in 0..<Self.bytesPerRow {
            guard let byte = model.byte(side, at: offset + index) else {
                result += AttributedString(" ")
                continue
            }
            let printable = byte >= 0x20 && byte <= 0x7E
            var piece = AttributedString(printable ? String(UnicodeScalar(byte)) : "·")
            if !printable { piece.foregroundColor = .secondary }
            if model.isChanged(side, at: offset + index) { piece.backgroundColor = highlight }
            result += piece
        }
        return result
    }
}

/// 「已省略」占位行。
private struct BinarySkippedRowView: View {
    let offset: Int
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "ellipsis")
            Text(L10n.t("diff.binary.skipped",
                        "已省略 %@（偏移 %@ 起）",
                        [ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file),
                         String(format: "0x%X", offset)]))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(TGType.font(10))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
