import Foundation

/// 文件在版本库中的叠加状态。
///
/// rawValue 会被写进 `.tgbadge` 二进制索引，**不要随意改数值**。
/// 排序即优先级：角标互斥，一个文件只能显示一个，取最高优先级。
public enum OverlayState: UInt8, CaseIterable, Sendable, Codable {
    case normal = 0
    case modified = 1
    case added = 2
    case deleted = 3
    case conflicted = 4
    case unversioned = 5
    case ignored = 6
    case readOnly = 7
    case external = 8

    /// 稳定标识名，用于 badgeID 与日志。
    public var name: String { String(describing: self) }

    /// Finder 角标标识符。
    public var badgeID: String { "tgit.\(name)" }

    /// 数值越小优先级越高。用于多状态合并（文件）与目录聚合。
    public var precedence: Int {
        switch self {
        case .conflicted: return 1
        case .deleted: return 2
        case .modified: return 3
        case .added: return 4
        case .external: return 5
        case .readOnly: return 6
        case .unversioned: return 7
        case .ignored: return 8
        case .normal: return 9
        }
    }

    /// 是否有可见角标（normal 不显示任何角标）。
    public var hasBadge: Bool { self != .normal }

    public static func highest(_ a: OverlayState, _ b: OverlayState) -> OverlayState {
        a.precedence <= b.precedence ? a : b
    }

    public init?(badgeID: String) {
        guard badgeID.hasPrefix("tgit.") else { return nil }
        let name = String(badgeID.dropFirst(5))
        guard let value = OverlayState.allCases.first(where: { $0.name == name }) else { return nil }
        self = value
    }
}
