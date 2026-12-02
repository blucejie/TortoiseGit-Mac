import XCTest
@testable import TGitKit

final class DiffOptionsTests: XCTestCase {

    func testDefaultOptionsProduceNoGitArguments() {
        XCTAssertEqual(DiffOptions.default.gitArguments, [])
    }

    func testIgnoreWhitespaceMapsToW() {
        XCTAssertEqual(DiffOptions(ignoreWhitespace: true).gitArguments, ["-w"])
    }

    func testIgnoreCRAtEOLMapsToFlag() {
        XCTAssertEqual(DiffOptions(ignoreCRAtEOL: true).gitArguments, ["--ignore-cr-at-eol"])
    }

    func testBothFlagsStack() {
        let options = DiffOptions(ignoreWhitespace: true, ignoreCRAtEOL: true)
        XCTAssertEqual(options.gitArguments, ["-w", "--ignore-cr-at-eol"])
    }

    /// git diff 不支持 --ignore-case（实测退出码 255），ignoreCase 必须只作用于词级层
    func testIgnoreCaseNeverReachesGit() {
        XCTAssertEqual(DiffOptions(ignoreCase: true).gitArguments, [])
        XCTAssertEqual(DiffOptions(ignoreCase: true).gitArguments.count, 0)
    }

    func testCodableRoundTrip() throws {
        let options = DiffOptions(ignoreWhitespace: true, ignoreCRAtEOL: true, ignoreCase: true)
        let data = try JSONEncoder().encode(options)
        let decoded = try JSONDecoder().decode(DiffOptions.self, from: data)
        XCTAssertEqual(decoded, options)
    }

    func testDecodesPartialJSON() throws {
        // 未来字段演进时旧 UserDefaults 数据要能读回来
        let data = Data(#"{"ignoreWhitespace":true}"#.utf8)
        let decoded = try JSONDecoder().decode(DiffOptions.self, from: data)
        XCTAssertEqual(decoded.ignoreWhitespace, true)
        XCTAssertEqual(decoded.ignoreCRAtEOL, false)
        XCTAssertEqual(decoded.ignoreCase, false)
    }
}
