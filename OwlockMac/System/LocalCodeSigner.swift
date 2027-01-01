import Foundation
import Security

/// 本机 20 年有效期自签名代码签名管理器：
/// - 在 `~/Library/Application Support/Owlock/signer.keychain-db` 维护独立签名钥匙串并配置 `codesign:` 分区免密码弹窗；
/// - 临时加入用户钥匙串搜索列表并在结束时还原，兼容 macOS 14/15（含 Intel 机型）下 `codesign --keychain` 行为；
/// - 提供当前应用包 CDHash 指纹与 Ad-hoc 签名状态检测。
enum LocalCodeSigner {
    static let localSignerName = "Owlock Local Signer"

    struct LocalSignerIdentity: Sendable, Equatable {
        let sha1: String
        /// 非 nil 表示位于 Owlock 独立签名钥匙串（已配置 codesign 分区免弹窗）；nil 表示兼容旧版登录钥匙串
        let keychainPath: String?
    }

    private static var dedicatedSignerDirURL: URL {
        URL(
            fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/Owlock"),
            isDirectory: true
        )
    }

    private static var dedicatedKeychainPath: String {
        dedicatedSignerDirURL.appendingPathComponent("signer.keychain-db").path
    }

    private static var dedicatedKeychainPassPath: String {
        dedicatedSignerDirURL.appendingPathComponent(".signer_kc_pass").path
    }

    /// 解锁 Owlock 专属签名钥匙串（若存在），成功返回钥匙串路径
    private static func unlockDedicatedKeychainIfPresent() -> String? {
        let fm = FileManager.default
        let kcPath = dedicatedKeychainPath
        let passPath = dedicatedKeychainPassPath
        guard fm.fileExists(atPath: kcPath),
              let rawPass = try? String(contentsOfFile: passPath, encoding: .utf8) else {
            return nil
        }
        let pass = rawPass.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pass.isEmpty else { return nil }
        guard let res = try? SubprocessRunner.run("/usr/bin/security", arguments: ["unlock-keychain", "-p", pass, kcPath]),
              res.status == 0 else {
            return nil
        }
        return kcPath
    }

    /// 返回已受系统信任的本机签名身份（优先独立签名钥匙串，其次兼容旧版登录钥匙串）
    static func findTrustedLocalSignerIdentity() -> LocalSignerIdentity? {
        if let kcPath = unlockDedicatedKeychainIfPresent(),
           let sha1 = findValidSignerSHA1(keychainPath: kcPath) {
            return LocalSignerIdentity(sha1: sha1, keychainPath: kcPath)
        }
        if let sha1 = findValidSignerSHA1(keychainPath: nil) {
            return LocalSignerIdentity(sha1: sha1, keychainPath: nil)
        }
        return nil
    }

    private static func findValidSignerSHA1(keychainPath: String? = nil) -> String? {
        var args = ["find-identity", "-v", "-p", "codesigning"]
        if let keychainPath {
            args.append(keychainPath)
        }
        guard let result = try? SubprocessRunner.run("/usr/bin/security", arguments: args),
              result.status == 0 else {
            return nil
        }
        for line in result.stdout.components(separatedBy: .newlines) {
            guard line.contains("\"\(localSignerName)\"") else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if tokens.count >= 2 {
                let candidate = String(tokens[1])
                if candidate.count == 40, candidate.allSatisfy({ $0.isHexDigit }) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// 直接在当前图形界面进程调用 Security.framework 原生 API 写入系统管理员代码签名信任（/Library/Security/Trust Settings/Admin.plist），
    /// 彻底规避 osascript 非交互子进程触发 `no user interaction was possible` 报错，且仅需首次授权一次（原生 Touch ID / 管理员密码框）。
    private static func trustCertificateForCodeSigning(_ cert: SecCertificate) throws {
        guard let policy = SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil) else {
            throw UpdateError.trustPolicyCreationFailed
        }
        let trustSettings: [[String: Any]] = [[
            kSecTrustSettingsPolicy as String: policy,
            kSecTrustSettingsResult as String: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)
        ]]
        let status = SecTrustSettingsSetTrustSettings(cert, .admin, trustSettings as CFTypeRef)
        guard status == errSecSuccess else {
            if status == errSecUserCanceled || status == -60006 {
                throw UpdateError.trustAuthorizationCancelled
            }
            let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            throw UpdateError.trustAuthorizationFailed(detail)
        }
    }

    /// 自动创建并信任本机 20 年有效期代码签名证书（若尚未存在），存入 Owlock 专属签名钥匙串并自动配置
    /// `set-key-partition-list -S apple-tool:,apple:,codesign:`，彻底免除后续 `codesign` 访问私钥时的钥匙串密码弹窗；
    /// 同时通过原生 `SecTrustSettingsSetTrustSettings(..., .admin, ...)` 设为系统信任（`anchor trusted = 0`），
    /// 确保 root `tccd`（辅助功能）、蓝牙权限与钥匙串开机密码在后续历次更新中 100% 持久保留。
    @discardableResult
    static func ensureLocalSignerIdentity(forceRecreate: Bool = false) throws -> LocalSignerIdentity {
        if !forceRecreate, let existing = findTrustedLocalSignerIdentity() {
            return existing
        }

        let fm = FileManager.default
        let dirURL = dedicatedSignerDirURL
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let kcPath = dedicatedKeychainPath
        let passPath = dedicatedKeychainPassPath
        try? fm.removeItem(atPath: kcPath)
        try? fm.removeItem(atPath: passPath)

        let kcPass = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try kcPass.write(toFile: passPath, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passPath)

        let cleanupDedicatedKeychain = {
            try? fm.removeItem(atPath: kcPath)
            try? fm.removeItem(atPath: passPath)
        }

        let createKC = try SubprocessRunner.run("/usr/bin/security", arguments: ["create-keychain", "-p", kcPass, kcPath])
        guard createKC.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.createKeychainFailed(createKC.stderr)
        }
        _ = try? SubprocessRunner.run("/usr/bin/security", arguments: ["set-keychain-settings", kcPath])
        let unlockKC = try SubprocessRunner.run("/usr/bin/security", arguments: ["unlock-keychain", "-p", kcPass, kcPath])
        guard unlockKC.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.unlockKeychainFailed(unlockKC.stderr)
        }

        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("OwlockSigner-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let cfgURL = tmpDir.appendingPathComponent("openssl.cnf")
        let keyURL = tmpDir.appendingPathComponent("OwlockLocalSigner.key")
        let certURL = tmpDir.appendingPathComponent("OwlockLocalSigner.crt")
        let derURL = tmpDir.appendingPathComponent("OwlockLocalSigner.der")
        let p12URL = tmpDir.appendingPathComponent("OwlockLocalSigner.p12")

        let opensslConfig = """
        [ req ]
        default_bits       = 2048
        distinguished_name = req_dn
        x509_extensions    = v3_codesign
        prompt             = no

        [ req_dn ]
        CN = \(localSignerName)
        O  = Owlock Local Signing

        [ v3_codesign ]
        basicConstraints       = critical, CA:FALSE
        keyUsage               = critical, digitalSignature
        extendedKeyUsage       = critical, codeSigning
        subjectKeyIdentifier   = hash
        authorityKeyIdentifier = keyid:always
        """
        try opensslConfig.write(to: cfgURL, atomically: true, encoding: .utf8)

        let gen = try SubprocessRunner.run("/usr/bin/openssl", arguments: [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-days", "7300",
            "-config", cfgURL.path
        ])
        guard gen.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.generateCertificateFailed(gen.stderr)
        }

        let derConvert = try SubprocessRunner.run("/usr/bin/openssl", arguments: [
            "x509", "-in", certURL.path, "-outform", "der", "-out", derURL.path
        ])
        guard derConvert.status == 0,
              let derData = try? Data(contentsOf: derURL),
              let secCert = SecCertificateCreateWithData(nil, derData as CFData) else {
            cleanupDedicatedKeychain()
            throw UpdateError.parseCertificateFailed
        }

        let p12Pass = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let exportP12 = try SubprocessRunner.run("/usr/bin/openssl", arguments: [
            "pkcs12", "-export",
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-out", p12URL.path,
            "-name", localSignerName,
            "-passout", "pass:\(p12Pass)"
        ])
        guard exportP12.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.exportCertificateFailed(exportP12.stderr)
        }

        let importRes = try SubprocessRunner.run("/usr/bin/security", arguments: [
            "import", p12URL.path,
            "-k", kcPath,
            "-P", p12Pass,
            "-T", "/usr/bin/codesign",
            "-T", "/usr/bin/security"
        ])
        guard importRes.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.importCertificateFailed(importRes.stderr)
        }

        // 核心：设置私钥分区列表，彻底消除 codesign 访问私钥时的登录钥匙串密码弹窗
        let partRes = try SubprocessRunner.run("/usr/bin/security", arguments: [
            "set-key-partition-list",
            "-S", "apple-tool:,apple:,codesign:",
            "-s",
            "-k", kcPass,
            kcPath
        ])
        guard partRes.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.configureKeychainPartitionFailed(partRes.stderr)
        }

        do {
            try trustCertificateForCodeSigning(secCert)
        } catch {
            cleanupDedicatedKeychain()
            throw error
        }

        guard let newIdentity = findTrustedLocalSignerIdentity() else {
            cleanupDedicatedKeychain()
            throw UpdateError.certificateNotEffectiveYet
        }
        return newIdentity
    }

    /// 临时将独立签名钥匙串加入用户钥匙串搜索列表并在结束时还原：
    /// 修复 macOS 14/15（尤其是 Intel 机型）上 `codesign --keychain <customPath>` 报错
    /// `The specified item could not be found in the keychain` 的系统缺陷，同时不污染用户「钥匙串访问」侧栏。
    static func withKeychainInUserSearchList<T>(_ keychainPath: String?, _ body: () throws -> T) throws -> T {
        guard let keychainPath, !keychainPath.isEmpty else {
            return try body()
        }
        let listRes = try? SubprocessRunner.run("/usr/bin/security", arguments: ["list-keychains", "-d", "user"])
        let existing: [String] = (listRes?.status == 0 ? listRes?.stdout : nil)?
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\""))) }
            .filter { !$0.isEmpty } ?? []

        let alreadyListed = existing.contains(keychainPath)
        if !alreadyListed && !existing.isEmpty {
            _ = try? SubprocessRunner.run("/usr/bin/security", arguments: ["list-keychains", "-d", "user", "-s"] + existing + [keychainPath])
        }
        defer {
            if !alreadyListed && !existing.isEmpty {
                _ = try? SubprocessRunner.run("/usr/bin/security", arguments: ["list-keychains", "-d", "user", "-s"] + existing)
            }
        }
        return try body()
    }

    static func resignAppBundle(at appURL: URL, identity: String, keychainPath: String? = nil) throws {
        _ = try? SubprocessRunner.run("/usr/bin/xattr", arguments: ["-cr", appURL.path])

        // 若使用独立签名钥匙串，在签名瞬间再次确保其已解锁，避免休眠或系统自动锁定后 codesign 找不到私钥
        if let keychainPath, keychainPath == dedicatedKeychainPath {
            _ = unlockDedicatedKeychainIfPresent()
        }

        let tmpEnt = FileManager.default.temporaryDirectory
            .appendingPathComponent("owlock-ent-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: tmpEnt) }

        let extracted = try? SubprocessRunner.run("/usr/bin/codesign", arguments: ["-d", "--entitlements", "-", "--xml", appURL.path])
        let entitlementsXML: String
        if let extracted, extracted.status == 0, extracted.stdout.contains("<plist") {
            entitlementsXML = extracted.stdout
        } else {
            entitlementsXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>com.apple.security.app-sandbox</key>
                <false/>
            </dict>
            </plist>
            """
        }
        try entitlementsXML.write(to: tmpEnt, atomically: true, encoding: .utf8)

        let sign: SubprocessResult = try withKeychainInUserSearchList(keychainPath) {
            var signArgs = [
                "--force", "--deep",
                "--options", "runtime",
                "--timestamp=none",
                "--entitlements", tmpEnt.path
            ]
            if let keychainPath {
                signArgs += ["--keychain", keychainPath]
            }
            signArgs += ["--sign", identity, appURL.path]

            let primary = try SubprocessRunner.run("/usr/bin/codesign", arguments: signArgs)
            if primary.status == 0 {
                return primary
            }
            // 兼容部分 macOS 版本：若按 40 位 SHA-1 失败但位于独立签名钥匙串中，尝试按证书名称再签一次
            if let keychainPath,
               primary.stderr.lowercased().contains("could not be found in the keychain") {
                let retryArgs = [
                    "--force", "--deep",
                    "--options", "runtime",
                    "--timestamp=none",
                    "--entitlements", tmpEnt.path,
                    "--keychain", keychainPath,
                    "--sign", localSignerName,
                    appURL.path
                ]
                let retry = try SubprocessRunner.run("/usr/bin/codesign", arguments: retryArgs)
                if retry.status == 0 {
                    return retry
                }
            }
            return primary
        }
        guard sign.status == 0 else {
            throw UpdateError.codesignFailed(sign.stderr)
        }

        let verify = try SubprocessRunner.run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", appURL.path])
        guard verify.status == 0 else {
            throw UpdateError.codesignVerifyFailed(verify.stderr)
        }
    }

    static func isKeychainItemNotFoundError(_ error: Error) -> Bool {
        if case UpdateError.codesignFailed(let detail) = error {
            let lower = detail.lowercased()
            return lower.contains("could not be found in the keychain") || lower.contains("errsecitemnotfound")
        }
        let lower = error.localizedDescription.lowercased()
        return lower.contains("could not be found in the keychain") || lower.contains("errsecitemnotfound")
    }

    /// 确保本机签名身份就绪并对指定应用包重签；若旧版/Intel macOS 上钥匙串条目丢失或损坏（`errSecItemNotFound`），
    /// 自动重建本机签名钥匙串并重试一次。
    @discardableResult
    static func ensureIdentityAndResignAppBundle(at appURL: URL) throws -> LocalSignerIdentity {
        let signer = try ensureLocalSignerIdentity()
        do {
            try resignAppBundle(at: appURL, identity: signer.sha1, keychainPath: signer.keychainPath)
            return signer
        } catch {
            guard isKeychainItemNotFoundError(error) else {
                throw error
            }
            let rebuilt = try ensureLocalSignerIdentity(forceRecreate: true)
            try resignAppBundle(at: appURL, identity: rebuilt.sha1, keychainPath: rebuilt.keychainPath)
            return rebuilt
        }
    }

    /// 返回当前应用包的二进制 CDHash 十六进制指纹（用于检测版本更新/重签后的二进制变更，及时在桌面完成钥匙串预热授权，避免锁屏后首次读钥匙串被系统弹窗卡住）
    static func currentBundleCDHash(_ bundleURL: URL = Bundle.main.bundleURL) -> String {
        var staticCode: SecStaticCode?
        if SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
           let code = staticCode {
            var infoRef: CFDictionary?
            if SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
               let info = infoRef as? [String: Any],
               let uniqueData = info[kSecCodeInfoUnique as String] as? Data,
               !uniqueData.isEmpty {
                return uniqueData.map { String(format: "%02x", $0) }.joined()
            }
        }
        let targetBundle = Bundle(url: bundleURL) ?? Bundle.main
        let ver = (targetBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        let build = (targetBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        return "\(ver)_\(build)"
    }

    /// 检测指定应用包是否为临时 Ad-hoc 签名（例如刚从 .dmg 拖入 Applications 尚未用本机证书转正）
    static func isBundleAdHocSigned(_ bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any] else {
            return false
        }
        if let flagsNum = info[kSecCodeInfoFlags as String] as? NSNumber {
            if (flagsNum.uint32Value & SecCodeSignatureFlags.adhoc.rawValue) != 0 {
                return true
            }
        }
        let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate]
        return (certs == nil || certs?.isEmpty == true)
    }
}
