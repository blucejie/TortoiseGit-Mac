import Foundation
import TGitCore

/// 把 git 推送失败的输出翻译成「下一步点哪儿」。
///
/// 放在 TGitKit 而不是界面里，是因为这些文案已经被真实踩坑纠正过两次，
/// 必须能被测试盯住：
/// - GitHub 的写权限拒绝是 `Permission to owner/repo.git denied to user.`，
///   不含 `permission denied`，只判后者会静默漏掉（push 403 那次）；
/// - 无共同祖先时 git 报的是 `non-fast-forward` + 「tip of your current branch is behind」，
///   照字面建议「先 pull」是错的：没有共同祖先，`pull --ff-only` 必然失败（这次）。
public enum PushFailureHint {

    public static func hint(for stderr: String, preflight: PushPreflight? = nil) -> String? {
        let text = stderr.lowercased()

        let nonFastForward = text.contains("non-fast-forward")
            || text.contains("fetch first")
            || text.contains("behind its remote counterpart")
            || text.contains("[rejected]")
            || text.contains("failed to push some refs")

        // 体检已经知道「本地与远端没有共同祖先」时，优先按这个事实给建议：
        // 此时 git 的报错长得像「落后于远端」，但 pull 救不了，只有合并无关历史或强推。
        if nonFastForward, let pf = preflight, pf.remoteExists, !pf.sharesHistory {
            return L10n.t("push.hint.noCommonAncestor", "本地与 %@ 没有共同祖先（远端那几个提交是另外初始化的），git 把这种情况也报成 non-fast-forward。别用 pull —— 没有共同祖先时 pull --ff-only 必然失败。用推送面板里的「合并远端历史后推送」把远端历史接上，或确认要覆盖远端时勾「强制推送（--force-with-lease）」。", [pf.remoteRef])
        }

        if text.contains("has no upstream branch") {
            return L10n.t("push.hint.noUpstream", "当前分支没有上游。勾上「设置上游（--set-upstream）」再推，或用主窗口的「推送并设置上游」。")
        }
        if text.contains("refusing to merge unrelated histories") || text.contains("unrelated histories") {
            return L10n.t("push.hint.unrelatedHistories", "本地与远端是两条无关的历史。点「合并远端历史后推送」，确认无需保留远端内容时也可勾「强制推送」。")
        }
        // GitHub 的写权限拒绝：有的版本前面还会带一句 403，两者都要认。
        if text.contains("returned error: 403")
            || text.contains("403 forbidden")
            || (text.contains("permission to") && text.contains("denied")) {
            return L10n.t("push.hint.noWritePermission", "身份是通的，但这个 token 没有该仓库的写权限（403）。点远程那一行的「认证」→「测试连接」，会分别报读和写得通不通：细粒度 token 要在 Permissions 里把 Contents 设为 Read and write 并勾上这个仓库；classic token 要勾 repo。换完 token 重推即可。")
        }
        if nonFastForward {
            return L10n.t("push.hint.behindRemote", "远端有本地没有的提交。先「拉取并合并」，确认要覆盖远端时再勾「强制推送（--force-with-lease）」。")
        }
        if text.contains("could not read username") || text.contains("authentication failed")
            || text.contains("permission denied") || text.contains("terminal prompts disabled") {
            return L10n.t("push.hint.authFailed", "认证没通过。在远程那一行点「认证」保存用户名 + Personal Access Token（GitHub 已不接受密码）；SSH 远程检查 ~/.ssh 下的密钥。")
        }
        if text.contains("repository not found") {
            return L10n.t("push.hint.repoNotFound", "仓库不存在或没有权限。核对 URL 大小写（GitHub 用户名/仓库名区分大小写）与账号权限。")
        }
        if text.contains("no configured push destination") {
            return L10n.t("push.hint.noDestination", "没有可用的推送目的地。检查远程是否配置、分支名是否正确。")
        }
        return nil
    }
}
