import AppKit
import FinderSync
import TGitCore

/// FinderSync 扩展主类。
///
/// 两条铁律：
/// 1. **扩展里绝不跑 git。** 状态由主 App 算好写进 mmap 索引，这里只做一次二分查找。
///    Finder 会在毫秒级预算内同步等我们返回，任何进程 fork 都会让 Finder 卡顿。
/// 2. **菜单构建零 IO。** `menu(for:)` 里不 stat、不读文件，全部走内存。
final class FinderSync: FIFinderSync {
    private var channel = SharedChannel.resolve()
    private var signer: LinkSigner?
    /// 有序保存，用于最长前缀匹配（Set 无序，无法做前缀比较）
    private var repoRoots: [String] = []
    private var notifyToken: NSObjectProtocol?
    private var badgeNotifyToken: NSObjectProtocol?

    // 心跳字段
    private var badgeCount = 0
    private var hasSigningKey = false
    private var selfCheckCount = 0

    // 索引缓存：仓库根 → 已 mmap 的读取器
    private var indexes: [String: BadgeIndexReader] = [:]
    private var indexStamps: [String: Date] = [:]

    // 注册表变更检测（分布式通知在沙盒里不一定收得到，mtime 是兜底）
    private var registryStamp: Date?

    // Finder 问过角标的条目。Finder 不会因为索引变了就重新问，
    // 所以我们要主动把已知条目的角标再推一遍，否则改动要等用户重新打开目录才可见。
    private var tracked: [URL] = []
    private var trackedSet: Set<URL> = []
    private static let trackedLimit = 3000

    private var pollTimer: DispatchSourceTimer?

    override init() {
        super.init()
        registerBadges()
        reloadRegistry()
        startObserving()
        startPolling()
        log("扩展已加载，通道=\(channel.tier.rawValue)，仓库数=\(repoRoots.count)，角标=\(badgeCount)")
        writeHeartbeat()
    }

    deinit {
        pollTimer?.cancel()
        if let notifyToken {
            DistributedNotificationCenter.default().removeObserver(notifyToken)
        }
        if let badgeNotifyToken {
            DistributedNotificationCenter.default().removeObserver(badgeNotifyToken)
        }
    }

    // MARK: - 角标注册

    private func registerBadges() {
        let controller = FIFinderSyncController.default()
        var registered = 0
        for state in OverlayState.allCases where state.hasBadge {
            guard let image = BadgeImageCache.image(for: state) else { continue }
            controller.setBadgeImage(image,
                                     label: BadgeImageCache.label(for: state),
                                     forBadgeIdentifier: state.badgeID)
            registered += 1
        }
        badgeCount = registered
        log("已注册 \(registered) 种角标")
    }

    // MARK: - 心跳

    /// 把"扩展已加载"写成文件事实，供主 App 与诊断脚本从外部读取。
    ///
    /// 这段代码只在扩展进程里跑：文件能出现在 App Group 容器中，
    /// 就等于证明了沙盒扩展既有读权限也有写权限。
    private func writeHeartbeat() {
        let bundleVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        let heartbeat = ExtensionHeartbeat(
            startedAt: Date(),
            pid: ProcessInfo.processInfo.processIdentifier,
            tier: channel.tier.rawValue,
            channelRoot: channel.root.path,
            repoCount: repoRoots.count,
            badgeCount: badgeCount,
            hasSigningKey: hasSigningKey,
            selfCheckCount: selfCheckCount,
            bundleVersion: bundleVersion,
            principalClass: NSStringFromClass(type(of: self))
        )
        ExtensionHeartbeatFile.write(heartbeat, in: channel)
    }

    // MARK: - 观察

    private func startObserving() {
        notifyToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.suchen.tortoisegit.registryChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reloadRegistry()
        }

        badgeNotifyToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.suchen.tortoisegit.badgesChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshTrackedBadges(force: true)
        }
    }

    /// 1.5 秒一次轮询索引 mtime。
    ///
    /// 为什么需要它：Finder 只在自己觉得必要时才调 `requestBadgeIdentifier`，
    /// 用户改完文件但目录窗口开着不动时，Finder 不会再问。没有这个轮询，
    /// 角标会一直停在旧状态直到手动刷新目录——TortoiseGit 用户会立刻察觉不对劲。
    /// 代价是每 1.5 秒几个 stat，可以忽略。
    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            self?.refreshTrackedBadges(force: false)
        }
        timer.resume()
        pollTimer = timer
    }

    // MARK: - 仓库注册表

    private func reloadRegistry() {
        channel = SharedChannel.resolve()
        signer = LinkSigner.load(in: channel)
        hasSigningKey = signer != nil

        registryStamp = Self.modificationDate(of: channel.registryFile)

        let registry = channel.readRegistry()
        repoRoots = registry.repos
            .filter(\.badge)
            .map { URL(fileURLWithPath: $0.root).resolvingSymlinksInPath().standardizedFileURL.path }

        var urls = Set<URL>()
        for path in repoRoots { urls.insert(URL(fileURLWithPath: path, isDirectory: true)) }
        // 上限 200 个仓库，超出会显著拖慢 Finder 的通知派发
        if urls.count > 200 { urls = Set(urls.prefix(200)) }
        FIFinderSyncController.default().directoryURLs = urls

        // 注册表变了，旧索引缓存里的键可能已失效
        indexes.removeAll()
        indexStamps.removeAll()

        log("已装载注册表：\(repoRoots.count) 个仓库；签名密钥=\(hasSigningKey ? "就绪" : "缺失")")
        refreshTrackedBadges(force: true)
    }

    /// 注册表文件被主 App 改过就重载。分布式通知收不到时靠这个。
    private func maybeReloadRegistry() {
        let stamp = Self.modificationDate(of: channel.registryFile)
        if stamp != registryStamp {
            reloadRegistry()
        }
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    // MARK: - FIFinderSync

    override func beginObservingDirectory(at url: URL) {
        // 目录被打开时顺手确认注册表没变（用户刚在 App 里加了仓库的情形）
        maybeReloadRegistry()
    }

    override func endObservingDirectory(at url: URL) {
        // 目录关闭：把它的条目从 tracked 里摘掉，防止内存随浏览路径无限增长
        let prefix = url.path.hasSuffix("/") ? url.path : url.path + "/"
        if tracked.count > Self.trackedLimit / 2 {
            tracked.removeAll { $0.path.hasPrefix(prefix) }
            trackedSet = Set(tracked)
        }
    }

    override func requestBadgeIdentifier(for url: URL) {
        track(url)
        applyBadge(to: url)
        // Finder 第一次问某个目录时，索引可能还没进内存；顺手做一次节流的刷新检查
        refreshTrackedBadges(force: false)
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let controller = FIFinderSyncController.default()
        let selection = controller.selectedItemURLs() ?? []
        let target = controller.targetedURL()
        let probe = selection.first ?? target
        let root = probe.flatMap { repoRoot(in: $0) }

        let context = MenuContext(selection: selection,
                                  target: target,
                                  repoRoot: root,
                                  menuKind: menuKind)

        return MenuBuilder.build(context: context,
                                 target: self,
                                 action: #selector(dispatch(_:)))
    }

    // MARK: - 动作

    @objc private func dispatch(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? MenuAction else { return }

        // 诊断动词在扩展内部闭环，不走 URL：它的唯一目的是证明"菜单回调活着"。
        if action.verb == .selfCheck {
            selfCheckCount += 1
            writeHeartbeat()
            refreshTrackedBadges(force: true)
            log("自检触发 #\(selfCheckCount)：pid=\(ProcessInfo.processInfo.processIdentifier) 仓库=\(repoRoots.count) 角标=\(badgeCount) 密钥=\(hasSigningKey ? "有" : "无")")
            return
        }

        var link = TGLink(verb: action.verb, root: action.root, paths: action.paths)
        if let signer { link = link.signed(with: signer) }
        guard let url = link.url() else {
            log("构造 URL 失败：\(action.verb.rawValue)")
            return
        }

        log("派发 \(action.verb.rawValue) → \(url.absoluteString)")
        // 沙盒扩展不能直接开文件给别的 App，但打开自定义 scheme 是允许的。
        // 所有动作一律转交主 App，扩展自己不做任何写操作。
        NSWorkspace.shared.open(url)
    }

    // MARK: - 角标

    private func track(_ url: URL) {
        guard !trackedSet.contains(url) else { return }
        guard tracked.count < Self.trackedLimit else { return }
        trackedSet.insert(url)
        tracked.append(url)
    }

    private func applyBadge(to url: URL) {
        let state = state(for: url)
        let controller = FIFinderSyncController.default()
        // 空串 = 移除角标。必须显式清，否则文件状态变回正常后旧角标会留在图标上。
        controller.setBadgeIdentifier(state.hasBadge ? state.badgeID : "", for: url)
    }

    /// 把 tracked 里的条目角标全部重算一遍。
    /// - Parameter force: true 表示跳过"索引有没有变"的判断，强制重推（注册表/通知触发时用）。
    private func refreshTrackedBadges(force: Bool) {
        maybeReloadRegistry()

        if !force {
            guard indexDidChange() else { return }
        } else {
            indexes.removeAll()
            indexStamps.removeAll()
        }

        guard !tracked.isEmpty else { return }
        for url in tracked { applyBadge(to: url) }
    }

    /// 检查所有已注册仓库的索引文件 mtime 是否变化。
    private func indexDidChange() -> Bool {
        var changed = false
        for root in repoRoots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            let url = BadgeIndexWriter.url(for: rootURL, in: channel)
            let stamp = Self.modificationDate(of: url)
            if indexStamps[root] != stamp {
                indexStamps[root] = stamp
                changed = true
            }
        }
        return changed
    }

    private func state(for url: URL) -> OverlayState {
        // 不在任何注册仓库内 → 不加角标（这是正确行为，不是退化）
        guard let root = repoRoot(in: url) else { return .normal }
        guard let reader = indexReader(for: root) else { return .normal }
        return reader.state(forAbsolutePath: url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    private func indexReader(for root: URL) -> BadgeIndexReader? {
        let key = root.path
        let indexURL = BadgeIndexWriter.url(for: root, in: channel)
        let stamp = Self.modificationDate(of: indexURL)

        if let cached = indexes[key], indexStamps[key] == stamp {
            return cached
        }
        guard let reader = BadgeIndexReader(url: indexURL) else {
            indexes[key] = nil
            indexStamps[key] = stamp
            return nil
        }
        indexes[key] = reader
        indexStamps[key] = stamp
        return reader
    }

    // MARK: - 辅助

    /// 最长前缀匹配：从任意深度的路径找到所属仓库根。
    private func repoRoot(in url: URL) -> URL? {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        var best: String?
        for root in repoRoots {
            if path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") {
                if best == nil || root.count > best!.count { best = root }
            }
        }
        return best.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func log(_ message: String) {
        NSLog("[TortoiseGitFinder] %@", message)
    }
}
