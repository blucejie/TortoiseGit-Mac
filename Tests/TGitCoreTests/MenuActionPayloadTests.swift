import XCTest
@testable import TGitCore

/// 回归测试：菜单动作必须能穿过 plist 序列化。
///
/// 曾经的 bug：`NSMenuItem.representedObject` 里放的是自定义 `NSObject` 子类，
/// FinderSync 把菜单序列化交给 Finder 时该对象被判为不可编码而丢弃，
/// 点击回到扩展时 `representedObject` 是 nil，`dispatch` 静默 return。
/// 用户在 Finder 里的感受就是「右键菜单点了全都没反应」，且没有任何日志。
final class MenuActionPayloadTests: XCTestCase {

    private var sample: MenuActionPayload {
        MenuActionPayload(verb: .commit,
                          root: URL(fileURLWithPath: "/Users/a/repo"),
                          paths: [URL(fileURLWithPath: "/Users/a/repo/b.txt"),
                                  URL(fileURLWithPath: "/Users/a/repo/中文 名.txt")])
    }

    func testDictionaryIsPropertyListCompatible() {
        let dict = sample.dictionary
        // 只允许 String 与 [String]，一旦混进自定义对象，这条断言会挂
        XCTAssertEqual(Set(dict.keys), ["v", "p", "r"])
        XCTAssertTrue(dict["v"] is String)
        XCTAssertTrue(dict["p"] is [String])
        XCTAssertTrue(dict["r"] is String)
        XCTAssertTrue(PropertyListSerialization.propertyList(dict, isValidFor: .binary))
    }

    func testPayloadSurvivesBinaryPropertyListRoundTrip() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: sample.dictionary,
                                                      format: .binary,
                                                      options: 0)
        let restored = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)

        guard let decoded = MenuActionPayload(any: restored) else {
            return XCTFail("plist 往返之后还原失败——这正是 FinderSync 菜单丢动作的原因")
        }
        XCTAssertEqual(decoded.verb, .commit)
        XCTAssertEqual(decoded.root?.path, "/Users/a/repo")
        XCTAssertEqual(decoded.paths.map(\.path),
                       ["/Users/a/repo/b.txt", "/Users/a/repo/中文 名.txt"])
    }

    func testPayloadSurvivesXMLPropertyListAndNSDictionaryBridge() throws {
        let nsDict = sample.dictionary as NSDictionary
        let data = try PropertyListSerialization.data(fromPropertyList: nsDict,
                                                      format: .xml,
                                                      options: 0)
        let restored = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? NSDictionary
        let decoded = MenuActionPayload(any: restored)
        XCTAssertEqual(decoded?.verb, .commit)
        XCTAssertEqual(decoded?.paths.count, 2)
    }

    func testRootIsOptional() {
        let withoutRoot = MenuActionPayload(verb: .about, root: nil, paths: [])
        XCTAssertFalse(withoutRoot.dictionary.keys.contains("r"))
        let decoded = MenuActionPayload(any: withoutRoot.dictionary)
        XCTAssertEqual(decoded?.verb, .about)
        XCTAssertNil(decoded?.root)
        XCTAssertEqual(decoded?.paths.count, 0)
    }

    func testUnknownVerbIsRejected() {
        // 未知动词必须返回 nil，而不是构造出一个空动作
        XCTAssertNil(MenuActionPayload(any: ["v": "no-such-verb", "p": []]))
        // 非字典、nil 更不能崩
        XCTAssertNil(MenuActionPayload(any: nil))
        XCTAssertNil(MenuActionPayload(any: "commit"))
        XCTAssertNil(MenuActionPayload(any: 42))
    }

    func testAllCatalogEntriesRoundTrip() throws {
        // 菜单里每个动词都要能来回，避免某个动词的 rawValue 写错导致点了没反应
        for surface in MenuCatalog.allEntries {
            let payload = MenuActionPayload(verb: surface.verb,
                                            root: URL(fileURLWithPath: "/tmp/repo"),
                                            paths: [])
            let data = try PropertyListSerialization.data(fromPropertyList: payload.dictionary,
                                                          format: .binary, options: 0)
            let restored = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            XCTAssertEqual(MenuActionPayload(any: restored)?.verb, surface.verb,
                           "动词 \(surface.verb.rawValue) 往返失败")
        }
    }
}
