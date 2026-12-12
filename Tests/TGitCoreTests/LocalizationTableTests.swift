import XCTest
@testable import TGitCore

/// 表格完整性：两张表必须同 key、占位符一致、英文里不能有中文，
/// 代码里用到的 key 必须都在表里，兜底文案必须与中文表一致。
///
/// 表在 `Resources/<lang>.lproj/Localizable.strings`，不随测试 bundle 分发，
/// 所以这里按 `#filePath` 定位仓库根直接读源码里的表；运行时 `L10n` 仍然走兜底。
final class LocalizationTableTests: XCTestCase {

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TGitCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
    }

    private static let sourceDirs = [
        "Sources/TortoiseGitMac",
        "Sources/TGitKit",
        "Sources/TGitCore",
        "Sources/TortoiseGitFinderExt",
    ]

    private lazy var zh = Self.table("zh-Hans")
    private lazy var en = Self.table("en")

    // MARK: - 解析

    private static func table(_ language: String) -> [String: String] {
        let url = repoRoot
            .appendingPathComponent("Resources")
            .appendingPathComponent("\(language).lproj")
            .appendingPathComponent("Localizable.strings")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            XCTFail("读不到语言表：\(url.path)")
            return [:]
        }
        return parse(text)
    }

    private static func parse(_ text: String) -> [String: String] {
        // 去掉 /* ... */ 注释（表头说明用）
        let withoutComments = text.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#,
            with: "",
            options: .regularExpression
        )
        let pattern = #""((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [:] }
        let ns = withoutComments as NSString
        var result: [String: String] = [:]
        regex.enumerateMatches(in: withoutComments,
                              range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match else { return }
            let key = unescape(ns.substring(with: match.range(at: 1)))
            let value = unescape(ns.substring(with: match.range(at: 2)))
            precondition(result[key] == nil, "重复 key：\(key)")
            result[key] = value
        }
        return result
    }

    private static func unescape(_ value: String) -> String {
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            let char = value[index]
            if char == "\\", value.index(after: index) < value.endIndex {
                let next = value[value.index(after: index)]
                switch next {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                default: result.append(next)
                }
                index = value.index(index, offsetBy: 2)
                continue
            }
            result.append(char)
            index = value.index(after: index)
        }
        return result
    }

    private static func placeholders(_ value: String) -> [String] {
        let pattern = #"%(?:[-+ 0#]*\d*(?:\.\d+)?(?:@|d|i|u|ld|lu|f|lf|s|%))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = value as NSString
        var found: [String] = []
        regex.enumerateMatches(in: value, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match else { return }
            let token = ns.substring(with: match.range)
            if token != "%%" { found.append(token) }
        }
        return found.sorted()
    }

    // MARK: - 源码里的取词

    private struct Call {
        let file: String
        let line: Int
        let key: String
        let fallback: String?
    }

    private func sourceCalls() -> [Call] {
        let root = Self.repoRoot
        var calls: [Call] = []
        let keyRegex = try! NSRegularExpression(pattern: #"L10n\.t\(\s*"((?:[^"\\]|\\.)*)""#)
        let fallbackRegex = try! NSRegularExpression(
            pattern: #"L10n\.t\(\s*"(?:[^"\\]|\\.)*"\s*,\s*"((?:[^"\\]|\\.)*)""#)
        // MenuEntry(.verb, "key", "中文兜底")：菜单标题的兜底走结构体里的 L10n.t
        let menuRegex = try! NSRegularExpression(
            pattern: #"MenuEntry\(\.\w+,\s*"([^"]+)",\s*"((?:[^"\\]|\\.)*)""#)

        for dir in Self.sourceDirs {
            let base = root.appendingPathComponent(dir)
            guard let enumerator = FileManager.default.enumerator(
                at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let rel = url.path.replacingOccurrences(of: root.path + "/", with: "")
                for (offset, rawLine) in text.components(separatedBy: "\n").enumerated() {
                    let line = rawLine.trimmingCharacters(in: .whitespaces)
                    // 注释行不算；文档注释里的示例偶尔会提到 L10n
                    if line.hasPrefix("//") || line.hasPrefix("*") { continue }
                    let ns = rawLine as NSString
                    let range = NSRange(location: 0, length: ns.length)
                    guard let keyMatch = keyRegex.firstMatch(in: rawLine, range: range) else { continue }
                    let key = Self.unescape(ns.substring(with: keyMatch.range(at: 1)))
                    var fallback: String?
                    if let fallbackMatch = fallbackRegex.firstMatch(in: rawLine, range: range) {
                        fallback = Self.unescape(ns.substring(with: fallbackMatch.range(at: 1)))
                    }
                    calls.append(Call(file: rel, line: offset + 1, key: key, fallback: fallback))

                    if let menuMatch = menuRegex.firstMatch(in: rawLine, range: range) {
                        let menuKey = ns.substring(with: menuMatch.range(at: 1))
                        let menuFallback = Self.unescape(ns.substring(with: menuMatch.range(at: 2)))
                        calls.append(Call(file: rel, line: offset + 1, key: menuKey, fallback: menuFallback))
                    }
                }
            }
        }
        return calls
    }

    // MARK: - 断言

    func testTablesParse() {
        XCTAssertGreaterThan(zh.count, 300, "中文表条目太少，多半是解析失败")
        XCTAssertGreaterThan(en.count, 300, "英文表条目太少，多半是解析失败")
    }

    func testKeySetsMatch() {
        XCTAssertEqual(Set(zh.keys), Set(en.keys),
                       "两张表的 key 必须一一对应：多 \(Set(zh.keys).symmetricDifference(Set(en.keys)).sorted())")
    }

    func testPlaceholdersMatch() {
        for key in Set(zh.keys).intersection(en.keys) {
            XCTAssertEqual(Self.placeholders(zh[key] ?? ""), Self.placeholders(en[key] ?? ""),
                           "占位符不一致：\(key)")
        }
    }

    func testEnglishHasNoChinese() {
        let cjk = try! NSRegularExpression(pattern: "[\u{3400}-\u{4DBF}\u{4E00}-\u{9FFF}]")
        for (key, value) in en {
            let range = NSRange(location: 0, length: (value as NSString).length)
            XCTAssertNil(cjk.firstMatch(in: value, range: range),
                         "英文表里还有中文：\(key) = \(value)")
        }
    }

    func testEveryUsedKeyExistsInBothTables() {
        var missingZH: [String] = []
        var missingEN: [String] = []
        for call in sourceCalls() {
            if zh[call.key] == nil { missingZH.append("\(call.file):\(call.line) \(call.key)") }
            if en[call.key] == nil { missingEN.append("\(call.file):\(call.line) \(call.key)") }
        }
        XCTAssertTrue(missingZH.isEmpty, "zh-Hans 表缺这些 key：\n" + missingZH.joined(separator: "\n"))
        XCTAssertTrue(missingEN.isEmpty, "en 表缺这些 key：\n" + missingEN.joined(separator: "\n"))
    }

    func testFallbacksMatchChineseTable() {
        var mismatched: [String] = []
        for call in sourceCalls() {
            guard let fallback = call.fallback else { continue }
            guard let value = zh[call.key] else { continue }
            if fallback != value {
                mismatched.append("\(call.file):\(call.line) \(call.key)\n  兜底: \(fallback)\n  表值: \(value)")
            }
        }
        XCTAssertTrue(mismatched.isEmpty, "兜底与中文表不一致：\n" + mismatched.joined(separator: "\n"))
    }
}