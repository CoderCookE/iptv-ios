// ICloudSettingsSync.swift
//
// Settings sync via iCloud Key-Value Storage — Apple only, no
// server of ours (and no server of anyone's: there is no custom
// backend in this app, everything is on-device or Apple iCloud).
//
// What syncs — ONE shared store for iPhone and Apple TV
// since M11d (Eric, Dec 10 2026: "we want the iOS and
// appletv app to sync"; both entitlements name the
// iPhone's store identifier, so the TV joined the store
// that already held the iPhone's settings):
// - This file: the Guide / On Demand toggles and
//   defaults, rail switches and hidden-rail sets, which
//   profile is active, and every profile's settings.
// - SetupSyncV2, called from every push and pull here:
//   playlist and On Demand source DEFINITIONS (addresses
//   sanitized of secrets), watch-provider preferences,
//   favourites and resume positions, union-merged with
//   tombstoned deletions. Its header is the contract.
// What NEVER syncs:
// - Credentials: playlist passwords / tokens and the
//   TMDB key stay in the Keychain on the device that
//   entered them. A synced source that needs one says
//   so on its detail screen.
// - The catalog, programmes, TMDB cache: local
//   SwiftData, rebuilt per device from the synced
//   definitions. KVS is 1 MB; setup is kilobytes.
//
// "Not available" (Eric's TV screenshot, same day) is
// FileManager.ubiquityIdentityToken == nil: this app
// can see no iCloud account. Apple gives no API to tell
// "no iCloud signed in on this TV" (the Apple TV's
// media account is not its iCloud account) from "the
// provisioning profile lacks the iCloud capability",
// so the Settings text names both checks instead of
// guessing.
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
    /// The truthful status (KvsStatusV2) and its facts,
    /// re-derived on launch, foreground, identity change,
    /// every external change and every push/pull - never a
    /// stale launch-time flag.
    @Published private(set) var status: KvsStatusV2 = .unavailable
    @Published private(set) var statusFacts = KvsStatusFactsV2()
    private static let lastExternalKey = "sync.lastExternalChangeAt"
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
    private static let profileTombstonesKey = "profileTombstones"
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
        (AppSettingsKey.showFeatured, true),
        (AppSettingsKey.showCuratedRails, true),
        (AppSettingsKey.showDecadeRails, true),
        (AppSettingsKey.showContinueWatching, true),
        (AppSettingsKey.showImportedVideos, true),
        (AppSettingsKey.showNewlyAdded, true),
        (AppSettingsKey.showHighestRated, true),
        (AppSettingsKey.showGenreRails, true),
    ]

    /// String setting keys, with the app's own default for each.
    private static let stringSettings: [(key: String, default: String)] = [
        (AppSettingsKey.moviesOrTV, "movies"),
        (AppSettingsKey.defaultGuideCountry, ""),
        (AppSettingsKey.defaultGuideCategory, ""),
        (AppSettingsKey.hiddenGenreRails, ""),
        (AppSettingsKey.hiddenCuratedRails, ""),
        (AppSettingsKey.hiddenDecadeRails, ""),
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
            Task { @MainActor in
                UserDefaults.standard.set(
                    Date().timeIntervalSince1970,
                    forKey: ICloudSettingsSync.lastExternalKey)
                await self?.pullFromCloud(policy: .external)
                self?.refreshAvailability()
            }
        }
        center.addObserver(forName: .NSUbiquityIdentityDidChange,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAvailability()
                await self?.pullFromCloud(policy: .external)
            }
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
        // Sources, favourites and resume positions change
        // in SwiftData, where no UserDefaults observer
        // fires. A quiet periodic sync while running
        // moves them within a couple of minutes; the
        // merge is user-scale and writes only on change.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                guard let self else { return }
                await self.pullFromCloud(policy: .external)
                self.pushAll()
            }
        }
    }

    /// Re-derive status from the KVS store itself (see
    /// KvsStatusV2). `synchronizeResult` is the caller's
    /// fresh synchronize() answer when it has one; the
    /// last known answer stands otherwise.
    func refreshAvailability(synchronizeResult: Bool? = nil) {
        let store = NSUbiquitousKeyValueStore.default
        let contents = store.dictionaryRepresentation
        let bytes = (try? PropertyListSerialization.data(
            fromPropertyList: contents, format: .binary, options: 0))?.count ?? 0
        let external = UserDefaults.standard.object(
            forKey: Self.lastExternalKey) as? Double
        statusFacts = KvsStatusFactsV2(
            identityTokenPresent: FileManager.default.ubiquityIdentityToken != nil,
            synchronizeSucceeded: synchronizeResult
                ?? statusFacts.synchronizeSucceeded,
            hasStoredData: !contents.isEmpty,
            usageBytes: bytes,
            lastExternalChangeAt: external.map {
                Date(timeIntervalSince1970: $0)
            })
        status = KvsStatusV2.derive(statusFacts)
        isICloudAvailable = status != .unavailable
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
        // The active profile row must carry the toggles
        // on screen before anything pushes it.
        if let context { ProfileStoreV2.saveCurrentSettings(context: context) }
        pushUserDefaults()
        pushSwiftData()
        if let context { SetupSyncEngineV2.synchronize(context: context) }
        let synchronized = NSUbiquitousKeyValueStore.default.synchronize()
        refreshAvailability(synchronizeResult: synchronized)
        lastSyncAt = Date()
        // synchronize() false is said, not swallowed: past
        // the 1 MB limit or without an account, writes do
        // not travel and nothing crashes to tell you.
        lastSyncNote = !synchronized && status == .working
            ? "iCloud refused the last write — the store may be past its 1 MB limit, or the account changed. Local settings are safe; they have not travelled."
            : isICloudAvailable
            ? "Sources, settings and activity synced to iCloud."
            : "iCloud isn't available to this app — everything stays on this device."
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
        // Setup and activity merge the same way in both
        // directions — union, newest per item, tombstones
        // — so launch and external change share one path
        // and a first sync can never clobber (SetupSyncV2).
        if let context { SetupSyncEngineV2.synchronize(context: context) }
        refreshAvailability()
        lastSyncAt = Date()
        if !isICloudAvailable {
            lastSyncNote = "iCloud isn't available to this app — everything stays on this device."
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

    /// Local + cloud profile tombstones, merged and
    /// pruned, written back to both.
    private func mergedProfileTombstones() -> [String: Double] {
        let store = NSUbiquitousKeyValueStore.default
        let local = UserDefaults.standard.dictionary(
            forKey: ProfileTombstonesV2.localKey) as? [String: Double] ?? [:]
        let cloud = store.dictionary(
            forKey: Self.profileTombstonesKey) as? [String: Double] ?? [:]
        let merged = ProfileTombstonesV2.merged(local, cloud)
        UserDefaults.standard.set(merged, forKey: ProfileTombstonesV2.localKey)
        store.set(merged, forKey: Self.profileTombstonesKey)
        return merged
    }

    private func pushSwiftData() {
        guard let context else { return }
        let store = NSUbiquitousKeyValueStore.default
        if let profiles = try? context.fetch(FetchDescriptor<ViewingProfileV2>()) {
            // Union with the cloud's profiles, never a
            // replace: a device that has not pulled yet
            // (a samples-only TV on its first push) must
            // not erase profiles it has never seen.
            // Profile deletions therefore still do not
            // propagate — stated, and the safe direction.
            var dict: [String: [String: String]] = [:]
            if let existing = store.dictionary(forKey: Self.profilesKey) {
                for (id, entry) in existing {
                    if let entry = entry as? [String: String] { dict[id] = entry }
                }
            }
            let tombstones = mergedProfileTombstones()
            for id in tombstones.keys { dict[id] = nil }
            for profile in profiles where tombstones[profile.id] == nil {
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
        // Tombstones first: a profile deleted on another
        // device leaves here too (never the last one).
        let tombstones = mergedProfileTombstones()
        if !tombstones.isEmpty {
            let rows = (try? context.fetch(FetchDescriptor<ViewingProfileV2>())) ?? []
            let doomed = Set(ProfileTombstonesV2.deletable(
                localIds: rows.map(\.id), tombstones: tombstones))
            if !doomed.isEmpty {
                for row in rows where doomed.contains(row.id) {
                    context.delete(row)
                }
                try? context.save()
                if let active = ProfileStoreV2.activeProfileId,
                   doomed.contains(active) {
                    ProfileStoreV2.activeProfileId = rows
                        .first { !doomed.contains($0.id) }?.id
                }
            }
        }
        if let dict = store.dictionary(forKey: Self.profilesKey) {
            let local = (try? context.fetch(FetchDescriptor<ViewingProfileV2>())) ?? []
            var changed = false
            for (id, entry) in dict where tombstones[id] == nil {
                guard let entry = entry as? [String: String],
                      let name = entry["name"]
                else { continue }
                let settingsJSON = entry["settings"] ?? ""
                if let existing = local.first(where: { $0.id == id }) {
                    // An empty remote row never clobbers a
                    // local profile that has settings: a
                    // fresh device's Default must not reset
                    // the toggles of the device that chose.
                    if policy == .external,
                       !(settingsJSON.isEmpty && !existing.settingsJSON.isEmpty),
                       existing.settingsJSON != settingsJSON || existing.name != name {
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

/// The iCloud screen's words, one copy for both
/// platforms so they can never describe different
/// syncs (M11d).
enum ICloudSyncCopyV2 {
    static let whatSyncs =
        "The iPhone and Apple TV apps share one iCloud store. Syncs: your sources themselves — playlists and On Demand sources, with their guide addresses, VPN flags and header overrides — profiles and their settings, the Guide and On Demand toggles and rail switches, watch-provider preferences, favourites, and where you left off in films. Add a source on the iPhone and it appears here; delete one and the deletion travels too. The first sync only ever adds: neither device can wipe the other."
    static let whatNever =
        "Never syncs: passwords and tokens (Keychain, on the device that entered them — a synced source that needs a sign-in says so on its detail screen), the TMDB key, and the channels, films and guide data themselves, which each device downloads from the synced definitions. A password carried in a playlist address is removed before the definition syncs."
    static let unavailable =
        "Not available means the iCloud key-value store holds nothing for this app and would not synchronize. Apple does not say which of the two it is: on Apple TV, check Settings → Users and Accounts → iCloud is signed in (the media account is not the iCloud account); in Xcode, both targets need the iCloud Key-Value Storage capability and a regenerated provisioning profile."
    static let appleOnly =
        "This is Apple's iCloud Key-Value Storage — no server of ours, and no server of anyone's. Config import and export in Data remain as a backup and for moving a setup by hand."
}

/// What the sync status actually knows (Eric, Dec 10,
/// 2026, real Apple TV: settings and favourites arrived
/// from the Mac simulator while the TV said "iCloud sync
/// not available"). The banner tested
/// FileManager.ubiquityIdentityToken - the ubiquity
/// CONTAINER identity, for an app whose only iCloud
/// entitlement is Key-Value Storage
/// (ubiquity-kvstore-identifier in both targets, no
/// container, no CloudKit, no app group). Worse, nothing
/// ever gated on that flag: push, pull and the periodic
/// merge ran regardless, so KVS worked and the banner
/// lied. Status is now derived from the store we use:
/// whether KVS holds data, what synchronize() answered,
/// when an external change last arrived, and the token
/// only as one fact among them. Pure, so the tests pin
/// every combination - including Eric's.
nonisolated struct KvsStatusFactsV2: Equatable, Sendable {
    var identityTokenPresent: Bool = false
    var synchronizeSucceeded: Bool? = nil
    var hasStoredData: Bool = false
    var usageBytes: Int = 0
    var lastExternalChangeAt: Date? = nil
}

nonisolated enum KvsStatusV2: Equatable, Sendable {
    /// KVS holds this app's data (or an external change
    /// has arrived): sync is working, whatever the
    /// container token says.
    case working
    /// synchronize() succeeded but the store is empty:
    /// reachable, nothing synced yet.
    case reachableEmpty
    /// An account token exists but KVS has proven nothing.
    case accountPresentUnproven
    /// No token, no data, synchronize failed or untested:
    /// signed out, or the capability is missing - Apple
    /// does not say which.
    case unavailable

    nonisolated static func derive(_ facts: KvsStatusFactsV2) -> KvsStatusV2 {
        if facts.hasStoredData || facts.lastExternalChangeAt != nil {
            return .working
        }
        if facts.synchronizeSucceeded == true { return .reachableEmpty }
        if facts.identityTokenPresent { return .accountPresentUnproven }
        return .unavailable
    }

    var label: String {
        switch self {
        case .working: return "Working"
        case .reachableEmpty: return "Reachable — nothing synced yet"
        case .accountPresentUnproven: return "iCloud account present"
        case .unavailable: return "Not available"
        }
    }

    /// Usage against Apple's 1 MB, in the open. The byte
    /// count is the store's own dictionary serialised -
    /// an honest approximation of what KVS holds, not a
    /// number Apple reports.
    nonisolated static func usageLine(bytes: Int) -> String {
        let kb = Double(bytes) / 1024
        let shown = kb < 10
            ? String(format: "%.1f", kb) : String(Int(kb.rounded()))
        var line = "About \(shown) KB of the 1 MB iCloud limit."
        if bytes > 700 * 1024 {
            line += " Getting close — kids approvals and favourites are the big items; nothing is dropped silently, but iCloud will refuse writes past the limit."
        }
        return line
    }
}

/// Profile deletions, tombstoned (Dec 10, 2026 sync
/// audit: profiles pushed as a union, so a deleted
/// profile resurrected from the other device forever -
/// the one deletion in the app that did not travel).
/// Same shape as SetupSyncV2's: id -> when, newest wins,
/// pruned at 180 days, absence alone never deletes. A
/// profile re-created under a tombstoned id cannot
/// happen (ids are UUIDs), so no resurrection rule is
/// needed. The last profile on a device is never
/// deleted by a tombstone: a device with no profiles is
/// worse than one stale row, and the Default ensure
/// would only invent a new one.
nonisolated enum ProfileTombstonesV2 {
    nonisolated static let localKey = "sync.profileTombstones"
    nonisolated static let days: Double = 180

    nonisolated static func merged(
        _ a: [String: Double], _ b: [String: Double], now: Date = Date()
    ) -> [String: Double] {
        var out = a
        for (id, when) in b { out[id] = max(out[id] ?? 0, when) }
        let cutoff = now.addingTimeInterval(-days * 86_400)
            .timeIntervalSince1970
        return out.filter { $0.value > cutoff }
    }

    /// Ids to delete locally: tombstoned, present, and
    /// never the last profile standing.
    nonisolated static func deletable(
        localIds: [String], tombstones: [String: Double]
    ) -> [String] {
        let doomed = localIds.filter { tombstones[$0] != nil }
        return doomed.count < localIds.count ? doomed : Array(doomed.dropLast())
    }
}
