import CoreFoundation
import TGitCore
import CryptoKit
import Foundation

/// 行尾风格。
public enum LineEnding: String, Sendable, Equatable, CaseIterable {
    case lf = "\n"
    case crlf = "\r\n"
    case cr = "\r"

    public var sequence: String { rawValue }

    public var displayName: String {
        switch self {
        case .lf: return "LF"
        case .crlf: return "CRLF"
        case .cr: return "CR"
        }
    }

    /// 在原始字节里数三种行尾，取最多的那种；都没出现时按平台默认 LF。
    static func dominant(in data: Data) -> (ending: LineEnding, mixed: Bool) {
        var crlf = 0, lf = 0, cr = 0
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x0D {
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    crlf += 1
                    index += 2
                    continue
                } else {
                    cr += 1
                }
            } else if byte == 0x0A {
                lf += 1
            }
            index += 1
        }
        let kinds = [crlf, lf, cr].filter { $0 > 0 }.count
        let ending: LineEnding
        if crlf >= lf, crlf >= cr, crlf > 0 {
            ending = .crlf
        } else if cr > lf, cr > 0 {
            ending = .cr
        } else {
            ending = .lf
        }
        return (ending, kinds > 1)
    }
}

/// 文本编码信息。`bom` 保留原始字节，写回时原样加回去。
public struct TextEncodingInfo: Sendable, Equatable {
    public enum Family: String, Sendable, Equatable {
        case utf8
        case utf16LE
        case utf16BE
        case gb18030
        case latin1

        public var displayName: String {
            switch self {
            case .utf8: return "UTF-8"
            case .utf16LE: return "UTF-16 LE"
            case .utf16BE: return "UTF-16 BE"
            case .gb18030: return "GB18030"
            case .latin1: return "Latin-1"
            }
        }
    }

    public let family: Family
    public let bom: Data?

    public init(family: Family, bom: Data? = nil) {
        self.family = family
        self.bom = bom
    }

    /// Latin-1 是"任何字节都能解码"的最后兜底，用它保存会把中文等字符写成 `?`，所以禁止保存。
    public var isLossy: Bool { family == .latin1 }

    public var displayName: String { family.displayName }

    public var stringEncoding: String.Encoding {
        switch family {
        case .utf8: return .utf8
        case .utf16LE: return .utf16LittleEndian
        case .utf16BE: return .utf16BigEndian
        case .gb18030: return WorktreeFileCodec.gb18030
        case .latin1: return .isoLatin1
        }
    }
}

/// 文件身份指纹：保存前用它判断文件是否被别的程序改过。
public struct FileFingerprint: Sendable, Equatable {
    public let size: Int
    public let modificationDate: Date?
    public let sha256: String
}

/// 一份已解码的工作树文本文件。
///
/// `text` / `lines` 里的换行统一成 LF、且已去掉 BOM——缓冲区与编辑器只跟 LF 打交道，
/// 写回时再按 `lineEnding` / `encoding` 还原，避免把 CRLF 文件悄悄改成 LF。
public struct WorktreeTextFile: Sendable, Equatable {
    public let url: URL
    public let fingerprint: FileFingerprint
    public let encoding: TextEncodingInfo
    public let lineEnding: LineEnding
    public let hasTrailingNewline: Bool
    public let mixedLineEndings: Bool
    public let isBinary: Bool
    public let permissions: UInt16
    public let text: String
    public let lines: [String]

    public var isEditable: Bool { !isBinary && !encoding.isLossy }

    /// 保存后刷新指纹用（内容变了，其余元信息不变）。
    public func replacingFingerprint(_ fingerprint: FileFingerprint,
                                     text: String,
                                     lines: [String],
                                     hasTrailingNewline: Bool) -> WorktreeTextFile {
        WorktreeTextFile(url: url,
                         fingerprint: fingerprint,
                         encoding: encoding,
                         lineEnding: lineEnding,
                         hasTrailingNewline: hasTrailingNewline,
                         mixedLineEndings: mixedLineEndings,
                         isBinary: isBinary,
                         permissions: permissions,
                         text: text,
                         lines: lines)
    }
}

public enum WorktreeFileError: Error, CustomStringConvertible, Sendable {
    case binary(URL)
    case tooLarge(URL, Int)
    case unreadable(URL, String)
    case encodingUnsupported(URL)
    case externallyModified(URL)
    case unsupported(URL, String)
    case writeFailed(URL, String)

    public var description: String {
        switch self {
        case .binary(let url):
            return L10n.t("worktree.error.binary", "「%@」是二进制文件，无法进行行编辑。",
                          [url.lastPathComponent])
        case .tooLarge(let url, let limit):
            return L10n.t("worktree.error.tooLarge", "「%@」超过 %d MB，已禁用编辑。",
                          [url.lastPathComponent, limit / 1024 / 1024])
        case .unreadable(let url, let reason):
            return L10n.t("worktree.error.unreadable", "读取「%@」失败：%@",
                          [url.lastPathComponent, reason])
        case .encodingUnsupported(let url):
            return L10n.t("worktree.error.encoding",
                          "「%@」的文字编码无法安全还原，已禁用编辑。", [url.lastPathComponent])
        case .externallyModified(let url):
            return L10n.t("worktree.error.externallyModified", "「%@」已被其他程序修改。",
                          [url.lastPathComponent])
        case .unsupported(let url, let reason):
            return L10n.t("worktree.error.unsupported", "「%@」不支持编辑：%@",
                          [url.lastPathComponent, reason])
        case .writeFailed(let url, let reason):
            return L10n.t("worktree.error.writeFailed", "保存「%@」失败：%@",
                          [url.lastPathComponent, reason])
        }
    }
}

/// 工作树文本文件的读写与编码探测。
///
/// 为什么要有这一层：`git diff` 的行文本不足以重建文件——截断、BOM、编码、行尾都会丢，
/// 直接写回等于把用户的文件改坏。所以编辑一律"读原始字节 → 缓冲区 → 按原格式写回"。
public enum WorktreeFileCodec {
    /// 超过这个大小就不让编辑（一次读进内存 + 哈希，8MB 已经足够覆盖源码与日志）
    public static let defaultMaxBytes = 8 * 1024 * 1024

    /// GB18030 不在 `String.Encoding` 的静态常量里，要经 CoreFoundation 转一次。
    public static let gb18030: String.Encoding = {
        let raw = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String.Encoding(rawValue: raw)
    }()

    // MARK: - 读

    public static func read(at url: URL,
                            maxBytes: Int = defaultMaxBytes) throws -> WorktreeTextFile {
        let manager = FileManager.default
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
                .contentModificationDateKey,
            ])
        } catch {
            throw WorktreeFileError.unreadable(url, error.localizedDescription)
        }

        if values.isSymbolicLink == true {
            throw WorktreeFileError.unsupported(url, L10n.t("worktree.error.symlink", "符号链接"))
        }
        if values.isRegularFile == false {
            throw WorktreeFileError.unsupported(url, L10n.t("worktree.error.notRegularFile", "不是普通文件"))
        }
        let size = values.fileSize ?? 0
        if size > maxBytes {
            throw WorktreeFileError.tooLarge(url, maxBytes)
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw WorktreeFileError.unreadable(url, error.localizedDescription)
        }

        let encoding = detectEncoding(data)
        // UTF-16 天然含 NUL，不能按"含 0 就是二进制"判；只有无 BOM 的才做二进制检测
        let binary = encoding.bom == nil && isBinary(data)

        let body = encoding.bom.map { data.dropFirst($0.count) } ?? data[...]
        var text = ""
        if !binary, let decoded = String(data: Data(body), encoding: encoding.stringEncoding) {
            text = normalize(decoded)
        } else if !binary {
            throw WorktreeFileError.encodingUnsupported(url)
        }

        let ending = LineEnding.dominant(in: data)
        let (lines, trailing) = splitLines(text)
        let permissions = (try? manager.attributesOfItem(atPath: url.path)[.posixPermissions])
            .flatMap { $0 as? NSNumber }?.uint16Value ?? 0o644
        return WorktreeTextFile(url: url,
                                fingerprint: fingerprint(of: data, values: values),
                                encoding: encoding,
                                lineEnding: ending.ending,
                                hasTrailingNewline: trailing,
                                mixedLineEndings: ending.mixed,
                                isBinary: binary,
                                permissions: permissions,
                                text: text,
                                lines: lines)
    }

    /// 只取指纹，不解析内容（用于保存前的"是否被外部改过"检查）。
    public static func currentFingerprint(of url: URL) throws -> FileFingerprint {
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return fingerprint(of: data, values: values)
        } catch {
            throw WorktreeFileError.unreadable(url, error.localizedDescription)
        }
    }

    private static func fingerprint(of data: Data, values: URLResourceValues) -> FileFingerprint {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return FileFingerprint(size: data.count,
                               modificationDate: values.contentModificationDate,
                               sha256: hex)
    }

    // MARK: - 编码探测

    /// BOM → 二进制 → 严格 UTF-8 → GB18030 → Latin-1（有损兜底）。
    /// UTF-8 必须排在 GB18030 前面：GB18030 几乎能解出一切字节，先试它会把 UTF-8 读成乱码。
    static func detectEncoding(_ data: Data) -> TextEncodingInfo {
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return TextEncodingInfo(family: .utf8, bom: Data(bytes[0..<3]))
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return TextEncodingInfo(family: .utf16LE, bom: Data(bytes[0..<2]))
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return TextEncodingInfo(family: .utf16BE, bom: Data(bytes[0..<2]))
        }
        let body = data
        if String(data: body, encoding: .utf8) != nil {
            return TextEncodingInfo(family: .utf8, bom: nil)
        }
        if String(data: body, encoding: gb18030) != nil {
            return TextEncodingInfo(family: .gb18030, bom: nil)
        }
        return TextEncodingInfo(family: .latin1, bom: nil)
    }

    /// 前 8KB 含 NUL 即视为二进制（与 `git` 的判定口径接近）。
    static func isBinary(_ data: Data) -> Bool {
        data.prefix(8000).contains(0)
    }

    /// 把任意 blob（比如 `git show rev:path` 的输出）解成统一 LF 的文本。
    /// 二进制或解不出来时返回空串 + `isBinary = true`。
    public static func decodeText(_ data: Data) -> (text: String, isBinary: Bool) {
        let encoding = detectEncoding(data)
        guard !(encoding.bom == nil && isBinary(data)) else { return ("", true) }
        let body = encoding.bom.map { data.dropFirst($0.count) } ?? data[...]
        guard let decoded = String(data: Data(body), encoding: encoding.stringEncoding) else {
            return ("", true)
        }
        return (normalize(decoded), false)
    }

    /// 统一成 LF，供缓冲区使用。
    ///
    /// 注意不能用 `text.contains("\r")` 判断：Swift 把 CRLF 当成**一个** Character，
    /// 于是 `"a\r\n"` 里"找不到" `"\r"`，守卫会直接把原文返回（这里踩过一次）。
    static func normalize(_ text: String) -> String {
        guard text.unicodeScalars.contains("\r") else { return text }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: - 切分 / 拼装

    /// 按 LF 切行，并报告原文是否以换行结尾（末尾换行不能丢，否则整文件会变成"最后一行有改动"）。
    public static func splitLines(_ text: String) -> (lines: [String], trailingNewline: Bool) {
        guard !text.isEmpty else { return ([], false) }
        var lines = text.components(separatedBy: "\n")
        var trailing = false
        if lines.last == "" {
            lines.removeLast()
            trailing = true
        }
        return (lines, trailing)
    }

    public static func encode(lines: [String],
                              lineEnding: LineEnding,
                              hasTrailingNewline: Bool,
                              encoding: TextEncodingInfo,
                              url: URL = URL(fileURLWithPath: "")) throws -> Data {
        guard !encoding.isLossy else {
            throw WorktreeFileError.encodingUnsupported(url)
        }
        var text = lines.joined(separator: "\n")
        if hasTrailingNewline, !lines.isEmpty { text += "\n" }
        if lineEnding != .lf {
            text = text.replacingOccurrences(of: "\n", with: lineEnding.sequence)
        }
        guard let body = text.data(using: encoding.stringEncoding, allowLossyConversion: false) else {
            throw WorktreeFileError.encodingUnsupported(url)
        }
        if let bom = encoding.bom { return bom + body }
        return body
    }

    // MARK: - 写

    /// 按原编码 / 行尾 / 权限写回，并返回刷新过指纹的新快照。
    ///
    /// - Parameter force: 跳过"被外部修改"检查（用户在冲突提示里选了覆盖）。
    @discardableResult
    /// 写回工作树文件。
    /// - Parameter backup: 覆盖前把原文件复制成 `xxx.bak`（对应 TortoiseGitMerge 的
    ///   “Backup original file”）。只在文件确实存在且内容会变时才备份。
    public static func write(_ file: WorktreeTextFile,
                             lines: [String],
                             hasTrailingNewline: Bool? = nil,
                             force: Bool = false,
                             backup: Bool = false) throws -> WorktreeTextFile {
        guard !file.encoding.isLossy else {
            throw WorktreeFileError.encodingUnsupported(file.url)
        }

        if !force {
            let current = try? currentFingerprint(of: file.url)
            if let current, current != file.fingerprint {
                throw WorktreeFileError.externallyModified(file.url)
            }
        }

        let trailing = hasTrailingNewline ?? file.hasTrailingNewline
        let data: Data
        do {
            data = try encode(lines: lines,
                              lineEnding: file.lineEnding,
                              hasTrailingNewline: trailing,
                              encoding: file.encoding,
                              url: file.url)
        } catch {
            throw WorktreeFileError.writeFailed(file.url, error.localizedDescription)
        }

        do {
            // 备份必须在覆盖前做：`.atomic` 写入会直接换掉 inode
            if backup {
                let backupURL = file.url.appendingPathExtension("bak")
                try? FileManager.default.removeItem(at: backupURL)
                if FileManager.default.fileExists(atPath: file.url.path) {
                    try FileManager.default.copyItem(at: file.url, to: backupURL)
                }
            }
            try data.write(to: file.url, options: [.atomic])
            // `.atomic` 走"临时文件 + rename"，会换掉 inode，权限位会退回默认值
            if file.permissions != 0 {
                try? FileManager.default.setAttributes([.posixPermissions: file.permissions],
                                                       ofItemAtPath: file.url.path)
            }
        } catch {
            throw WorktreeFileError.writeFailed(file.url, error.localizedDescription)
        }

        let text = normalize(lines.joined(separator: "\n") + (trailing && !lines.isEmpty ? "\n" : ""))
        let fingerprint = (try? currentFingerprint(of: file.url))
            ?? FileFingerprint(size: data.count, modificationDate: nil, sha256: "")
        return file.replacingFingerprint(fingerprint,
                                         text: text,
                                         lines: lines,
                                         hasTrailingNewline: trailing)
    }
}
