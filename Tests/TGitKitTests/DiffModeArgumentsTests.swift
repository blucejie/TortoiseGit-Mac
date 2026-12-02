import XCTest
@testable import TGitKit

/// diff 命令参数拼装：这类错误在界面上只表现为"结果为空"，只能靠单测卡住。
final class DiffModeArgumentsTests: XCTestCase {

    func testCommitVsWorktreePutsPathAfterSeparator() {
        let args = GitRepository.diffArguments(mode: .commitVsWorktree("abc1234"),
                                               path: "Sources/a.txt",
                                               options: .default,
                                               contextLines: 100_000)
        XCTAssertTrue(args.contains("abc1234"))
        XCTAssertTrue(args.contains("--"))
        XCTAssertTrue(args.contains("-U100000"))

        let hashIndex = try? XCTUnwrap(args.firstIndex(of: "abc1234"))
        let separatorIndex = try? XCTUnwrap(args.firstIndex(of: "--"))
        let pathIndex = args.lastIndex(of: "Sources/a.txt")
        XCTAssertNotNil(hashIndex)
        XCTAssertNotNil(separatorIndex)
        XCTAssertNotNil(pathIndex)
        if let hashIndex, let separatorIndex, let pathIndex {
            XCTAssertLessThan(hashIndex, separatorIndex, "提交哈希必须在 -- 之前")
            XCTAssertLessThan(separatorIndex, pathIndex, "路径必须在 -- 之后")
        }
        XCTAssertEqual(args.first, "--no-optional-locks")
        XCTAssertTrue(args.contains("--no-color"))
        XCTAssertTrue(args.contains("--no-ext-diff"))
    }

    func testCommitFileDoesNotAppendPathTwice() {
        let args = GitRepository.diffArguments(mode: .commitFile("abc", "a.txt"),
                                               path: "a.txt",
                                               options: .default,
                                               contextLines: 3)
        XCTAssertEqual(args.filter { $0 == "a.txt" }.count, 1,
                       "路径已经在模式里给过，不能再追加一次")
        XCTAssertEqual(args.first, "--no-optional-locks")
        XCTAssertTrue(args.contains("show"))
    }

    func testWorktreeVsHeadUsesHEAD() {
        let args = GitRepository.diffArguments(mode: .worktreeVsHead, path: nil,
                                               options: .default, contextLines: 3)
        XCTAssertTrue(args.contains("HEAD"))
        XCTAssertFalse(args.contains("--"))
        XCTAssertTrue(args.contains("-U3"))
    }

    func testIndexVsHeadUsesCached() {
        let args = GitRepository.diffArguments(mode: .indexVsHead, path: "b.txt",
                                               options: .default, contextLines: 3)
        XCTAssertTrue(args.contains("--cached"))
        XCTAssertEqual(args.suffix(2), ["--", "b.txt"])
    }

    func testIgnoreOptionsAppended() {
        let options = DiffOptions(ignoreWhitespace: true, ignoreCRAtEOL: true, ignoreCase: true)
        let args = GitRepository.diffArguments(mode: .commitVsWorktree("abc"), path: "a.txt",
                                               options: options, contextLines: 3)
        XCTAssertTrue(args.contains("-w"))
        XCTAssertTrue(args.contains("--ignore-cr-at-eol"))
        XCTAssertFalse(args.contains("--ignore-case"), "git 不支持大小写忽略，只能在词级比较里处理")
    }

    func testRangeHasBothEnds() {
        let args = GitRepository.diffArguments(mode: .range("older", "newer"), path: nil,
                                               options: .default, contextLines: 3)
        XCTAssertEqual(args.suffix(2), ["older", "newer"])
    }

    func testEmptyTreeConstantIsValidSHA1() {
        XCTAssertEqual(GitRepository.emptyTreeHash.count, 40)
        XCTAssertTrue(GitRepository.emptyTreeHash.allSatisfy { $0.isHexDigit })
    }
}
