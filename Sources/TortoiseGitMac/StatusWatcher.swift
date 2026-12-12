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
    /// 事件涉及的绝对路径。`nil` 表示「说不清改了什么」——事件被合并/丢弃过，
    /// 调用方只能按全量处理。
    private let onEvent: ([String]?) -> Void

    /// 一次给太多路径不值得拼命令行，超过这个数就退回全量扫描。
    static let pathLimit = 256

    init(path: String, onEvent: @escaping ([String]?) -> Void) {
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
        // FileEvents 是「增量扫描」的前提：没有具体路径就只能整仓跑一遍。
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes
                           | kFSEventStreamCreateFlagNoDefer
                           | kFSEventStreamCreateFlagFileEvents)

        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<RepoStatusWatcher>.fromOpaque(info).takeUnretainedValue()

            // 内核丢过事件、或要求重扫子目录：路径不完整，只能全量
            for index in 0..<count {
                let flag = eventFlags[index]
                let mustRescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
                    | FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)
                    | FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)
                if flag & mustRescan != 0 {
                    watcher.onEvent(nil)
                    return
                }
            }

            guard count <= RepoStatusWatcher.pathLimit else {
                watcher.onEvent(nil)
                return
            }

            let paths = unsafeBitCast(eventPaths, to: CFArray.self)
            var changed: [String] = []
            changed.reserveCapacity(count)
            for index in 0..<count {
                guard let raw = CFArrayGetValueAtIndex(paths, index) else { continue }
                changed.append(unsafeBitCast(raw, to: CFString.self) as String)
            }
            watcher.onEvent(changed)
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
    /// 扫描期间又来的事件：路径攒起来，扫完再补一次增量
    private var pendingPaths: [String: Set<String>] = [:]
    /// 攒的事件里有「说不清改了什么」的那一类，补扫时只能全量
    private var pendingFullRescan: Set<String> = []
    /// 节流窗口内攒起来的变更路径
    private var bufferedPaths: [String: Set<String>] = [:]
    private var bufferedFull: Set<String> = []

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
            bufferedPaths[path] = nil
            bufferedFull.remove(path)
            summaries[path] = nil
        }

        for path in wanted where watchers[path] == nil {
            let watcher = RepoStatusWatcher(path: path) { [weak self] changed in
                Task { @MainActor in self?.scheduleRescan(path: path, changed: changed) }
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

    /// `changed` 为 nil：事件路径不完整（被合并/丢弃），只能全量。
    private func scheduleRescan(path: String, changed: [String]?) {
        if let changed, !changed.isEmpty {
            bufferedPaths[path, default: []].formUnion(changed)
        } else {
            bufferedFull.insert(path)
        }

        debounceTasks[path]?.cancel()
        debounceTasks[path] = Task { [weak self] in
            // 节流时长可由用户调整：大仓库里体感差别很大（设置 → 通用 → 扫描节流）
            let delay = UInt64(AppPreferences.scanDebounce * 1_000_000_000)
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            let paths = self.bufferedPaths.removeValue(forKey: path) ?? []
            let full = self.bufferedFull.remove(path) != nil
            self.rescan(path: path, changed: Array(paths), full: full)
        }
    }

    func rescanAll(force: Bool = false) {
        for path in watchers.keys { rescan(path: path, force: force) }
    }

    func rescan(path: String, force: Bool = false, changed: [String] = [], full: Bool = false) {
        guard let engine else { return }
        if isScanning.contains(path) {
            // 正在扫的时候又来一次：记下来，扫完再补一次，避免丢更新
            pendingPaths[path, default: []].formUnion(changed)
            if full || force { pendingFullRescan.insert(path) }
            return
        }

        let root = URL(fileURLWithPath: path, isDirectory: true)
        let base = lastStatus[path]
        // 全量时 scope 为空，`base` 也不参与合并
        var scope: [String] = []
        if !force, !full {
            switch StatusScanScope.decide(changedPaths: changed, root: path, base: base) {
            case .full:
                break
            case .partial(let paths):
                scope = paths
            case .nothing:
                // 忽略目录里的动静，连 git 都不用跑
                return
            }
        }
        isScanning.insert(path)

        Task { [weak self] in
            do {
                let status = try await engine.scan(root: root,
                                                   includeIgnored: true,
                                                   paths: scope,
                                                   base: scope.isEmpty ? nil : base)
                await MainActor.run {
                    self?.publish(status)
                }
            } catch {
                await MainActor.run {
                    self?.log?(L10n.t("scan.failed", "扫描失败 %@：%@", [path, String(describing: error)]), true)
                    self?.summaries[path] = L10n.t("scan.failedShort", "扫描失败：%@", [String(describing: error)])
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
        let pending = pendingPaths.removeValue(forKey: path) ?? []
        let pendingFull = pendingFullRescan.remove(path) != nil
        if pendingFull || !pending.isEmpty {
            rescan(path: path, changed: Array(pending), full: pendingFull)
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
            let mode = status.isIncremental
                ? L10n.t("workbench.scan.incremental", "增量")
                : L10n.t("workbench.scan.full", "全量")
            summaries[rootPath] = L10n.t("scan.summary", "%d 文件 + %d 目录 · %@ · git %dms · 索引 %@",
                                          [files, dirs, mode, ms, url.lastPathComponent])
            log?(L10n.t("scan.refreshed", "已刷新区块 %@：%d 文件、%d 目录，%@ git %dms",
                       [rootPath, files, dirs, mode, ms]), false)
        } catch {
            log?(L10n.t("scan.indexWriteFailed", "写索引失败 %@：%@", [rootPath, String(describing: error)]), true)
        }

        // 通知扩展：索引换了，请把已知条目的角标重新推一遍。
        // 分布式通知在沙盒里未必能收到，所以扩展侧还有 mtime 兜底（见 FinderSync）。
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.suchen.tortoisegit.badgesChanged"),
            object: nil, userInfo: ["root": rootPath], deliverImmediately: true)
    }
}
