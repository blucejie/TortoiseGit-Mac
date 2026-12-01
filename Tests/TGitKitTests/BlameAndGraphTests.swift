import XCTest
@testable import TGitKit

final class BlameParserTests: XCTestCase {

    // git blame --porcelain 的真实形状：每个 hunk 首行给完整元信息，
    // 同一个 hunk 的后续行只给 `<sha> <orig> <final>` 头。
    private let sample = """
    3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f40 1 1 2
    author Alice
    author-mail <alice@example.com>
    author-time 1700000000
    author-tz +0800
    committer Alice
    committer-mail <alice@example.com>
    committer-time 1700000000
    committer-tz +0800
    summary 初始提交
    filename src/main.swift
    \tlet a = 1
    3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f40 2 2
    \tlet b = 2
    0000000000000000000000000000000000000000 3 3 1
    author Not Committed Yet
    author-mail <not.committed.yet>
    author-time 1700001000
    summary 未提交的改动
    filename src/main.swift
    \tlet c = 3
    """

    func testParsesLinesAndMetadata() {
        let lines = BlameParser.parse(sample)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].id, 1)
        XCTAssertEqual(lines[0].author, "Alice")
        XCTAssertEqual(lines[0].content, "let a = 1")
        XCTAssertEqual(lines[0].summary, "初始提交")
        XCTAssertNotNil(lines[0].authorTime)
    }

    /// 同一个 hunk 的第二行没有重复元信息，必须靠 sha 缓存补上。
    func testReusesCachedMetadataForRepeatHeader() {
        let lines = BlameParser.parse(sample)
        XCTAssertEqual(lines[1].author, "Alice")
        XCTAssertEqual(lines[1].content, "let b = 2")
    }

    func testDetectsUncommittedLine() {
        let lines = BlameParser.parse(sample)
        XCTAssertTrue(lines[2].isUncommitted)
        XCTAssertEqual(lines[2].content, "let c = 3")
    }

    func testSummaryAggregatesAuthors() {
        let summary = BlameSummary.make(from: BlameParser.parse(sample))
        XCTAssertEqual(summary.totalLines, 3)
        XCTAssertEqual(summary.uncommittedLines, 1)
        XCTAssertEqual(summary.authors.first?.name, "Alice")
        XCTAssertEqual(summary.authors.first?.count, 2)
    }

    /// 内容为空的行也要保留（不然 blame 视图会错行）。
    func testKeepsEmptyContentLines() {
        let text = """
        abcdef1234567890abcdef1234567890abcdef12 1 1 1
        author Bob
        author-time 1700000000
        summary x
        \t
        """
        let lines = BlameParser.parse(text)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].content, "")
    }
}

final class CommitGraphTests: XCTestCase {

    private func commit(_ hash: String, parents: [String]) -> CommitEntry {
        CommitEntry(hash: hash, shortHash: String(hash.prefix(7)),
                    authorName: "A", authorEmail: "a@b", authorDate: Date(),
                    committerName: "A", committerDate: Date(),
                    parents: parents, refsRaw: "", subject: hash, body: "")
    }

    func testLinearHistoryStaysInOneLane() {
        let commits = [commit("c3", parents: ["c2"]),
                       commit("c2", parents: ["c1"]),
                       commit("c1", parents: [])]
        let rows = CommitGraph.build(commits)
        XCTAssertEqual(rows.map(\.lane), [0, 0, 0])
        XCTAssertEqual(rows.map(\.laneCount), [1, 1, 1])
    }

    func testBranchingAllocatesNewLane() {
        // c4 是合并提交，c3 与 c2 是两条支线，c1 是共同祖先
        let commits = [commit("c4", parents: ["c3", "c2"]),
                       commit("c3", parents: ["c1"]),
                       commit("c2", parents: ["c1"]),
                       commit("c1", parents: [])]
        let rows = CommitGraph.build(commits)
        XCTAssertEqual(rows[0].lane, 0)
        XCTAssertEqual(rows[0].parentLanes.count, 2)
        XCTAssertGreaterThanOrEqual(rows.map(\.laneCount).max() ?? 0, 2)
        // 所有行宽度一致，避免列表左右抖动
        XCTAssertEqual(Set(rows.map(\.laneCount)).count, 1)
    }

    func testUnknownCommitGetsAppendedLane() {
        let commits = [commit("x", parents: [])]
        let rows = CommitGraph.build(commits)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].lane, 0)
    }

    func testEmptyInput() {
        XCTAssertTrue(CommitGraph.build([]).isEmpty)
    }
}
