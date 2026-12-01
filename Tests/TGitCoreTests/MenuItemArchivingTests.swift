import AppKit
import XCTest
@testable import TGitCore

/// 模拟 FinderSync 菜单真正的跨进程通道：`NSKeyedArchiver`。
///
/// 系统把扩展返回的 NSMenu 归档后交给 Finder，点击时再归档回扩展。
/// 这道边界有两个硬约束，正是老实现"右键菜单点了没反应"的根因：
/// 1. 目标进程里必须存在该对象所属的类。自定义类 `MenuAction` 只存在于扩展包里，
///    Finder 的进程里没有它，于是 `representedObject` 还原成 nil。
/// 2. 只有 plist 类型是双方都天然认得的最小公共集合。
final class MenuItemArchivingTests: XCTestCase {

    /// 老实现用的自定义对象。保留它只为证明"这条路走不通"。
    private final class LegacyActionBox: NSObject {
        let verb = "commit"
    }

    private func roundTrip(_ item: NSMenuItem) throws -> NSMenuItem? {
        let data = try NSKeyedArchiver.archivedData(withRootObject: item,
                                                    requiringSecureCoding: false)
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = false
        return unarchiver.decodeObject(of: NSMenuItem.self, forKey: NSKeyedArchiveRootObjectKey)
    }

    /// 现在的实现：载荷是 plist 字典，必须原样活下来。
    func testPayloadDictionarySurvivesArchive() throws {
        let payload = MenuActionPayload(verb: .log,
                                        root: URL(fileURLWithPath: "/Users/a/repo"),
                                        paths: [URL(fileURLWithPath: "/Users/a/repo/x.txt")])
        let item = NSMenuItem(title: "显示日志", action: nil, keyEquivalent: "")
        item.tag = 4242
        item.representedObject = payload.dictionary as NSDictionary

        let restored = try XCTUnwrap(try roundTrip(item), "菜单项归档失败")
        XCTAssertEqual(restored.tag, 4242)
        XCTAssertEqual(restored.title, "显示日志")

        let decoded = MenuActionPayload(any: restored.representedObject)
        XCTAssertEqual(decoded?.verb, .log, "representedObject 在归档后丢了——右键菜单就会点了没反应")
        XCTAssertEqual(decoded?.root?.path, "/Users/a/repo")
        XCTAssertEqual(decoded?.paths.first?.path, "/Users/a/repo/x.txt")
    }

    /// 反证：把自定义对象放进 `representedObject`，菜单归档会直接抛异常
    /// （`encodeWithCoder:` 未实现）。系统在把菜单交给 Finder 时只能把这个字段丢掉，
    /// 于是点击回到扩展时 `representedObject == nil`——这就是"右键菜单点了没反应"的机制。
    func testCustomObjectBreaksMenuArchiving() {
        let item = NSMenuItem(title: "提交", action: nil, keyEquivalent: "")
        item.representedObject = LegacyActionBox()

        XCTAssertThrowsError(try NSKeyedArchiver.archivedData(withRootObject: item,
                                                             requiringSecureCoding: false),
                             "自定义对象居然能归档了，说明平台行为变了，双通道设计的理由要重新评估")

        // 换成 plist 字典之后，同样的菜单项就能归档成功
        item.representedObject = MenuActionPayload(verb: .commit, root: nil, paths: []).dictionary as NSDictionary
        XCTAssertNoThrow(try NSKeyedArchiver.archivedData(withRootObject: item,
                                                          requiringSecureCoding: false))
    }

    /// tag 通道同样要活下来——它是 representedObject 失效时的兜底。
    func testTagSurvivesArchive() throws {
        let item = NSMenuItem(title: "同步", action: nil, keyEquivalent: "")
        item.tag = 99_991
        let restored = try XCTUnwrap(try roundTrip(item))
        XCTAssertEqual(restored.tag, 99_991)
    }

    /// 子菜单里的条目也要能归档（TortoiseGit ▸ 那一层是用户最常用的入口）。
    func testItemInsideSubmenuSurvivesArchive() throws {
        let root = NSMenu(title: "TortoiseGit")
        let payload = MenuActionPayload(verb: .commit,
                                        root: URL(fileURLWithPath: "/Users/a/repo"),
                                        paths: [])
        let child = NSMenuItem(title: "提交…", action: nil, keyEquivalent: "")
        child.tag = 7
        child.representedObject = payload.dictionary as NSDictionary
        root.addItem(child)

        let data = try NSKeyedArchiver.archivedData(withRootObject: root, requiringSecureCoding: false)
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = false
        let restored = try XCTUnwrap(unarchiver.decodeObject(of: NSMenu.self,
                                                             forKey: NSKeyedArchiveRootObjectKey))
        let restoredChild = try XCTUnwrap(restored.item(at: 0))
        XCTAssertEqual(restoredChild.tag, 7)
        XCTAssertEqual(MenuActionPayload(any: restoredChild.representedObject)?.verb, .commit)
    }
}
