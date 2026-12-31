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
        if updateStatus != errSecItemNotFound {
            delete(account: account)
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
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// 严格 ACL 钥匙串接力交接（零放宽安全性 + 零密码弹窗）：
    /// 在应用内自更新完成新版签名后、原子替换退出前，由当前已获授权的旧版进程将钥匙串条目的严格访问控制列表
    /// 仅授权给 `[当前旧版, 刚验签通过的新版 stagedAppURL]`（其他任何程序包括同 Bundle ID 伪造程序均被系统拒绝），
    /// 并同步授予新版 `kSecACLAuthorizationChangeACL` 权限以支持无限代无缝接力，彻底消除更新后的钥匙串弹窗。
    @discardableResult
    public static func handoffStrictAccess(account: String, toAppAt nextAppURL: URL) -> Bool {
        guard hasItem(account: account) else { return true }
        guard let secretData = loadData(account: account), !secretData.isEmpty else {
            return false
        }

        var selfApp: SecTrustedApplication?
        var nextApp: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &selfApp) == errSecSuccess,
              let trustedSelf = selfApp,
              SecTrustedApplicationCreateFromPath(nextAppURL.path, &nextApp) == errSecSuccess,
              let trustedNext = nextApp else {
            return false
        }

        let trustedList = [trustedSelf, trustedNext] as CFArray
        var accessRef: SecAccess?
        guard SecAccessCreate("Owlock" as CFString, trustedList, &accessRef) == errSecSuccess,
              let access = accessRef else {
            return false
        }

        // 同时授予新版修改/删除 ACL 权限，使新版在未来下一次升级时同样能无缝交接给下下版
        if let changeACLs = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationChangeACL) as? [SecACL] {
            for acl in changeACLs {
                _ = SecACLSetContents(acl, trustedList, "Owlock" as CFString, SecKeychainPromptSelector(rawValue: 0))
            }
        }

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        guard SecItemDelete(deleteQuery as CFDictionary) == errSecSuccess else {
            return false
        }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: secretData,
            kSecAttrAccess as String: access
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecSuccess {
            return true
        }
        // 极端兜底：若带自定义 ACL 写回失败，立刻回退普通写回，确保绝不丢失用户已保存的开机密码
        return saveData(secretData, account: account)
    }
}
