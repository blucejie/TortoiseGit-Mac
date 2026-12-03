import XCTest
@testable import TGitKit
import TGitCore

/// `git status --porcelain=v2 -z` 解析的回归测试。
///
/// 这些用例直接来自真实仓库的输出（`~/tgit-demo-real`），
/// 包括最容易漏的三处：子模块行、未跟踪目录的尾斜杠、冲突行。
final class StatusEngineParseTests: XCTestCase {
    private let root = "/tmp/repo"

    /// 把若干行按 -z 语义用 NUL 拼起来（末尾也带一个 NUL，与 git 一致）。
    private func porcelain(_ lines: [String]) -> Data {
        var data = Data()
        for line in lines {
            data.append(contentsOf: Array(line.utf8))
            data.append(0)
        }
        return data
    }

    func testSubmoduleDirtyMapsToExternal() {
        // 注意 `S.M.`：S 表示这是子模块，第 3 位 m=已修改内容
        let data = porcelain([
            "1 .M S.M. 160000 160000 160000 d07731e90d06b8150de717b3aa037bf917386b7c d07731e90d06b8150de717b3aa037bf917386b7c sub",
        ])
        let states = StatusEngine.parse(porcelainV2: data, rootPath: root)
        XCTAssertEqual(states["/tmp/repo/sub"], .external, "子模块内容变更必须映射成 external")
    }

    func testAllBasicStates() {
        let data = porcelain([
            "# branch.oid f93453bf8b6c671c62961949d036d80ce57c451b",
            "# branch.head main",
            "1 A. N... 000000 100644 100644 0000000000000000000000000000000000000000 836d65354734fe18251e83c7a91b768f8127aedc added.txt",
            "1 D. N... 100644 000000 000000 78fc67abfe8e25caa4a7d76ea90cf09fd7e5e7bc 0000000000000000000000000000000000000000 deleted.txt",
            "1 M. N... 100644 100644 100644 78fc67abfe8e25caa4a7d76ea90cf09fd7e5e7bc b546927bbcef6c5e652ea0ae4b79d9cf81102e8a modified.txt",
            "1 .M S.M. 160000 160000 160000 d07731e90d06b8150de717b3aa037bf917386b7c d07731e90d06b8150de717b3aa037bf917386b7c sub",
            "1 M. N... 100644 100644 100644 78fc67abfe8e25caa4a7d76ea90cf09fd7e5e7bc 30e35f86f90acc72fa9cd129c7fc22f27bdc9314 子目录/child.txt",
            "u UU N... 100644 100644 100644 100644 78fc67abfe8e25caa4a7d76ea90cf09fd7e5e7bc d7d7af8fc5fa4e08c063638781c7581b7be4124a c31226a92487cde0ce577129be5c1ad93bed52dd conflict.txt",
            "? .gitignore",
            "? unversioned.txt",
            "! ignored.log",
        ])
        let states = StatusEngine.parse(porcelainV2: data, rootPath: root)

        XCTAssertEqual(states["/tmp/repo/added.txt"], .added)
        XCTAssertEqual(states["/tmp/repo/deleted.txt"], .deleted)
        XCTAssertEqual(states["/tmp/repo/modified.txt"], .modified)
        XCTAssertEqual(states["/tmp/repo/sub"], .external)
        XCTAssertEqual(states["/tmp/repo/子目录/child.txt"], .modified)
        XCTAssertEqual(states["/tmp/repo/conflict.txt"], .conflicted)
        XCTAssertEqual(states["/tmp/repo/.gitignore"], .unversioned)
        XCTAssertEqual(states["/tmp/repo/unversioned.txt"], .unversioned)
        XCTAssertEqual(states["/tmp/repo/ignored.log"], .ignored)
        XCTAssertNil(states["/tmp/repo"], "分支头不能被当成文件")
    }

    func testUntrackedDirectoryTrailingSlashIsStripped() {
        let data = porcelain(["? nested-repo/"])
        let states = StatusEngine.parse(porcelainV2: data, rootPath: root)
        XCTAssertEqual(states["/tmp/repo/nested-repo"], .unversioned,
                       "尾斜杠必须去掉，否则和 Finder 给的路径哈希对不上")
    }

    func testRenameRecordSwallowsOriginalPath() {
        // 类型 2 后面紧跟一条独立记录，是重命名前的路径，不能被当成独立条目
        let data = porcelain([
            "2 R. N... 100644 100644 100644 abcdefabcdefabcdefabcdefabcdefabcdefabcd R100 new-name.txt",
            "old-name.txt",
            "? another.txt",
        ])
        let states = StatusEngine.parse(porcelainV2: data, rootPath: root)
        XCTAssertEqual(states["/tmp/repo/new-name.txt"], .modified)
        XCTAssertNil(states["/tmp/repo/old-name.txt"], "原路径是附属信息，不该单独成条")
        XCTAssertEqual(states["/tmp/repo/another.txt"], .unversioned)
    }

    func testPathWithSpaces() {
        let data = porcelain([
            "1 M. N... 100644 100644 100644 aaaa bbbb my file with spaces.txt",
        ])
        let states = StatusEngine.parse(porcelainV2: data, rootPath: root)
        XCTAssertEqual(states["/tmp/repo/my file with spaces.txt"], .modified)
    }

    func testDirectoryAggregationBubblesHighestPrecedence() {
        let files: [String: OverlayState] = [
            "/tmp/repo/a/normal.txt": .normal,
            "/tmp/repo/a/b/modified.txt": .modified,
            "/tmp/repo/a/b/c/conflict.txt": .conflicted,
            "/tmp/repo/x/ignored.log": .ignored,
        ]
        let dirs = StatusEngine.aggregateDirectories(fileStates: files, rootPath: "/tmp/repo")
        XCTAssertEqual(dirs["/tmp/repo/a/b/c"], .conflicted)
        XCTAssertEqual(dirs["/tmp/repo/a/b"], .conflicted, "冲突的优先级高于修改，要继续往上冒")
        XCTAssertEqual(dirs["/tmp/repo/a"], .conflicted)
        XCTAssertNil(dirs["/tmp/repo/x"], "只有被忽略的文件不该给目录打角标")
        XCTAssertNil(dirs["/tmp/repo"], "仓库根不打角标")
    }

    // MARK: - 分支头

    func testBranchHeaderParsesNameAndAheadBehind() {
        let data = porcelain([
            "# branch.oid 3f2a1c",
            "# branch.head feature/workbench",
            "# branch.upstream origin/feature/workbench",
            "# branch.ab +3 -1",
            "1 .M N... 100644 100644 100644 aaa bbb src/main.swift",
        ])
        let head = StatusEngine.parseBranchHeader(data)
        XCTAssertEqual(head.branch, "feature/workbench")
        XCTAssertEqual(head.upstream, "origin/feature/workbench")
        XCTAssertEqual(head.ahead, 3)
        XCTAssertEqual(head.behind, 1)
    }

    func testBranchHeaderDetachedHeadIsNil() {
        let data = porcelain([
            "# branch.oid 3f2a1c",
            "# branch.head (detached)",
        ])
        let head = StatusEngine.parseBranchHeader(data)
        XCTAssertNil(head.branch, "分离头指针没有分支名，不能显示成 (detached)")
        XCTAssertNil(head.upstream)
        XCTAssertEqual(head.ahead, 0)
    }
}

/// 索引的写入 / 读取 / 二分查找。
final class BadgeIndexTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgindex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRoundTrip() throws {
        let root = URL(fileURLWithPath: "/tmp/repo", isDirectory: true)
        var entries: [String: OverlayState] = [:]
        for i in 0..<500 {
            entries["/tmp/repo/file\(i).txt"] = OverlayState(rawValue: UInt8(i % 9))!
        }
        entries["/tmp/repo/中文 文件名.txt"] = .conflicted

        let url = directory.appendingPathComponent("test.tgbadge")
        let writer = BadgeIndexWriter(entries: entries, repoRoot: root)
        try writeData(writer, to: url)

        guard let reader = BadgeIndexReader(url: url) else {
            return XCTFail("读取器初始化失败")
        }
        XCTAssertEqual(reader.entryCount, entries.count)
        for (path, state) in entries {
            XCTAssertEqual(reader.state(forAbsolutePath: path), state, "回读不一致：\(path)")
        }
        XCTAssertEqual(reader.state(forAbsolutePath: "/tmp/repo/不存在.txt"), .normal)
    }

    /// 直接复用 writer 的编码逻辑，写到测试目录而不是 App Group。
    private func writeData(_ writer: BadgeIndexWriter, to url: URL) throws {
        let sorted = writer.entries
            .map { (BadgeIndexFormat.hash($0.key), $0.value.rawValue) }
            .sorted { $0.0 < $1.0 }

        var data = Data()
        func put(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func put(_ v: UInt64) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 8)) }
        put(BadgeIndexFormat.magic)
        put(BadgeIndexFormat.version)
        put(UInt32(sorted.count))
        put(UInt32(0))
        put(writer.generatedAt.timeIntervalSince1970.bitPattern)
        put(BadgeIndexFormat.hash("/tmp/repo"))
        for (hash, state) in sorted {
            put(hash)
            data.append(state)
            data.append(contentsOf: [UInt8](repeating: 0, count: 7))
        }
        try data.write(to: url, options: .atomic)
    }
}
