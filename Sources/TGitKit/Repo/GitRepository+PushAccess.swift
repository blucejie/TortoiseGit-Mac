import Foundation
import TGitCore

/// 推送权限探测的结果。
///
/// 为什么需要单独探一次：`git ls-remote` 只走读路径，一个只有 `Contents: Read` 的
/// 细粒度 token 能顺利通过它 —— 用户会看到「连接成功」，然后在 push 时撞上 403
/// （`remote: Permission to <owner>/<repo>.git denied to <user>.`）。读和写要分开验。
public struct PushAccessProbe: Sendable, Equatable {

    public enum Verdict: String, Sendable {
        /// 握手通过了写入前的权限校验。引用可能因为非快进等历史原因被拒，但那是另一回事。
        case allowed
        /// 明确被拒：token 没有写权限，或认证根本没通过。
        case denied
        /// 没探到结论（网络、取消、异常）。
        case undetermined
    }

    public let verdict: Verdict
    /// 远端返回的原始信息（已截断），用于界面展示。
    public let detail: String

    public var isDenied: Bool { verdict == .denied }

    public init(verdict: Verdict, detail: String = "") {
        self.verdict = verdict
        self.detail = detail
    }

    /// 把 `git push --dry-run` 的输出归类。抽成纯函数，才能拿 GitHub 的真实报错原文做测试。
    public static func classify(exitCode: Int32, stderr: String, stdout: String) -> PushAccessProbe {
        let text = (stderr + "\n" + stdout).lowercased()
        if exitCode == 0 {
            return PushAccessProbe(verdict: .allowed, detail: excerpt(stderr))
        }
        // GitHub 的写权限拒绝：remote: Permission to owner/repo.git denied to user.
        // 它不含 "permission denied"，只判后者会漏掉这一类。
        let permissionDenied = (text.contains("permission to") && text.contains("denied"))
            || text.contains("returned error: 403")
            || text.contains("403 forbidden")
        let authFailed = text.contains("authentication failed")
            || text.contains("could not read username")
            || text.contains("invalid username or password")
            || text.contains("terminal prompts disabled")
            || text.contains("permission denied (publickey)")
        if permissionDenied || authFailed {
            return PushAccessProbe(verdict: .denied, detail: excerpt(stderr))
        }
        // 远程本身够不着（地址写错、主机不可达、仓库不存在）：既不是权限问题也不是历史问题，
        // 不能当成「写权限没问题」放过去。
        let unreachable = text.contains("does not appear to be a git repository")
            || text.contains("repository not found")
            || text.contains("could not resolve host")
            || text.contains("connection refused")
            || text.contains("could not read from remote repository")
            // 空仓库 / 分支名写错：根本没有可推的引用，探不出写权限
            || text.contains("src refspec")
            || text.contains("does not match any")
        if unreachable {
            return PushAccessProbe(verdict: .undetermined, detail: excerpt(stderr))
        }
        // 非快进、没有上游、引用被拒…… 说明认证已经过了，问题不在权限上。
        return PushAccessProbe(verdict: .allowed, detail: excerpt(stderr))
    }

    /// 只留最有信息量的几行：git 的长报错里真正的结论通常在 `remote:` 与 `fatal:` 上。
    static func excerpt(_ text: String) -> String {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let picked = lines.filter { $0.hasPrefix("remote:") || $0.hasPrefix("fatal:") }
        let chosen = picked.isEmpty ? lines : picked
        return chosen.suffix(3).joined(separator: " / ")
    }
}

extension GitRepository {

    /// 用 `git push --dry-run` 探一次写权限。
    ///
    /// `--dry-run` 会完整走一遍：连接 → 认证 → 协商引用 → 报告将要发生的事，
    /// 但**不更新远端任何引用**。所以它拿得到 403，却不会留下任何痕迹。
    /// 探完不设上游（`--set-upstream` 在 dry-run 下仍可能写本地配置，不用）。
    public func probePushAccess(remote: String, branch: String? = nil) async -> PushAccessProbe {
        var target = branch
        if target == nil {
            let listing = try? await branches()
            target = listing?.current ?? listing?.local.first
        }
        if target == nil {
            return PushAccessProbe(verdict: .undetermined, detail: L10n.t("push.access.noBranch", "没有可探测的本地分支"))
        }

        let options = PushOptions(remote: remote,
                                  sourceBranch: target,
                                  targetBranch: target,
                                  dryRun: true)
        do {
            let result = try await push(options: options)
            return PushAccessProbe.classify(exitCode: result.exitCode,
                                            stderr: result.stderr,
                                            stdout: result.stdoutText)
        } catch {
            return PushAccessProbe(verdict: .undetermined, detail: String(describing: error))
        }
    }
}
