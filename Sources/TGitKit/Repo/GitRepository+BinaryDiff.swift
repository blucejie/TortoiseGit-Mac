import Foundation

extension GitRepository {
    /// 取出二进制文件某一侧的原始内容。该侧不存在（或读取失败）时返回 nil。
    public func data(from source: BinaryContentSource) async throws -> Data? {
        switch source {
        case .none:
            return nil
        case .revision(let revision, let path):
            return try await blob("\(revision):\(path)")
        case .index(let path):
            return try await blob(":\(path)")
        case .worktree(let path):
            let url = try worktreeURL(for: path)
            return try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        case .file(let url):
            return try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        }
    }

    /// `git cat-file blob <object>`：按 blob 原样输出字节，不经任何转换（textconv / 编码）。
    private func blob(_ object: String) async throws -> Data? {
        let result = try await executor.run(["--no-optional-locks", "cat-file", "blob", object],
                                            in: root, timeout: 120)
        guard result.exitCode == 0 else { return nil }
        return result.stdout
    }

    /// 二进制文件的两侧内容来源，与产生这份 diff 的比较模式一一对应。
    ///
    /// 旧侧一律取 `oldPath`、新侧取 `newPath`：重命名的文件两侧路径不同，
    /// 用错一侧会读不到内容。
    public static func binarySources(for file: FileDiff,
                                     context: BinaryDiffContext) -> (left: BinaryContentSource, right: BinaryContentSource) {
        let oldPath = file.oldPath
        let newPath = file.newPath.isEmpty ? file.oldPath : file.newPath

        var left: BinaryContentSource
        var right: BinaryContentSource
        switch context {
        case .diffMode(let mode):
            switch mode {
            case .worktreeVsIndex:
                left = .index(newPath)
                right = .worktree(newPath)
            case .indexVsHead:
                left = .revision("HEAD", path: oldPath)
                right = .index(newPath)
            case .worktreeVsHead:
                left = .revision("HEAD", path: oldPath)
                right = .worktree(newPath)
            case .commit(let hash), .commitFile(let hash, _):
                left = .revision("\(hash)^", path: oldPath)
                right = .revision(hash, path: newPath)
            case .range(let older, let newer):
                left = .revision(older, path: oldPath)
                right = .revision(newer, path: newPath)
            case .commitVsWorktree(let hash):
                left = .revision(hash, path: oldPath)
                right = .worktree(newPath)
            }
        case .untracked:
            left = .none
            right = .worktree(newPath)
        case .filePair(let first, let second):
            left = .file(first)
            right = .file(second)
        }

        // 新增的文件没有旧版本，删除的文件没有新版本：省掉一次注定失败的 git 调用，
        // 界面上也能直接显示「该侧不存在」而不是「读取失败」。
        if file.isNew { left = .none }
        if file.isDeleted { right = .none }
        return (left, right)
    }

    /// 读取二进制文件的两侧内容并做逐字节比较。
    public func loadBinaryDiff(for file: FileDiff,
                               context: BinaryDiffContext) async throws -> BinaryDiffModel {
        let sources = Self.binarySources(for: file, context: context)
        async let left = data(from: sources.left)
        async let right = data(from: sources.right)
        let (leftData, rightData) = try await (left, right)
        // 类型识别与块对齐是纯计算，大文件时要几十毫秒，挪出执行器所在的线程
        return await Task.detached(priority: .userInitiated) {
            BinaryDiffModel(left: leftData, right: rightData)
        }.value
    }
}
