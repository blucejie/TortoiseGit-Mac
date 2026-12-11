import XCTest
@testable import TGitKit

/// 二进制差异的纯计算部分：类型识别、逐字节差异块、显示行。
final class BinaryDiffTests: XCTestCase {

    private func bytes(_ values: [UInt8]) -> [UInt8] { values }

    /// 把一串十六进制文本（允许空格）转成字节，写用例时比 `[UInt8]` 字面量直观
    private func hex(_ text: String) -> [UInt8] {
        let digits = text.replacingOccurrences(of: " ", with: "")
        var result: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            result.append(UInt8(digits[index..<next], radix: 16)!)
            index = next
        }
        return result
    }

    private func changed(_ model: BinaryDiffModel, _ side: BinaryDiffModel.Side) -> [Int] {
        let count = side == .old ? model.leftBytes?.count ?? 0 : model.rightBytes?.count ?? 0
        return (0..<count).filter { model.isChanged(side, at: $0) }
    }

    // MARK: - 类型识别

    func testDetectsCommonFormatsByMagicBytes() {
        let png = Array(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUg==")!)
        XCTAssertEqual(BinaryFileInfo.detect(png).category, .image)
        XCTAssertEqual(BinaryFileInfo.detect(png).format, "PNG")
        XCTAssertEqual(BinaryFileInfo.detect(png).size, png.count)

        XCTAssertEqual(BinaryFileInfo.detect(hex("FF D8 FF E0")).format, "JPEG")
        XCTAssertEqual(BinaryFileInfo.detect(hex("89 50 4E 47 0D 0A 1A 0A")).category, .image)
        XCTAssertEqual(BinaryFileInfo.detect(hex("25 50 44 46 2D 31 2E")).category, .pdf)
        XCTAssertEqual(BinaryFileInfo.detect(hex("50 4B 03 04 0A 00")).format, "ZIP")
        XCTAssertEqual(BinaryFileInfo.detect(hex("1F 8B 08 00")).format, "GZIP")
        XCTAssertEqual(BinaryFileInfo.detect(hex("37 7A BC AF 27 1C")).format, "7z")
        XCTAssertEqual(BinaryFileInfo.detect(hex("FE ED FA CE 00 00")).format, "Mach-O")
        XCTAssertEqual(BinaryFileInfo.detect(hex("CF FA ED FE 01 00")).format, "Mach-O")
        XCTAssertEqual(BinaryFileInfo.detect(hex("7F 45 4C 46 02 01")).format, "ELF")
        XCTAssertEqual(BinaryFileInfo.detect(hex("4D 5A 90 00")).format, "PE")
        XCTAssertEqual(BinaryFileInfo.detect(hex("77 4F 46 46 00 01")).category, .font)
        XCTAssertEqual(BinaryFileInfo.detect(hex("53 51 4C 69 74 65 20 66 6F 72 6D 61 74 20 33 00")).category, .database)
    }

    func testDistinguishesRiffContainers() {
        XCTAssertEqual(BinaryFileInfo.detect(hex("52 49 46 46 10 00 00 00 57 45 42 50")).format, "WebP")
        XCTAssertEqual(BinaryFileInfo.detect(hex("52 49 46 46 10 00 00 00 57 41 56 45")).format, "WAV")
        XCTAssertEqual(BinaryFileInfo.detect(hex("52 49 46 46 10 00 00 00 41 56 49 20")).format, "AVI")
    }

    func testEmptyAndUnknownData() {
        XCTAssertEqual(BinaryFileInfo.detect([]).category, .empty)
        // git 因为 NUL 把它当二进制，其余都是可读字符
        XCTAssertEqual(BinaryFileInfo.detect(bytes([0x41, 0x00, 0x42, 0x0A])).category, .text)
        XCTAssertEqual(BinaryFileInfo.detect(bytes([0x00, 0xFF, 0x01, 0x80])).category, .other)
        XCTAssertNil(BinaryFileInfo.detect(bytes([0x00, 0xFF])).format)
    }

    // MARK: - 差异块

    func testIdenticalContentHasNoChanges() {
        let model = BinaryDiffModel(left: Data([1, 2, 3, 4]), right: Data([1, 2, 3, 4]))
        XCTAssertTrue(model.isIdentical)
        XCTAssertTrue(model.blocks.isEmpty)
        XCTAssertEqual(model.removedByteCount, 0)
        XCTAssertEqual(model.addedByteCount, 0)
        XCTAssertEqual(model.changeRows, [])
    }

    func testChangedBytesAreMarkedOnBothSides() {
        let old = bytes([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        var new = old
        new[3] = 0xFF
        new[4] = 0xFF
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertFalse(model.isIdentical)
        XCTAssertEqual(changed(model, .old), [3, 4])
        XCTAssertEqual(changed(model, .new), [3, 4])
        XCTAssertEqual(model.removedByteCount, 2)
        XCTAssertEqual(model.addedByteCount, 2)
        XCTAssertEqual(model.changeRows, [0])
    }

    func testInsertedBytesRealignWhatFollows() {
        // 开头插入 40 字节：后面 300 个字节完全相同，不应被标成差异
        let tail = (0..<300).map { UInt8($0 % 251) }
        let old = tail
        let new = bytes([0xAA, 0xBB]) + Array(repeating: UInt8(0x7F), count: 38) + tail
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertEqual(changed(model, .old), [])
        XCTAssertEqual(changed(model, .new), Array(0..<40))
        XCTAssertEqual(model.addedByteCount, 40)
        XCTAssertEqual(model.removedByteCount, 0)
        XCTAssertEqual(model.blocks.count, 1)
        XCTAssertNil(model.blocks[0].left)
        XCTAssertEqual(model.blocks[0].right, 0..<40)
    }

    func testDeletedBytesOnlyMarkTheRemovedRange() {
        let old = bytes([1, 2, 3, 4]) + Array(repeating: UInt8(9), count: 40) + bytes([5, 6, 7, 8])
        let new = bytes([1, 2, 3, 4, 5, 6, 7, 8])
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertEqual(changed(model, .old), Array(4..<44))
        XCTAssertEqual(changed(model, .new), [])
        XCTAssertEqual(model.removedByteCount, 40)
    }

    func testModificationAfterInsertionStaysSeparateFromIt() {
        let tail = Array(repeating: UInt8(0x33), count: 200)
        let old = bytes([0, 1, 2, 3]) + tail + bytes([7, 7, 7, 7]) + tail
        var new = bytes([0, 1, 2, 3]) + Array(repeating: UInt8(0x11), count: 32) + tail
        new += [9, 9, 9, 9]
        new += tail
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        // 中间那段 200 个相同字节必须对齐上：旧侧不能有被误标的高亮
        // 只有 7→9 那 4 个字节是改动：33 的数量两侧相同，只是位置错开
        XCTAssertEqual(changed(model, .old), Array(204..<208))
        XCTAssertEqual(changed(model, .new), Array(4..<36) + Array(236..<240))
    }

    func testChangeRightAfterOddLengthInsertionIsReportedExactly() {
        // 插入 8 个字节（不是 16 的整数倍）后紧跟一段长串相同字节，再改 4 个字节：
        // 块级对齐的边界会压进这段相同字节里，必须由逐字节对齐收窄回来
        var old = bytes([0, 1, 2, 3]) + Array(repeating: UInt8(0x33), count: 200) + bytes([7, 7, 7, 7])
        old += Array(repeating: UInt8(0x44), count: 100)
        var new = bytes([0, 1, 2, 3]) + Array(repeating: UInt8(0x11), count: 8)
        new += Array(repeating: UInt8(0x33), count: 200) + bytes([9, 9, 9, 9])
        new += Array(repeating: UInt8(0x44), count: 100)
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertEqual(changed(model, .new), Array(4..<12) + Array(212..<216))
        XCTAssertEqual(changed(model, .old), Array(204..<208))
        XCTAssertEqual(model.addedByteCount, 12)
        XCTAssertEqual(model.removedByteCount, 4)
    }

    func testRepeatedBytesShiftedByDeletionAreNotReportedAsChanges() {
        // 删掉 5 个 A 后面的内容完全没变，不应被整片标成差异
        let old = Array(repeating: UInt8(0x41), count: 64) + Array(repeating: UInt8(0x42), count: 64)
            + Array(repeating: UInt8(0x43), count: 64) + Array(repeating: UInt8(0x44), count: 64)
        let new = Array(repeating: UInt8(0x41), count: 59) + Array(repeating: UInt8(0x42), count: 64)
            + Array(repeating: UInt8(0x43), count: 64) + Array(repeating: UInt8(0x44), count: 64)
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        // 只报被删掉的 5 个 A：后面的 B / C / D 原样对齐，不能被整片标成差异
        XCTAssertEqual(model.blocks.count, 1)
        XCTAssertEqual(model.removedByteCount, 5)
        XCTAssertEqual(model.addedByteCount, 0)
        XCTAssertEqual(model.blocks[0].left, 59..<64)
        XCTAssertNil(model.blocks[0].right)
        XCTAssertEqual(changed(model, .new), [])
    }

    func testLargeRewrittenRegionFallsBackToBlockBoundaries() {
        // 两侧中间段各改掉 3000 字节：超出逐字节对齐的规模，按整段报出
        let old = Array(repeating: UInt8(1), count: 3000) + Array(repeating: UInt8(7), count: 3000)
            + Array(repeating: UInt8(1), count: 4000)
        let new = Array(repeating: UInt8(1), count: 3000) + Array(repeating: UInt8(9), count: 3000)
            + Array(repeating: UInt8(1), count: 4000)
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertEqual(model.blocks.count, 1)
        XCTAssertEqual(model.removedByteCount, 3000)
        XCTAssertEqual(model.addedByteCount, 3000)
        XCTAssertEqual(model.blocks[0].left, 3000..<6000)
    }

    func testLargeFileWithOneInsertionAndOneChange() {
        // 两侧中间段各有 5000 多字节且长度不等，超出逐字节对齐的规模：
        // 开头插入的 1 个字节之后内容整体错开一位，后面 5000 个相同字节不能被标成差异
        var old = Array(repeating: UInt8(7), count: 5000) + bytes([1, 2, 3]) + Array(repeating: UInt8(9), count: 5000)
        var new = bytes([0xAA]) + Array(repeating: UInt8(7), count: 5000) + bytes([4, 5, 6])
        new += Array(repeating: UInt8(9), count: 5000)
        old = Array(repeating: UInt8(5), count: 3000) + old
        new = Array(repeating: UInt8(5), count: 3000) + new
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertEqual(model.blocks.count, 2)
        XCTAssertEqual(model.blocks[0].left, nil)
        XCTAssertEqual(model.blocks[0].right, 3000..<3001)
        XCTAssertEqual(model.blocks[1].left, 8000..<8003)
        XCTAssertEqual(model.blocks[1].right, 8001..<8004)
        XCTAssertEqual(model.removedByteCount, 3)
        XCTAssertEqual(model.addedByteCount, 4)
    }

    func testEqualLengthChangeInsideLongRunIsReportedInPlace() {
        // 改动两侧都是成片的相同字节：等长区域按位置比较，报告的就是被改的那几个字节
        let old = Array(repeating: UInt8(0), count: 64) + bytes([1, 2, 3]) + Array(repeating: UInt8(0), count: 64)
        let new = Array(repeating: UInt8(0), count: 64) + bytes([1, 9, 3]) + Array(repeating: UInt8(0), count: 64)
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertEqual(model.blocks.map(\.right), [65..<66])
        XCTAssertEqual(model.blocks.map(\.left), [65..<66])
    }

    func testNearbyChangesAreMergedAndFarApartOnesAreNot() {
        let base = Array(repeating: UInt8(1), count: 128)
        var left = base
        var right = base
        left[32] = 2
        right[32] = 3
        right[40] = 4          // 与上一处只隔 7 字节，应并成一处
        right[48] = 5          // 与 40 隔 7 字节，也并进去
        right[100] = 6         // 离得远，单独一处
        let model = BinaryDiffModel(left: Data(left), right: Data(right))
        XCTAssertEqual(model.blocks.count, 2)
        XCTAssertEqual(model.blocks[0].right, 32..<49)
        XCTAssertEqual(model.blocks[1].right, 100..<101)
    }

    func testOneSidedFiles() {
        let added = BinaryDiffModel(left: nil, right: Data([1, 2, 3]))
        XCTAssertNil(added.leftInfo)
        XCTAssertEqual(added.rightInfo?.size, 3)
        XCTAssertEqual(added.addedByteCount, 3)
        XCTAssertEqual(added.blocks.first?.right, 0..<3)
        XCTAssertFalse(added.hasBytes(on: .old))
        XCTAssertTrue(added.summary.contains("旧版本中没有这个文件"))

        let deleted = BinaryDiffModel(left: Data([1, 2, 3]), right: nil)
        XCTAssertEqual(deleted.removedByteCount, 3)
        XCTAssertNil(deleted.blocks.first?.right)
        XCTAssertTrue(deleted.summary.contains("已删除"))

        let both = BinaryDiffModel(left: Data([1, 2, 3]), right: Data([1, 2, 3]))
        XCTAssertEqual(both.summary, "两侧内容完全相同。")
        XCTAssertEqual(both.shortSummary, "二进制 · 内容相同")
    }

    func testTooLargeFileSkipsByteComparison() {
        let data = Data(count: BinaryDiffModel.maxAnalyzeBytes + 1)
        let model = BinaryDiffModel(left: data, right: Data([1]))
        XCTAssertTrue(model.isTooLarge)
        XCTAssertTrue(model.blocks.isEmpty)
        XCTAssertTrue(model.isTruncated)
        XCTAssertFalse(model.isIdentical)
        XCTAssertTrue(model.summary.contains("不做逐字节比较"))
    }

    func testDisplayRangeIsCapped() {
        let data = Data(count: BinaryDiffModel.maxDisplayBytes + 8)
        let model = BinaryDiffModel(left: Data(), right: data)
        XCTAssertTrue(model.isTruncated)
        XCTAssertEqual(model.rowCount, BinaryDiffModel.maxDisplayBytes / BinaryDiffModel.bytesPerRow)
        XCTAssertEqual(model.byte(.new, at: BinaryDiffModel.maxDisplayBytes - 1), 0)
        XCTAssertNil(model.byte(.old, at: 0))
    }

    func testRowsAndBytes() {
        let model = BinaryDiffModel(left: Data([1, 2, 3]), right: Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]))
        XCTAssertEqual(model.rowCount, 2)
        XCTAssertEqual(model.maxByteCount, 10)
        XCTAssertEqual(model.changeRows, [0])
        XCTAssertTrue(model.rowHasChanges(0))
        XCTAssertTrue(model.rowHasChanges(1))
        XCTAssertFalse(model.rowHasChanges(2))
    }
}

// MARK: - 回归与随机验证

struct ByteGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
    mutating func byte(alphabet: Int) -> UInt8 { UInt8(next() % UInt64(alphabet)) }
    mutating func count(upper: Int) -> Int { Int(next() % UInt64(upper)) }

    /// 成片的相同字节与零星改动混杂的数据，最接近真实的二进制文件
    mutating func data(length: Int, alphabet: Int) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(length)
        while result.count < length {
            let value = byte(alphabet: alphabet)
            result.append(contentsOf: Array(repeating: value, count: 1 + count(upper: 40)))
        }
        return Array(result.prefix(length))
    }

    /// 在数据上做若干处替换 / 插入 / 删除
    mutating func edited(_ source: [UInt8], alphabet: Int) -> [UInt8] {
        var result = source
        for _ in 0..<(1 + count(upper: 5)) where !result.isEmpty {
            let at = count(upper: result.count)
            switch count(upper: 3) {
            case 0:
                for index in at..<min(at + 1 + count(upper: 12), result.count) {
                    result[index] = byte(alphabet: alphabet)
                }
            case 1:
                result.insert(contentsOf: data(length: 1 + count(upper: 30), alphabet: alphabet), at: at)
            default:
                result.removeSubrange(at..<min(at + 1 + count(upper: 30), result.count))
            }
        }
        return result
    }
}

final class BinaryDiffFuzzTests: XCTestCase {
    private func check(_ model: BinaryDiffModel, left: [UInt8]?, right: [UInt8]?, file: StaticString = #filePath, line: UInt = #line) {
        let sides: [(BinaryDiffModel.Side, [UInt8]?, Int)] = [(.old, left, 0), (.new, right, 1)]
        for (side, bytes, slot) in sides {
            guard let bytes else {
                XCTAssertTrue(model.blocks.allSatisfy { slot == 0 ? $0.left == nil : $0.right == nil },
                              "一侧没有内容时不应报出这一侧的字节", file: file, line: line)
                continue
            }
            var previousUpper = 0
            var total = 0
            for block in model.blocks {
                let range = slot == 0 ? block.left : block.right
                guard let range else { continue }
                XCTAssertLessThan(range.lowerBound, range.upperBound, "空范围", file: file, line: line)
                XCTAssertGreaterThanOrEqual(range.lowerBound, previousUpper, "差异块重叠或顺序错乱", file: file, line: line)
                XCTAssertLessThanOrEqual(range.upperBound, bytes.count, "差异块越界", file: file, line: line)
                previousUpper = range.upperBound
                total += range.count
            }
            XCTAssertEqual(total, slot == 0 ? model.removedByteCount : model.addedByteCount, file: file, line: line)
            // 标记为「已改动」的字节必须正好是差异块里的字节
            XCTAssertEqual((0..<bytes.count).filter { model.isChanged(side, at: $0) }.count,
                           min(total, BinaryDiffModel.maxDisplayBytes), file: file, line: line)
        }
        if let left, let right {
            if left == right {
                XCTAssertTrue(model.blocks.isEmpty, "内容相同却报出了差异", file: file, line: line)
            } else {
                XCTAssertFalse(model.blocks.isEmpty, "内容不同却显示「没有差异」", file: file, line: line)
            }
            // 差异块必须构成一份有效的改动脚本：两块之间的字节在两侧一一配对且相同，
            // 每一块把旧侧的范围换成新侧的范围，按这个规则从旧内容必须能得到新内容
            var rebuilt: [UInt8] = []
            var i = 0
            var j = 0
            for block in model.blocks {
                let leftGap = block.left.map { $0.lowerBound - i }
                let rightGap = block.right.map { $0.lowerBound - j }
                if let leftGap, let rightGap { XCTAssertEqual(leftGap, rightGap, "两块之间的字节数两侧不同", file: file, line: line) }
                let gap = leftGap ?? rightGap ?? 0
                guard gap >= 0, j + gap <= right.count else {
                    XCTFail("差异块顺序错乱", file: file, line: line)
                    return
                }
                rebuilt += right[j..<j + gap]
                i += gap
                j += gap
                if let l = block.left { i = l.upperBound }
                if let r = block.right {
                    rebuilt += right[r]
                    j = r.upperBound
                }
            }
            rebuilt += right[j...]
            XCTAssertEqual(rebuilt, right, "差异块之间的字节并不相同", file: file, line: line)
        }
    }

    /// 大区域走「粗对齐」分支时，结尾对齐曾把右侧下标算到数组之外（#669 崩溃）
    func testCoarseAlignmentNeverReadsPastTheEnd() {
        var generator = ByteGenerator(seed: 7)
        // 前缀必须共享（data 是 mutating，连调两次会生成两段不同的数据）；
        // 差异区用随机字节而不是成片补零，掐头去尾才不会把它吃掉。
        // 右侧比左侧短 1 字节，逼粗对齐走「结尾对齐」分支——旧代码在这里越界。
        let head = generator.data(length: 200, alphabet: 256)
        let old = head + generator.data(length: 3000, alphabet: 256)
        let new = head + generator.data(length: 2999, alphabet: 256)
        let model = BinaryDiffModel(left: Data(old), right: Data(new))
        XCTAssertFalse(model.blocks.isEmpty)
        XCTAssertLessThanOrEqual(model.removedByteCount, 3000)
        XCTAssertLessThanOrEqual(model.addedByteCount, 2999)
        check(model, left: old, right: new)
    }

    func testRandomPairsNeverCrashAndStayConsistent() {
        var generator = ByteGenerator(seed: 20261211)
        // 小文件：逐字节对齐；大文件：块锚点 + 粗对齐。字母表越小、成片相同字节越多，对齐越容易出错
        let shapes: [(length: Int, alphabet: Int, rounds: Int)] = [
            (300, 2, 120), (300, 16, 120), (300, 256, 120),
            (2500, 2, 10), (2500, 256, 10), (3000, 256, 6),
        ]
        for shape in shapes {
            for round in 0..<shape.rounds {
                var left = generator.data(length: 1 + generator.count(upper: shape.length), alphabet: shape.alphabet)
                // 去掉成片结构，换成接近随机的数据（大区域的粗对齐最容易在这里出问题）
                if round % 3 == 1 { left = (0..<left.count).map { _ in generator.byte(alphabet: shape.alphabet) } }
                var right = generator.edited(left, alphabet: shape.alphabet)
                if round % 5 == 0 { right = left }
                if round % 7 == 0 { right.insert(contentsOf: left, at: 0) }
                let pair: ([UInt8]?, [UInt8]?) = round % 11 == 0 ? (left, nil) : (left, right)
                let model = BinaryDiffModel(left: pair.0.map { Data($0) }, right: pair.1.map { Data($0) })
                check(model, left: pair.0, right: pair.1)
            }
        }
    }
}
