// KeychainHelper.swift
//
// Minimal Keychain wrapper for the user's own secrets: the TMDB API
// key, and one secret per authenticated playlist (its password for
// Basic auth, or its bearer token). A secret is typed into Settings
// by the user — or moved here from an imported config file — and
// stored here on device. It is never hard-coded, never written to a
// file, never stored in SwiftData, never synced to iCloud, and never
// committed. Only "auth saved" state (and the Basic username, which
// is not a secret) is ever shown on screen.
//
// Playlist secrets are keyed by the playlist's slug, so deleting
// the playlist deletes its secret with it (see SettingsView).

import Foundation
import Security

enum KeychainHelper {
    private static let service = "com.codercooke.iptv-ios"
    private static let tmdbAccount = "tmdb-api-key"

    /// Keychain account for one playlist's secret.
    private static func playlistAccount(forSlug slug: String) -> String {
        "playlist-auth-\(slug)"
    }

    // MARK: - Generic item access

    /// iCloud Keychain (Dec 10, 2026 late): playlist
    /// secrets and the TMDB key are synchronizable, so a
    /// reinstall or a second device of the same app does
    /// not ask again. Never KVS, never a file. Honest
    /// limit, in code because it will bite otherwise: the
    /// iPhone and TV apps still have different bundle IDs,
    /// which means different default keychain access
    /// groups, so these items do NOT cross between them
    /// yet. Unifying the bundle ID (queued, Eric approved)
    /// is what makes this cross-device for real; a shared
    /// access-group entitlement was not guessed at blind,
    /// because a wrong group orphans the existing items.
    /// The parent PIN record stays local: its hash already
    /// syncs through KVS with a timestamp.
    private static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else { return nil }
        return value
    }

    private static func write(
        _ value: String, account: String, synchronizable: Bool = true
    ) {
        // Delete then add: an item's synchronizable flag
        // cannot be flipped by SecItemUpdate, so this is
        // also the migration for items written before
        // iCloud Keychain - they move the next time they
        // are written, and migrateSecretsToICloud below
        // rewrites the ones that exist.
        delete(account: account)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        if synchronizable {
            query[kSecAttrSynchronizable as String] = true
        }
        SecItemAdd(query as CFDictionary, nil)
    }

    /// Rewrite existing secrets as synchronizable, once
    /// per launch is cheap and idempotent in effect: the
    /// TMDB key and each named playlist's secret. Values
    /// never leave the Keychain boundary here.
    static func migrateSecretsToICloud(playlistSlugs: [String]) {
        let flag = "keychain.iCloudMigrated.v2"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)
        if let key = tmdbAPIKey { write(key, account: tmdbAccount) }
        for slug in playlistSlugs {
            if let secret = playlistSecret(forSlug: slug) {
                write(secret, account: playlistAccount(forSlug: slug))
            }
        }
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - TMDB API key

    /// The saved TMDB key, if the user has entered one.
    static var tmdbAPIKey: String? {
        get { read(account: tmdbAccount) }
        set {
            if let newValue, !newValue.isEmpty {
                write(newValue, account: tmdbAccount)
            } else {
                delete(account: tmdbAccount)
            }
        }
    }

    /// Last 4 characters of the saved key, for display only.
    /// The full key is never shown on screen.
    static var tmdbAPIKeyLastFour: String? {
        guard let key = tmdbAPIKey else { return nil }
        return String(key.suffix(4))
    }

    // MARK: - Parent PIN record

    /// The parent PIN's salted hash record (never the PIN).
    /// Per device on purpose: this Keychain does not sync,
    /// a PIN is a household convenience lock rather than an
    /// account credential, and syncing even a hash through
    /// KVS would put it in a payload designed for settings.
    static var parentPinRecord: String? {
        get { read(account: "parent-pin") }
        set {
            if let newValue, !newValue.isEmpty {
                write(newValue, account: "parent-pin", synchronizable: false)
            } else {
                delete(account: "parent-pin")
            }
        }
    }

    /// The purge guard's marker (SetupPurgeGuardV2):
    /// counts and a hash recording that THIS device had
    /// a setup, kept in the Keychain because Keychain
    /// items live outside the app data container tvOS
    /// may purge. Device-local by design — the marker
    /// describes this device's store, so it must never
    /// travel to another device and describe theirs.
    static var setupMarkerRecord: String? {
        get { read(account: "setup-marker") }
        set {
            if let newValue, !newValue.isEmpty {
                write(newValue, account: "setup-marker", synchronizable: false)
            } else {
                delete(account: "setup-marker")
            }
        }
    }

    // MARK: - Per-playlist secrets

    /// The saved secret for one playlist (password for Basic auth,
    /// token for Bearer auth), if one was saved. Nil means no
    /// credentials saved for this playlist.
    static func playlistSecret(forSlug slug: String) -> String? {
        read(account: playlistAccount(forSlug: slug))
    }

    /// True when a secret is saved for this playlist. The UI shows
    /// only this state — never the secret itself.
    static func hasPlaylistSecret(forSlug slug: String) -> Bool {
        playlistSecret(forSlug: slug) != nil
    }

    /// Save (or, when `secret` is nil or empty, remove) one
    /// playlist's secret.
    static func setPlaylistSecret(_ secret: String?, forSlug slug: String) {
        if let secret, !secret.isEmpty {
            write(secret, account: playlistAccount(forSlug: slug))
        } else {
            delete(account: playlistAccount(forSlug: slug))
        }
    }

    /// Remove one playlist's secret. Called when the playlist is
    /// deleted, and when its auth is removed in Settings.
    static func deletePlaylistSecret(forSlug slug: String) {
        delete(account: playlistAccount(forSlug: slug))
    }

    /// Build an `Authorization` header value from a kind, a
    /// username, and a secret, without needing a playlist row.
    /// Used by Add Playlist validation, before the playlist exists.
    static func authorizationHeader(kind: PlaylistAuthKind, username: String, secret: String?) -> String? {
        guard let secret, !secret.isEmpty else { return nil }
        switch kind {
        case .none:
            return nil
        case .basic:
            // "Basic base64(username:password)", per RFC 7617.
            let credentials = "\(username):\(secret)"
            return "Basic \(Data(credentials.utf8).base64EncodedString())"
        case .bearer:
            // A token is sent as "Bearer <token>". A value that
            // already carries a scheme ("Bearer …", "Token …") is
            // used as-is, so a custom Authorization header value
            // typed in full keeps working.
            if secret.contains(" ") { return secret }
            return "Bearer \(secret)"
        }
    }
}
