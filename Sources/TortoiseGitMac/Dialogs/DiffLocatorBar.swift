import SwiftUI
import TGitCore

/// 差异视图的滚动位置。单独成对象，避免每一帧滚动都把整个差异视图的 body 重算一遍。
@MainActor
final class DiffScrollTracker: ObservableObject {
    @Published private(set) var offsetY: CGFloat = 0
    @Published private(set) var viewportHeight: CGFloat = 0
    @Published private(set) var contentHeight: CGFloat = 0

    func update(offsetY: CGFloat, viewport: CGFloat, content: CGFloat) {
        // 亚像素抖动不算变化，否则滚动时定位条会一直在重绘
        let newOffset = max(offsetY, 0)
        guard abs(newOffset - self.offsetY) > 0.5
            || abs(viewport - viewportHeight) > 0.5
            || abs(content - contentHeight) > 0.5 else { return }
        self.offsetY = newOffset
        viewportHeight = viewport
        contentHeight = content
    }

    /// 视口在整份内容里的位置（0...1）。定位条据此画方框。
    var visibleFraction: (start: Double, length: Double) {
        guard contentHeight > 0, viewportHeight > 0 else { return (0, 1) }
        let start = min(max(Double(offsetY / contentHeight), 0), 1)
        let length = min(Double(viewportHeight / contentHeight), 1)
        return (start, length)
    }
}

/// 挂在 ScrollView 内容背后的探针，把滚动偏移与内容高度报给 `DiffScrollTracker`。
struct DiffScrollMetricsProbe: View {
    let onUpdate: (CGFloat, CGFloat) -> Void

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .named(DiffMergeView.scrollSpace))
            Color.clear
                .onAppear {
                    onUpdate(-frame.minY, proxy.size.height)
                }
                .onChange(of: frame.minY) { _, minY in
                    onUpdate(-minY, proxy.size.height)
                }
                .onChange(of: proxy.size.height) { _, height in
                    onUpdate(-frame.minY, height)
                }
        }
    }
}

/// 左侧改动定位条：竖条上每一道小横线是一个差异块的位置，
/// 半透明方框表示当前视口，点或拖动可直接跳到文件相应位置。
/// 对应 TortoiseGitMerge 窗口左侧的 locator bar。
struct DiffLocatorBar: View {
    @ObservedObject var state: DiffMergeState
    @ObservedObject var tracker: DiffScrollTracker

    static let width: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let height = max(geo.size.height, 1)
            ZStack(alignment: .topLeading) {
                Color(nsColor: .underPageBackgroundColor)

                ForEach(Array(state.changeMarkFractions.enumerated()), id: \.offset) { _, fraction in
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.65))
                        .frame(height: 2)
                        .offset(y: min(CGFloat(fraction) * height, height - 2))
                }

                viewportBox(height: height)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        state.scroll(toFraction: value.location.y / height)
                    }
            )
            .help(L10n.t("diff.locator.help", "拖动跳到文件任意位置；蓝色小横线是差异块"))
        }
        .frame(width: Self.width)
    }

    private func viewportBox(height: CGFloat) -> some View {
        let fraction = tracker.visibleFraction
        let boxHeight = max(height * CGFloat(fraction.length), 10)
        let y = min(height * CGFloat(fraction.start), max(height - boxHeight, 0))
        return RoundedRectangle(cornerRadius: 2)
            .fill(Color.secondary.opacity(0.16))
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color.secondary.opacity(0.45), lineWidth: 0.5)
            )
            .frame(width: Self.width - 1, height: boxHeight)
            .offset(y: y)
            .allowsHitTesting(false)
    }
}

/// 被折叠的未改动行：一行提示，点一下展开。
struct DiffCollapsedRowView: View {
    let count: Int
    let onExpand: () -> Void

    var body: some View {
        Button(action: onExpand) {
            HStack(spacing: 6) {
                Image(systemName: "ellipsis")
                    .font(TGType.font(9))
                Text(L10n.t("diff.collapsed.count", "%d 行未改动", [count]))
                    .font(TGType.font(10.5))
                Text(L10n.t("diff.collapsed.expand", "展开"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 8)
            .background(Color(nsColor: .underPageBackgroundColor).opacity(0.6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("diff.collapsed.help", "这段内容没有改动，已折叠；点击展开"))
    }
}
