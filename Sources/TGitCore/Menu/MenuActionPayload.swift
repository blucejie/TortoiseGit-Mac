import Foundation

/// 菜单动作的**线上格式**。
///
/// 为什么需要它：FinderSync 扩展返回的 `NSMenu` 不是在本进程里显示的——
/// 系统会把它序列化后交给 Finder，点击时再把动作回传给扩展。
/// 这道边界只接受 **plist 类型**（String / Number / Array / Dictionary / Data / Date）。
/// 一个自定义的 `NSObject` 子类放进去，会在序列化时被静默丢弃，
/// 表现为「菜单能看见、点了完全没反应」——没有任何报错。
///
/// 所以动作必须编码成纯字符串字典：
///   `v` → 动词（`TGVerb.rawValue`）
///   `r` → 仓库根路径（可选）
///   `p` → 选中路径数组
///
/// 放在 TGitCore 而不是扩展里的理由：线上格式是协议的一部分，
/// 主 App、扩展、单测三方都要能引用同一份编解码实现。
public struct MenuActionPayload: Sendable, Equatable {
    public let verb: TGVerb
    public let root: URL?
    public let paths: [URL]

    public init(verb: TGVerb, root: URL?, paths: [URL]) {
        self.verb = verb
        self.root = root
        self.paths = paths
    }

    /// 编码成 plist 安全的字典。值只允许 String 与 [String]。
    public var dictionary: [String: Any] {
        var dict: [String: Any] = [
            "v": verb.rawValue,
            "p": paths.map { $0.standardizedFileURL.path },
        ]
        if let root { dict["r"] = root.standardizedFileURL.path }
        return dict
    }

    /// 从任意对象还原。接受 `[String: Any]`、`NSDictionary`、以及属性列表反序列化的结果。
    public init?(any: Any?) {
        if let existing = any as? MenuActionPayload {
            self = existing
            return
        }
        guard let dict = any as? [String: Any],
              let raw = dict["v"] as? String,
              let verb = TGVerb(rawValue: raw) else { return nil }
        self.verb = verb
        self.root = (dict["r"] as? String).map { URL(fileURLWithPath: $0) }
        self.paths = (dict["p"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
    }
}
