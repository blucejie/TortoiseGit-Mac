import XCTest
@testable import TGitKit

/// 工作树文件编解码层：编码 / BOM / 行尾 / 权限 / 外部修改检测。
///
/// 这一层如果出错，用户的文件会被悄悄改写（编码丢失、CRLF 变 LF、权限被重置），
/// 所以每个分支都单独测一遍原始字节。
final class WorktreeCodecTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tgit-codec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        try super.tearDownWithError()
    }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    @discardableResult
    private func write(_ data: Data, to name: String) throws -> URL {
        let target = url(name)
        try data.write(to: target)
        return target
    }

    @discardableResult
    private func write(_ text: String, to name: String,
                       encoding: String.Encoding = .utf8) throws -> URL {
        guard let data = text.data(using: encoding) else {
            XCTFail("无法用 \(encoding) 编码测试文本")
            throw WorktreeFileError.encodingUnsupported(url(name))
        }
        return try write(data, to: name)
    }

    // MARK: - 基本往返

    func testUTF8RoundTrip() throws {
        let target = try write("第一行\nsecond\n", to: "a.txt")
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertEqual(file.encoding.family, .utf8)
        XCTAssertNil(file.encoding.bom)
        XCTAssertEqual(file.lineEnding, .lf)
        XCTAssertEqual(file.lines, ["第一行", "second"])
        XCTAssertTrue(file.hasTrailingNewline)
        XCTAssertFalse(file.isBinary)
        XCTAssertTrue(file.isEditable)

        let saved = try WorktreeFileCodec.write(file, lines: ["第一行", "second", "第三行"])
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "第一行\nsecond\n第三行\n")
        XCTAssertEqual(saved.lines, ["第一行", "second", "第三行"])
    }

    func testUTF8BOMRoundTrip() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(contentsOf: Array("abc\n".utf8))
        let target = try write(data, to: "bom.txt")

        let file = try WorktreeFileCodec.read(at: target)
        XCTAssertEqual(file.encoding.family, .utf8)
        XCTAssertEqual(file.encoding.bom?.count, 3)
        XCTAssertEqual(file.text, "abc\n", "BOM 不能混进文本")

        try WorktreeFileCodec.write(file, lines: ["xyz"])
        let bytes = try Data(contentsOf: target)
        XCTAssertEqual([UInt8](bytes.prefix(3)), [0xEF, 0xBB, 0xBF], "BOM 必须原样写回")
        XCTAssertEqual(String(decoding: bytes.dropFirst(3), as: UTF8.self), "xyz\n")
    }

    func testCRLFPreserved() throws {
        let target = try write(Data("a\r\nb\r\n".utf8), to: "crlf.txt")
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertEqual(file.lineEnding, .crlf)
        XCTAssertFalse(file.mixedLineEndings)
        XCTAssertEqual(file.lines, ["a", "b"])
        XCTAssertEqual(file.text, "a\nb\n", "缓冲区统一用 LF")

        try WorktreeFileCodec.write(file, lines: ["a", "B"])
        XCTAssertEqual(try Data(contentsOf: target), Data("a\r\nB\r\n".utf8))
    }

    func testLoneCRDetected() throws {
        let target = try write(Data("a\rb".utf8), to: "cr.txt")
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertEqual(file.lineEnding, .cr)
        XCTAssertEqual(file.lines, ["a", "b"])
        XCTAssertFalse(file.hasTrailingNewline)
    }

    func testMixedLineEndingsUsesDominant() throws {
        let target = try write(Data("a\r\nb\nc\r\n".utf8), to: "mixed.txt")
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertTrue(file.mixedLineEndings)
        XCTAssertEqual(file.lineEnding, .crlf, "CRLF 出现最多就按 CRLF 保存")
    }

    func testNoTrailingNewlinePreserved() throws {
        let target = try write("abc", to: "noeol.txt")
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertFalse(file.hasTrailingNewline)
        try WorktreeFileCodec.write(file, lines: ["abc"])
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "abc")
    }

    func testGB18030DetectedAndRoundTripped() throws {
        let target = try write("中文ABC\n", to: "gb.txt", encoding: WorktreeFileCodec.gb18030)
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertEqual(file.encoding.family, .gb18030)
        XCTAssertEqual(file.text, "中文ABC\n")
        XCTAssertTrue(file.isEditable)

        try WorktreeFileCodec.write(file, lines: ["中文ABC", "新增一行"])
        let saved = try WorktreeFileCodec.read(at: target)
        XCTAssertEqual(saved.lines, ["中文ABC", "新增一行"])
        XCTAssertEqual(saved.encoding.family, .gb18030, "保存不能把 GB18030 改成 UTF-8")
    }

    func testBinaryDetected() throws {
        let target = try write(Data([0x00, 0x01, 0x02, 0xFF]), to: "a.bin")
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertTrue(file.isBinary)
        XCTAssertFalse(file.isEditable)
        XCTAssertTrue(file.lines.isEmpty)
    }

    func testTooLargeThrows() throws {
        let target = try write(String(repeating: "x", count: 2048), to: "big.txt")
        XCTAssertThrowsError(try WorktreeFileCodec.read(at: target, maxBytes: 1024)) { error in
            guard case WorktreeFileError.tooLarge = error else {
                return XCTFail("期望 tooLarge，实际 \(error)")
            }
        }
    }

    func testLossyLatin1BlocksSave() throws {
        // 0xC3 0x28 既不是合法 UTF-8，也不是合法 GB18030（尾字节 < 0x40），只能落到 Latin-1
        let target = try write(Data([0xC3, 0x28, 0x0A]), to: "latin1.txt")
        let file = try WorktreeFileCodec.read(at: target)

        XCTAssertEqual(file.encoding.family, .latin1)
        XCTAssertTrue(file.encoding.isLossy)
        XCTAssertFalse(file.isEditable)

        XCTAssertThrowsError(try WorktreeFileCodec.write(file, lines: ["hello"])) { error in
            guard case WorktreeFileError.encodingUnsupported = error else {
                return XCTFail("期望 encodingUnsupported，实际 \(error)")
            }
        }
    }

    // MARK: - 外部修改 / 权限

    func testExternalModificationDetected() throws {
        let target = try write("v1\n", to: "ext.txt")
        let file = try WorktreeFileCodec.read(at: target)

        try Data("v2 被别人改了\n".utf8).write(to: target)

        XCTAssertThrowsError(try WorktreeFileCodec.write(file, lines: ["v1-mod"])) { error in
            guard case WorktreeFileError.externallyModified = error else {
                return XCTFail("期望 externallyModified，实际 \(error)")
            }
        }

        // force 覆盖
        try WorktreeFileCodec.write(file, lines: ["forced"], force: true)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "forced\n")
    }

    func testPermissionsPreserved() throws {
        let target = try write("#!/bin/sh\necho hi\n", to: "run.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)

        let file = try WorktreeFileCodec.read(at: target)
        XCTAssertEqual(file.permissions, 0o755)

        try WorktreeFileCodec.write(file, lines: ["#!/bin/sh", "echo hello"])
        let mode = (try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]
            as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o755, "原子写会换 inode，权限必须显式恢复")
    }

    // MARK: - 行切分

    func testSplitLinesEdges() {
        XCTAssertEqual(WorktreeFileCodec.splitLines("").lines, [])
        XCTAssertFalse(WorktreeFileCodec.splitLines("").trailingNewline)

        let single = WorktreeFileCodec.splitLines("\n")
        XCTAssertEqual(single.lines, [""])
        XCTAssertTrue(single.trailingNewline)

        let trailing = WorktreeFileCodec.splitLines("a\nb\n")
        XCTAssertEqual(trailing.lines, ["a", "b"])
        XCTAssertTrue(trailing.trailingNewline)

        let blank = WorktreeFileCodec.splitLines("a\n\n")
        XCTAssertEqual(blank.lines, ["a", ""], "末尾空行是有意义的，不能吃掉")
        XCTAssertTrue(blank.trailingNewline)
    }

    func testEncodeEmptyLines() throws {
        let data = try WorktreeFileCodec.encode(lines: [], lineEnding: .crlf,
                                                hasTrailingNewline: true,
                                                encoding: TextEncodingInfo(family: .utf8))
        XCTAssertTrue(data.isEmpty, "空文件不该被写成单独一个换行")
    }
}
