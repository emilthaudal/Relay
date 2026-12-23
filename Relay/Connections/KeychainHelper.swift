//
//  KeychainHelper.swift
//  Relay
//

import Foundation
@preconcurrency import Security

enum KeychainHelper {

    @preconcurrency
    static func set(_ value: String, forKey key: String) {
        let data = Data(value.utf8)
        delete(forKey: key)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "emtb.Relay",
            kSecAttrAccount: key,
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    /// Items saved by earlier versions can only be read while the phone is unlocked, which
    /// background sync can't count on. Does nothing to items that are already updated.
    static func allowReadingWhileLocked() {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "emtb.Relay"
        ]
        let update: [CFString: Any] = [kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock]
        SecItemUpdate(query as CFDictionary, update as CFDictionary)
    }

    @preconcurrency
    static func get(forKey key: String) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "emtb.Relay",
            kSecAttrAccount: key,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @preconcurrency
    static func delete(forKey key: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "emtb.Relay",
            kSecAttrAccount: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}
