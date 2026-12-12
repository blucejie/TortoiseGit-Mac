import AppKit
import SwiftUI
import TGitCore

/// 首次使用引导。
///
/// 以前这里只有一句「先添加一个仓库」，但真正卡住新用户的是前一步：
/// 扩展没勾选，加多少仓库都不会有角标。三步按依赖顺序排：开扩展 → 加仓库 → 看效果。
/// 每步都能就地操作，不用自己去翻系统设置。
struct OnboardingView: View {
    @ObservedObject var model = AppModel.shared

    /// 扩展写过心跳，才说明 Finder 真的把它加载起来了。
    private var extensionConnected: Bool { model.heartbeat != nil }

    var body: some View {
        // 内容比窗口矮时居中：窗口默认 600pt 高，全挤在顶部会像页面没加载完。
        // 用 ScrollView + minHeight 而不是 VStack+Spacer：窗口被压小时还能滚。
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)
                    content
                    Spacer(minLength: 24)
                }
                .frame(minHeight: proxy.size.height)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            header

            step(index: 1,
                 done: extensionConnected,
                 title: L10n.t("onboarding.step1.title", "打开 Finder 扩展"),
                 detail: L10n.t("onboarding.step1.detail",
                                "系统设置 → 通用 → 登录项与扩展 → 访达扩展，勾选 TortoiseGit。")) {
                HStack(spacing: 8) {
                    Button(L10n.t("onboarding.step1.button", "打开系统设置")) {
                        model.openExtensionManagement()
                    }
                    .controlSize(.small)
                    stateLabel(connected: extensionConnected,
                               done: L10n.t("onboarding.step1.connected", "扩展已连接"),
                               waiting: L10n.t("onboarding.step1.waiting", "扩展还没上报心跳"))
                }
            }

            step(index: 2,
                 done: !model.repos.isEmpty,
                 title: L10n.t("onboarding.step2.title", "添加一个仓库"),
                 detail: L10n.t("onboarding.step2.detail",
                                "只有登记过的目录，Finder 里才会显示角标与右键菜单。")) {
                HStack(spacing: 8) {
                    Button(L10n.t("onboarding.step2.button", "添加目录…")) {
                        model.addRepository()
                    }
                    .controlSize(.small)
                    Button(L10n.t("onboarding.step2.demo", "生成演示仓库")) {
                        model.prepareDemo()
                    }
                    .controlSize(.small)
                    .buttonStyle(.link)
                }
            }

            step(index: 3,
                 done: false,
                 title: L10n.t("onboarding.step3.title", "在 Finder 里看效果"),
                 detail: L10n.t("onboarding.step3.detail",
                                "改一个文件，图标角标会变成红色感叹号；右键可以直接提交、看日志。")) {
                EmptyView()
            }

            Text(L10n.t("onboarding.footnote", "外观、字号、扫描节流都在设置里，随时能改。"))
                .font(TGType.font(10.5))
                .foregroundStyle(.tertiary)
            }
            .padding(24)
            .frame(maxWidth: 600, alignment: .leading)
            .frame(maxWidth: .infinity)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "tortoise.fill")
                .font(TGType.font(26, weight: .light))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("onboarding.title", "三步用起来"))
                    .font(TGType.font(16, weight: .semibold))
                Text(L10n.t("onboarding.subtitle", "TortoiseGit 把 Git 装进 Finder：图标角标 + 右键菜单。"))
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func step<Actions: View>(index: Int,
                                     done: Bool,
                                     title: String,
                                     detail: String,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(done ? Color.green.opacity(0.16) : Color.secondary.opacity(0.12))
                    .frame(width: 22, height: 22)
                if done {
                    Image(systemName: "checkmark")
                        .font(TGType.font(9, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Text("\(index)")
                        .font(TGType.font(10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(TGType.font(12, weight: .medium))
                Text(detail)
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                actions()
                    .padding(.top, 1)
            }
        }
    }

    private func stateLabel(connected: Bool, done: String, waiting: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(connected ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(connected ? done : waiting)
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
        }
    }
}
