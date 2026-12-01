import CryptoKit
import Foundation
import Security

/// 用 HMAC-SHA256 给自定义 URL 签名。
///
/// 为什么要签名：`tortoisegit://` 这个 scheme 对系统上任何 App 开放，
/// 恶意程序可以构造 `tortoisegit://removerepo?root=/Users/you/work` 骗我们删仓库注册。
public struct LinkSigner: Sendable {
    private let key: SymmetricKey

    public init(key: Data) {
        self.key = SymmetricKey(data: key)
    }

    /// 从共享通道读取密钥；不存在则生成 32 字节随机密钥并落盘（0600）。
    public static func loadOrCreate(in channel: SharedChannel) -> LinkSigner? {
        let fm = FileManager.default
        if let data = channel.readData(channel.linkKeyFile), data.count == 32 {
            return LinkSigner(key: data)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let data = Data(bytes)
        do {
            try channel.writeData(data, to: channel.linkKeyFile)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: channel.linkKeyFile.path)
            return LinkSigner(key: data)
        } catch {
            return nil
        }
    }

    /// 只读载入，不创建。扩展侧使用。
    public static func load(in channel: SharedChannel) -> LinkSigner? {
        guard let data = channel.readData(channel.linkKeyFile), data.count == 32 else { return nil }
        return LinkSigner(key: data)
    }

    public func signature(for payload: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public func verify(payload: String, signature: String, timestamp: Int,
                       now: Date = Date(), tolerance: TimeInterval = 60) -> Bool {
        // 时效窗口，防重放
        let delta = abs(now.timeIntervalSince1970 - TimeInterval(timestamp))
        guard delta <= tolerance else { return false }

        let expected = self.signature(for: payload)
        // 定长比较，避免时序侧信道
        guard expected.utf8.count == signature.utf8.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(expected.utf8, signature.utf8) { diff |= a ^ b }
        return diff == 0
    }
}
