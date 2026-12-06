// KeychainHelper.swift
//
// Minimal Keychain wrapper for the user's own TMDB API key.
// The key is typed into Settings by the user and stored here on device.
// It is never hard-coded, never written to a file, and never committed.

import Foundation
import Security

enum KeychainHelper {
    private static let service = "com.codercooke.iptv-ios"
    private static let tmdbAccount = "tmdb-api-key"

    /// The saved TMDB key, if the user has entered one.
    static var tmdbAPIKey: String? {
        get {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: tmdbAccount,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            guard status == errSecSuccess,
                  let data = item as? Data,
                  let key = String(data: data, encoding: .utf8),
                  !key.isEmpty
            else { return nil }
            return key
        }
        set {
            if let newValue, !newValue.isEmpty {
                let data = Data(newValue.utf8)
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: tmdbAccount,
                ]
                let attributes: [String: Any] = [kSecValueData as String: data]
                let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
                if status == errSecItemNotFound {
                    var addQuery = query
                    addQuery[kSecValueData as String] = data
                    SecItemAdd(addQuery as CFDictionary, nil)
                }
            } else {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: tmdbAccount,
                ]
                SecItemDelete(query as CFDictionary)
            }
        }
    }

    /// Last 4 characters of the saved key, for display only.
    /// The full key is never shown on screen.
    static var tmdbAPIKeyLastFour: String? {
        guard let key = tmdbAPIKey else { return nil }
        return String(key.suffix(4))
    }
}
