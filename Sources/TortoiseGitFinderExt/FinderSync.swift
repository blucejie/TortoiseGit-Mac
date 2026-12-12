// l10n:ignore-file —— 本文件的中文只剩 DispatchJournal / NSLog 调度日志；界面文案在 MenuCatalog 与 BadgeImageCache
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

    /// 每个条目上次推给 Finder 的角标 id。重推时只推发生变化的，避免索引一变就重推几千个。
    private var appliedBadges: [URL: String] = [:]

    /// 正在被 Finder 观察的目录数（有窗口开着）。为 0 时轮询直接跳过。
    private var observedDirectories = 0

    /// `requestBadgeIdentifier` 里的节流刷新检查，最多每 0.5 秒做一次 stat。
    private var lastRefreshCheck = Date.distantPast

    // 所有可变状态只在主线程访问：FinderSync 回调、分布式通知、轮询定时器都落在主队列。
    private var pollTimer: DispatchSourceTimer?

    /// 菜单动作表。`NSMenuItem` 跨进程交给 Finder 时只有 plist 类型能活下来，
    /// 所以除了 representedObject 里的字典，这里还留一份按 tag 索引的兜底。
    private let menuFactory = MenuFactory()

    override init() {
        super.init()
        syncLanguageFromApp()
        registerBadges()
        reloadRegistry()
        startObserving()
        startPolling()
        log("扩展已加载，通道=\(channel.tier.rawValue)，仓库数=\(repoRoots.count)，角标=\(badgeCount)")
        DispatchJournal.append("扩展启动 pid=\(ProcessInfo.processInfo.processIdentifier) "
                               + "通道=\(channel.tier.rawValue) 仓库=\(repoRoots.count) "
                               + "角标=\(badgeCount) 密钥=\(hasSigningKey ? "有" : "无")",
                               in: channel, source: "EXT")
        writeHeartbeat()
        pollSelfTestFlag(delay: 1.0)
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

    // MARK: - 语言

    /// 语言偏好由主 App 镜像到 App Group：扩展是沙盒进程，读不到 App 的 UserDefaults.standard。
    /// 每次右键构建菜单前再读一次，切语言后不需要重启 Finder。
    /// 返回语言是否发生变化——角标的无障碍文本是在注册时交给 Finder 的，变了要重注册。
    @discardableResult
    private func syncLanguageFromApp() -> Bool {
        let before = L10n.languageCode
        let raw = UserDefaults(suiteName: SharedChannel.appGroupID)?.string(forKey: L10n.defaultsKey)
        L10n.setLanguage(raw == nil || raw == "system" ? nil : raw)
        return before != L10n.languageCode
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
    ///
    /// 定时器挂在主队列：`tracked` / `indexes` 这些状态也在 Finder 回调（主线程）里读写，
    /// 分开队列会形成数据竞争。每次 tick 只有几个 stat，主线程负担可以忽略；
    /// 没有任何窗口在观察仓库目录时直接跳过。
    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.tracked.isEmpty || self.observedDirectories > 0 {
                self.refreshTrackedBadges(force: false)
            }
            self.pollSelfTestFlag()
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
        observedDirectories += 1
        // 目录被打开时顺手确认注册表没变（用户刚在 App 里加了仓库的情形）
        maybeReloadRegistry()
    }

    override func endObservingDirectory(at url: URL) {
        observedDirectories = max(0, observedDirectories - 1)
        // 目录关闭：把它的条目从 tracked 里摘掉，防止内存随浏览路径无限增长
        let prefix = url.path.hasSuffix("/") ? url.path : url.path + "/"
        guard tracked.contains(where: { $0.path.hasPrefix(prefix) }) else { return }
        tracked.removeAll { $0.path.hasPrefix(prefix) }
        trackedSet = Set(tracked)
        appliedBadges = appliedBadges.filter { !$0.key.path.hasPrefix(prefix) }
    }

    override func requestBadgeIdentifier(for url: URL) {
        track(url)
        applyBadge(to: url)
        // Finder 第一次问某个目录时，索引可能还没进内存；顺手做一次节流的刷新检查
        let now = Date()
        if now.timeIntervalSince(lastRefreshCheck) > 0.5 {
            lastRefreshCheck = now
            refreshTrackedBadges(force: false)
        }
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        if syncLanguageFromApp() { registerBadges() }
        let controller = FIFinderSyncController.default()
        let selection = controller.selectedItemURLs() ?? []
        let target = controller.targetedURL()
        let probe = selection.first ?? target
        let root = probe.flatMap { probe -> URL? in
            let path = probe.resolvingSymlinksInPath().standardizedFileURL.path
            return repoRoot(inNormalizedPath: path).map { URL(fileURLWithPath: $0, isDirectory: true) }
        }

        let context = MenuContext(selection: selection,
                                  target: target,
                                  repoRoot: root,
                                  menuKind: menuKind)

        let menu = menuFactory.build(context: context,
                                     target: self,
                                     action: #selector(dispatch(_:)))

        // 右键菜单是用户唯一能触发的入口，它的构建结果必须留痕，
        // 否则「菜单里没有这一项」和「点了没反应」从外部看起来一样。
        //
        // 但这段写在 Finder **同步等待**菜单返回的路径上，所以必须异步落盘：
        // 菜单构建本身依然零 IO，删掉这行不会影响任何功能，它只服务于诊断。
        let kindName = Self.name(of: menuKind)
        let selectionCount = selection.count
        let repoName = root?.lastPathComponent ?? "无"
        let topLevelCount = menu.items.count
        let channelSnapshot = channel
        DispatchQueue.global(qos: .utility).async {
            DispatchJournal.append("构建菜单 kind=\(kindName) 选中=\(selectionCount) "
                                   + "仓库=\(repoName) 顶层项=\(topLevelCount)",
                                   in: channelSnapshot, source: "EXT")
        }
        return menu
    }

    private static func name(of kind: FIMenuKind) -> String {
        switch kind {
        case .contextualMenuForItems: return "items"
        case .contextualMenuForContainer: return "container"
        case .contextualMenuForSidebar: return "sidebar"
        case .toolbarItemMenu: return "toolbar"
        @unknown default: return "unknown"
        }
    }

    // MARK: - 动作

    @objc private func dispatch(_ sender: NSMenuItem) {
        // 先按标准通道还原，再用 tag 兜底：两条通道任意一条活着就能走通。
        // 实测（macOS 14.6）：Finder 交回来的菜单项上 representedObject 是空的，
        // 只有 tag 活下来——所以 tag 才是真正在跑的那条路，不能当备份看待。
        var action = MenuFactory.decode(sender.representedObject)
        var channelUsed = "载荷"
        if action == nil {
            action = menuFactory.action(forTag: sender.tag)
            let objectType = sender.representedObject.map { String(describing: type(of: $0)) } ?? "nil"
            channelUsed = "tag(载荷类型=\(objectType))"
        }
        guard let action else {
            DispatchJournal.append("失败：动作无法还原 title=「\(sender.title)」 "
                                   + "tag=\(sender.tag) object=\(String(describing: sender.representedObject))",
                                   in: channel, source: "EXT")
            log("动作无法还原：\(sender.title)")
            return
        }

        // 诊断动词在扩展内部闭环，不走 URL：它的唯一目的是证明"菜单回调活着"。
        if action.verb == .selfCheck {
            selfCheckCount += 1
            writeHeartbeat()
            refreshTrackedBadges(force: true)
            log("自检触发 #\(selfCheckCount)")
            DispatchJournal.append("自检 #\(selfCheckCount) pid=\(ProcessInfo.processInfo.processIdentifier) "
                                   + "仓库=\(repoRoots.count) 角标=\(badgeCount) 密钥=\(hasSigningKey ? "有" : "无")",
                                   in: channel, source: "EXT")
            return
        }

        var link = TGLink(verb: action.verb, root: action.root, paths: action.paths)
        if let signer { link = link.signed(with: signer) }
        guard let url = link.url() else {
            log("构造 URL 失败：\(action.verb.rawValue)")
            DispatchJournal.append("失败：URL 构造不出 verb=\(action.verb.rawValue)", in: channel, source: "EXT")
            return
        }

        // 沙盒扩展不能直接开文件给别的 App，但打开自定义 scheme 是允许的。
        // 所有动作一律转交主 App，扩展自己不做任何写操作。
        let accepted = NSWorkspace.shared.open(url)
        log("派发 \(action.verb.rawValue) → \(url.absoluteString) accepted=\(accepted)")
        DispatchJournal.append("派发 verb=\(action.verb.rawValue) 通道=\(channelUsed) "
                               + "签名=\(link.signature == nil ? "无" : "有") "
                               + "系统接受=\(accepted) url=\(url.absoluteString)",
                               in: channel, source: "EXT")
    }

    // MARK: - 菜单自检
    //
    // 右键菜单的点击不可自动化（要辅助功能权限去点 UI），
    // 但整条链路里**唯一不受我们控制的一环只有"Finder 把点击交给扩展"**。
    // 其余每一环都能在这里跑一遍真实代码：
    //   构建菜单 → 归档（Finder 就是这么把菜单拿走的）→ 解档 → 还原动作 → 唤起主 App
    //
    // 通过一个标志文件触发，跑完即删，正常运行永远不会碰它。

    private var selfTestFlagURL: URL {
        channel.badgeCacheDirectory.appendingPathComponent("menu-selftest.flag")
    }

    /// 主 App 的「运行菜单自检」按钮只是 touch 一个标志文件，
    /// 扩展在轮询里发现它就跑一次自检——不依赖通知，也不需要重启扩展。
    private func pollSelfTestFlag(delay: TimeInterval = 0) {
        guard FileManager.default.fileExists(atPath: selfTestFlagURL.path) else { return }
        try? FileManager.default.removeItem(at: selfTestFlagURL)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.runMenuSelfTest()
        }
    }

    private func runMenuSelfTest() {
        if syncLanguageFromApp() { registerBadges() }
        guard let root = repoRoots.first else {
            DispatchJournal.append("自检：没有注册仓库，跳过", in: channel, source: "EXT")
            return
        }
        let repoURL = URL(fileURLWithPath: root, isDirectory: true)
        let context = MenuContext(selection: [],
                                  target: repoURL,
                                  repoRoot: repoURL,
                                  menuKind: .contextualMenuForContainer)
        let menu = menuFactory.build(context: context,
                                     target: self,
                                     action: #selector(dispatch(_:)))

        // 标题会随语言变，按「非顶层的提交项」取当前语言标题，别写死中文
        let commitTitle = MenuCatalog.groups.flatMap(\.entries)
            .first { $0.verb == .commit }?.title ?? "Commit…"
        var targetItem: NSMenuItem?
        var archiveNote = "归档失败"
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: menu,
                                                        requiringSecureCoding: false)
            let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
            unarchiver.requiresSecureCoding = false
            if let restored = unarchiver.decodeObject(of: NSMenu.self,
                                                      forKey: NSKeyedArchiveRootObjectKey) {
                archiveNote = "归档成功(\(data.count) 字节)"
                targetItem = Self.findItem(titled: commitTitle, in: restored)
            }
        } catch {
            archiveNote = "归档抛错：\(error)"
        }

        guard let item = targetItem ?? Self.findItem(titled: commitTitle, in: menu) else {
            DispatchJournal.append("自检：\(archiveNote)，但找不到「提交…」菜单项", in: channel, source: "EXT")
            return
        }

        let decoded = MenuFactory.decode(item.representedObject)
        let byTag = menuFactory.action(forTag: item.tag)
        DispatchJournal.append("自检：\(archiveNote)；解档后 tag=\(item.tag) "
                               + "载荷还原=\(decoded.map { "\($0.verb.rawValue)@\($0.root?.lastPathComponent ?? "-")" } ?? "失败") "
                               + "tag兜底=\(byTag.map { $0.verb.rawValue } ?? "无") "
                               + "顶层项=\(menu.items.count)",
                               in: channel, source: "EXT")

        guard decoded != nil || byTag != nil else {
            DispatchJournal.append("自检结论：动作不可还原——右键菜单必然点了没反应", in: channel, source: "EXT")
            return
        }
        DispatchJournal.append("自检结论：动作可还原，开始真实派发", in: channel, source: "EXT")
        dispatch(item)
    }

    private static func findItem(titled title: String, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if item.title == title { return item }
            if let submenu = item.submenu, let found = findItem(titled: title, in: submenu) {
                return found
            }
        }
        return nil
    }

    // MARK: - 角标
    private func track(_ url: URL) {
        guard !trackedSet.contains(url) else { return }
        guard tracked.count < Self.trackedLimit else { return }
        trackedSet.insert(url)
        tracked.append(url)
    }

    private func applyBadge(to url: URL) {
        let identifier = badgeIdentifier(for: url)
        appliedBadges[url] = identifier
        let controller = FIFinderSyncController.default()
        // 空串 = 移除角标。必须显式清，否则文件状态变回正常后旧角标会留在图标上。
        controller.setBadgeIdentifier(identifier, for: url)
    }

    /// 条目应当显示的角标 id；不在任何仓库内或没有索引时为空串。
    private func badgeIdentifier(for url: URL) -> String {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        // 不在任何注册仓库内 → 不加角标（这是正确行为，不是退化）
        guard let root = repoRoot(inNormalizedPath: path) else { return "" }
        guard let reader = indexReader(for: URL(fileURLWithPath: root, isDirectory: true)) else { return "" }
        let state = reader.state(forAbsolutePath: path)
        return state.hasBadge ? state.badgeID : ""
    }

    /// 把 tracked 里的条目角标重算一遍，只把**状态变了**的条目重新推给 Finder。
    /// - Parameter force: true 表示跳过"索引有没有变"的判断，强制重算（注册表/通知触发时用）。
    private func refreshTrackedBadges(force: Bool) {
        maybeReloadRegistry()

        if !force {
            guard indexDidChange() else { return }
        } else {
            indexes.removeAll()
            indexStamps.removeAll()
        }

        guard !tracked.isEmpty else { return }
        for url in tracked {
            let identifier = badgeIdentifier(for: url)
            guard identifier != appliedBadges[url] else { continue }
            appliedBadges[url] = identifier
            FIFinderSyncController.default().setBadgeIdentifier(identifier, for: url)
        }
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

    /// 最长前缀匹配：从任意深度的（已标准化）路径找到所属仓库根。
    private func repoRoot(inNormalizedPath path: String) -> String? {
        var best: String?
        for root in repoRoots {
            if path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") {
                if best == nil || root.count > best!.count { best = root }
            }
        }
        return best
    }

    private func log(_ message: String) {
        NSLog("[TortoiseGitFinder] %@", message)
    }
}
