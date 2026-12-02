import SwiftUI

/// 单栏底部的横向滚动条（关闭换行时出现）。
///
/// 不是系统 NSScroller，而是自绘的胶囊滑块：双栏各自的滚动条要钉在可视区底部，
/// 而正文本身还在一个懒加载列表里，套真的 NSScrollView 会牺牲懒加载。
/// 交互对齐系统滚动条：按在滑块上拖动 = 滚动；按在轨道上 = 滑块跳到该处。
struct DiffPaneScrollbar: View {
    /// 正文宽度（点，含右内边距）
    let contentWidth: CGFloat
    /// 正文可视宽度（点）
    let viewportWidth: CGFloat
    @Binding var offset: CGFloat

    @State private var dragBase: CGFloat?

    private let inset: CGFloat = 6
    private let knobHeight: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let track = max(geo.size.width - inset * 2, 1)
            let maximum = max(0, contentWidth - viewportWidth)
            let knobWidth = maximum > 0
                ? min(track, max(26, track * viewportWidth / max(contentWidth, 1)))
                : track
            let travel = max(track - knobWidth, 0)
            let progress = maximum > 0 ? min(max(offset / maximum, 0), 1) : 0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(nsColor: .quaternaryLabelColor).opacity(maximum > 0 ? 0.55 : 0.16))
                    .frame(width: track, height: knobHeight)

                Capsule()
                    .fill(Color(nsColor: .secondaryLabelColor)
                        .opacity(maximum > 0 ? 0.55 : 0.22))
                    .frame(width: knobWidth, height: knobHeight)
                    .offset(x: progress * travel)
            }
            .padding(.horizontal, inset)
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard maximum > 0, travel > 0 else { return }
                        if dragBase == nil {
                            let knobStart = progress * travel
                            let onKnob = value.startLocation.x >= knobStart + inset - 2
                                && value.startLocation.x <= knobStart + knobWidth + inset + 2
                            let base = onKnob
                                ? offset
                                : ((value.startLocation.x - inset - knobWidth / 2) / travel) * maximum
                            dragBase = min(max(base, 0), maximum)
                            offset = dragBase ?? offset
                        }
                        let delta = (value.translation.width / travel) * maximum
                        let next = (dragBase ?? offset) + delta
                        offset = min(max(next, 0), maximum)
                    }
                    .onEnded { _ in dragBase = nil }
            )
        }
    }
}
