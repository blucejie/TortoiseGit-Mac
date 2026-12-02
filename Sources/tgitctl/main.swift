import Foundation
import TGitCore
import TGitKit

/// 调试用 CLI。Phase 0 用它核对共享通道、git 定位与状态解析，
/// 不必每次都启动 GUI。
///
///   tgitctl channel            打印共享通道落点与可写性
///   tgitctl git                打印 git 定位结果
///   tgitctl status <repo>      打印 git status 原文
///   tgitctl registry           打印仓库注册表
///   tgitctl menu               打印右键菜单结构

/// 同步跑一个 async 任务。main.swift 的顶层代码不便直接 await，
/// 用 detached task + 信号量包一层，避免依赖顶层并发语义。
func runBlocking<T>(_ work: @escaping @Sendable () async -> T) -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached(priority: .userInitiated) {
        box.value = await work()
        semaphore.signal()
    }
    semaphore.wait()
    return box.value!
}

final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}

func describeChannel() -> String {
    var lines: [String] = []
    let channel = SharedChannel.resolve()
    lines.append("App Group ID : \(SharedChannel.appGroupID)")
    lines.append("落点 tier     : \(channel.tier.rawValue)")
    lines.append("root         : \(channel.root.path)")
    lines.append("扩展可见      : \(channel.isVisibleToExtension ? "是" : "否")")
    lines.append("可写性        : \(SharedChannel.probe(channel.root).rawValue)")
    let registry = channel.readRegistry()
    lines.append("已注册仓库    : \(registry.repos.count)")
    for repo in registry.repos {
        lines.append("  - \(repo.root)  badge=\(repo.badge)  fileProvider=\(repo.isFileProvider)")
    }
    return lines.joined(separator: "\n")
}

func describeGit() -> String {
    var lines: [String] = []
    let locator = GitLocator()
    if let candidate = locator.locate() {
        lines.append("git 路径      : \(candidate.path)  [\(candidate.source)]")
        lines.append("版本          : \(locator.versionOutput() ?? "未知")")
    } else {
        lines.append("git 路径      : 未找到")
        for candidate in GitLocator.candidates() {
            let exists = FileManager.default.isExecutableFile(atPath: candidate.path)
            lines.append("  候选 \(candidate.path)  可执行=\(exists)")
        }
    }
    lines.append("SSH_AUTH_SOCK : \(SSHAuthorization.socketPath() ?? "未找到")")
    return lines.joined(separator: "\n")
}

func describeStatus(_ path: String) -> String {
    guard let executor = GitExecutor() else { return "找不到 git" }
    let url = URL(fileURLWithPath: path).standardizedFileURL
    var lines: [String] = []

    let outcome: Result<GitResult, Error> = runBlocking {
        do {
            return .success(try await executor.status(in: url, includeIgnored: false))
        } catch {
            return .failure(error)
        }
    }

    switch outcome {
    case .success(let result):
        lines.append("退出码 \(result.exitCode)  耗时 \(Int(result.duration * 1000))ms  字节 \(result.stdout.count)")
        lines.append(result.stdoutText.replacingOccurrences(of: "\u{0}", with: "\n"))
        if !result.stderr.isEmpty { lines.append("--- stderr ---\n\(result.stderr)") }
    case .failure(let error):
        lines.append("失败：\(error)")
    }
    return lines.joined(separator: "\n")
}

/// 跑一次状态引擎、写索引，并把解析结果打出来。
/// 这是验证 `--porcelain=v2` 解析是否正确的主要手段：不必启动 GUI，
/// 也不必让 Finder 参与。
func describeIndex(_ path: String) -> String {
    guard let executor = GitExecutor() else { return "找不到 git" }
    let channel = SharedChannel.resolve()
    let root = URL(fileURLWithPath: path).standardizedFileURL
    let engine = StatusEngine(executor: executor)

    let outcome: Result<RepoStatus, Error> = runBlocking {
        do {
            return .success(try await engine.scan(root: root, includeIgnored: true))
        } catch {
            return .failure(error)
        }
    }

    switch outcome {
    case .failure(let error):
        return "扫描失败：\(error)"

    case .success(let status):
        var lines: [String] = []
        lines.append("仓库        : \(status.root.path)")
        lines.append("git 耗时     : \(Int(status.duration * 1000))ms  退出码 \(status.exitCode)")
        lines.append("文件条目     : \(status.fileStates.count)")
        lines.append("目录条目     : \(status.directoryStates.count)")

        let writer = BadgeIndexWriter(entries: status.allStates, repoRoot: status.root)
        do {
            let url = try writer.write(into: channel)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            lines.append("索引文件     : \(url.path)  \(size) 字节")
            if let reader = BadgeIndexReader(url: url) {
                lines.append("索引校验     : magic/version 通过，条目 \(reader.entryCount)")
                // 抽样回读，确认写入与查询的哈希一致
                var mismatches = 0
                for (path, state) in status.allStates {
                    if reader.state(forAbsolutePath: path) != state { mismatches += 1 }
                }
                lines.append("回读校验     : \(mismatches == 0 ? "全部一致" : "\(mismatches) 条不一致")")
            } else {
                lines.append("索引校验     : 读取失败")
            }
        } catch {
            lines.append("写索引失败   : \(error)")
        }

        lines.append("")
        lines.append("—— 文件（按路径排序）——")
        for (path, state) in status.fileStates.sorted(by: { $0.key < $1.key }) {
            let relative = path.replacingOccurrences(of: status.root.path + "/", with: "")
            lines.append(String(format: "  %-10@ %@", state.name as NSString, relative))
        }
        if !status.directoryStates.isEmpty {
            lines.append("")
            lines.append("—— 目录聚合 ——")
            for (path, state) in status.directoryStates.sorted(by: { $0.key < $1.key }) {
                let relative = path.replacingOccurrences(of: status.root.path + "/", with: "")
                lines.append(String(format: "  %-10@ %@", state.name as NSString, relative))
            }
        }
        return lines.joined(separator: "\n")
    }
}

func describeHeartbeat() -> String {
    let channel = SharedChannel.resolve()
    guard let beat = ExtensionHeartbeatFile.read(in: channel) else {
        return "没有心跳文件。路径：\(ExtensionHeartbeatFile.url(in: channel).path)\n说明 Finder 扩展从未被加载。"
    }
    let formatter = ISO8601DateFormatter()
    return [
        "扩展 pid     : \(beat.pid)",
        "写入时间     : \(formatter.string(from: beat.startedAt))（\(Int(beat.age())) 秒前）",
        "共享通道     : \(beat.tier) @ \(beat.channelRoot)",
        "读到仓库数   : \(beat.repoCount)",
        "注册角标数   : \(beat.badgeCount)",
        "签名密钥     : \(beat.hasSigningKey ? "有" : "无")",
        "自检次数     : \(beat.selfCheckCount)",
        "principal    : \(beat.principalClass)",
        "版本         : \(beat.bundleVersion)",
    ].joined(separator: "\n")
}

/// 打印结构化状态（StatusSnapshot），验证 XY 明细与分组是否符合 TortoiseGit 语义。
func describeSnapshot(_ path: String) -> String {
    guard let executor = GitExecutor() else { return "找不到 git" }
    let root = URL(fileURLWithPath: path).standardizedFileURL
    let repo = GitRepository(root: root, executor: executor)

    let outcome: Result<StatusSnapshot, Error> = runBlocking {
        do { return .success(try await repo.status(includeIgnored: true)) }
        catch { return .failure(error) }
    }

    switch outcome {
    case .failure(let error):
        return "读取失败：\(error)"
    case .success(let snapshot):
        var lines: [String] = []
        lines.append("仓库     : \(snapshot.root.path)")
        lines.append("分支     : \(snapshot.branch ?? "(detached)")  上游=\(snapshot.upstream ?? "无")  +\(snapshot.ahead) -\(snapshot.behind)")
        lines.append("HEAD     : \(snapshot.headOID?.prefix(10) ?? "无提交")")
        lines.append("耗时     : \(Int(snapshot.duration * 1000))ms")
        lines.append("条目     : 共 \(snapshot.entries.count)  已暂存 \(snapshot.staged.count)  未暂存 \(snapshot.unstaged.count)  未跟踪 \(snapshot.untracked.count)  忽略 \(snapshot.ignored.count)  冲突 \(snapshot.conflicted.count)")
        lines.append("")
        lines.append("—— 条目明细 ——")
        for entry in snapshot.entries {
            let xy = "\(entry.x.map(String.init) ?? " ")"
                + "\(entry.y.map(String.init) ?? " ")"
            let rename = entry.origPath.map { "  ← \($0)" } ?? ""
            lines.append(String(format: "  %-4@ %-10@ %@%@",
                                xy as NSString,
                                entry.overlayState.name as NSString,
                                entry.path,
                                rename))
        }
        return lines.joined(separator: "\n")
    }
}

/// 打印提交历史，验证 `git log` 记录分隔符解析（含正文、引用、父提交）。
func describeLog(_ path: String, limit: Int) -> String {
    guard let executor = GitExecutor() else { return "找不到 git" }
    let root = URL(fileURLWithPath: path).standardizedFileURL
    let repo = GitRepository(root: root, executor: executor)

    let outcome: Result<LogPage, Error> = runBlocking {
        do { return .success(try await repo.log(limit: limit)) }
        catch { return .failure(error) }
    }

    switch outcome {
    case .failure(let error):
        return "读取失败：\(error)"
    case .success(let page):
        var lines: [String] = ["提交数 \(page.commits.count)，还有更多=\(page.hasMore)"]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        for commit in page.commits {
            let refs = commit.refs.isEmpty ? "" : "  [\(commit.refs.joined(separator: "|"))]"
            let merge = commit.isMerge ? "  (合并)" : ""
            lines.append("  \(commit.displayHash)  \(formatter.string(from: commit.authorDate))  \(commit.authorName)  \(commit.subject)\(refs)\(merge)")
            if !commit.body.isEmpty {
                lines.append("      正文: \(commit.body.prefix(60))")
            }
        }
        if let first = page.commits.first {
            lines.append("")
            lines.append("—— 首个提交的文件变更 ——")
            let files: Result<[CommitFileChange], Error> = runBlocking {
                do { return .success(try await repo.files(inCommit: first.hash)) }
                catch { return .failure(error) }
            }
            switch files {
            case .failure(let error): lines.append("  失败：\(error)")
            case .success(let list):
                for change in list {
                    lines.append("  \(change.statusText)  \(change.path)\(change.origPath.map { "  ← \($0)" } ?? "")")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// 打印 diff 解析结果，验证 hunk 行号与增删计数。
func describeDiff(_ path: String, mode: String) -> String {
    guard let executor = GitExecutor() else { return "找不到 git" }
    let root = URL(fileURLWithPath: path).standardizedFileURL
    let repo = GitRepository(root: root, executor: executor)

    let diffMode: GitRepository.DiffMode
    switch mode {
    case "cached": diffMode = .indexVsHead
    case "worktree": diffMode = .worktreeVsIndex
    default: diffMode = .worktreeVsHead
    }

    let outcome: Result<UnifiedDiff, Error> = runBlocking {
        do { return .success(try await repo.diff(mode: diffMode, options: .default)) }
        catch { return .failure(error) }
    }

    switch outcome {
    case .failure(let error):
        return "读取失败：\(error)"
    case .success(let diff):
        var lines: [String] = []
        lines.append("文件数 \(diff.files.count)  增 \(diff.totalAdded)  删 \(diff.totalDeleted)  耗时 \(Int(diff.duration * 1000))ms")
        for file in diff.files {
            let flag = file.isNew ? "新增" : (file.isDeleted ? "删除" : (file.isRename ? "重命名" : "修改"))
            lines.append("")
            lines.append("▸ \(file.displayPath)  [\(flag)]  +\(file.addedCount) -\(file.deletedCount)  hunk=\(file.hunks.count)\(file.isBinary ? "  二进制" : "")")
            for hunk in file.hunks {
                lines.append("    \(hunk.header)")
                for line in hunk.lines.prefix(6) {
                    let marker: String
                    switch line.kind {
                    case .addition: marker = "+"
                    case .deletion: marker = "-"
                    case .context: marker = " "
                    case .marker: marker = "\\"
                    }
                    let number = line.newLine ?? line.oldLine ?? 0
                    lines.append("      \(marker) \(String(format: "%4d", number))  \(line.text)")
                }
                if hunk.lines.count > 6 {
                    lines.append("      … 还有 \(hunk.lines.count - 6) 行")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

func describeMenu() -> String {
    var lines: [String] = ["顶层："]
    for entry in MenuCatalog.topLevel {
        lines.append("  \(entry.title)  [\(entry.verb.rawValue)]")
    }
    lines.append("")
    lines.append("\(MenuCatalog.submenuTitle) ▸")
    for group in MenuCatalog.groups {
        lines.append("  --- \(group.title ?? "（无标题分隔）") ---")
        for entry in group.entries {
            lines.append("    \(entry.title)  [\(entry.verb.rawValue)]")
        }
    }
    return lines.joined(separator: "\n")
}

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "channel"

switch command {
case "channel", "registry":
    print(describeChannel())
case "git":
    print(describeGit())
case "status":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeStatus(target))
case "index":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeIndex(target))
case "heartbeat":
    print(describeHeartbeat())
case "menu":
    print(describeMenu())
case "snapshot":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeSnapshot(target))
case "log":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    let limit = arguments.count > 2 ? (Int(arguments[2]) ?? 10) : 10
    print(describeLog(target, limit: limit))
case "diff":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    let mode = arguments.count > 2 ? arguments[2] : "head"
    print(describeDiff(target, mode: mode))
case "config":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeConfig(target))
case "blame":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    let file = arguments.count > 2 ? arguments[2] : ""
    print(describeBlame(target, file: file))
case "graph":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    let limit = arguments.count > 2 ? (Int(arguments[2]) ?? 20) : 20
    print(describeGraph(target, limit: limit))
case "reflog":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeReflog(target))
case "tree":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    let revision = arguments.count > 2 ? arguments[2] : "HEAD"
    let path = arguments.count > 3 ? arguments[3] : ""
    print(describeTree(target, revision: revision, path: path))
case "props":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    let file = arguments.count > 2 ? arguments[2] : "."
    print(describeProperties(target, path: file))
case "branches":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeBranches(target))
case "tags":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeTags(target))
case "stash":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeStash(target))
case "submodules":
    let target = arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath
    print(describeSubmodules(target))
case "dispatch":
    // 菜单点击链路的落盘日志。加了 `clear` 参数就先清空、便于观察一次干净的重现。
    let channel = SharedChannel.resolve()
    if arguments.count > 1, arguments[1] == "clear" {
        DispatchJournal.clear(in: channel)
        print("已清空 \(DispatchJournal.url(in: channel).path)")
    } else {
        let count = arguments.count > 1 ? (Int(arguments[1]) ?? 40) : 40
        let lines = DispatchJournal.tail(count, in: channel)
        print("日志文件：\(DispatchJournal.url(in: channel).path)")
        print("共 \(lines.count) 条（最多显示 \(count) 条，从旧到新）：")
        for line in lines { print("  \(line)") }
    }
default:
    print("用法：tgitctl [channel|git|status|index|snapshot|log|diff|config|dispatch|heartbeat|registry|menu] <repo> [参数]")
}

func describeConfig(_ path: String) -> String {
    guard let executor = GitExecutor() else { return "找不到 git" }
    let root = URL(fileURLWithPath: path).standardizedFileURL
    let repo = GitRepository(root: root, executor: executor)
    let outcome: Result<[String: String], Error> = runBlocking {
        do { return .success(try await repo.configList()) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let values):
        var lines = ["配置项 \(values.count) 条"]
        lines.append("user.name  = \(values["user.name"] ?? "(缺失)")")
        lines.append("user.email = \(values["user.email"] ?? "(缺失)")")
        let raw: Result<GitResult, Error> = runBlocking {
            do { return .success(try await executor.run(["config", "--list", "--null"], in: root, timeout: 20)) }
            catch { return .failure(error) }
        }
        if case .success(let result) = raw {
            lines.append("原始输出 \(result.stdout.count) 字节，退出码 \(result.exitCode)")
            let tokens = String(decoding: result.stdout, as: UTF8.self)
                .split(separator: "\u{0}")
            lines.append("以 NUL 切出 \(tokens.count) 段；前 3 段：")
            for token in tokens.prefix(3) {
                lines.append("  「\(token.replacingOccurrences(of: "\n", with: "⏎"))」")
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 新增只读命令

func makeRepo(_ path: String) -> (repo: GitRepository, root: URL)? {
    guard let executor = GitExecutor() else { return nil }
    let root = URL(fileURLWithPath: path).standardizedFileURL
    return (GitRepository(root: root, executor: executor), root)
}

func describeBlame(_ path: String, file: String) -> String {
    guard let (repo, root) = makeRepo(path) else { return "找不到 git" }
    guard !file.isEmpty else { return "用法：tgitctl blame <repo> <相对路径>" }
    let outcome: Result<[BlameLine], Error> = runBlocking {
        do { return .success(try await repo.blame(path: file)) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let lines):
        let summary = BlameSummary.make(from: lines)
        var out = ["文件 \(file)（仓库 \(root.lastPathComponent)）",
                   "共 \(summary.totalLines) 行，\(summary.authors.count) 位作者，未提交 \(summary.uncommittedLines) 行"]
        for (name, count) in summary.authors.prefix(5) {
            out.append("  \(name)：\(count) 行")
        }
        for line in lines.prefix(15) {
            out.append(String(format: "%4d  %-8@ %@", line.id,
                              line.isUncommitted ? "未提交" : line.shortSha as NSString,
                              line.content as NSString))
        }
        return out.joined(separator: "\n")
    }
}

func describeGraph(_ path: String, limit: Int) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let outcome: Result<[GraphRow], Error> = runBlocking {
        do { return .success(CommitGraph.build(try await repo.log(limit: limit).commits)) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let rows):
        var out = ["版本图（\(rows.count) 行，最宽 \(rows.map(\.laneCount).max() ?? 0) 条泳道）"]
        for row in rows {
            var canvas = Array(repeating: Character(" "), count: max(row.laneCount, 1) * 2)
            for lane in row.lanesBefore.indices where lane * 2 < canvas.count { canvas[lane * 2] = Character("|") }
            if row.lane * 2 < canvas.count { canvas[row.lane * 2] = Character("●") }
            out.append("\(String(canvas))  \(row.commit.shortHash)  \(row.commit.subject)")
        }
        return out.joined(separator: "\n")
    }
}

func describeReflog(_ path: String) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let outcome: Result<[ReflogEntry], Error> = runBlocking {
        do { return .success(try await repo.reflogWithDates(limit: 30)) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let entries):
        var out = ["引用日志 \(entries.count) 条"]
        for entry in entries {
            out.append("  \(entry.shortHash)  \(entry.selector)  \(entry.action)")
        }
        return out.joined(separator: "\n")
    }
}

func describeTree(_ path: String, revision: String, path treePath: String) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let outcome: Result<[TreeEntry], Error> = runBlocking {
        do { return .success(try await repo.tree(at: revision, path: treePath)) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let entries):
        var out = ["\(revision):\(treePath.isEmpty ? "/" : treePath) 共 \(entries.count) 项"]
        for entry in entries {
            out.append(String(format: "  %@ %-10@ %8llu  %@",
                              entry.mode as NSString,
                              entry.typeLabel as NSString,
                              entry.size,
                              entry.name as NSString))
        }
        return out.joined(separator: "\n")
    }
}

func describeProperties(_ path: String, path file: String) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let items = runBlocking { await repo.properties(of: file) }
    var out = ["属性 \(file)（\(items.count) 项）"]
    var group = ""
    for item in items {
        if item.group != group {
            group = item.group
            out.append("[\(group)]")
        }
        out.append("  \(item.key) = \(item.value)")
    }
    return out.joined(separator: "\n")
}

func describeBranches(_ path: String) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let outcome: Result<[BranchInfo], Error> = runBlocking {
        do { return .success(try await repo.branchesDetailed()) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let list):
        var out = ["分支 \(list.count) 个"]
        for branch in list where !branch.isRemote {
            let mark = branch.isCurrent ? "*" : " "
            out.append("  \(mark) \(branch.name)  \(branch.shortHash)  \(branch.upstream ?? "-")  \(branch.subject)")
        }
        let remote = list.filter(\.isRemote)
        if !remote.isEmpty {
            out.append("远程分支 \(remote.count) 个")
        }
        return out.joined(separator: "\n")
    }
}

func describeTags(_ path: String) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let outcome: Result<[TagInfo], Error> = runBlocking {
        do { return .success(try await repo.tagsDetailed()) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let list):
        var out = ["标签 \(list.count) 个"]
        for tag in list {
            out.append("  \(tag.name)  \(tag.shortHash)  \(tag.isAnnotated ? "附注" : "轻量")  \(tag.subject)")
        }
        return out.joined(separator: "\n")
    }
}

func describeStash(_ path: String) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let outcome: Result<[StashEntry], Error> = runBlocking {
        do { return .success(try await repo.stashes()) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let list):
        var out = ["储藏 \(list.count) 条"]
        for entry in list {
            out.append("  #\(entry.index)  \(entry.message)")
        }
        return out.joined(separator: "\n")
    }
}

func describeSubmodules(_ path: String) -> String {
    guard let (repo, _) = makeRepo(path) else { return "找不到 git" }
    let outcome: Result<[SubmoduleEntry], Error> = runBlocking {
        do { return .success(try await repo.submodules()) }
        catch { return .failure(error) }
    }
    switch outcome {
    case .failure(let error): return "读取失败：\(error)"
    case .success(let list):
        var out = ["子模块 \(list.count) 个"]
        for entry in list {
            out.append("  \(entry.path)  \(entry.hash)  \(entry.stateLabel)")
        }
        return out.joined(separator: "\n")
    }
}
