// ICloudSettingsSync.swift
//
// Settings sync via iCloud Key-Value Storage — Apple only, no
// server of ours (and no server of anyone's: there is no custom
// backend in this app, everything is on-device or Apple iCloud).
//
// What syncs:
// - The Guide / On Demand toggles and defaults (Favorites only,
//   Only guide data, Adult visibility, Local only, Hide WEBM-only,
//   Hide no-playable-source, the film-detail toggles, Trending /
//   Suggestions, Movies-or-TV, the default country / category).
// - Which profile is active, and every profile's settings
//   (including its per-source on/off map).
// - Each playlist's VPN-only flag and manual Referer /
//   User-Agent overrides (by slug, for playlists the other
//   device already has — the playlists themselves never
//   travel). M11d correction, on entitlement evidence:
//   "the other device" means another device running the
//   SAME target. The iPhone (codercooke.iptv-ios) and TV
//   (codercooke.iptv-tv) targets have different bundle
//   ids and both entitlements use the per-app
//   $(TeamIdentifierPrefix)$(CFBundleIdentifier) KVS id,
//   so they hold SEPARATE key-value stores and cannot see
//   each other at all — an override typed on the iPhone
//   never reached the TV, whatever an earlier version of
//   this comment hoped. Config import is the bridge.
// What NEVER syncs:
// - Credentials: playlist passwords / tokens and the TMDB key stay
//   in the Keychain on the device that entered them.
// - Playlist contents, channels, films, favourites, resume
//   positions: local SwiftData, never in iCloud.
//
// How it works: NSUbiquitousKeyValueStore, the same store Apple
// documents for small settings. Local changes are pushed after a
// short debounce (toggles via a UserDefaults observer, profile
// changes via a notification from the profile store); changes from
// another device arrive as didChangeExternally and are pulled in.
// No CloudKit containers, no SwiftData CloudKit sync — that is the
// follow-up if this outgrows key-value storage.
//
// Merge policy, stated plainly because it is last-write-wins in
// places:
// - While the app is running, a change from another device wins
//   for toggles and VPN-only flags.
// - On launch, local state is kept and then pushed: toggles are
//   adopted from the cloud only when never set locally, profiles
//   are only created when missing, VPN-only flags are not adopted.
// - Profile settings are adopted from the cloud only on an
//   external change while running, never on launch.
// - A change made offline can be overwritten by the cloud value
//   on the next launch or external change.
//
// M10 (docs/REBUILD.md B.7, the M6 amendment's assignment): the
// SwiftData payload — profiles and VPN-only flags — now reads
// and writes the v2 rows (ViewingProfileV2 / PlaylistV2)
// instead of the v1 rows. Type substitution only: every key,
// encoding, merge rule, and quirk above is unchanged (pull
// still never applies the adopted profile's snapshot and
// never posts .iptvProfilesChanged; deletions still never
// propagate), and the wire format is identical, so v1-era
// cloud data reads the same. The engine's one context must
// be the v2 container's — both start sites (ContentView,
// TVGuideView) pass ModelContext(rebuildContainer).
//
// The store only works with the iCloud capability turned on (see
// iptv-ios.entitlements, wired in the project via
// CODE_SIGN_ENTITLEMENTS). Without it — no iCloud account, or the
// capability missing — the store silently does nothing, and this
// layer degrades to local-only: isICloudAvailable stays false and
// Settings says so, instead of pretending to sync.

import Combine
import Foundation
import SwiftData
import UIKit

@MainActor
final class ICloudSettingsSync: ObservableObject {
    static let shared = ICloudSettingsSync()

    /// True when an iCloud account is signed in on this device.
    /// False also when the iCloud capability isn't enabled — the
    /// store can't tell those apart, and either way sync is off.
    @Published private(set) var isICloudAvailable = false
    /// When the last push or pull ran, if any.
    @Published private(set) var lastSyncAt: Date?
    /// Plain-language result of the last sync, if any.
    @Published private(set) var lastSyncNote: String?

    private var context: ModelContext?
    private var started = false
    private var applyingRemote = false
    private var pushTask: Task<Void, Never>?

    private init() {}

    // MARK: - Keys

    /// Toggles and defaults, one dictionary: Bool keys are Bools,
    /// the rest are Strings. The key names are the AppSettingsKey
    /// values, so no second naming scheme to keep in step.
    private static let togglesKey = "settings.toggles"
    private static let activeProfileKey = "activeProfileId"
    /// [profile id: ["name": String, "settings": String (JSON)]].
    private static let profilesKey = "profiles"
    /// [playlist slug: Bool] — the VPN-only flag only, never auth.
    private static let vpnOnlyKey = "playlistVpnOnly"
    /// [playlist slug: ["referer": String, "userAgent":
    /// String]] — manual header overrides only, never auth.
    /// Every playlist a device knows is in the map, empty
    /// strings included, and pushes preserve slugs only
    /// another device knows: slugs differ across devices
    /// for hand-added playlists, so a missing slug must
    /// mean "not mine", never "cleared".
    private static let headerOverridesKey = "playlistHeaderOverrides"

    /// Bool toggle keys, with the app's own default for each.
    private static let boolToggles: [(key: String, default: Bool)] = [
        (AppSettingsKey.favoritesOnly, false),
        (AppSettingsKey.onlyGuideData, false),
        (AppSettingsKey.adultVisible, false),
        (AppSettingsKey.hideUnplayable, true),
        (AppSettingsKey.hideWebmOnly, false),
        (AppSettingsKey.localOnly, false),
        (AppSettingsKey.showTmdbDetails, true),
        (AppSettingsKey.showWhereToWatch, true),
        (AppSettingsKey.showTrending, true),
        (AppSettingsKey.showSuggestions, true),
    ]

    /// String setting keys, with the app's own default for each.
    private static let stringSettings: [(key: String, default: String)] = [
        (AppSettingsKey.moviesOrTV, "movies"),
        (AppSettingsKey.defaultGuideCountry, ""),
        (AppSettingsKey.defaultGuideCategory, ""),
    ]

    // MARK: - Lifecycle

    /// Start observing and do the first sync. Call once, at launch
    /// (ContentView), with the app's ModelContext so profile and
    /// VPN-only state can be read and written.
    func start(context: ModelContext) {
        guard !started else { return }
        started = true
        self.context = context
        refreshAvailability()
        let center = NotificationCenter.default
        center.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                           object: NSUbiquitousKeyValueStore.default, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.pullFromCloud(policy: .external) }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAvailability()
                await self?.pullFromCloud(policy: .launch)
                self?.pushAll()
            }
        }
        center.addObserver(forName: UserDefaults.didChangeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                // Optional-chained, like the sibling observers
                // above: Swift 6 mode rejects `guard let self`
                // here — rebinding the weak capture inside the
                // concurrently-executing Task closure reads as a
                // reference to a captured var (Eric's build,
                // Dec 8). The behaviour is identical: no push
                // when self is gone or a remote value is being
                // applied, pushSoon otherwise.
                if self?.applyingRemote == false { self?.pushSoon() }
            }
        }
        center.addObserver(forName: .iptvProfilesChanged,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pushSoon() }
        }
        Task {
            await pullFromCloud(policy: .launch)
            pushAll()
        }
    }

    private func refreshAvailability() {
        isICloudAvailable = FileManager.default.ubiquityIdentityToken != nil
    }

    // MARK: - Push / pull entry points

    /// Push local state to iCloud after a short debounce, so a
    /// burst of toggle flips sends one write. Called on local
    /// changes; safe to call before start() — it no-ops then.
    func pushSoon() {
        guard started else { return }
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.pushAll()
        }
    }

    /// Push everything local to iCloud now.
    func pushAll() {
        guard started else { return }
        pushUserDefaults()
        pushSwiftData()
        NSUbiquitousKeyValueStore.default.synchronize()
        lastSyncAt = Date()
        lastSyncNote = isICloudAvailable
            ? "Settings synced to iCloud."
            : "iCloud isn't available — settings stay on this device."
    }

    /// Pull from iCloud, then push. The Settings → Sync now button.
    func syncNow() async {
        guard started else { return }
        await pullFromCloud(policy: .external)
        pushAll()
    }

    private enum PullPolicy {
        /// First launch / returning to the app: keep local state,
        /// adopt the cloud only where local has nothing.
        case launch
        /// A change arrived from another device while running, or
        /// the user asked to sync now: the cloud wins.
        case external
    }

    /// Pull everything from iCloud, under the policy above.
    private func pullFromCloud(policy: PullPolicy) async {
        guard started else { return }
        applyingRemote = true
        defer { applyingRemote = false }
        pullUserDefaults(policy: policy)
        pullSwiftData(policy: policy)
        lastSyncAt = Date()
        if !isICloudAvailable {
            lastSyncNote = "iCloud isn't available — settings stay on this device."
        }
    }

    // MARK: - UserDefaults (toggles)

    private func pushUserDefaults() {
        let defaults = UserDefaults.standard
        var dict: [String: Any] = [:]
        for (key, defaultValue) in Self.boolToggles {
            dict[key] = defaults.object(forKey: key) as? Bool ?? defaultValue
        }
        for (key, defaultValue) in Self.stringSettings {
            dict[key] = defaults.string(forKey: key) ?? defaultValue
        }
        NSUbiquitousKeyValueStore.default.set(dict, forKey: Self.togglesKey)
        if let activeId = ProfileStoreV2.activeProfileId {
            NSUbiquitousKeyValueStore.default.set(activeId, forKey: Self.activeProfileKey)
        }
    }

    private func pullUserDefaults(policy: PullPolicy) {
        let store = NSUbiquitousKeyValueStore.default
        let defaults = UserDefaults.standard
        guard let dict = store.dictionary(forKey: Self.togglesKey) else { return }
        for (key, _) in Self.boolToggles {
            guard let value = dict[key] as? Bool else { continue }
            switch policy {
            case .external:
                defaults.set(value, forKey: key)
            case .launch:
                // Adopt only when never set locally — a first
                // launch on a second device picks the cloud up
                // without clobbering a device that already chose.
                if defaults.object(forKey: key) == nil {
                    defaults.set(value, forKey: key)
                }
            }
        }
        for (key, _) in Self.stringSettings {
            guard let value = dict[key] as? String else { continue }
            switch policy {
            case .external:
                defaults.set(value, forKey: key)
            case .launch:
                if defaults.object(forKey: key) == nil {
                    defaults.set(value, forKey: key)
                }
            }
        }
    }

    // MARK: - SwiftData (profiles, VPN-only, active profile)

    private func pushSwiftData() {
        guard let context else { return }
        let store = NSUbiquitousKeyValueStore.default
        if let profiles = try? context.fetch(FetchDescriptor<ViewingProfileV2>()) {
            var dict: [String: [String: String]] = [:]
            for profile in profiles {
                dict[profile.id] = [
                    "name": profile.name,
                    "settings": profile.settingsJSON,
                    // So the oldest-profile fallback orders the same
                    // on every device after a cloud-created profile.
                    "createdAt": String(profile.createdAt.timeIntervalSince1970),
                ]
            }
            store.set(dict, forKey: Self.profilesKey)
        }
        if let playlists = try? context.fetch(FetchDescriptor<PlaylistV2>()) {
            var vpnOnly: [String: Bool] = [:]
            for playlist in playlists where playlist.vpnOnly {
                vpnOnly[playlist.slug] = true
            }
            store.set(vpnOnly, forKey: Self.vpnOnlyKey)
            var overrides: [String: [String: String]] = [:]
            if let existing = store.dictionary(forKey: Self.headerOverridesKey) {
                for (slug, entry) in existing {
                    if let entry = entry as? [String: String] {
                        overrides[slug] = entry
                    }
                }
            }
            for playlist in playlists {
                overrides[playlist.slug] = [
                    "referer": playlist.headerOverrides.referer,
                    "userAgent": playlist.headerOverrides.userAgent,
                ]
            }
            store.set(overrides, forKey: Self.headerOverridesKey)
        }
    }

    private func pullSwiftData(policy: PullPolicy) {
        guard let context else { return }
        let store = NSUbiquitousKeyValueStore.default
        // Profiles: create any the cloud knows that this device
        // doesn't. On an external change the cloud's settings also
        // win for profiles this device already has; on launch the
        // local profile is kept.
        if let dict = store.dictionary(forKey: Self.profilesKey) {
            let local = (try? context.fetch(FetchDescriptor<ViewingProfileV2>())) ?? []
            var changed = false
            for (id, entry) in dict {
                guard let entry = entry as? [String: String],
                      let name = entry["name"]
                else { continue }
                let settingsJSON = entry["settings"] ?? ""
                if let existing = local.first(where: { $0.id == id }) {
                    if policy == .external, existing.settingsJSON != settingsJSON || existing.name != name {
                        existing.name = name
                        existing.settingsJSON = settingsJSON
                        changed = true
                    }
                } else {
                    let profile = ViewingProfileV2(id: id, name: name)
                    profile.settingsJSON = settingsJSON
                    if let createdAt = entry["createdAt"], let interval = Double(createdAt) {
                        profile.createdAt = Date(timeIntervalSince1970: interval)
                    }
                    context.insert(profile)
                    changed = true
                }
            }
            // Active profile: adopt the cloud's pick when it names
            // a profile this device has — on launch only when this
            // device has never picked one.
            if let activeId = store.string(forKey: Self.activeProfileKey),
               (try? context.fetch(FetchDescriptor<ViewingProfileV2>()))?.contains(where: { $0.id == activeId }) == true {
                switch policy {
                case .external:
                    ProfileStoreV2.activeProfileId = activeId
                case .launch:
                    if ProfileStoreV2.activeProfileId == nil {
                        ProfileStoreV2.activeProfileId = activeId
                    }
                }
            }
            if changed { try? context.save() }
        }
        // VPN-only flags: adopted only on an external change (see
        // the file header). A playlist the cloud doesn't mention
        // keeps its local flag.
        if policy == .external,
           let vpnOnly = store.dictionary(forKey: Self.vpnOnlyKey),
           let playlists = try? context.fetch(FetchDescriptor<PlaylistV2>()) {
            var changed = false
            for playlist in playlists {
                let remote = vpnOnly[playlist.slug] as? Bool ?? false
                if playlist.vpnOnly != remote {
                    playlist.vpnOnly = remote
                    changed = true
                }
            }
            if changed { try? context.save() }
        }
        // Manual header overrides: adopted only on an
        // external change, and only for slugs the map
        // actually mentions — a cleared override travels as
        // empty strings, while a missing slug is a playlist
        // only this device knows (or an older build's
        // silence) and keeps its local values.
        if policy == .external,
           let overrides = store.dictionary(forKey: Self.headerOverridesKey),
           let playlists = try? context.fetch(FetchDescriptor<PlaylistV2>()) {
            var changed = false
            for playlist in playlists {
                guard let entry = overrides[playlist.slug] as? [String: String]
                else { continue }
                let remote = PlaylistHeaderOverrides(
                    referer: entry["referer"] ?? "",
                    userAgent: entry["userAgent"] ?? "")
                if playlist.headerOverrides != remote {
                    playlist.refererOverride = remote.referer
                    playlist.userAgentOverride = remote.userAgent
                    changed = true
                }
            }
            if changed { try? context.save() }
        }
    }
}
