import Foundation
import TGitCore

/// 冲突标记解析与合并结果生成。
///
/// TortoiseMerge 的核心不是"显示三个文件"，而是**逐个冲突块做决定**。
/// 所以这里先把工作区文件（含 `<<<<<<<` 标记）切成"普通文本"与"冲突块"两种片段，
/// 用户对每个块选一次，最后按选择拼回结果——比让用户手工删标记可靠得多。
public enum ConflictMarkers {

    public enum Choice: Sendable, Equatable {
        case unresolved
        case ours
        case theirs
        case both
        case neither
    }

    public struct Block: Identifiable, Sendable {
        public let id = UUID()
        public let oursLabel: String
        public let theirsLabel: String
        public let baseLabel: String?
        public let ours: String
        public let theirs: String
        public let base: String?
        public var choice: Choice = .unresolved

        public var oursLines: Int { ours.isEmpty ? 0 : ours.components(separatedBy: "\n").count }
        public var theirsLines: Int { theirs.isEmpty ? 0 : theirs.components(separatedBy: "\n").count }
    }

    public struct Segment: Identifiable, Sendable {
        public enum Kind: Sendable {
            case text(String)
            case conflict(Int)   // 指向 blocks 的下标
        }
        public let id = UUID()
        public let kind: Kind
    }

    public struct Parsed: Sendable {
        public var segments: [Segment]
        public var blocks: [Block]
        public var hasConflicts: Bool { !blocks.isEmpty }

        public init(segments: [Segment] = [], blocks: [Block] = []) {
            self.segments = segments
            self.blocks = blocks
        }
    }

    /// 解析带冲突标记的文件。没有标记时整份内容就是一个文本片段。
    public static func parse(_ text: String) -> Parsed {
        var segments: [Segment] = []
        var blocks: [Block] = []

        var textBuffer: [String] = []
        var ours: [String] = []
        var theirs: [String] = []
        var base: [String] = []
        var state: State = .text
        var labels = (ours: "", theirs: "", base: String?.none)

        enum State { case text, ours, base, theirs }

        func flushText() {
            guard !textBuffer.isEmpty else { return }
            segments.append(Segment(kind: .text(textBuffer.joined(separator: "\n"))))
            textBuffer.removeAll()
        }

        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("<<<<<<<") {
                flushText()
                state = .ours
                labels.ours = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                ours.removeAll(); theirs.removeAll(); base.removeAll()
                labels.base = nil
                continue
            }
            if line.hasPrefix("|||||||"), state == .ours {
                state = .base
                labels.base = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                continue
            }
            if line == "=======", state == .ours || state == .base {
                state = .theirs
                continue
            }
            if line.hasPrefix(">>>>>>>"), state == .theirs {
                let block = Block(oursLabel: labels.ours.isEmpty ? L10n.t("conflict.ours", "我方") : labels.ours,
                                  theirsLabel: String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces).isEmpty
                                      ? L10n.t("conflict.theirs", "对方") : String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces),
                                  baseLabel: labels.base,
                                  ours: ours.joined(separator: "\n"),
                                  theirs: theirs.joined(separator: "\n"),
                                  base: labels.base == nil ? nil : base.joined(separator: "\n"))
                blocks.append(block)
                segments.append(Segment(kind: .conflict(blocks.count - 1)))
                state = .text
                continue
            }

            switch state {
            case .text: textBuffer.append(line)
            case .ours: ours.append(line)
            case .base: base.append(line)
            case .theirs: theirs.append(line)
            }
        }
        flushText()
        return Parsed(segments: segments, blocks: blocks)
    }

    /// 按用户选择拼出最终内容。
    public static func render(_ parsed: Parsed, blocks: [Block], trailingNewline: Bool = true) -> String {
        var pieces: [String] = []
        for segment in parsed.segments {
            switch segment.kind {
            case .text(let text):
                pieces.append(text)
            case .conflict(let index):
                guard blocks.indices.contains(index) else { continue }
                let block = blocks[index]
                switch block.choice {
                case .ours: pieces.append(block.ours)
                case .theirs: pieces.append(block.theirs)
                case .both: pieces.append([block.ours, block.theirs].filter { !$0.isEmpty }.joined(separator: "\n"))
                case .neither: break
                case .unresolved:
                    // 未决定的块保留标记，防止误保存成"看起来解决了"的文件
                    var lines = ["<<<<<<< \(block.oursLabel)"]
                    lines.append(block.ours)
                    if let base = block.base, let label = block.baseLabel {
                        lines.append("||||||| \(label)")
                        lines.append(base)
                    }
                    lines.append("=======")
                    lines.append(block.theirs)
                    lines.append(">>>>>>> \(block.theirsLabel)")
                    pieces.append(lines.joined(separator: "\n"))
                }
            }
        }
        let joined = pieces.joined(separator: "\n")
        return trailingNewline && !joined.hasSuffix("\n") ? joined + "\n" : joined
    }

    /// 重新解析同一份文件后，把上一次的选择搬过来。
    ///
    /// 合并面板会在窗口重新加载时重新解析（保存后、切换比较模式后），
    /// 但 `Block.id` 是每次新建的 UUID，直接重解析会把用户已经点过的块全部清零。
    /// 这里按「我方 + 对方原文」配对：内容一模一样的块视为同一块，
    /// 内容变了就退回到未决定——宁可让用户再点一次，也不能把选择套到别的块上。
    public static func carryChoices(from old: Parsed, into new: inout Parsed) {
        guard !old.blocks.isEmpty, !new.blocks.isEmpty else { return }
        var decided: [String: Choice] = [:]
        for block in old.blocks where block.choice != .unresolved {
            decided[choiceKey(block)] = block.choice
        }
        guard !decided.isEmpty else { return }
        for index in new.blocks.indices {
            if let choice = decided[choiceKey(new.blocks[index])] {
                new.blocks[index].choice = choice
            }
        }
    }

    private static func choiceKey(_ block: Block) -> String {
        block.ours + "\u{0}" + block.theirs
    }
}

/// 判断一组行里哪些相对基线是新增的。
///
/// 用"该行是否出现在基线里"的集合判定，而不是 LCS：
/// 冲突块通常只有几十行，这个近似的偏差在视觉上无感，
/// 却能避免为了一次高亮去跑一个 O(n²) 的对齐。
public enum LineHighlighter {
    public static func addedFlags(base: String?, side: String) -> [Bool] {
        guard let base, !base.isEmpty else {
            return side.components(separatedBy: "\n").map { _ in true }
        }
        let baseLines = Set(base.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        return side.components(separatedBy: "\n").map {
            !baseLines.contains($0.trimmingCharacters(in: .whitespaces))
        }
    }
}
