import Foundation
import TGitCore

public struct GitResult: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: String
    public let duration: TimeInterval

    public var stdoutText: String { String(data: stdout, encoding: .utf8) ?? "" }
    public var succeeded: Bool { exitCode == 0 }

    /// 哨兵结果：操作在 git 之外完成（比如纯文件操作），只是让返回类型对齐
    public static let empty = GitResult(exitCode: 0, stdout: Data(), stderr: "", duration: 0)
}

public enum GitError: Error, CustomStringConvertible {
    case gitNotFound
    case launchFailed(String)
    case timedOut(TimeInterval)
    case nonZeroExit(Int32, String)

    public var description: String {
        switch self {
        case .gitNotFound: return L10n.t("git.error.notFound", "找不到 git 可执行文件。请在设置里指定路径。")
        case .launchFailed(let why): return L10n.t("git.error.launch", "启动 git 失败：%@", [why])
        case .timedOut(let seconds): return L10n.t("git.error.timeout", "git 执行超时（%d 秒）", [Int(seconds)])
        case .nonZeroExit(let code, let stderr):
            return L10n.t("git.error.exitCode", "git 退出码 %d：%@", [code, stderr])
        }
    }
}

/// 跨线程传一段数据。
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
        lock.lock(); storage = data; lock.unlock()
    }

    var value: Data {
        lock.lock(); defer { lock.unlock() }; return storage
    }
}

/// 等进程退出：terminationHandler 可能早于/晚于 await 到达，两种顺序都要正确。
private final class ExitWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?
    private var continuation: CheckedContinuation<Int32, Never>?

    func finish(status: Int32) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: status)
        } else {
            self.status = status
            lock.unlock()
        }
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let status {
                lock.unlock()
                continuation.resume(returning: status)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

public actor GitExecutor {
    private let gitPath: String
    private var baseEnvironment: [String: String]
    private var running: Set<Int32> = []

    /// 进程环境里没有 SSH_AUTH_SOCK 时，由后台探测补上的值（见 GitEnvironment.detectSSHSocket）。
    private var sshSocketOverride: String?

    public init(gitPath: String) {
        self.gitPath = gitPath
        self.baseEnvironment = GitEnvironment.make(gitPath: gitPath)
        // 探测只在缺值时做；放在后台，避免在主线程（App 启动 / 首次开对话框）上卡住
        if baseEnvironment["SSH_AUTH_SOCK"] == nil {
            let executor = self
            Task.detached(priority: .utility) {
                let socket = await GitEnvironment.detectSSHSocket()
                await executor.injectSSHSocket(socket)
            }
        }
    }

    public init?(locator: GitLocator = GitLocator()) {
        guard let candidate = locator.locate() else { return nil }
        self.init(gitPath: candidate.path)
    }

    public var binaryPath: String { gitPath }

    /// 后台探测完成后调用；进程环境自带 SSH_AUTH_SOCK 时忽略。
    func injectSSHSocket(_ socket: String?) {
        guard let socket, baseEnvironment["SSH_AUTH_SOCK"] == nil else { return }
        sshSocketOverride = socket
    }

    /// 实际执行时用的环境：基础环境 + 运行期补上的 SSH socket + 本次调用的额外变量。
    private func environment(extra: [String: String]) -> [String: String] {
        var env = baseEnvironment
        if env["SSH_AUTH_SOCK"] == nil, let sshSocketOverride {
            env["SSH_AUTH_SOCK"] = sshSocketOverride
        }
        return env.merging(extra) { _, new in new }
    }

    public func run(_ arguments: [String],
                    in directory: URL? = nil,
                    timeout: TimeInterval = 60) async throws -> GitResult {
        try await runRaw(arguments, in: directory, timeout: timeout, extraEnvironment: [:])
    }

    /// 需要临时改变环境变量的调用（例如交互式变基要替换 sequence.editor）。
    public func runWithEnv(_ arguments: [String],
                           in directory: URL? = nil,
                           timeout: TimeInterval = 60,
                           env: [String: String] = [:]) async throws -> GitResult {
        try await runRaw(arguments, in: directory, timeout: timeout, extraEnvironment: env)
    }

    /// `git status --porcelain=v2` 专用入口，带上解析所需的全局参数。
    public func status(in repository: URL,
                       includeIgnored: Bool,
                       untrackedAll: Bool = true,
                       paths: [String] = []) async throws -> GitResult {
        // --ignore-submodules=none：TortoiseGit 会把"子模块内容有改动"单独标出来，
        // 默认的 dirty 会把它吞掉，角标就少了 external 这一种。
        var args = ["--no-optional-locks", "-c", "core.quotepath=false", "status",
                    "--porcelain=v2", "-z", "--branch",
                    "--ignore-submodules=none"]
        args.append(untrackedAll ? "--untracked-files=all" : "--untracked-files=normal")
        if includeIgnored { args.append("--ignored=matching") }
        // 路径限制必须放在所有选项之后（`--` 之后一律按 pathspec 解释）
        if !paths.isEmpty {
            args.append("--")
            args.append(contentsOf: paths)
        }
        return try await runRaw(args, in: repository, timeout: 120, extraEnvironment: [:])
    }

    private func runRaw(_ arguments: [String],
                        in directory: URL?,
                        timeout: TimeInterval,
                        extraEnvironment: [String: String]) async throws -> GitResult {
        let started = Date()
        return try await Self.execute(
            gitPath: gitPath,
            arguments: arguments,
            directory: directory,
            environment: environment(extra: extraEnvironment),
            timeout: timeout,
            started: started
        )
    }

    /// 带 stdin 的调用。提交信息必须走这条：`-m` 参数会把多行中文信息交给 shell 转义，
    /// 换行符与引号都可能被改写；`commit -F -` 从 stdin 读才原样保留。
    public func runWithStdin(_ arguments: [String],
                             input: String,
                             in directory: URL? = nil,
                             timeout: TimeInterval = 60) async throws -> GitResult {
        let started = Date()
        return try await Self.execute(gitPath: gitPath,
                                      arguments: arguments,
                                      directory: directory,
                                      environment: environment(extra: [:]),
                                      timeout: timeout,
                                      started: started,
                                      stdin: Data(input.utf8))
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private static func execute(gitPath: String,
                                arguments: [String],
                                directory: URL?,
                                environment: [String: String],
                                timeout: TimeInterval,
                                started: Date,
                                stdin: Data? = nil) async throws -> GitResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gitPath)
        process.arguments = arguments
        process.environment = environment
        if let directory { process.currentDirectoryURL = directory }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        // 没有 stdin 时必须显式给 /dev/null，否则 git 可能等输入挂住
        let stdinPipe = stdin == nil ? nil : Pipe()
        process.standardInput = stdinPipe ?? FileHandle.nullDevice

        // 读管道用"阻塞读到 EOF"而不是 readabilityHandler。
        //
        // 之前用 dispatch source + DispatchGroup 的写法在测试里会偶发卡死：
        // EOF 依赖所有写端都已关闭，而父进程手里还留着这两根管道的写端，
        // 一旦 Process 没有替我们关掉，group 就永远等不到 leave。
        // 改成两个后台线程直接 readDataToEndOfFile，并在 run() 之后立刻关掉父进程的写端，
        // EOF 的条件就只剩"子进程退出"这一个，确定性成立。
        let outData = DataBox()
        let errData = DataBox()
        let readers = DispatchGroup()

        readers.enter()
        Thread.detachNewThread {
            outData.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            readers.leave()
        }
        readers.enter()
        Thread.detachNewThread {
            errData.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            readers.leave()
        }

        // 终止回调要在 run() 之前挂上，否则进程秒退时可能收不到通知
        let exit = ExitWaiter()
        process.terminationHandler = { finished in
            exit.finish(status: finished.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            throw GitError.launchFailed(error.localizedDescription)
        }

        // 关键：父进程不再需要写入端，立刻关掉，读端才会在子进程退出时读到 EOF
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        // 写入 stdin 后立即关闭，让 git 读到 EOF。写入失败不致命（git 会自行报错）。
        if let stdinPipe, let stdin {
            DispatchQueue.global(qos: .userInitiated).async {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: stdin)
                try? stdinPipe.fileHandleForWriting.close()
            }
        }

        // 两段式超时：SIGTERM，2 秒后 SIGKILL
        let timedOut = Flag()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            timedOut.set()
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        timer.resume()

        let status = await exit.wait()
        timer.cancel()

        // 进程退了，读端随后到 EOF；这里只等把缓冲区读干净
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            readers.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }

        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()

        let duration = Date().timeIntervalSince(started)
        if timedOut.isSet {
            throw GitError.timedOut(timeout)
        }

        let stderr = String(data: errData.value, encoding: .utf8) ?? ""
        return GitResult(exitCode: status,
                         stdout: outData.value,
                         stderr: stderr,
                         duration: duration)
    }
}
