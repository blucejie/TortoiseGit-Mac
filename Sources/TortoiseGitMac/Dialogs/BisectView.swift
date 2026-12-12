import AppKit
import SwiftUI
import TGitCore
import TGitKit

@MainActor
final class BisectSession: DialogSession {
    let root: URL
    private let repository: GitRepository

    @Published private(set) var state: GitRepository.BisectState?
    @Published var startBad = ""
    @Published var startGood = ""

    init(root: URL, repository: GitRepository) {
        self.root = root
        self.repository = repository
    }

    func load() async {
        state = await repository.bisectState()
        if startBad.isEmpty { startBad = state?.currentHash.prefix(8).isEmpty == false ? String(state!.currentHash.prefix(8)) : "HEAD" }
    }

    func start() async {
        let bad = startBad.trimmingCharacters(in: .whitespaces)
        let good = startGood.trimmingCharacters(in: .whitespaces)
        let ok = await perform(L10n.t("bisect.action.startWith",
                                      "开始二分（坏 = %@，好 = %@）",
                                      [bad, good.isEmpty ? L10n.t("bisect.value.unspecified", "暂不指定") : good])) {
            let result = try await self.repository.bisectStart(bad: bad, good: good.isEmpty ? nil : good)
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stdoutText + result.stderr
        }
        if ok {
            succeed(L10n.t("bisect.notice.started", "二分已开始，在当前提交上试试看，然后回答「好的 / 坏的」"))
            await load()
        }
    }

    func answerGood(_ revision: String? = nil) async {
        await answer(L10n.t("bisect.action.markGood", "标记为「好的」"), { try await self.repository.bisectGood(revision) })
    }

    func answerBad(_ revision: String? = nil) async {
        await answer(L10n.t("bisect.action.markBad", "标记为「坏的」"), { try await self.repository.bisectBad(revision) })
    }

    func answerSkip(_ revision: String? = nil) async {
        await answer(L10n.t("bisect.action.skip", "跳过这个提交"), { try await self.repository.bisectSkip(revision) })
    }

    private func answer(_ label: String,
                        _ work: @escaping () async throws -> GitResult) async {
        let ok = await perform(label) {
            let result = try await work()
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stdoutText + result.stderr
        }
        if ok {
            if let conclusion = state?.conclusion {
                succeed(L10n.t("bisect.notice.found", "定位完成：%@", [conclusion]), detail: L10n.t("bisect.notice.foundDetail", "确认结果后点「结束二分」回到原来的位置"))
            } else {
                succeed(L10n.t("bisect.notice.answered", "%@完成，git 已切到下一个待测试的提交", [label]))
            }
            await load()
        }
    }

    func reset() async {
        let ok = await perform(L10n.t("bisect.action.reset", "结束二分（回到开始前的位置）")) {
            let result = try await self.repository.bisectReset()
            guard result.exitCode == 0 else { throw GitError.nonZeroExit(result.exitCode, result.stderr) }
            return result.stdoutText + result.stderr
        }
        if ok {
            succeed(L10n.t("bisect.notice.reset", "已结束二分，回到开始前的检出位置"))
            await load()
        }
    }
}

struct BisectView: View {
    @ObservedObject var session: BisectSession

    var body: some View {
        DialogScaffold(icon: "arrow.triangle.capsulepath",
                       title: L10n.t("bisect.title", "二分查找 — %@", [session.root.lastPathComponent]),
                       subtitle: session.state?.inProgress == true
                           ? L10n.t("bisect.subtitle.inProgress", "进行中")
                           : L10n.t("bisect.subtitle.start", "定位第一个坏提交")) {
            VStack(spacing: 0) {
                if let notice = session.notice {
                    DialogNoticeBar(level: notice.isError ? .failure : .success,
                                    text: notice.text, detail: notice.detail,
                                    onDismiss: { session.clearNotice() })
                }
                content
                Divider()
                console
            }
        } footer: {
            if session.busy { ProgressView().controlSize(.small) }
            Spacer()
            if session.state?.inProgress == true {
                Button(L10n.t("bisect.action.endBisect", "结束二分")) { Task { await session.reset() } }
                    .disabled(session.busy)
            }
            Button(L10n.t("common.close", "关闭")) { DialogClose.current() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(minWidth: 760, minHeight: 520)
        .task { await session.load() }
    }

    @ViewBuilder
    private var content: some View {
        if let state = session.state, state.inProgress {
            inProgress(state)
        } else {
            startForm
        }
    }

    /// 开始表单：坏提交（当前 HEAD）与好提交（可选）
    private var startForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "bug.fill")
                    .font(TGType.font(16))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("bisect.intro.title", "反复回答「这个提交是好的还是坏的」，git 会自动缩小范围"))
                        .font(TGType.font(11.5, weight: .medium))
                    Text(L10n.t("bisect.intro.detail", "适合「昨天还好好的，今天坏了」这类问题。开始前最好先确认当前没有未提交的改动。"))
                        .font(TGType.font(10))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Text(L10n.t("bisect.field.bad", "坏的（已确认有问题）"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 120, alignment: .trailing)
                TextField(L10n.t("bisect.field.badPlaceholder", "提交号 / 分支 / tag，通常是 HEAD"), text: $session.startBad)
                    .textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 8) {
                Text(L10n.t("bisect.field.good", "好的（最后确认正常的）"))
                    .font(TGType.font(10.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 120, alignment: .trailing)
                TextField(L10n.t("bisect.field.goodPlaceholder", "可留空，之后在窗口里回答"), text: $session.startGood)
                    .textFieldStyle(.roundedBorder)
                Button(L10n.t("bisect.action.start", "开始二分")) { Task { await session.start() } }
                    .disabled(session.startBad.trimmingCharacters(in: .whitespaces).isEmpty || session.busy)
            }

            Text(L10n.t("bisect.hint", "提示：git 会在两个版本之间来回检出提交，每切一个位置就重新编译 / 测试，然后在下面回答。"))
                .font(TGType.font(9.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 进行中：当前提交 + 回答按钮 + 判定历史
    private func inProgress(_ state: GitRepository.BisectState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let conclusion = state.conclusion {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.red)
                    Text(L10n.t("bisect.found.title", "已定位：第一个坏提交"))
                        .font(TGType.font(12, weight: .semibold))
                    Spacer()
                }
                Text(conclusion)
                    .font(TGType.font(11, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.08)))
            }

            HStack(spacing: 8) {
                Image(systemName: "scope")
                    .font(TGType.font(11))
                    .foregroundStyle(.secondary)
                Text(L10n.t("bisect.current", "当前检出：%@", [String(state.currentHash.prefix(10))]))
                    .font(TGType.font(11, design: .monospaced))
                    .textSelection(.enabled)
                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    Task { await session.answerGood() }
                } label: {
                    Label(L10n.t("bisect.answer.good", "好的（没有问题）"), systemImage: "hand.thumbsup")
                }
                .keyboardShortcut(.defaultAction)
                .disabled(session.busy)

                Button {
                    Task { await session.answerBad() }
                } label: {
                    Label(L10n.t("bisect.answer.bad", "坏的（有问题）"), systemImage: "hand.thumbsdown")
                }
                .tint(.red)
                .disabled(session.busy)

                Button {
                    Task { await session.answerSkip() }
                } label: {
                    Label(L10n.t("bisect.answer.skip", "跳过（无法测试）"), systemImage: "forward.end")
                }
                .disabled(session.busy)
            }

            if !state.logText.isEmpty {
                Text(L10n.t("bisect.history.title", "判定历史（git bisect log）"))
                    .font(TGType.font(10, weight: .semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(state.logText)
                        .font(TGType.font(9.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            }

            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var console: some View {
        Group {
            if session.output.isEmpty {
                EmptyView()
            } else {
                CommandConsole(lines: session.output, height: 96)
                    .padding(10)
            }
        }
    }
}
