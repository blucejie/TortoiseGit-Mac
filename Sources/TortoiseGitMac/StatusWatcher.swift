import CoreServices
import Foundation
import TGitCore
import TGitKit

/// 单个仓库的目录变更监听（FSEvents）。
///
/// 为什么用 FSEvents 而不是 `.git/index` 的 DispatchSource：
/// 用户改文件时 `index` 并不会变（变的只是工作区），守 index 永远等不到通知。
/// FSEvents 监听整个仓库树，才能捕捉"某行代码被改"这种事。
final class RepoStatusWatcher {
    private var stream: FSEventStreamRef?
    private let path: String
    private let onEvent: () -> Void

    init(path: String, onEvent: @escaping () -> Void) {
        self.path = path
        self.onEvent = onEvent
    }

    func start() {
        stop()
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        // 延迟 0.25s：合并短时间内的密集写入，避免一次保存触发十几次 git status。
        // 不用 kFSEventStreamCreateFlagFileEvents：只关心"这个仓库有变动"，
        // 不需要知道具体哪个文件变了（git status 会告诉我们）。
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)

        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<RepoStatusWatcher>.fromOpaque(info).takeUnretainedValue().onEvent()
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else { return }

        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(stream)
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }
}

/// 状态协调器：仓库注册表 → 扫描 → 写索引 → 通知扩展。
///
/// 这是主 App 侧唯一允许调用 `git status` 的地方。扩展永远不跑 git。
@MainActor
final class StatusCoordinator {
    private let channel: SharedChannel
    private var engine: StatusEngine?
    private var watchers: [String: RepoStatusWatcher] = [:]
    private var debounceTasks: [String: Task<Void, Never>] = [:]
    private var isScanning: Set<String> = []
    private var pendingRescan: Set<String> = []

    /// 每个仓库最近一次扫描摘要，供 UI 显示
    private(set) var summaries: [String: String] = [:]
    private(set) var lastStatus: [String: RepoStatus] = [:]

    var log: ((String, Bool) -> Void)?
    /// 摘要变化回调（UI 刷新用）
    var onChange: (() -> Void)?

    init(channel: SharedChannel) {
        self.channel = channel
    }

    func configure(executor: GitExecutor) {
        engine = StatusEngine(executor: executor)
    }

    // MARK: - 仓库集合

    func apply(repos: [RepoRef]) {
        let wanted = Set(repos.filter(\.badge).map { $0.root })

        // 摘掉不再需要的
        for path in watchers.keys where !wanted.contains(path) {
            watchers[path]?.stop()
            watchers[path] = nil
            debounceTasks[path]?.cancel()
            debounceTasks[path] = nil
            summaries[path] = nil
        }

        for path in wanted where watchers[path] == nil {
            let watcher = RepoStatusWatcher(path: path) { [weak self] in
                Task { @MainActor in self?.scheduleRescan(path: path) }
            }
            watcher.start()
            watchers[path] = watcher
        }

        // 新加的仓库立刻算一次，否则要等到第一次文件变动才有角标
        for path in wanted where summaries[path] == nil {
            rescan(path: path)
        }
    }

    // MARK: - 扫描

    private func scheduleRescan(path: String) {
        debounceTasks[path]?.cancel()
        debounceTasks[path] = Task { [weak self] in
            // 节流时长可由用户调整：大仓库里体感差别很大（设置 → 通用 → 扫描节流）
            let delay = UInt64(AppPreferences.scanDebounce * 1_000_000_000)
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self?.rescan(path: path)
        }
    }

    func rescanAll(force: Bool = false) {
        for path in watchers.keys { rescan(path: path, force: force) }
    }

    func rescan(path: String, force: Bool = false) {
        guard let engine else { return }
        if isScanning.contains(path) {
            // 正在扫的时候又来一次：记下来，扫完再补一次，避免丢更新
            pendingRescan.insert(path)
            return
        }
        isScanning.insert(path)

        let root = URL(fileURLWithPath: path, isDirectory: true)
        Task { [weak self] in
            do {
                let status = try await engine.scan(root: root, includeIgnored: true)
                await MainActor.run {
                    self?.publish(status)
                }
            } catch {
                await MainActor.run {
                    self?.log?("扫描失败 \(path)：\(error)", true)
                    self?.summaries[path] = "扫描失败：\(error)"
                }
            }
            await MainActor.run {
                self?.finish(path: path)
            }
        }
    }

    private func finish(path: String) {
        isScanning.remove(path)
        onChange?()
        if pendingRescan.remove(path) != nil {
            rescan(path: path)
        }
    }

    private func publish(_ status: RepoStatus) {
        let rootPath = status.root.path
        lastStatus[rootPath] = status

        let index = BadgeIndexWriter(entries: status.allStates,
                                     repoRoot: status.root,
                                     generatedAt: status.generatedAt)
        do {
            let url = try index.write(into: channel)
            let files = status.fileStates.count
            let dirs = status.directoryStates.count
            let ms = Int(status.duration * 1000)
            summaries[rootPath] = "\(files) 文件 + \(dirs) 目录 · git \(ms)ms · 索引 \(url.lastPathComponent)"
            log?("已刷新区块 \(rootPath)：\(files) 文件、\(dirs) 目录，git \(ms)ms", false)
        } catch {
            log?("写索引失败 \(rootPath)：\(error)", true)
        }

        // 通知扩展：索引换了，请把已知条目的角标重新推一遍。
        // 分布式通知在沙盒里未必能收到，所以扩展侧还有 mtime 兜底（见 FinderSync）。
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.suchen.tortoisegit.badgesChanged"),
            object: nil, userInfo: ["root": rootPath], deliverImmediately: true)
    }
}
