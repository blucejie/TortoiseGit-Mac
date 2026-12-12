import XCTest
@testable import TGitCore

/// 取词机制本身：缺 key 回退兜底、带参格式化、切语言广播与 locale 映射。
final class L10nTests: XCTestCase {

    override func tearDown() {
        L10n.setLanguage(nil)
        super.tearDown()
    }

    func testMissingKeyFallsBackToChinese() {
        XCTAssertEqual(L10n.t("test.missing.key", "中文兜底"), "中文兜底")
    }

    func testFormatArguments() {
        XCTAssertEqual(
            L10n.t("test.missing.format", "已继续 %@（第 %d 个）", ["合并", 3]),
            "已继续 合并（第 3 个）"
        )
    }

    func testPercentLiteralSurvivesFormat() {
        // 字面百分号要写 %%；String(format:) 只把 %% 还原成 %
        XCTAssertEqual(L10n.t("test.percent", "100%%，共 %d 个", [3]), "100%，共 3 个")
    }

    func testLanguageCodeAndLocale() {
        L10n.setLanguage("en")
        XCTAssertEqual(L10n.languageCode, "en")
        XCTAssertTrue(L10n.locale.identifier.hasPrefix("en"), "en 的 locale 不对：\(L10n.locale.identifier)")

        L10n.setLanguage("zh-Hans")
        XCTAssertEqual(L10n.languageCode, "zh-Hans")
        XCTAssertTrue(L10n.locale.identifier.hasPrefix("zh"), "zh-Hans 的 locale 不对：\(L10n.locale.identifier)")

        L10n.setLanguage(nil)
        XCTAssertNil(L10n.languageCode)
        XCTAssertEqual(L10n.locale, .current)
    }

    func testLanguageChangePostsNotification() {
        L10n.setLanguage(nil)
        let expectation = expectation(forNotification: L10n.didChange, object: nil)
        L10n.setLanguage("en")
        wait(for: [expectation], timeout: 1)
        L10n.setLanguage("en")
        XCTAssertEqual(L10n.languageCode, "en")
    }
}