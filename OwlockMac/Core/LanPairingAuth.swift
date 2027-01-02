import Foundation
import CryptoKit
import Security

/// 同局域网已配对可信 Mac 记录（含 256-bit 长期共享密钥，首次通过 6 位配对码 + X25519 协商生成）。
struct LanPairedPeer: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var hostName: String
    let sharedKeyBase64: String
    let pairedAt: Date

    var symmetricKey: SymmetricKey? {
        guard let raw = Data(base64Encoded: sharedKeyBase64), raw.count == 32 else { return nil }
        return SymmetricKey(data: raw)
    }
}

/// 已配对局域网 Mac 持久化存储（独立 `0600` 权限 JSON 文件，位于 `~/Library/Application Support/Owlock/`，
/// 避免在无付费 Apple 开发者账号时于每次版本更新后触发额外的系统钥匙串弹窗）。
final class LanPairingStore {
    let fileURL: URL

    init(directory: URL? = nil) {
        let baseDir: URL
        if let directory {
            baseDir = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            baseDir = appSupport.appendingPathComponent("Owlock", isDirectory: true)
        }
        self.fileURL = baseDir.appendingPathComponent("lan_paired_peers.json")
    }

    func loadAll() -> [String: LanPairedPeer] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([LanPairedPeer].self, from: data) else {
            return [:]
        }
        var dict: [String: LanPairedPeer] = [:]
        for peer in list where !peer.id.isEmpty && peer.symmetricKey != nil {
            dict[peer.id] = peer
        }
        return dict
    }

    @discardableResult
    func saveAll(_ peers: [String: LanPairedPeer]) -> Bool {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let sorted = peers.values.sorted { $0.pairedAt < $1.pairedAt }
        guard let data = try? JSONEncoder().encode(sorted) else { return false }
        do {
            try data.write(to: fileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }
}

/// 纯 CryptoKit 实现的局域网一次性 6 位配对码（X25519 + HKDF-SHA256 + 双向 HMAC 确认）
/// 与日常连接双向挑战-应答 HMAC-SHA256 + 递增序号防重放工具。
enum LanPairingCrypto {
    struct PairingDerivedKeys {
        let longTermKeyData: Data
        let confirmKey: SymmetricKey
    }

    /// 规范化用户输入的配对码（仅保留 ASCII 数字，允许输入空格或横线）。
    static func normalizeCode(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { $0.value >= 0x30 && $0.value <= 0x39 }.map(Character.init))
    }

    /// 生成密码学安全的 6 位数字配对码（`000000`–`999999`）。
    static func generateSixDigitCode() -> String {
        var value: UInt32 = 0
        let status = SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &value)
        if status != errSecSuccess {
            value = UInt32.random(in: 0..<1_000_000)
        }
        return String(format: "%06u", value % 1_000_000)
    }

    /// 生成密码学安全随机字节（用于连接挑战与配对 Nonce）。
    static func randomNonce(byteCount: Int = 16) -> Data {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for i in 0..<byteCount {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    // MARK: - One-Time Pairing (X25519 + 6-Digit Code Confirmation)

    static func derivePairingKeys(
        sharedSecret: SharedSecret,
        pairingCode: String,
        joinerNonce: Data,
        hostNonce: Data
    ) -> PairingDerivedKeys {
        let code = normalizeCode(pairingCode)
        var salt = Data("owlock-pair-v1:\(code):".utf8)
        salt.append(joinerNonce)
        salt.append(hostNonce)

        let longTermSym = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("owlock-longterm-v1".utf8),
            outputByteCount: 32
        )
        let longTermData = longTermSym.withUnsafeBytes { Data($0) }
        let confirmKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("owlock-confirm-v1".utf8),
            outputByteCount: 32
        )
        return PairingDerivedKeys(longTermKeyData: longTermData, confirmKey: confirmKey)
    }

    private static func pairingProofMessage(
        role: String,
        hostId: String,
        joinerId: String,
        hostPublicKey: Data,
        joinerPublicKey: Data
    ) -> Data {
        var msg = Data("owlock-proof-v1|\(role)|\(hostId)|\(joinerId)|".utf8)
        msg.append(hostPublicKey)
        msg.append(joinerPublicKey)
        return msg
    }

    static func computePairingProof(
        role: String,
        hostId: String,
        joinerId: String,
        hostPublicKey: Data,
        joinerPublicKey: Data,
        confirmKey: SymmetricKey
    ) -> Data {
        let msg = pairingProofMessage(
            role: role,
            hostId: hostId,
            joinerId: joinerId,
            hostPublicKey: hostPublicKey,
            joinerPublicKey: joinerPublicKey
        )
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: confirmKey))
    }

    static func verifyPairingProof(
        _ proof: Data,
        role: String,
        hostId: String,
        joinerId: String,
        hostPublicKey: Data,
        joinerPublicKey: Data,
        confirmKey: SymmetricKey
    ) -> Bool {
        guard proof.count == 32 else { return false }
        let msg = pairingProofMessage(
            role: role,
            hostId: hostId,
            joinerId: joinerId,
            hostPublicKey: hostPublicKey,
            joinerPublicKey: joinerPublicKey
        )
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: msg, using: confirmKey)
    }

    // MARK: - Per-Connection Session Auth & Frame HMAC

    static func deriveSessionKey(
        longTermKey: SymmetricKey,
        serverNonce: Data,
        clientNonce: Data,
        serverId: String,
        clientId: String
    ) -> SymmetricKey {
        var salt = Data()
        salt.append(serverNonce)
        salt.append(clientNonce)
        let info = Data("owlock-lan-session-v3|\(serverId)|\(clientId)".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: longTermKey,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    static func subscribeMAC(
        sessionKey: SymmetricKey,
        clientId: String,
        serverId: String,
        sortedKeys: [String]
    ) -> String {
        let msg = Data("sub|\(clientId)|\(serverId)|\(sortedKeys.joined(separator: ","))".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: sessionKey)).base64EncodedString()
    }

    static func verifySubscribeMAC(
        _ macBase64: String,
        sessionKey: SymmetricKey,
        clientId: String,
        serverId: String,
        sortedKeys: [String]
    ) -> Bool {
        guard let mac = Data(base64Encoded: macBase64), mac.count == 32 else { return false }
        let msg = Data("sub|\(clientId)|\(serverId)|\(sortedKeys.joined(separator: ","))".utf8)
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: msg, using: sessionKey)
    }

    static func authOKMAC(
        sessionKey: SymmetricKey,
        serverId: String,
        clientId: String
    ) -> String {
        let msg = Data("ok|\(serverId)|\(clientId)".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: sessionKey)).base64EncodedString()
    }

    static func verifyAuthOKMAC(
        _ macBase64: String,
        sessionKey: SymmetricKey,
        serverId: String,
        clientId: String
    ) -> Bool {
        guard let mac = Data(base64Encoded: macBase64), mac.count == 32 else { return false }
        let msg = Data("ok|\(serverId)|\(clientId)".utf8)
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: msg, using: sessionKey)
    }

    static func frameMAC(
        sessionKey: SymmetricKey,
        direction: String,
        seq: UInt64,
        type: String,
        fp: String,
        rssi: Int?
    ) -> String {
        let rssiStr = rssi.map(String.init) ?? ""
        let msg = Data("\(direction)|\(seq)|\(type)|\(fp)|\(rssiStr)".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: sessionKey)).base64EncodedString()
    }

    static func verifyFrameMAC(
        _ macBase64: String,
        sessionKey: SymmetricKey,
        direction: String,
        seq: UInt64,
        type: String,
        fp: String,
        rssi: Int?
    ) -> Bool {
        guard let mac = Data(base64Encoded: macBase64), mac.count == 32 else { return false }
        let rssiStr = rssi.map(String.init) ?? ""
        let msg = Data("\(direction)|\(seq)|\(type)|\(fp)|\(rssiStr)".utf8)
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: msg, using: sessionKey)
    }
}
