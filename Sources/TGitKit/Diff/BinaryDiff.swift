import Foundation
import TGitCore

// MARK: - 内容来源

/// 二进制文件某一侧内容的来源。
public enum BinaryContentSource: Sendable, Equatable {
    /// 某个提交里的 blob（`<revision>:<path>`）
    case revision(String, path: String)
    /// 暂存区里的 blob（`:<path>`）
    case index(String)
    /// 工作区里的文件（相对仓库根）
    case worktree(String)
    /// 任意磁盘文件（两个文件互相比）
    case file(URL)
    /// 该侧没有内容（新增 / 删除的文件）
    case none
}

/// 差异视图里二进制文件该从哪里取两侧内容。
///
/// 与文本差异不同，二进制文件在 `git diff` 的输出里只有一行
/// 「Binary files a/x and b/x differ」，没有任何内容——要逐字节比较就必须另外把两侧的
/// 原始内容读出来。宿主按自己产生这份 diff 的比较模式设置，取法与文本行一一对应。
public enum BinaryDiffContext: Sendable {
    /// 与产生这份 diff 的 `GitRepository.DiffMode` 一致
    case diffMode(GitRepository.DiffMode)
    /// 未跟踪文件：旧版本不存在，新版本是工作区文件
    case untracked
    /// 两个文件互相比
    case filePair(URL, URL)
}

// MARK: - 类型识别

/// 二进制文件的基本信息：大小与类型（按文件头判断）。
public struct BinaryFileInfo: Sendable, Equatable {
    public enum Category: String, Sendable, Equatable {
        case empty
        case image
        case pdf
        case archive
        case executable
        case font
        case audio
        case video
        case database
        case text
        case other
    }

    /// 字节数
    public let size: Int
    public let category: Category
    /// 具体格式（PNG / Mach-O / ZIP……），识别不出时为 nil
    public let format: String?

    /// 界面显示用的类型名
    public var label: String {
        let unknown = L10n.t("binary.unknownFormat", "未知格式")
        let name = format ?? unknown
        switch category {
        case .empty: return L10n.t("binary.label.empty", "空文件")
        case .image: return L10n.t("binary.label.image", "图像（%@）", [name])
        case .pdf: return L10n.t("binary.label.pdf", "PDF 文档")
        case .archive: return L10n.t("binary.label.archive", "压缩包（%@）", [name])
        case .executable:
            switch format {
            case "Mach-O": return L10n.t("binary.label.executableMachO", "可执行文件（Mach-O）")
            case "ELF": return L10n.t("binary.label.executableELF", "可执行文件（ELF）")
            case "PE": return L10n.t("binary.label.executablePE", "Windows 可执行文件")
            default: return L10n.t("binary.label.executable", "可执行文件")
            }
        case .font: return L10n.t("binary.label.font", "字体（%@）", [name])
        case .audio: return L10n.t("binary.label.audio", "音频（%@）", [name])
        case .video: return L10n.t("binary.label.video", "视频（%@）", [name])
        case .database: return L10n.t("binary.label.database", "SQLite 数据库")
        case .text: return L10n.t("binary.label.text", "文本（含 NUL 字节）")
        case .other: return L10n.t("binary.label.other", "二进制数据")
        }
    }

    /// 按文件头识别类型。
    public static func detect(_ bytes: [UInt8]) -> BinaryFileInfo {
        let size = bytes.count
        guard size > 0 else {
            return BinaryFileInfo(size: 0, category: .empty, format: nil)
        }

        func matches(_ magic: [UInt8], at offset: Int = 0) -> Bool {
            guard offset >= 0, offset + magic.count <= size else { return false }
            for (index, byte) in magic.enumerated() where bytes[offset + index] != byte { return false }
            return true
        }
        func matches(_ text: String, at offset: Int = 0) -> Bool {
            matches(Array(text.utf8), at: offset)
        }
        /// `[offset, offset + length)` 范围内的 ASCII 文本
        func text(at offset: Int, length: Int) -> String? {
            guard offset >= 0, offset + length <= size else { return nil }
            return String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
        }

        let category: Category
        let format: String

        if matches([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            (category, format) = (.image, "PNG")
        } else if matches([0xFF, 0xD8, 0xFF]) {
            (category, format) = (.image, "JPEG")
        } else if matches("GIF8") {
            (category, format) = (.image, "GIF")
        } else if matches("RIFF"), text(at: 8, length: 4) == "WEBP" {
            (category, format) = (.image, "WebP")
        } else if matches("BM") {
            (category, format) = (.image, "BMP")
        } else if matches([0x49, 0x49, 0x2A, 0x00]) || matches([0x4D, 0x4D, 0x00, 0x2A]) {
            (category, format) = (.image, "TIFF")
        } else if matches([0x00, 0x00, 0x01, 0x00]) {
            (category, format) = (.image, "ICO")
        } else if matches("ftyp", at: 4),
                  ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(text(at: 8, length: 4) ?? "") {
            (category, format) = (.image, "HEIC")
        } else if matches("%PDF") {
            (category, format) = (.pdf, "PDF")
        } else if matches([0x50, 0x4B, 0x03, 0x04]) || matches([0x50, 0x4B, 0x05, 0x06]) {
            (category, format) = (.archive, "ZIP")
        } else if matches([0x1F, 0x8B]) {
            (category, format) = (.archive, "GZIP")
        } else if matches([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) {
            (category, format) = (.archive, "XZ")
        } else if matches("BZh") {
            (category, format) = (.archive, "BZip2")
        } else if matches([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) {
            (category, format) = (.archive, "7z")
        } else if matches("Rar!\u{1A}\u{07}") {
            (category, format) = (.archive, "RAR")
        } else if matches([0xFE, 0xED, 0xFA, 0xCE]) || matches([0xCE, 0xFA, 0xED, 0xFE])
                    || matches([0xFE, 0xED, 0xFA, 0xCF]) || matches([0xCF, 0xFA, 0xED, 0xFE])
                    || matches([0xCA, 0xFE, 0xBA, 0xBE]) {
            (category, format) = (.executable, "Mach-O")
        } else if matches([0x7F, 0x45, 0x4C, 0x46]) {
            (category, format) = (.executable, "ELF")
        } else if matches("MZ") {
            (category, format) = (.executable, "PE")
        } else if matches("wOFF") {
            (category, format) = (.font, "WOFF")
        } else if matches("wOF2") {
            (category, format) = (.font, "WOFF2")
        } else if matches("OTTO") {
            (category, format) = (.font, "OpenType")
        } else if matches([0x00, 0x01, 0x00, 0x00]) || matches("true") || matches("ttcf") {
            (category, format) = (.font, "TrueType")
        } else if matches("ID3") || matches([0xFF, 0xFB]) || matches([0xFF, 0xF3]) || matches([0xFF, 0xF2]) {
            (category, format) = (.audio, "MP3")
        } else if matches("RIFF"), text(at: 8, length: 4) == "WAVE" {
            (category, format) = (.audio, "WAV")
        } else if matches("OggS") {
            (category, format) = (.audio, "Ogg")
        } else if matches("fLaC") {
            (category, format) = (.audio, "FLAC")
        } else if matches("ftyp", at: 4), text(at: 8, length: 4) == "M4A " {
            (category, format) = (.audio, "M4A")
        } else if matches("RIFF"), text(at: 8, length: 4) == "AVI " {
            (category, format) = (.video, "AVI")
        } else if matches([0x1A, 0x45, 0xDF, 0xA3]) {
            (category, format) = (.video, "Matroska")
        } else if matches("ftyp", at: 4),
                  ["isom", "iso2", "mp42", "avc1", "M4V "].contains(text(at: 8, length: 4) ?? "") {
            (category, format) = (.video, "MP4")
        } else if matches("SQLite format 3\u{00}") {
            (category, format) = (.database, "SQLite")
        } else {
            let sample = min(size, 256)
            let isText = bytes[0..<sample].allSatisfy { byte in
                byte == 0 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte >= 0x20
            }
            (category, format) = isText ? (.text, "文本") : (.other, "未知")   // l10n:ignore —— 内部代号，不进界面
        }
        return BinaryFileInfo(size: size,
                             category: category,
                             format: category == .text || category == .other ? nil : format)
    }

    /// 大小的界面文本（与仓库浏览器同一种写法）
    public var sizeText: String { GitRepository.byteText(Int64(size)) }
}

// MARK: - 差异模型

/// 两个二进制文件的逐字节比较结果。
///
/// 文本差异按「行」对齐，二进制没有行的概念，这里按**偏移**对齐：两侧第 N 个字节并排显示，
/// 不相同的字节高亮。插入 / 删除会让后面的字节整体错位，所以分两步对齐：先把两侧都出现过的
/// 16 字节块配成「锚点」，再在锚点之间逐字节对齐（最长公共子序列），配不上的字节就是差异；
/// 最后把相隔很近的差异并成一处。
public struct BinaryDiffModel: Sendable, Equatable {
    /// 一处差异：两侧各自的字节范围。某一侧为 nil 表示该侧在这一处没有字节（纯新增 / 纯删除）。
    public struct Block: Sendable, Equatable, Identifiable {
        public let id: Int
        public let left: Range<Int>?
        public let right: Range<Int>?
    }

    public enum Side: Sendable {
        case old
        case new
    }

    /// 超过这个大小只比较大小与类型，不做逐字节比较（避免打开几百 MB 的文件时卡住界面）
    public static let maxAnalyzeBytes = 16 * 1024 * 1024
    /// 十六进制视图每侧最多铺出的字节数（其余以「已省略」占位）
    public static let maxDisplayBytes = 512 * 1024
    /// 每行显示的字节数
    public static let bytesPerRow = 8

    public let leftBytes: [UInt8]?
    public let rightBytes: [UInt8]?
    public let leftInfo: BinaryFileInfo?
    public let rightInfo: BinaryFileInfo?
    /// 差异块，按偏移升序
    public let blocks: [Block]
    /// 任一侧超过 `maxAnalyzeBytes`：没有逐字节比较，`blocks` 为空
    public let isTooLarge: Bool
    /// 落在差异块里的字节数（旧侧 = 被改掉或删除的，新侧 = 被改掉或新增的）
    public let removedByteCount: Int
    public let addedByteCount: Int

    /// 逐字节高亮标记（下标 = 字节偏移，长度不超过 `maxDisplayBytes`）
    private let leftMask: [Bool]
    private let rightMask: [Bool]

    public init(left: Data?, right: Data?) {
        let leftBytes = left.map { [UInt8]($0) }
        let rightBytes = right.map { [UInt8]($0) }
        self.leftBytes = leftBytes
        self.rightBytes = rightBytes
        self.leftInfo = leftBytes.map(BinaryFileInfo.detect)
        self.rightInfo = rightBytes.map(BinaryFileInfo.detect)

        let largest = max(leftBytes?.count ?? 0, rightBytes?.count ?? 0)
        if largest > Self.maxAnalyzeBytes {
            blocks = []
            isTooLarge = true
            removedByteCount = 0
            addedByteCount = 0
            leftMask = []
            rightMask = []
            return
        }
        let blocks = Self.changedBlocks(left: leftBytes ?? [], right: rightBytes ?? [])
        self.blocks = blocks
        isTooLarge = false
        removedByteCount = blocks.reduce(0) { $0 + ($1.left?.count ?? 0) }
        addedByteCount = blocks.reduce(0) { $0 + ($1.right?.count ?? 0) }
        leftMask = Self.mask(blocks: blocks, \.left, length: min(leftBytes?.count ?? 0, Self.maxDisplayBytes))
        rightMask = Self.mask(blocks: blocks, \.right, length: min(rightBytes?.count ?? 0, Self.maxDisplayBytes))
    }

    public var isIdentical: Bool { leftBytes == rightBytes }

    /// 两侧中较长一侧的字节数
    public var maxByteCount: Int { max(leftBytes?.count ?? 0, rightBytes?.count ?? 0) }

    private var displayableBytes: Int { min(maxByteCount, Self.maxDisplayBytes) }

    /// 十六进制视图的行数（每行 `bytesPerRow` 个字节）
    public var rowCount: Int {
        displayableBytes / Self.bytesPerRow + (displayableBytes % Self.bytesPerRow == 0 ? 0 : 1)
    }

    /// 超出 `maxDisplayBytes` 的部分没有铺出来
    public var isTruncated: Bool { maxByteCount > Self.maxDisplayBytes }

    public func byte(_ side: Side, at offset: Int) -> UInt8? {
        let bytes = side == .old ? leftBytes : rightBytes
        guard let bytes, bytes.indices.contains(offset) else { return nil }
        return bytes[offset]
    }

    public func isChanged(_ side: Side, at offset: Int) -> Bool {
        let mask = side == .old ? leftMask : rightMask
        return mask.indices.contains(offset) && mask[offset]
    }

    /// 该侧在文件里是否存在（新增文件没有旧版本，删除的文件没有新版本）
    public func hasBytes(on side: Side) -> Bool {
        (side == .old ? leftBytes : rightBytes) != nil
    }

    /// 每个差异块的起始行（去重升序），「上一处 / 下一处」的落点
    public var changeRows: [Int] {
        var rows = Set<Int>()
        for block in blocks {
            if let range = block.left { rows.insert(range.lowerBound / Self.bytesPerRow) }
            if let range = block.right { rows.insert(range.lowerBound / Self.bytesPerRow) }
        }
        return rows.filter { $0 < rowCount }.sorted()
    }

    /// 某一行里是否有高亮的字节（任一侧）
    public func rowHasChanges(_ index: Int) -> Bool {
        let start = index * Self.bytesPerRow
        let end = min(start + Self.bytesPerRow, displayableBytes)
        guard start < end else { return false }
        return (start..<end).contains { isChanged(.old, at: $0) || isChanged(.new, at: $0) }
    }

    /// 一句话结论（差异窗口顶部与底部状态栏共用）
    public var summary: String {
        if isTooLarge {
            return L10n.t("binary.summary.tooLarge",
                          "文件超过 %@，只比较大小与类型，不做逐字节比较。",
                          [GitRepository.byteText(Int64(Self.maxAnalyzeBytes))])
        }
        let bytes = { (count: Int) in
            ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
        }
        switch (leftBytes, rightBytes) {
        case (nil, nil):
            return L10n.t("binary.summary.empty", "两侧都没有内容。")
        case (nil, let right?):
            return L10n.t("binary.summary.added",
                          "旧版本中没有这个文件，新版本为 %@。", [bytes(right.count)])
        case (let left?, nil):
            return L10n.t("binary.summary.removed",
                          "新版本中已删除该文件，旧版本为 %@。", [bytes(left.count)])
        case (let left?, let right?):
            if left == right { return L10n.t("binary.summary.identical", "两侧内容完全相同。") }
            let delta = right.count - left.count
            let sizeText = delta == 0
                ? L10n.t("binary.summary.sameSize", "大小不变")
                : (delta > 0
                   ? L10n.t("binary.summary.grew", "大小增加 %@", [bytes(abs(delta))])
                   : L10n.t("binary.summary.shrank", "大小减少 %@", [bytes(abs(delta))]))
            return L10n.t("binary.summary.diff",
                          "共 %d 处差异，改动 %d 个旧字节、%d 个新字节，%@。",
                          [blocks.count, removedByteCount, addedByteCount, sizeText])
        }
    }

    /// 底部状态栏用的短文本
    public var shortSummary: String {
        if isTooLarge { return L10n.t("binary.short.tooLarge", "二进制 · 文件过大") }
        switch (leftBytes, rightBytes) {
        case (nil, nil): return L10n.t("binary.short.empty", "二进制 · 空")
        case (nil, _): return L10n.t("binary.short.added", "二进制 · 新增文件")
        case (_, nil): return L10n.t("binary.short.deleted", "二进制 · 已删除")
        case (let left?, let right?):
            if left == right { return L10n.t("binary.short.identical", "二进制 · 内容相同") }
            return L10n.t("binary.short.diff", "二进制 · %d 处差异 · −%d +%d 字节",
                          [blocks.count, removedByteCount, addedByteCount])
        }
    }

    private static func mask(blocks: [Block],
                            _ keyPath: KeyPath<Block, Range<Int>?>,
                            length: Int) -> [Bool] {
        guard length > 0 else { return [] }
        var mask = [Bool](repeating: false, count: length)
        for block in blocks {
            guard let range = block[keyPath: keyPath] else { continue }
            for offset in range where offset < length { mask[offset] = true }
        }
        return mask
    }
// MARK: 差异块计算

    /// 局部逐字节对齐的规模上限（DP 是 O(n·m)，再大就只按块给出粗略范围）
    private static let maxRefineCells = 4_000_000

    /// 从 `start` 起连续 `count` 个字节的指纹（Rabin–Karp：可以滑动一格时增量更新）
    private static let hashBase: UInt64 = 0x100000001b3

    private static func windowHash(_ bytes: [UInt8], start: Int, count: Int) -> UInt64 {
        var hash: UInt64 = 0
        for index in start..<(start + count) {
            hash = (hash &* hashBase) &+ UInt64(bytes[index])
        }
        return hash
    }

    /// 在升序数组里找到第一个不小于 `value` 的位置；没有则为数组长度
    private static func lowerBound(_ values: [Int], _ value: Int) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] < value {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }

    /// 一处差异：两侧各自的字节范围，某一侧可能没有。
    private struct Piece {
        var left: Range<Int>?
        var right: Range<Int>?
    }

    private static func union(_ a: Range<Int>?, _ b: Range<Int>?) -> Range<Int>? {
        switch (a, b) {
        case (nil, nil): return nil
        case (let first?, nil): return first
        case (nil, let second?): return second
        case (let first?, let second?):
            return min(first.lowerBound, second.lowerBound)..<max(first.upperBound, second.upperBound)
        }
    }

    /// 两段之间夹了多少字节。一侧缺段时无法比较，返回「不相邻」。
    /// 两段的公共部分；不相交时为 nil
    private static func overlap(_ a: Range<Int>, _ b: Range<Int>) -> Range<Int>? {
        let lower = max(a.lowerBound, b.lowerBound)
        let upper = min(a.upperBound, b.upperBound)
        return lower < upper ? lower..<upper : nil
    }

    /// 两段之间夹了多少字节；一侧缺段时无法比较，返回 nil。
    private static func gap(_ a: Range<Int>?, _ b: Range<Int>?) -> Int? {
        switch (a, b) {
        case (nil, nil): return 0
        case (let first?, let second?): return second.lowerBound - first.upperBound
        default: return nil
        }
    }

    /// 两处差异是否挨得足够近，应当并成一处。
    ///
    /// 某一侧没有字节时无法比较距离，就不拿它当否决理由——例如「改了一个字节」后面紧跟着
    /// 「插入了几个字节」，前一处只有新侧的范围、后一处只有旧侧的范围，两侧各缺一边。
    /// 但两侧都比不了距离时不能算相邻，否则文件里相隔很远的两处纯插入 / 纯删除会被并到一起。
    private static func isNear(_ a: Piece, _ b: Piece, mergeGap: Int) -> Bool {
        let leftGap = gap(a.left, b.left)
        let rightGap = gap(a.right, b.right)
        if leftGap == nil, rightGap == nil { return true }
        for value in [leftGap, rightGap].compactMap({ $0 }) where value > mergeGap { return false }
        return true
    }

    static func changedBlocks(left: [UInt8], right: [UInt8],
                              blockSize: Int = 16, mergeGap: Int = 8) -> [Block] {
        guard left != right else { return [] }

        // 1. 掐头去尾：开头与结尾逐字节相同的部分不算差异
        let common = min(left.count, right.count)
        var prefix = 0
        while prefix < common, left[prefix] == right[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < common - prefix,
              left[left.count - 1 - suffix] == right[right.count - 1 - suffix] { suffix += 1 }
        let leftEnd = left.count - suffix
        let rightEnd = right.count - suffix
        // 锚点查找里的可变游标会借用这几个名字，先把终点另存一份
        let leftEndLimit = leftEnd
        let rightEndLimit = rightEnd

        // 2. 锚点：两侧完全相同的最长连续段。
        //    先在旧内容里每隔 8 个字节登记一个 16 字节窗口的指纹，再沿着新内容逐字节滑动找指纹相同的
        //    窗口（指纹可能碰巧相同，所以逐字节确认过才算），找到后向两侧延伸到不相同为止。
        //    按字节滑动（而不是按 16 字节切块）才能对准插入 / 删除造成的任意长度的错位，
        //    哪怕错位发生在成片相同的字节里。
        struct Anchor {
            var left: Range<Int>
            var right: Range<Int>
        }
        var anchors: [Anchor] = []
        var leftCursor = prefix
        var rightCursor = prefix
        if leftEnd - prefix >= blockSize, rightEnd - prefix >= blockSize {
            let stride = max(blockSize / 2, 1)
            var table: [UInt64: [Int]] = [:]
            var position = prefix
            while position + blockSize <= leftEnd {
                // 成片重复的字节（补零、填充、短周期图案）里到处都是相同的窗口，拿它当锚点
                // 只会把差异切得七零八落。这样的窗口不登记，它们所在的区域交给逐字节对齐。
                var seen: UInt16 = 0
                var distinct = 0
                for index in position..<(position + blockSize) {
                    let bit = UInt16(1) << (left[index] % 16)
                    if seen & bit == 0 {
                        seen |= bit
                        distinct += 1
                    }
                }
                if distinct >= 4 {
                    table[windowHash(left, start: position, count: blockSize), default: []].append(position)
                }
                position += stride
            }

            // 滑动窗口每移动一格：去掉最前面那个字节的贡献，再把新进来的字节接到末尾
            var power: UInt64 = 1
            for _ in 1..<blockSize { power = power &* hashBase }
            var hash = windowHash(right, start: prefix, count: blockSize)
            var rightPosition = prefix
            while rightPosition + blockSize <= rightEnd {
                var matched: Int?
                if let candidates = table[hash] {
                    // 只考虑上一个锚点之后的位置，保证锚点在两侧都是从前到后的
                    let index = lowerBound(candidates, leftCursor)
                    if index < candidates.count { matched = candidates[index] }
                }
                if let start = matched,
                   left[start..<(start + blockSize)] == right[rightPosition..<(rightPosition + blockSize)] {
                    var leftStart = start
                    var leftEnd = start + blockSize
                    var rightStart = rightPosition
                    var rightEnd = rightPosition + blockSize
                    while leftStart > leftCursor, rightStart > rightCursor,
                          left[leftStart - 1] == right[rightStart - 1] {
                        leftStart -= 1
                        rightStart -= 1
                    }
                    while leftEnd < leftEndLimit, rightEnd < rightEndLimit,
                          left[leftEnd] == right[rightEnd] {
                        leftEnd += 1
                        rightEnd += 1
                    }
                    anchors.append(Anchor(left: leftStart..<leftEnd, right: rightStart..<rightEnd))
                    leftCursor = leftEnd
                    rightCursor = rightEnd
                    rightPosition = rightEnd
                    if rightPosition + blockSize <= rightEndLimit {
                        hash = windowHash(right, start: rightPosition, count: blockSize)
                    }
                    continue
                }
                guard rightPosition + blockSize < rightEnd else { break }
                hash = (hash &- UInt64(right[rightPosition]) &* power) &* hashBase &+ UInt64(right[rightPosition + blockSize])
                rightPosition += 1
            }
        }

        // 3. 锚点之间的区域逐字节对齐，对不上的字节就是差异
        var pieces: [Piece] = []
        leftCursor = prefix
        rightCursor = prefix
        for anchor in anchors {
            pieces += verifiedPieces(left: left, leftGap: leftCursor..<anchor.left.lowerBound,
                                     right: right, rightGap: rightCursor..<anchor.right.lowerBound)
            leftCursor = anchor.left.upperBound
            rightCursor = anchor.right.upperBound
        }
        pieces += verifiedPieces(left: left, leftGap: leftCursor..<leftEnd,
                                 right: right, rightGap: rightCursor..<rightEnd)

        // 4. 相隔很近的段之间只有几个相同的字节，没必要分开显示。
        //    合并后的范围必须仍然「把旧内容换成新内容」：并进来的字节在两侧要一一对应，
        //    所以每次合并都先校验，不成立就保持分开。
        var merged: [Piece] = []
        leftCursor = prefix
        rightCursor = prefix
        // 上一块的起点；某一块的某一侧没有字节时，这一侧沿用当时游标的位置
        var lastStart = (left: prefix, right: prefix)
        for piece in pieces {
            var combined: Piece?
            if let last = merged.last, isNear(last, piece, mergeGap: mergeGap) {

                // 先确认两块之间夹着的字节在两侧一一相同，再把它们并进去
                let start = (left: last.left?.lowerBound ?? lastStart.left,
                             right: last.right?.lowerBound ?? lastStart.right)
                let end = (left: piece.left?.upperBound ?? leftCursor,
                           right: piece.right?.upperBound ?? rightCursor)
        if gapsMatch([last, piece], left: left, right: right, from: start, throughEnd: end) {
                    func joined(_ older: Range<Int>?, _ newer: Range<Int>?, fallback: Int) -> Range<Int>? {
                        guard let upper = (newer ?? older)?.upperBound else { return nil }
                        return min(older?.lowerBound ?? fallback, newer?.lowerBound ?? fallback)..<upper
                    }
                    combined = Piece(left: joined(last.left, piece.left, fallback: lastStart.left),
                                     right: joined(last.right, piece.right, fallback: lastStart.right))
                }
            }
            if let combined {
                merged[merged.count - 1] = combined
                lastStart = (combined.left?.lowerBound ?? lastStart.left,
                             combined.right?.lowerBound ?? lastStart.right)
            } else {
                merged.append(piece)
                lastStart = (piece.left?.lowerBound ?? leftCursor, piece.right?.lowerBound ?? rightCursor)
            }
            leftCursor = piece.left?.upperBound ?? leftCursor
            rightCursor = piece.right?.upperBound ?? rightCursor

        }

        return merged.enumerated().map { index, piece in
            Block(id: index, left: piece.left, right: piece.right)
        }
    }

    /// 一个区域内的差异块。区域两侧长度相等时按位置比较，否则交给逐字节对齐。
    private static func verifiedPieces(left: [UInt8], leftGap: Range<Int>,
                                       right: [UInt8], rightGap: Range<Int>) -> [Piece] {
        let pieces = refinedPiece(left: left, leftGap: leftGap, right: right, rightGap: rightGap)
        if gapsMatch(pieces, left: left, right: right,
                     from: (leftGap.lowerBound, rightGap.lowerBound),
                     throughEnd: (leftGap.upperBound, rightGap.upperBound)) {
            return pieces
        }
        // 对齐结果自相矛盾（多半是成片相同字节导致的歧义）：按整段报出，宁可多标不可错标
        guard !leftGap.isEmpty || !rightGap.isEmpty else { return [] }
        return [Piece(left: leftGap.isEmpty ? nil : leftGap, right: rightGap.isEmpty ? nil : rightGap)]
    }

    /// 检查一组差异块是否成立，成立的标准是它构成一份有效的「改动脚本」：
    /// 从两侧的起点开始，两块之间的字节在两侧一一配对且相同，遇到一块就跳过它的范围
    /// （旧侧的范围被替换成新侧的范围），最后两侧都走到 `throughEnd` 给出的终点。
    /// 某一侧没有范围的块（纯插入 / 纯删除）不推进这一侧的游标。
    private static func gapsMatch(_ pieces: [Piece], left: [UInt8], right: [UInt8],
                                  from: (left: Int, right: Int),
                                  throughEnd: (left: Int, right: Int)? = nil) -> Bool {
        var i = from.left
        var j = from.right
        // 配对不能越过任何一块的范围，也不能越过终点
        var bound = (left: from.left, right: from.right)
        for piece in pieces {
            bound.left = max(bound.left, piece.left?.upperBound ?? 0)
            bound.right = max(bound.right, piece.right?.upperBound ?? 0)
        }
        if let end = throughEnd {
            bound.left = max(bound.left, end.left)
            bound.right = max(bound.right, end.right)
        }

        func advance(to leftTarget: Int?, _ rightTarget: Int?) -> Bool {
            while leftTarget.map({ i < $0 }) ?? false || rightTarget.map({ j < $0 }) ?? false {
                // 某一侧已经到了自己这块的起点，另一侧却还没到：中间的字节数两侧对不上
                let leftOpen = leftTarget.map { i < $0 } ?? true
                let rightOpen = rightTarget.map { j < $0 } ?? true
                guard leftOpen, rightOpen, i < bound.left, j < bound.right,
                      left[i] == right[j] else { return false }
                i += 1
                j += 1
            }
            return true
        }
        for piece in pieces {
            guard advance(to: piece.left?.lowerBound, piece.right?.lowerBound) else { return false }
            i = piece.left?.upperBound ?? i
            j = piece.right?.upperBound ?? j
        }
        guard let end = throughEnd else { return true }
        return advance(to: end.left, end.right)
    }

    /// 对齐两个锚点之间的区域（文件开头到第一个锚点、最后一个锚点到文件结尾也算），
    /// 返回其中对不上的字节。区域为空时返回空数组。
    private static func refinedPiece(left: [UInt8], leftGap: Range<Int>,
                                     right: [UInt8], rightGap: Range<Int>) -> [Piece] {
        guard !leftGap.isEmpty || !rightGap.isEmpty else { return [] }

        // 两侧一样长：中间没有净插入 / 删除，按位置逐字节比较就是最自然的对齐
        // （视图也是按位置并排显示的，标出来的正好是肉眼看到不同的那些字节）
        if leftGap.count == rightGap.count, !leftGap.isEmpty {
            return positionalPieces(left, leftGap, right, rightGap)
        }

        // 锚点边界是按块对齐的，真正的差异可能压在锚点里侧十几个字节上，
        // 所以比较范围向两侧各多探 16 字节，算完只保留落在区域内的部分。
        let windowLeft = max(leftGap.lowerBound - 16, 0)..<min(leftGap.upperBound + 16, left.count)
        let windowRight = max(rightGap.lowerBound - 16, 0)..<min(rightGap.upperBound + 16, right.count)
        let rows = windowLeft.count
        let columns = windowRight.count
        guard rows * columns <= maxRefineCells else {
            return coarsePieces(left: left, right: right, leftGap: leftGap, rightGap: rightGap)
        }

        // 最长公共子序列：common[i, j] = 左窗口第 i 个字节起、右窗口第 j 个字节起的公共长度
        let width = columns + 1
        var common = [Int32](repeating: 0, count: (rows + 1) * width)
        var row = rows - 1
        while row >= 0 {
            let leftByte = left[windowLeft.lowerBound + row]
            var column = columns - 1
            while column >= 0 {
                if leftByte == right[windowRight.lowerBound + column] {
                    common[row * width + column] = common[(row + 1) * width + column + 1] + 1
                } else {
                    common[row * width + column] = max(common[(row + 1) * width + column],
                                                        common[row * width + column + 1])
                }
                column -= 1
            }
            row -= 1
        }

        var pieces: [Piece] = []
        var pendingLeft: Range<Int>?
        var pendingRight: Range<Int>?
        func flush() {
            // 只保留落在区域内的部分（探进锚点的那一圈不算差异）
            let piece = Piece(left: pendingLeft.flatMap { overlap($0, leftGap) },
                              right: pendingRight.flatMap { overlap($0, rightGap) })
            if piece.left != nil || piece.right != nil { pieces.append(piece) }
            pendingLeft = nil
            pendingRight = nil
        }

        var i = 0
        var j = 0
        while i < rows || j < columns {
            let leftByte = i < rows ? left[windowLeft.lowerBound + i] : nil
            let rightByte = j < columns ? right[windowRight.lowerBound + j] : nil
            let same = leftByte != nil && leftByte == rightByte
            // 相等时默认配对；但把左侧这个字节跳过去也不损失公共长度时（连续重复的字节里
            // 多出来几个），宁可让它留在后面再配——这样紧挨着锚点的字节不会被误判成差异
            let skipLeft: Bool
            if i >= rows {
                skipLeft = false
            } else if j >= columns {
                skipLeft = true
            } else if same {
                skipLeft = common[(i + 1) * width + j] >= common[i * width + j]
            } else {
                skipLeft = common[(i + 1) * width + j] >= common[i * width + j + 1]
            }
            if same, !skipLeft {
                flush()
                i += 1
                j += 1
            } else if skipLeft {
                pendingLeft = union(pendingLeft, (windowLeft.lowerBound + i)..<(windowLeft.lowerBound + i + 1))
                i += 1
            } else {
                pendingRight = union(pendingRight, (windowRight.lowerBound + j)..<(windowRight.lowerBound + j + 1))
                j += 1
            }
        }
        flush()
        guard !pieces.isEmpty || (leftGap.isEmpty && rightGap.isEmpty) else {
            // 逐字节对齐把差异推到了区域之外（两侧都是成片相同字节时对齐方式不唯一），
            // 不能让一个确实不同的区域显示成「没有差异」：按整段报出
            return [Piece(left: leftGap.isEmpty ? nil : leftGap, right: rightGap.isEmpty ? nil : rightGap)]
        }
        return pieces
    }

    /// 等长的两个区域：按位置比较，每一段连续不同的字节算一处差异。
    private static func positionalPieces(_ left: [UInt8], _ leftGap: Range<Int>,
                                         _ right: [UInt8], _ rightGap: Range<Int>) -> [Piece] {
        var pieces: [Piece] = []
        var start: Int?
        for offset in 0..<leftGap.count {
            let differs = left[leftGap.lowerBound + offset] != right[rightGap.lowerBound + offset]
            if differs {
                if start == nil { start = offset }
            } else if let first = start {
                pieces.append(Piece(left: (leftGap.lowerBound + first)..<(leftGap.lowerBound + offset),
                                    right: (rightGap.lowerBound + first)..<(rightGap.lowerBound + offset)))
                start = nil
            }
        }
        if let first = start {
            pieces.append(Piece(left: (leftGap.lowerBound + first)..<leftGap.upperBound,
                                right: (rightGap.lowerBound + first)..<rightGap.upperBound))
        }
        return pieces
    }

    /// 太大、没法逐字节对齐的区域（逐字节对齐的计算量是两侧长度之积）。
    ///
    /// 只利用两种一定能确定的对齐：位置对齐的相同字节，以及「新侧多出 N 个字节」时整体错开
    /// N 个字节之后仍然相同的字节。靠这两条把区域逐步削小，削不动的部分整段按差异报出。
    private static func coarsePieces(left: [UInt8], right: [UInt8],
                                     leftGap: Range<Int>, rightGap: Range<Int>) -> [Piece] {
        var pieces: [Piece] = []
        var stack: [(left: Range<Int>, right: Range<Int>)] = [(leftGap, rightGap)]
        while let region = stack.popLast() {
            let l = region.left
            let r = region.right
            if l.isEmpty && r.isEmpty { continue }
            if l.count == r.count {
                pieces += positionalPieces(left, l, right, r)
                continue
            }

            // 开头位置对齐的相同字节
            var head = 0
            while head < min(l.count, r.count), left[l.lowerBound + head] == right[r.lowerBound + head] { head += 1 }
            let body = (l.lowerBound + head)..<l.upperBound
            let bodyRight = (r.lowerBound + head)..<r.upperBound

            // 假设多出来的字节就插在 / 删在这一点：其后的内容应整体错开 extra 个字节仍然相同
            let extra = r.count - l.count
            var shifted = 0
            if extra > 0 {
                while body.lowerBound + shifted < l.upperBound,
                      bodyRight.lowerBound + extra + shifted < r.upperBound,
                      left[body.lowerBound + shifted] == right[bodyRight.lowerBound + extra + shifted] {
                    shifted += 1
                }
            } else {
                while body.lowerBound - extra + shifted < l.upperBound,
                      bodyRight.lowerBound + shifted < r.upperBound,
                      left[body.lowerBound - extra + shifted] == right[bodyRight.lowerBound + shifted] {
                    shifted += 1
                }
            }
            // 错开之后相同的字节太短就当作巧合，免得把一大片真实改动判成「插入」
            if shifted >= 16 {
                // 这一段拆成三部分：多出来的字节（即报出的这一块）、其后错开仍然相同的部分、
                // 再往后对不上的部分。后两部分各自继续细分；栈是后进先出，所以靠右的先压进去，
                // 保证最后报出的差异块是从左到右的。
                let matched: (left: Range<Int>, right: Range<Int>)
                let rest: (left: Range<Int>, right: Range<Int>)
                if extra > 0 {
                    pieces.append(Piece(left: nil, right: bodyRight.lowerBound..<(bodyRight.lowerBound + extra)))
                    matched = ((body.lowerBound)..<(body.lowerBound + shifted),
                               (bodyRight.lowerBound + extra)..<(bodyRight.lowerBound + extra + shifted))
                    rest = ((body.lowerBound + shifted)..<l.upperBound,
                            (bodyRight.lowerBound + extra + shifted)..<r.upperBound)
                } else {
                    pieces.append(Piece(left: body.lowerBound..<(body.lowerBound - extra), right: nil))
                    matched = ((body.lowerBound - extra)..<(body.lowerBound - extra + shifted),
                               bodyRight.lowerBound..<(bodyRight.lowerBound + shifted))
                    rest = ((body.lowerBound - extra + shifted)..<l.upperBound,
                            (bodyRight.lowerBound + shifted)..<r.upperBound)
                }
                stack.append(rest)
                stack.append(matched)
                continue
            }

            // 结尾处相同的字节：多出来的字节落在这一段的开头时，两侧的结尾是对齐的。
            // （多出来的字节落在结尾的情况由上面的「开头位置对齐」覆盖，不必再试。）
            let shorter = min(l.count, r.count) - head
            var tail = 0
            while tail < shorter,
                  left[l.upperBound - 1 - tail] == right[r.upperBound - 1 - tail] {
                tail += 1
            }
            if head == 0, tail == 0 {
                // 完全对不上：整段按差异报出
                pieces.append(Piece(left: l.isEmpty ? nil : l, right: r.isEmpty ? nil : r))
            } else {
                stack.append(((l.lowerBound + head)..<(l.upperBound - tail),
                              (r.lowerBound + head)..<(r.upperBound - tail)))
            }
        }
        return pieces
    }
}
