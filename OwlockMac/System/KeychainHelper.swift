import Foundation
import Security

public enum KeychainHelper {
    private static let service = "com.hurbai.owlock"

    @discardableResult
    public static func saveData(_ data: Data, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrsToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attrsToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addQuery[kSecValueData as String] = data
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        // 仅对明确的旧二进制归属错误（errSecInvalidOwnerEdit）才走删除重建；
        // 遇到钥匙串锁定/用户取消授权/交互受限等瞬时错误时直接返回失败，绝不误删已有旧密码。
        guard updateStatus == errSecInvalidOwnerEdit else {
            return false
        }
        guard delete(account: account) else {
            return false
        }
        var addQuery = query
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = data
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    /// 仅检查钥匙串条目是否存在（不解密读取 kSecReturnData，避免应用启动或刷新 UI 时触发多余的钥匙串密码弹窗）
    public static func hasItem(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    public static func loadData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    public static func saveString(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        return saveData(data, account: account)
    }

    public static func loadString(account: String) -> String? {
        guard let data = loadData(account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return true
        }
        // 当条目仍归属于旧版本二进制 cdhash 分区时，SecItemDelete 会返回 errSecInvalidOwnerEdit (-25244)，
        // 通过系统 security CLI 仅按 service/account 删除旧归属条目（绝不通过命令行传递任何密码数据）。
        return deleteWithSecurityCLI(account: account)
    }

    /// 在严格 ACL 模式下完成新版二进制对钥匙串条目的归属权接管（不放宽 ACL 安全性）：
    /// macOS `login.keychain-db` 对无 Apple Team ID 的应用强制绑定创建者二进制 `cdhash` 分区；
    /// 新版在桌面亮屏阶段完成 1 次用户授权读取后，立即删除旧版 `cdhash` 归属条目并由当前新版进程通过 `SecItemAdd` 原生重写，
    /// 使条目严格归属于当前新版 `cdhash`（其他任何程序仍被系统拒绝访问），从而彻底杜绝锁屏界面后再次弹钥匙串授权窗卡死自动解锁。
    @discardableResult
    public static func reownStrictItem(account: String, data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        guard delete(account: account) else { return false }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecSuccess {
            return true
        }
        if status == errSecDuplicateItem, deleteWithSecurityCLI(account: account) {
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return saveData(data, account: account)
    }

    private static func deleteWithSecurityCLI(account: String) -> Bool {
        do {
            let status = try SubprocessRunner.runQuiet(
                "/usr/bin/security",
                arguments: ["delete-generic-password", "-s", service, "-a", account]
            )
            // 0 = 删除成功；44 = errSecItemNotFound（已不存在）
            return status == 0 || status == 44
        } catch {
            return false
        }
    }
}
