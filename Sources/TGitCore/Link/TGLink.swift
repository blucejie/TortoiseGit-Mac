import Foundation

/// `tortoisegit://<verb>?root=..&path=..&ts=..&sig=..`
///
/// 这是扩展唤起主 App 的唯一动作通道。不用 NSXPC 的理由：
/// 主 App 未启动时 XPC 连接必然失败，要救就得常驻 LaunchAgent，成本远大于收益。
public struct TGLink: Sendable {
    public var verb: TGVerb
    public var root: URL?
    public var paths: [URL]
    public var timestamp: Int
    public var signature: String?

    public init(verb: TGVerb, root: URL? = nil, paths: [URL] = [], timestamp: Int = Int(Date().timeIntervalSince1970), signature: String? = nil) {
        self.verb = verb
        self.root = root
        self.paths = paths
        self.timestamp = timestamp
        self.signature = signature
    }

    /// 签名载荷：动词 | 根目录 | 排序后的路径 | 时间戳
    /// 路径必须排序，否则同一批选中项顺序不同会签名不一致。
    public func canonicalPayload() -> String {
        let pathList = paths
            .map { $0.standardizedFileURL.path }
            .sorted()
            .joined(separator: "\u{1F}")
        return [verb.rawValue, root?.standardizedFileURL.path ?? "", pathList, String(timestamp)]
            .joined(separator: "\u{1E}")
    }

    public func signed(with signer: LinkSigner) -> TGLink {
        var copy = self
        copy.signature = signer.signature(for: canonicalPayload())
        return copy
    }

    public func url() -> URL? {
        var components = URLComponents()
        components.scheme = SharedChannel.urlScheme
        components.host = verb.rawValue

        var items: [URLQueryItem] = []
        if let root { items.append(URLQueryItem(name: "root", value: root.standardizedFileURL.path)) }
        for path in paths {
            items.append(URLQueryItem(name: "path", value: path.standardizedFileURL.path))
        }
        items.append(URLQueryItem(name: "ts", value: String(timestamp)))
        if let signature { items.append(URLQueryItem(name: "sig", value: signature)) }
        components.queryItems = items

        return components.url
    }

    public static func parse(_ url: URL) -> TGLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == SharedChannel.urlScheme,
              let host = components.host,
              let verb = TGVerb(rawValue: host) else { return nil }

        let items = components.queryItems ?? []
        let root = items.first { $0.name == "root" }.flatMap { $0.value }.map { URL(fileURLWithPath: $0) }
        let paths = items.filter { $0.name == "path" }.compactMap { $0.value }.map { URL(fileURLWithPath: $0) }
        let ts = items.first { $0.name == "ts" }.flatMap { $0.value }.flatMap { Int($0) } ?? 0
        let sig = items.first { $0.name == "sig" }.flatMap { $0.value }

        return TGLink(verb: verb, root: root, paths: paths, timestamp: ts, signature: sig)
    }
}
