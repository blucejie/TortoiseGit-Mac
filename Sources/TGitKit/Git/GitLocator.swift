import Foundation

/// 定位要使用的 git 可执行文件。
///
/// 不能只依赖 `PATH`：从 Finder / LaunchServices 启动的 App 继承的是 launchd 的极简环境，
/// 拿不到 Homebrew 的路径。所以按优先级逐个探测并缓存结果。
public struct GitLocator: Sendable {
    public struct Candidate: Sendable {
        public let path: String
        public let source: String
    }

    public init() {}

    /// 按优先级返回候选路径。
    public static func candidates() -> [Candidate] {
        var list: [Candidate] = []
        if let configured = UserDefaults.standard.string(forKey: "git.binaryPath"), !configured.isEmpty {
            list.append(Candidate(path: configured, source: "用户设置"))
        }
        list.append(Candidate(path: "/opt/homebrew/bin/git", source: "Homebrew (arm64)"))
        list.append(Candidate(path: "/usr/local/bin/git", source: "Homebrew (Intel)"))
        list.append(Candidate(path: "/usr/bin/git", source: "Xcode CLT / 系统"))
        return list
    }

    /// 找到第一个存在且可执行的 git。
    public func locate() -> Candidate? {
        let fm = FileManager.default
        for candidate in Self.candidates() where fm.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    /// `git --version` 的原始输出，用于 doctor 自检。
    public func versionOutput() -> String? {
        guard let candidate = locate() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: candidate.path)
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 统一注入 git 运行环境。
///
/// 每一条都踩过坑：
/// - `GIT_TERMINAL_PROMPT=0`：绝不让 git 卡在终端密码提示上（GUI 进程没有终端）
/// - `GIT_OPTIONAL_LOCKS=0`：只读命令不抢 index.lock，避免和用户的命令行 git 打架
/// - `LC_ALL=C`：稳定解析，不受用户 locale 影响
/// - `core.quotepath=false`：中文路径不被转义成八进制
public enum GitEnvironment {
    public static func make(gitPath: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ].joined(separator: ":")

        env["LC_ALL"] = "C"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_PAGER"] = "cat"
        env["PAGER"] = "cat"
        env["GIT_EDITOR"] = "true"
        env["GIT_SEQUENCE_EDITOR"] = "true"
        env["GIT_MERGE_AUTOEDIT"] = "no"

        // GUI 进程里通常没有 SSH_AUTH_SOCK，缺失会导致 push/pull 莫名失败
        if env["SSH_AUTH_SOCK"] == nil {
            env["SSH_AUTH_SOCK"] = SSHAuthorization.socketPath()
        }

        return env
    }
}

/// ssh-agent socket 的三级兜底探测。
public enum SSHAuthorization {
    public static func socketPath() -> String? {
        // 1) launchd 当前会话
        if let value = launchctlGetenv("SSH_AUTH_SOCK") { return value }
        // 2) 登录 shell 里抓一次
        if let value = loginShellValue("SSH_AUTH_SOCK") { return value }
        // 3) 常见固定位置
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for path in ["\(home)/.ssh/agent.sock", "/private/tmp/com.apple.launchd.sshagent/Listeners"] {
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return nil
    }

    private static func launchctlGetenv(_ name: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["getenv", name]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
    }

    private static func loginShellValue(_ name: String) -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lic", "printenv \(name)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["SSH_AUTH_SOCK"] = ""
        process.environment = env.filter { $0.key != name }
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
    }
}
