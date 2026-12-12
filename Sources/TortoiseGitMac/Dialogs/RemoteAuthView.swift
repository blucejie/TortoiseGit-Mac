import SwiftUI
import AppKit
import TGitCore
import TGitKit

/// 远程认证面板的状态。
///
/// 只做三件事：看清这个远程用什么协议、HTTPS 存 / 删凭据、再用 `git ls-remote` 真正握一次手。
/// SSH 不走这里 —— 密钥归 ssh-agent 管，面板只做体检和指路。
@MainActor
final class RemoteAuthSession: ObservableObject, Identifiable {
    let id = UUID()
    let remote: RemoteInfo
    private let root: URL
    private let repository: GitRepository

    @Published private(set) var endpoint: RemoteEndpoint?
    @Published private(set) var status: CredentialStatus?
    @Published private(set) var sshKeys: [String] = []
    @Published private(set) var busy: String?
    @Published private(set) var message: (ok: Bool, text: String)?

    @Published var userName = ""
    @Published var secret = ""

    init(root: URL, repository: GitRepository, remote: RemoteInfo) {
        self.root = root
        self.repository = repository
        self.remote = remote
    }

    var canSave: Bool {
        !userName.trimmingCharacters(in: .whitespaces).isEmpty
            && !secret.isEmpty
            && busy == nil
    }

    func load() async {
        endpoint = RemoteEndpoint(url: remote.fetchURL)
        guard let endpoint else {
            message = (false, L10n.t("remote.auth.parse.failed", "解析不了远程地址：%@", [remote.fetchURL]))
            return
        }
        switch endpoint.kind {
        case .https:
            let status = await repository.credentialStatus(host: endpoint.host,
                                                           credentialProtocol: endpoint.credentialProtocol)
            self.status = status
            if userName.isEmpty {
                userName = status.userName ?? endpoint.userName ?? ""
            }
        case .ssh:
            sshKeys = Self.listSSHKeys()
        case .local:
            break
        }
    }

    func save() async {
        guard let endpoint else { return }
        busy = L10n.t("remote.auth.busy.saving", "保存凭据…")
        message = nil
        do {
            let result = try await repository.saveHTTPSCredential(
                host: endpoint.host, userName: userName, password: secret,
                credentialProtocol: endpoint.credentialProtocol)
            guard result.exitCode == 0 else {
                let detail = result.stderr.isEmpty
                    ? L10n.t("remote.auth.exitCode", "退出码 %d", [result.exitCode])
                    : result.stderr
                message = (false, L10n.t("settings.identity.saveFailed", "保存失败：%@", [detail]))
                busy = nil
                return
            }
            secret = ""
            let refreshed = await repository.credentialStatus(host: endpoint.host,
                                                              credentialProtocol: endpoint.credentialProtocol)
            status = refreshed
            message = (true, L10n.t("remote.auth.save.succeeded",
                                    "已存到%@，之后 fetch / push 会自动用它。",
                                    [refreshed.storage.summary]))
        } catch {
            message = (false, String(describing: error))
        }
        busy = nil
    }

    func erase() async {
        guard let endpoint else { return }
        busy = L10n.t("remote.auth.busy.erasing", "删除凭据…")
        message = nil
        let result = await repository.eraseHTTPSCredential(
            host: endpoint.host, userName: status?.userName ?? userName,
            credentialProtocol: endpoint.credentialProtocol)
        let refreshed = await repository.credentialStatus(host: endpoint.host,
                                                          credentialProtocol: endpoint.credentialProtocol)
        status = refreshed
        message = result.exitCode == 0
            ? (true, L10n.t("remote.auth.erase.done", "已删除 %@ 的凭据。", [endpoint.host]))
            : (false, L10n.t("remote.auth.erase.failed", "删除失败：%@", [result.stderr]))
        busy = nil
    }

    /// 先读后写各握一次手。
    ///
    /// 只做 `ls-remote` 是不够的：一个只有 `Contents: Read` 的细粒度 token 能读成功，
    /// 用户看到「连接成功」，push 时才撞上 403 —— 这条路径上必须把写也验掉。
    func testConnection() async {
        guard let endpoint else { return }
        busy = L10n.t("remote.auth.busy.testing", "连接 %@…", [endpoint.displayHost])
        message = nil
        let read = await repository.testRemoteAccess(remote: remote.name)
        guard read.exitCode == 0 else {
            let detail = read.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = detail.isEmpty
                ? L10n.t("remote.auth.exitCode", "退出码 %d", [read.exitCode])
                : detail
            message = (false, L10n.t("remote.auth.test.failed", "连接失败：%@", [reason]))
            busy = nil
            return
        }
        let count = read.stdoutText.split(separator: "\n").filter { !$0.isEmpty }.count

        switch endpoint.kind {
        case .https:
            busy = L10n.t("remote.auth.busy.verifyingWrite", "验证写权限…")
            let probe = await repository.probePushAccess(remote: remote.name)
            switch probe.verdict {
            case .allowed:
                message = (true, L10n.t("remote.auth.test.ok", "读写都通过：远端返回 %d 个分支引用，写权限也验过了（`push --dry-run`，没有改动远端）。", [count]))
            case .denied:
                message = (false, L10n.t("remote.auth.test.denied", "能读，但写被拒 —— %@。这通常是 token 只给了读权限：细粒度 token 要选「Contents: Read and write」并勾上这个仓库；classic token 要勾 `repo`。改完把新 token 粘到上面保存。", [probe.detail]))
            case .undetermined:
                message = (true, L10n.t("remote.auth.test.undetermined", "读通过（%d 个分支引用），写权限没探出结论：%@", [count, probe.detail]))
            }
        case .ssh:
            message = (true, L10n.t("remote.auth.test.sshOk", "连接成功，远端返回 %d 个分支引用。SSH 的写权限取决于这把密钥有没有被仓库授权（deploy key 默认只读），要 push 时才能确认。", [count]))
        case .local:
            message = (true, L10n.t("remote.auth.test.localOk", "连接成功，远端返回 %d 个分支引用。", [count]))
        }
        busy = nil
    }

    func openSSHDirectory() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if FileManager.default.fileExists(atPath: dir.path) {
            NSWorkspace.shared.open(dir)
        } else {
            message = (false, L10n.t("remote.auth.ssh.noDirectory", "还没有 ~/.ssh 目录。先在终端跑 ssh-keygen -t ed25519 生成一对密钥。"))
        }
    }

    enum TokenKind {
        case fineGrained
        case classic
    }

    /// 直接开到「新建 token」页：落到列表页还得再点一次，且容易复制到旧的那个只读 token。
    func openTokenPage(_ kind: TokenKind = .fineGrained) {
        let address = kind == .classic
            ? "https://github.com/settings/tokens/new?scopes=repo&description=TortoiseGit"
            : "https://github.com/settings/personal-access-tokens/new"
        if let url = URL(string: address) {
            NSWorkspace.shared.open(url)
        }
    }

    func openSSHKeysPage() {
        if let url = URL(string: "https://github.com/settings/keys") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 只看私钥和 config：有 .pub 没私钥是残局，列出来反而误导。
    static func listSSHKeys() -> [String] {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names
            .filter { $0 == "config" || ($0.hasPrefix("id_") && !$0.hasSuffix(".pub")) }
            .sorted()
    }
}

struct RemoteAuthSheet: View {
    @ObservedObject var session: RemoteAuthSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if let endpoint = session.endpoint {
                switch endpoint.kind {
                case .https: httpsForm(endpoint)
                case .ssh: sshInfo(endpoint)
                case .local: localInfo(endpoint)
                }
            }

            if let message = session.message {
                banner(message)
            }

            Divider()
            footer()
        }
        .padding(16)
        .frame(width: 520)
        .task { await session.load() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.horizontal")
                .font(TGType.font(16, weight: .light))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("remote.auth.title", "远程认证 · %@", [session.remote.name]))
                    .font(TGType.font(13, weight: .semibold))
                Text(session.remote.displayURL)
                    .font(TGType.font(10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if let endpoint = session.endpoint {
                Text(endpoint.kindLabel)
                    .font(TGType.font(9, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - HTTPS

    @ViewBuilder
    private func httpsForm(_ endpoint: RemoteEndpoint) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                label(L10n.t("remote.auth.host", "主机"))
                Text(endpoint.displayHost)
                    .font(TGType.font(11, design: .monospaced))
            }
            GridRow {
                label(L10n.t("remote.auth.status", "当前状态"))
                if let status = session.status, status.hasStored {
                    Label(status.userName.map { L10n.t("remote.auth.status.storedAs", "已保存（%@）", [$0]) }
                            ?? L10n.t("remote.auth.status.stored", "已保存"),
                          systemImage: "checkmark.circle.fill")
                        .font(TGType.font(11))
                        .foregroundStyle(Palette.addedText)
                } else {
                    Label(L10n.t("remote.auth.status.none", "没有可用凭据"), systemImage: "xmark.circle")
                        .font(TGType.font(11))
                        .foregroundStyle(Palette.deletedText)
                }
            }
            GridRow {
                label(L10n.t("remote.auth.storage", "存放位置"))
                Text(session.status?.storage.summary ?? L10n.t("remote.auth.status.detecting", "检测中…"))
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
            }
            GridRow {
                label(L10n.t("remote.auth.userName", "用户名"))
                TextField(L10n.t("remote.auth.userPlaceholder", "GitHub 用户名"), text: $session.userName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
            }
            GridRow {
                label("Token")
                SecureField("Personal Access Token", text: $session.secret)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("remote.auth.tokenHelp", "GitHub 已不接受账号密码，必须用 Personal Access Token：classic token 勾 repo；fine-grained token 在 Permissions 里把 Contents 设为 Read and write，并在 Repository access 里勾上这个仓库。Token 只在粘贴这一刻出现，存进去后不会再显示。"))
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if session.status?.storage.isPlainText == true {
                Label(L10n.t("remote.auth.plainTextWarning", "当前存到明文文件，同机其他程序可读。想更安全可以改装钥匙串（需要 git-credential-osxkeychain）。"),
                      systemImage: "exclamationmark.triangle")
                    .font(TGType.font(10))
                    .foregroundStyle(Palette.modifiedText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(L10n.t("remote.auth.newFineGrainedToken", "新建细粒度 Token…")) { session.openTokenPage(.fineGrained) }
                    .buttonStyle(.borderless)
                    .font(TGType.font(10))
                Button(L10n.t("remote.auth.newClassicToken", "classic Token…")) { session.openTokenPage(.classic) }
                    .buttonStyle(.borderless)
                    .font(TGType.font(10))
                Spacer()
                if session.status?.hasStored == true {
                    Button(L10n.t("remote.auth.erase", "删除已保存凭据")) {
                        Task { await session.erase() }
                    }
                    .buttonStyle(.borderless)
                    .font(TGType.font(10))
                    .foregroundStyle(Palette.deletedText)
                }
                Button(L10n.t("remote.auth.test", "测试连接")) {
                    Task { await session.testConnection() }
                }
                .font(TGType.font(10))
                .disabled(session.busy != nil)
                Button(L10n.t("common.save", "保存")) {
                    Task { await session.save() }
                }
                .font(TGType.font(10))
                .buttonStyle(.borderedProminent)
                .disabled(!session.canSave)
            }
        }
    }

    // MARK: - SSH / 本地

    @ViewBuilder
    private func sshInfo(_ endpoint: RemoteEndpoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("remote.auth.ssh.help", "这个远程走 SSH（%@@%@），凭据不是密码，而是 ~/.ssh 下的私钥 + ssh-agent。App 不会读写你的私钥，只负责告诉你现在有什么。", [endpoint.userName ?? "git", endpoint.displayHost]))
                .font(TGType.font(10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if session.sshKeys.isEmpty {
                Label(L10n.t("remote.auth.ssh.noKeys", "~/.ssh 里没有找到私钥或 config"), systemImage: "exclamationmark.triangle")
                    .font(TGType.font(10))
                    .foregroundStyle(Palette.modifiedText)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("remote.auth.ssh.detectedKeys", "检测到的密钥"))
                        .font(TGType.font(10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ForEach(session.sshKeys, id: \.self) { key in
                        Text("~/.ssh/\(key)")
                            .font(TGType.font(10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                Button(L10n.t("remote.auth.ssh.openDirectory", "打开 ~/.ssh")) { session.openSSHDirectory() }
                    .font(TGType.font(10))
                Button("GitHub SSH Keys…") { session.openSSHKeysPage() }
                    .buttonStyle(.borderless)
                    .font(TGType.font(10))
                Spacer()
                Button(L10n.t("remote.auth.test", "测试连接")) { Task { await session.testConnection() } }
                    .font(TGType.font(10))
                    .disabled(session.busy != nil)
            }
        }
    }

    @ViewBuilder
    private func localInfo(_ endpoint: RemoteEndpoint) -> some View {
        Text(L10n.t("remote.auth.local.help", "这是一个本地路径远程（%@），不需要认证。", [session.remote.fetchURL]))
            .font(TGType.font(10))
            .foregroundStyle(.secondary)
    }

    // MARK: - 公共部件

    private func footer() -> some View {
        HStack(spacing: 8) {
            if let busy = session.busy {
                ProgressView().controlSize(.small)
                Text(busy)
                    .font(TGType.font(10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L10n.t("common.close", "关闭")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private func banner(_ message: (ok: Bool, text: String)) -> some View {
        let tint = message.ok
            ? Palette.addedText
            : Palette.deletedText
        return Label(message.text, systemImage: message.ok ? "checkmark.circle" : "exclamationmark.circle")
            .font(TGType.font(10))
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.08)))
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(TGType.font(11))
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }
}
