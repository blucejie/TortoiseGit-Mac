import Foundation
import TGitCore

public struct GitResult: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: String
    public let duration: TimeInterval

    public var stdoutText: String { String(data: stdout, encoding: .utf8) ?? "" }
    public var succeeded: Bool { exitCode == 0 }
}

public enum GitError: Error, CustomStringConvertible {
    case gitNotFound
    case launchFailed(String)
    case timedOut(TimeInterval)
    case nonZeroExit(Int32, String)

    public var description: String {
        switch self {
        case .gitNotFound: return "找不到 git 可执行文件。请在设置里指定路径。"
        case .launchFailed(let why): return "启动 git 失败：\(why)"
        case .timedOut(let seconds): return "git 执行超时（\(Int(seconds)) 秒）"
        case .nonZeroExit(let code, let stderr): return "git 退出码 \(code)：\(stderr)"
        }
    }
}

/// 读 pipe 的收集器，避免多线程写入竞争。
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ chunk: Data) {
        lock.lock(); buffer.append(chunk); lock.unlock()
    }

    var data: Data {
        lock.lock(); defer { lock.unlock() }; return buffer
    }
}

/// git 命令执行层。
///
/// 关键约束：
/// - stdin 必须显式重定向到 /dev/null，否则 git 可能等 stdin 永久挂住
/// - stdout 用 readabilityHandler 流式读，不能 readDataToEndOfFile 后再 waitUntilExit（大输出会死锁）
/// - 超时用 SIGTERM → 2s → SIGKILL 两段式
public actor GitExecutor {
    private let gitPath: String
    private let baseEnvironment: [String: String]
    private var running: Set<Int32> = []

    public init(gitPath: String) {
        self.gitPath = gitPath
        self.baseEnvironment = GitEnvironment.make(gitPath: gitPath)
    }

    public init?(locator: GitLocator = GitLocator()) {
        guard let candidate = locator.locate() else { return nil }
        self.init(gitPath: candidate.path)
    }

    public var binaryPath: String { gitPath }

    public func run(_ arguments: [String],
                    in directory: URL? = nil,
                    timeout: TimeInterval = 60) async throws -> GitResult {
        try await runRaw(arguments, in: directory, timeout: timeout, extraEnvironment: [:])
    }

    /// `git status --porcelain=v2` 专用入口，带上解析所需的全局参数。
    public func status(in repository: URL, includeIgnored: Bool, untrackedAll: Bool = true) async throws -> GitResult {
        // --ignore-submodules=none：TortoiseGit 会把"子模块内容有改动"单独标出来，
        // 默认的 dirty 会把它吞掉，角标就少了 external 这一种。
        var args = ["--no-optional-locks", "-c", "core.quotepath=false", "status",
                    "--porcelain=v2", "-z", "--branch",
                    "--ignore-submodules=none"]
        args.append(untrackedAll ? "--untracked-files=all" : "--untracked-files=normal")
        if includeIgnored { args.append("--ignored=matching") }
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
            environment: baseEnvironment.merging(extraEnvironment) { _, new in new },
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
                                      environment: baseEnvironment,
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

        let outCollector = OutputCollector()
        let errCollector = OutputCollector()
        let group = DispatchGroup()

        group.enter()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                group.leave()
            } else {
                outCollector.append(chunk)
            }
        }

        group.enter()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                group.leave()
            } else {
                errCollector.append(chunk)
            }
        }

        do {
            try process.run()
        } catch {
            throw GitError.launchFailed(error.localizedDescription)
        }

        // 写入 stdin 后立即关闭，让 git 读到 EOF。写入失败不致命（git 会自行报错）。
        if let stdinPipe, let stdin {
            stdinPipe.fileHandleForWriting.writeabilityHandler = nil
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

        // 先等 EOF，再等进程退出，顺序不能反
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        process.waitUntilExit()
        timer.cancel()

        // 显式关掉读端。
        // 不关的话 readabilityHandler 挂的 dispatch source 会一直留在全局队列上，
        // 进程退出时 XCTest / 命令行工具会卡在等待线程收尾（实测表现为"测试全过但不退出"）。
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let duration = Date().timeIntervalSince(started)
        if timedOut.isSet {
            throw GitError.timedOut(timeout)
        }

        let stderr = String(data: errCollector.data, encoding: .utf8) ?? ""
        return GitResult(exitCode: process.terminationStatus,
                         stdout: outCollector.data,
                         stderr: stderr,
                         duration: duration)
    }
}
