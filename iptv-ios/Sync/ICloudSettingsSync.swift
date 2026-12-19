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
    /// Visible Sync Now state and proof (Dec 10, 2026,
    /// Eric: tapping it changed nothing he could see -
    /// the timestamps showed only minutes, and the
    /// pull-first order erased his rename before the
    /// push). Seconds, a summary every tap, and the
    /// profile names actually in the iCloud payload.
    @Published private(set) var isSyncing = false
    @Published private(set) var lastPushAt: Date?
    @Published private(set) var lastPullAt: Date?
    @Published private(set) var syncDetail: String?
    /// What the profile gate's sync actually saw (Dec 11,
    /// 2026 fresh-install profiles): who was local, whether
    /// iCloud's profiles were already here, arrived during
    /// the bounded wait, or had not arrived when it ran
    /// out, and who the picker settled on. Persisted, so
    /// the next fresh install is provable from Settings
    /// instead of remembered from the couch.
    @Published private(set) var gateSyncNote: String? =
        UserDefaults.standard.string(forKey: ICloudSettingsSync.gateSyncNoteKey)
    private static let gateSyncNoteKey = "sync.profileGateNote.v2"
    /// The gate's wait ran out on a seed-only device:
    /// profiles may still be on their way, and the picker
    /// says so until a reconcile sees the cloud's.
    @Published private(set) var profilesMayStillArrive = false

    private var context: ModelContext?
    private var started = false
    private var applyingRemote = false
    private var pushTask: Task<Void, Never>?
    /// The last profile reconcile withheld a seed-only
    /// write (InitialProfileSyncV2): the active-profile
    /// key is withheld with it, or a fresh install would
    /// still overwrite the household's active profile
    /// with its seed before the first download lands.
    private var seedOnlyWriteWithheld = false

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
    /// Favorites-only is NOT here either (Dec 11, 2026):
    /// it is where one screen is standing, not a setting,
    /// and syncing it let one device's landing answer
    /// another device's category pick. Old KVS values are
    /// never read again.
    /// Rail switches are NOT here (Dec 10, 2026 late): they
    /// live in each profile's settings and sync under the
    /// profile record, so a global copy would overwrite
    /// whoever is active on the other device. Old values
    /// left in KVS are simply never read again.
    private static let boolToggles: [(key: String, default: Bool)] = [
        (AppSettingsKey.onlyGuideData, false),
        (AppSettingsKey.adultVisible, false),
        (AppSettingsKey.hideUnplayable, true),
        (AppSettingsKey.hideWebmOnly, false),
        (AppSettingsKey.localOnly, false),
        (AppSettingsKey.showTmdbDetails, true),
        (AppSettingsKey.showWhereToWatch, true),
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
            // Ask before reading (Dec 11, 2026): the first
            // reconcile used to read whatever the local KVS
            // cache happened to hold and only synchronize
            // on the push after it. synchronize() requests
            // the download; didChangeExternally above folds
            // in whatever lands after this read.
            _ = NSUbiquitousKeyValueStore.default.synchronize()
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

    /// Sync, in the profile gate, before the picker
    /// settles (Dec 11, 2026, Eric's fresh iPhone
    /// install: playlists synced, the gate showed only
    /// Default, "the Eric profile does eventually show
    /// up"). On iPhone sync used to start in ContentView,
    /// after a profile was picked, so a first launch
    /// could never offer a synced profile; the TV started
    /// it beside its gate and never had the bug. Both
    /// gates call this now.
    ///
    /// A device with real profiles does not wait at all:
    /// one profile reconcile (user-scale rows, plus the
    /// parent PIN the gate may need) and the picker shows,
    /// with the external-change observer start() installed
    /// folding in anything later, live, through the
    /// picker's own query. A seed-only device waits up to
    /// InitialProfileSyncV2's cap for KVS's first
    /// delivery, polling the local cache the daemon fills;
    /// past the cap the picker shows Default, says profiles
    /// may still arrive, and updates in place when they do.
    /// Sources, favorites and history stay on start()'s
    /// background reconcile - the gate waits for who, never
    /// for the catalog's setup.
    func startForProfileGate(context: ModelContext) async {
        start(context: context)
        let fresh = ModelContext(context.container)
        let began = Date()
        let before = profileNames(context: fresh)
        _ = NSUbiquitousKeyValueStore.default.synchronize()
        var remote = cloudProfileRecords()
        let rows = (try? fresh.fetch(FetchDescriptor<ViewingProfileV2>())) ?? []
        var cloudState = remote.isEmpty
            ? "iCloud held no profiles" : "iCloud profiles were already here"
        var timedOut = false
        if InitialProfileSyncV2.shouldWait(
            local: localProfileFacts(rows: rows, remote: remote, context: fresh),
            cloudHasProfiles: !remote.isEmpty) {
            while remote.isEmpty,
                  Date().timeIntervalSince(began) < InitialProfileSyncV2.waitCapSeconds {
                try? await Task.sleep(nanoseconds:
                    UInt64(InitialProfileSyncV2.pollSeconds * 1_000_000_000))
                if Task.isCancelled { break }
                remote = cloudProfileRecords()
            }
            let waited = String(
                format: "%.1f", Date().timeIntervalSince(began))
            if remote.isEmpty {
                timedOut = true
                cloudState = "iCloud profiles had not arrived within \(waited)s"
            } else {
                cloudState = "iCloud profiles arrived after \(waited)s"
            }
        }
        ProfileStoreV2.saveCurrentSettings(context: fresh)
        reconcileParentPin()
        let result = reconcileProfiles(context: fresh)
        // Restore before anything (Dec 19, 2026 purge
        // guard): the setup document gets its reconcile
        // HERE, inside the gate, not only in the
        // background round — a store tvOS purged and
        // recreated refills its playlists and sources
        // from iCloud before the picker settles and
        // before any catalog load or sync write can run
        // on the fresh store. The engine is read-only
        // until the document has actually been read, so
        // an early call can only restore, never publish.
        let setupNote = SetupSyncEngineV2.synchronize(context: fresh)
        if timedOut { profilesMayStillArrive = true }
        let after = profileNames(context: fresh)
        // The background reconcile start() spawned may have
        // done the retiring during the wait; the note says
        // what happened, not which call did it.
        let retired = result.retiredSeededDefault
            || (before == ["Default"] && !after.contains("Default"))
        let note = "Profile gate sync "
            + began.formatted(date: .abbreviated, time: .standard)
            + ": local [\(before.joined(separator: ", "))], \(cloudState)"
            + (retired ? ", retired the untouched seeded Default" : "")
            + "; showing [\(after.joined(separator: ", "))]."
            + (setupNote.map { " \($0)" } ?? "")
        gateSyncNote = note
        UserDefaults.standard.set(note, forKey: Self.gateSyncNoteKey)
        refreshAvailability()
    }

    private func profileNames(context: ModelContext) -> [String] {
        ((try? context.fetch(FetchDescriptor<ViewingProfileV2>())) ?? [])
            .sorted { $0.createdAt < $1.createdAt }.map(\.name)
    }

    /// The profiles dictionary iCloud holds right now, as
    /// records. Empty means the key is absent or empty -
    /// a store nobody synced to, or a first download that
    /// has not landed; KVS does not say which.
    private func cloudProfileRecords() -> [SyncedProfileRecordV2] {
        let now = Date().timeIntervalSince1970
        var remote: [SyncedProfileRecordV2] = []
        if let dict = NSUbiquitousKeyValueStore.default
            .dictionary(forKey: Self.profilesKey) {
            for (id, entry) in dict {
                guard let entry = entry as? [String: String],
                      let name = entry["name"] else { continue }
                remote.append(SyncedProfileRecordV2(
                    id: id, name: name,
                    settingsJSON: entry["settings"] ?? "",
                    createdAt: Double(entry["createdAt"] ?? "") ?? now,
                    updatedAt: Double(entry["updatedAt"] ?? "") ?? 0))
            }
        }
        return remote
    }

    private func decodedSettings(_ json: String) -> ProfileSettings {
        guard !json.isEmpty, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(
                ProfileSettings.self, from: data)
        else { return ProfileSettings() }
        return decoded
    }

    /// LocalProfileFactsV2 for every local row: the
    /// untouched-seed questions, answered from the rows
    /// themselves. Activity is the three per-profile
    /// tables; a kids parent can be named by a local row
    /// or by a cloud profile not inserted yet, so both
    /// are read.
    private func localProfileFacts(
        rows: [ViewingProfileV2], remote: [SyncedProfileRecordV2],
        context: ModelContext
    ) -> [LocalProfileFactsV2] {
        let parentIds = Set(
            rows.map(\.settings.parentProfileId)
                + remote.map { decodedSettings($0.settingsJSON).parentProfileId }
        ).subtracting([""])
        return rows.map { row in
            LocalProfileFactsV2(
                id: row.id, name: row.name,
                settingsAreFactoryDefaults: row.settings == ProfileSettings(),
                hasActivity: hasActivity(profileId: row.id, context: context),
                isKidsParent: parentIds.contains(row.id),
                seededOnThisDevice:
                    ProfileStoreV2.seededDefaultProfileId == row.id)
        }
    }

    private func hasActivity(profileId: String, context: ModelContext) -> Bool {
        let wanted = profileId
        let favorites = (try? context.fetchCount(FetchDescriptor<FavoriteV2>(
            predicate: #Predicate { $0.profileId == wanted }))) ?? 0
        let watched = (try? context.fetchCount(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.profileId == wanted }))) ?? 0
        let resumes = (try? context.fetchCount(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.profileId == wanted }))) ?? 0
        return favorites + watched + resumes > 0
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
        let summary = reconcileAll()
        lastPushAt = Date()
        let synchronized = NSUbiquitousKeyValueStore.default.synchronize()
        refreshAvailability(synchronizeResult: synchronized)
        lastSyncAt = Date()
        // synchronize() false is said, not swallowed: past
        // the 1 MB limit or without an account, writes do
        // not travel and nothing crashes to tell you.
        lastSyncNote = !synchronized && status == .working
            ? "iCloud refused the last write — the store may be past its 1 MB limit, or the account changed. Local settings are safe; they have not travelled."
            : isICloudAvailable
            ? summary
            : "iCloud isn't available to this app — everything stays on this device."
    }

    /// Pull from iCloud, then push. The Settings → Sync now button.
    func syncNow() async {
        guard started, !isSyncing else {
            if !started {
                lastSyncNote = "Sync has not started yet this launch - open the Guide once, then try again."
                lastSyncAt = Date()
            }
            return
        }
        isSyncing = true
        // Ask KVS for whatever other devices wrote, then
        // reconcile per record and push the merged result.
        // Never pull-cloud-wins first: that erased a local
        // rename before it could travel (Dec 10, 2026).
        _ = NSUbiquitousKeyValueStore.default.synchronize()
        lastPullAt = Date()
        pushAll()
        isSyncing = false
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
        _ = policy
        // One path in both directions now (SyncMergeV2):
        // per record, newest wins, so a pull can never
        // clobber an unsynced local edit and launch,
        // external change and Sync Now all reconcile the
        // same way.
        lastSyncNote = reconcileAll()
        lastPullAt = Date()
        refreshAvailability()
        lastSyncAt = Date()
        if !isICloudAvailable {
            lastSyncNote = "iCloud isn't available to this app — everything stays on this device."
        }
    }


    // MARK: - Reconciliation (SyncMergeV2)

    private static let toggleStampsKey = "settings.toggleStamps"
    private static let localProfileStampsKey = "sync.profileStamps.v2"
    private static let localToggleStampsKey = "sync.toggleStamps.v2"

    private func stampMap(_ key: String) -> [String: (stamp: Double, hash: String)] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        var out: [String: (stamp: Double, hash: String)] = [:]
        for (id, value) in raw {
            let parts = value.split(separator: "|", maxSplits: 1)
            if parts.count == 2, let stamp = Double(parts[0]) {
                out[id] = (stamp, String(parts[1]))
            }
        }
        return out
    }

    private func saveStampMap(
        _ map: [String: (stamp: Double, hash: String)], key: String
    ) {
        UserDefaults.standard.set(
            map.mapValues { "\($0.stamp)|\($0.hash)" }, forKey: key)
    }

    /// Pull, reconcile per record, push merged - the one
    /// sync. Returns the plain summary every surface shows.
    @discardableResult
    private func reconcileAll() -> String {
        guard let context else { return "Sync is not ready yet." }
        applyingRemote = true
        defer { applyingRemote = false }
        // A FRESH context every time: the long-lived one
        // could hold registered rows from before a rename
        // another context saved.
        let fresh = ModelContext(context.container)
        ProfileStoreV2.saveCurrentSettings(context: fresh)
        let togglesChanged = reconcileToggles()
        reconcileParentPin()
        let profiles = reconcileProfiles(context: fresh)
        let setupNote = SetupSyncEngineV2.synchronize(context: fresh)
        if !seedOnlyWriteWithheld,
           let activeId = ProfileStoreV2.activeProfileId {
            NSUbiquitousKeyValueStore.default.set(
                activeId, forKey: Self.activeProfileKey)
        }
        // No profiles-changed post here: this engine
        // observes that name to schedule pushes, and
        // posting it from a reconcile would loop forever.
        // SwiftData saves refresh the @Query pickers.
        if profiles.applied == 0, profiles.sent == 0, togglesChanged == 0 {
            return setupNote
                ?? "Already up to date - profiles, settings, sources, favorites and history match iCloud."
        }
        var parts: [String] = []
        if profiles.sent > 0 { parts.append("\(profiles.sent) profile\(profiles.sent == 1 ? "" : "s") sent") }
        if profiles.applied > 0 { parts.append("\(profiles.applied) profile\(profiles.applied == 1 ? "" : "s") received") }
        if togglesChanged > 0 { parts.append("\(togglesChanged) setting\(togglesChanged == 1 ? "" : "s") reconciled") }
        parts.append("sources, favorites and history merged")
        if let setupNote { parts.append(setupNote) }
        return "Synced: " + parts.joined(separator: ", ") + "."
    }

    /// Parent PIN hash (ParentPinSyncV2): Keychain local,
    /// KVS carries stamp + salted hash only.
    private func reconcileParentPin() {
        let store = NSUbiquitousKeyValueStore.default
        let defaults = UserDefaults.standard
        var recorded: (stamp: Double, hash: String)?
        if let raw = defaults.string(forKey: "sync.parentPin.v2"),
           let cut = raw.firstIndex(of: "|"),
           let stamp = Double(raw[..<cut]) {
            recorded = (stamp, String(raw[raw.index(after: cut)...]))
        }
        guard let winner = ParentPinSyncV2.winner(
            local: KeychainHelper.parentPinRecord, recorded: recorded,
            remote: ParentPinSyncV2.decode(store.string(forKey: "parentPin.v2")),
            now: Date().timeIntervalSince1970)
        else { return }
        if KeychainHelper.parentPinRecord != winner.record {
            KeychainHelper.parentPinRecord = winner.record
        }
        store.set(ParentPinSyncV2.encode(winner), forKey: "parentPin.v2")
        defaults.set("\(winner.stamp)|\(SyncMergeV2.hash(winner.record))",
                     forKey: "sync.parentPin.v2")
    }

    private func reconcileProfiles(
        context: ModelContext
    ) -> (applied: Int, sent: Int, retiredSeededDefault: Bool) {
        let store = NSUbiquitousKeyValueStore.default
        let now = Date().timeIntervalSince1970
        var tombstones = mergedProfileTombstones()
        let remote = cloudProfileRecords()
        if !remote.isEmpty { profilesMayStillArrive = false }
        let remoteById = Dictionary(
            remote.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var stamps = stampMap(Self.localProfileStampsKey)
        let rows = (try? context.fetch(FetchDescriptor<ViewingProfileV2>())) ?? []
        let local: [SyncedProfileRecordV2] = rows.map { row in
            var record = SyncedProfileRecordV2(
                id: row.id, name: row.name, settingsJSON: row.settingsJSON,
                createdAt: row.createdAt.timeIntervalSince1970, updatedAt: 0)
            record.updatedAt = SyncMergeV2.localStamp(
                contentHash: record.contentHash,
                recorded: stamps[row.id],
                remote: remoteById[row.id].map {
                    (stamp: $0.updatedAt, hash: $0.contentHash)
                },
                now: now)
            return record
        }
        // The seeded Default retires when real synced
        // profiles arrive and nobody ever used it
        // (SeededDefaultV2 - the rules and the safety
        // cases live there). Tombstoned, not just dropped:
        // a seed that already traveled would otherwise
        // walk back in from the other device's next push.
        // A used Default is never a candidate, so entering
        // it, starring a channel or saving a toggle keeps
        // it whole beside the synced profiles.
        let facts = localProfileFacts(rows: rows, remote: remote, context: context)
        let retiring = facts.first { fact in
            guard let record = local.first(where: { $0.id == fact.id })
            else { return false }
            return SeededDefaultV2.shouldRetire(
                fact, localContentHash: record.contentHash,
                remote: remote, tombstones: tombstones)
        }
        if let retiring {
            tombstones[retiring.id] = now
            UserDefaults.standard.set(
                tombstones, forKey: ProfileTombstonesV2.localKey)
            store.set(tombstones, forKey: Self.profileTombstonesKey)
        }
        let merged = SyncMergeV2.mergeProfiles(
            local: local, remote: remote, tombstones: tombstones)
        // Never delete the last profile standing.
        let records = merged.records.isEmpty ? local : merged.records
        var applied = 0
        var sent = 0
        for record in records {
            if let row = rows.first(where: { $0.id == record.id }) {
                if row.name != record.name
                    || row.settingsJSON != record.settingsJSON {
                    row.name = record.name
                    row.settingsJSON = record.settingsJSON
                    applied += 1
                }
            } else {
                let row = ViewingProfileV2(id: record.id, name: record.name)
                row.settingsJSON = record.settingsJSON
                row.createdAt = Date(timeIntervalSince1970: record.createdAt)
                context.insert(row)
                applied += 1
            }
            if remoteById[record.id]?.contentHash != record.contentHash {
                sent += 1
            }
            stamps[record.id] = (record.updatedAt, record.contentHash)
        }
        let keepIds = Set(records.map(\.id))
        for row in rows where !keepIds.contains(row.id) {
            context.delete(row)
            stamps[row.id] = nil
            applied += 1
        }
        try? context.save()
        saveStampMap(stamps, key: Self.localProfileStampsKey)
        let retiredSeed = retiring.map { !keepIds.contains($0.id) } ?? false
        if retiredSeed, ProfileStoreV2.seededDefaultProfileId == retiring?.id {
            ProfileStoreV2.seededDefaultProfileId = nil
        }
        // The active id must name a profile that exists:
        // a retired seed (or a profile another device
        // deleted) leaves it dangling, and the picker and
        // preload would fall back silently. The cloud's
        // active profile wins when it is here - a fresh
        // install should land on who the household last
        // watched as - else the oldest standard profile.
        // Its settings are applied, so the preload behind
        // the picker warms that profile, not the seed's
        // factory toggles.
        if !records.isEmpty,
           ProfileStoreV2.activeProfileId.map({ !keepIds.contains($0) }) ?? true {
            let cloudActive = store.string(forKey: Self.activeProfileKey)
            let chosen = records.first { $0.id == cloudActive }
                ?? records.first {
                    decodedSettings($0.settingsJSON).kind == .standard
                }
                ?? records[0]
            ProfileStoreV2.activeProfileId = chosen.id
            ProfileStoreV2.apply(decodedSettings(chosen.settingsJSON))
        }
        var dict: [String: [String: String]] = [:]
        for record in records {
            dict[record.id] = [
                "name": record.name,
                "settings": record.settingsJSON,
                "createdAt": String(record.createdAt),
                "updatedAt": String(record.updatedAt),
            ]
        }
        seedOnlyWriteWithheld = InitialProfileSyncV2.withholdsSeedOnlyWrite(
            local: facts, cloudHasProfiles: !remote.isEmpty)
        if seedOnlyWriteWithheld {
            // Nothing written, on purpose (see
            // InitialProfileSyncV2): the untouched seed is
            // not worth a whole-key conflict with a first
            // download that may still be on its way.
            syncDetail = "Profiles in iCloud: none seen yet. This device has only its untouched Default, which is not pushed until it is used or another profile exists, so it can never overwrite profiles still on their way here."
            return (applied, 0, retiredSeed)
        }
        store.set(dict, forKey: Self.profilesKey)
        // Proof, in Eric's own diagnostics: the names the
        // payload actually holds, and when each last changed.
        syncDetail = "Profiles in iCloud: " + records.map {
            "\($0.name) (changed \(Date(timeIntervalSince1970: $0.updatedAt).formatted(date: .abbreviated, time: .standard)))"
        }.joined(separator: ", ") + ". If another device still shows an old name, iCloud has not delivered it there yet - its Sync screen shows when it last received."
        return (applied, sent, retiredSeed)
    }

    private func reconcileToggles() -> Int {
        let store = NSUbiquitousKeyValueStore.default
        let defaults = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        let remote = store.dictionary(forKey: Self.togglesKey) ?? [:]
        let remoteStamps = store.dictionary(
            forKey: Self.toggleStampsKey) as? [String: Double] ?? [:]
        var stamps = stampMap(Self.localToggleStampsKey)
        var out: [String: Any] = [:]
        var outStamps: [String: Double] = [:]
        var changed = 0
        func reconcile(key: String, local: String, remoteValue: String?) -> String {
            let localHash = SyncMergeV2.hash(local)
            let stamp = SyncMergeV2.localStamp(
                contentHash: localHash, recorded: stamps[key],
                remote: remoteValue.map {
                    (stamp: remoteStamps[key] ?? 0, hash: SyncMergeV2.hash($0))
                },
                now: now)
            let winner = SyncMergeV2.toggleWinner(
                local: (local, stamp),
                remote: remoteValue.map { ($0, remoteStamps[key] ?? 0) })
            if winner.value != local || remoteValue != winner.value {
                changed += 1
            }
            stamps[key] = (winner.stamp, SyncMergeV2.hash(winner.value))
            outStamps[key] = winner.stamp
            return winner.value
        }
        for (key, defaultValue) in Self.boolToggles {
            let local = (defaults.object(forKey: key) as? Bool ?? defaultValue)
                ? "1" : "0"
            let winner = reconcile(
                key: key, local: local,
                remoteValue: (remote[key] as? Bool).map { $0 ? "1" : "0" })
            defaults.set(winner == "1", forKey: key)
            out[key] = winner == "1"
        }
        for (key, defaultValue) in Self.stringSettings {
            let winner = reconcile(
                key: key,
                local: defaults.string(forKey: key) ?? defaultValue,
                remoteValue: remote[key] as? String)
            defaults.set(winner, forKey: key)
            out[key] = winner
        }
        saveStampMap(stamps, key: Self.localToggleStampsKey)
        store.set(out, forKey: Self.togglesKey)
        store.set(outStamps, forKey: Self.toggleStampsKey)
        return changed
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
        "The iPhone and Apple TV apps share one iCloud store. Syncs: your sources themselves — playlists and On Demand sources, with their guide addresses, VPN flags and header overrides — profiles and their settings, the Guide and On Demand toggles and rail switches, watch-provider preferences, favorites, and where you left off in films. Add a source on the iPhone and it appears here; delete one and the deletion travels too. The first sync only ever adds: neither device can wipe the other."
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
            line += " Getting close — kids approvals and favorites are the big items; nothing is dropped silently, but iCloud will refuse writes past the limit."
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
