import XCTest
@testable import TGitCore

final class OverlayStateTests: XCTestCase {
    func testPrecedenceOrder() {
        // 冲突必须压过一切
        XCTAssertEqual(OverlayState.highest(.conflicted, .modified), .conflicted)
        XCTAssertEqual(OverlayState.highest(.modified, .deleted), .deleted)
        XCTAssertEqual(OverlayState.highest(.added, .modified), .modified)
        XCTAssertEqual(OverlayState.highest(.unversioned, .ignored), .unversioned)
        XCTAssertEqual(OverlayState.highest(.normal, .readOnly), .readOnly)
    }

    func testBadgeIDRoundTrip() {
        for state in OverlayState.allCases {
            XCTAssertEqual(OverlayState(badgeID: state.badgeID), state, "\(state.name) 的 badgeID 无法回解")
        }
        XCTAssertEqual(OverlayState.modified.badgeID, "tgit.modified")
        XCTAssertEqual(OverlayState.readOnly.badgeID, "tgit.readOnly")
        XCTAssertNil(OverlayState(badgeID: "other.modified"))
    }

    func testNormalHasNoBadge() {
        XCTAssertFalse(OverlayState.normal.hasBadge)
        XCTAssertTrue(OverlayState.allCases.filter { $0 != .normal }.allSatisfy(\.hasBadge))
    }
}

final class TGLinkTests: XCTestCase {
    private let key = Data(repeating: 7, count: 32)

    func testURLRoundTrip() {
        let link = TGLink(verb: .commit,
                          root: URL(fileURLWithPath: "/Users/a/src/p"),
                          paths: [URL(fileURLWithPath: "/Users/a/src/p/中文 文件.txt")],
                          timestamp: 1_700_000_000)
        guard let url = link.url() else { return XCTFail("URL 构造失败") }
        guard let parsed = TGLink.parse(url) else { return XCTFail("URL 解析失败") }

        XCTAssertEqual(parsed.verb, .commit)
        XCTAssertEqual(parsed.root?.path, "/Users/a/src/p")
        XCTAssertEqual(parsed.paths.map(\.path), ["/Users/a/src/p/中文 文件.txt"])
        XCTAssertEqual(parsed.timestamp, 1_700_000_000)
    }

    func testSignatureVerification() {
        let signer = LinkSigner(key: key)
        let stamp = 1_700_000_000
        // 验签必须把"现在"也固定到同一个时刻，否则会被 60 秒防重放窗口拒掉——
        // 这条用例本身就在验证那个窗口确实生效。
        let now = Date(timeIntervalSince1970: TimeInterval(stamp))
        let link = TGLink(verb: .revert,
                          root: URL(fileURLWithPath: "/repo"),
                          paths: [URL(fileURLWithPath: "/repo/b"), URL(fileURLWithPath: "/repo/a")],
                          timestamp: stamp)
        let signed = link.signed(with: signer)

        guard let signature = signed.signature else { return XCTFail("没有签名") }
        XCTAssertTrue(signer.verify(payload: signed.canonicalPayload(),
                                    signature: signature,
                                    timestamp: stamp,
                                    now: now))

        // 路径顺序不同但集合相同，载荷必须一致（内部会排序）
        let reordered = TGLink(verb: .revert,
                               root: URL(fileURLWithPath: "/repo"),
                               paths: [URL(fileURLWithPath: "/repo/a"), URL(fileURLWithPath: "/repo/b")],
                               timestamp: stamp)
        XCTAssertEqual(reordered.canonicalPayload(), signed.canonicalPayload())

        // 篡改载荷必须失败
        XCTAssertFalse(signer.verify(payload: signed.canonicalPayload() + "x",
                                     signature: signature,
                                     timestamp: stamp,
                                     now: now))

        // 换一个动词也必须失败
        XCTAssertFalse(signer.verify(payload: TGLink(verb: .delete,
                                                     root: URL(fileURLWithPath: "/repo"),
                                                     paths: [URL(fileURLWithPath: "/repo/b"),
                                                             URL(fileURLWithPath: "/repo/a")],
                                                     timestamp: stamp).canonicalPayload(),
                                     signature: signature,
                                     timestamp: stamp,
                                     now: now))

        // 过期必须失败
        XCTAssertFalse(signer.verify(payload: signed.canonicalPayload(),
                                     signature: signature,
                                     timestamp: stamp,
                                     now: Date(timeIntervalSince1970: TimeInterval(stamp) + 120)))
    }
}
