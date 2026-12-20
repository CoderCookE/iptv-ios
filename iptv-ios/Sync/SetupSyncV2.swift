// SetupSyncV2.swift
//
// iPhone ↔ Apple TV setup and activity sync (M11d,
// Eric Dec 10 2026: "we want the iOS and appletv app
// to sync"). The two targets now share ONE iCloud
// key-value store (the iPhone's identifier in both
// entitlements files, so data already synced stays),
// and this file is what rides it beyond the toggles
// and profiles ICloudSettingsSync already carried:
//
// - Playlists and On Demand sources, whole definitions
//   — the TV gets the Xtream panel without anyone
//   typing a URL with a remote.
// - Watch-provider preferences.
// - Favourites and resume positions, capped.
//
// NEVER: the catalog, the TMDB cache, programmes, or a
// secret. A playlist URL can carry its password in the
// query (Xtream get.php, xmltv.php, token parameters),
// so every address is sanitized before it enters the
// document: secret parameters and URL passwords are
// removed, a query username becomes the row's Basic
// sign-in username, and the receiving device says
// "sign-in needed on this device" until the password
// is entered there (or arrives in a config file the
// user moves themselves). At fetch time
// XtreamURL.completingQueryCredentials puts the
// Keychain secret back into the query, so a synced
// definition works the moment the sign-in exists.
// Favourite stream URLs never travel at all — an
// Xtream stream address embeds credentials in its
// path. iCloud Keychain for the secrets themselves was
// considered and deferred: synchronizable items plus a
// shared keychain access group is a provisioning and
// item-migration change that needs two real devices to
// prove, and M11e's sign-in entry is the honest path
// until then.
//
// Merge safety, the part that must not clobber:
// - Identity is the sanitized address for playlists
//   (hand-added slugs are per-device UUIDs; the same
//   panel added on both devices is one source, and no
//   slug is ever renamed under a stored catalog), the
//   stable id for On Demand sources, the row key for
//   favourites and resume.
// - First sync is a UNION: absence is never deletion.
//   A samples-only TV meeting an iPhone with real
//   sources gains them and loses nothing, both ways.
// - Deletions propagate only as tombstones, generated
//   by comparing this device's rows with the last
//   document this device synced — an item that was
//   there and is gone was deleted here, on purpose.
// - Per item, newest wins; a tombstone newer than the
//   item wins, an item edited after the tombstone
//   (re-added) wins back. Applying never deletes an
//   item merely for being absent from the document.
//
// KVS math (1 MB total, 1024 keys; this is ONE key):
// a playlist definition is a few hundred bytes of
// JSON, a source similar, a favourite ~150, a resume
// ~250. Caps — 500 favourites, 200 resumes, tombstones
// pruned at 180 days — keep the document near 200 KB
// in the worst realistic case, beside the small
// toggle/profile keys. The catalog is why KVS was
// never an option for data; setup is tiny.

import Foundation
import SwiftData

// MARK: - The document

// nonisolated throughout the document and logic: the
// targets build with default MainActor isolation, and
// a Sendable protocol's requirements are nonisolated —
// main-actor-isolated conformers do not conform
// (Eric's red build, Dec 10 2026). These are plain
// values and pure functions; only the engine below,
// which touches SwiftData rows, is main-actor.
nonisolated protocol SetupSyncItemV2: Codable, Equatable, Sendable {
    var syncId: String { get }
    var updatedAt: Date { get set }
    /// Field equality for change detection: everything
    /// except the timestamp and per-device identity
    /// (a playlist's slug differs across devices and
    /// must not read as an edit every sync).
    func sameFields(as other: Self) -> Bool
}

nonisolated struct SyncedPlaylistV2: SetupSyncItemV2 {
    var syncId: String
    var updatedAt: Date
    var slug: String
    var name: String
    var url: String
    var kindRaw: String
    var isEnabled: Bool
    var country: String
    var category: String
    var epgURL: String
    var epgLabel: String
    var authKindRaw: String
    var authUsername: String
    var vpnOnly: Bool
    var refererOverride: String
    var userAgentOverride: String
    var createdAt: Date
    /// Who added it (Dec 11, 2026, SourceEnablementV2):
    /// a source arriving from another device must land
    /// on for its adder alone there too, not for everyone
    /// who never touched it. Optional so a document
    /// written by an older build still decodes; nil and
    /// "" both mean a legacy row.
    var addedByProfileId: String? = nil

    func sameFields(as other: Self) -> Bool {
        var a = self; var b = other
        a.updatedAt = b.updatedAt; a.slug = b.slug
        return a == b
    }
}

nonisolated struct SyncedSourceV2: SetupSyncItemV2 {
    var syncId: String
    var updatedAt: Date
    var typeRaw: String
    var name: String
    var isEnabled: Bool
    var mediaType: String
    var licenseFilter: String
    var licenseFilterQuery: String?
    var notes: String
    var playlistId: String?
    var collection: String?
    var kind: String?
    var apiBaseUrl: String?
    var seedQueriesJSON: String
    var createdAt: Date
    /// See SyncedPlaylistV2.addedByProfileId.
    var addedByProfileId: String? = nil

    func sameFields(as other: Self) -> Bool {
        var a = self; a.updatedAt = other.updatedAt
        return a == other
    }
}

nonisolated struct SyncedProviderPrefV2: SetupSyncItemV2 {
    var syncId: String
    var updatedAt: Date
    var providerId: Int
    var name: String
    var isEnabled: Bool
    var lastSeenCategory: String

    func sameFields(as other: Self) -> Bool {
        var a = self; a.updatedAt = other.updatedAt
        return a == other
    }
}

nonisolated struct SyncedFavoriteV2: SetupSyncItemV2 {
    var syncId: String
    var updatedAt: Date
    var name: String
    var tvgId: String
    var createdAt: Date

    func sameFields(as other: Self) -> Bool {
        var a = self; a.updatedAt = other.updatedAt
        return a == other
    }
}

nonisolated struct SyncedResumeV2: SetupSyncItemV2 {
    var syncId: String
    var updatedAt: Date
    var positionSeconds: Double
    var durationSeconds: Double
    var title: String
    var year: Int
    var posterURL: String
    var group: String

    func sameFields(as other: Self) -> Bool {
        var a = self; a.updatedAt = other.updatedAt
        return a == other
    }
}

/// One Recently Viewed channel, per profile by its
/// composite history key. updatedAt IS watchedAt, so a
/// re-watch on either device wins and leads.
nonisolated struct SyncedRecentV2: SetupSyncItemV2 {
    var syncId: String
    var updatedAt: Date
    var name: String
    // watchedAt IS the field: a re-watch changes nothing
    // else, and ignoring it would keep the old stamp and
    // the channel would never move to the front elsewhere.
    func sameFields(as other: Self) -> Bool { self == other }
}

/// One imported video (YouTube/Vimeo). The list is
/// household-wide today, not per profile - resume places
/// in it already are per profile. Public watch addresses
/// only; nothing secret exists to sanitize beyond the
/// usual address scrub.
nonisolated struct SyncedImportedV2: SetupSyncItemV2 {
    var syncId: String
    var updatedAt: Date
    var platformRaw: String
    var videoId: String
    var title: String
    var posterURL: String
    var durationSec: Int
    var watchURL: String
    var playlistKey: String
    var playlistTitle: String
    /// Optional so older documents decode (PRD #6).
    var importedByProfileId: String? = nil
    func sameFields(as other: Self) -> Bool {
        var a = self; a.updatedAt = other.updatedAt
        return a == other
    }
}

nonisolated struct SetupSyncDocumentV2: Codable, Equatable, Sendable {
    var version = 1
    var playlists: [String: SyncedPlaylistV2] = [:]
    var sources: [String: SyncedSourceV2] = [:]
    var providerPrefs: [String: SyncedProviderPrefV2] = [:]
    var favorites: [String: SyncedFavoriteV2] = [:]
    var resumes: [String: SyncedResumeV2] = [:]
    /// "playlist|<id>" / "source|…" / "favorite|…" /
    /// "resume|…" / "provider|…" → when it was deleted.
    var recents: [String: SyncedRecentV2] = [:]
    var imported: [String: SyncedImportedV2] = [:]
    var tombstones: [String: Date] = [:]

    /// Missing collections mean empty: a document written
    /// before recents/imported joined must decode, or the
    /// first sync of this build would read the cloud as
    /// nothing and lose every tombstone in it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        playlists = try c.decodeIfPresent([String: SyncedPlaylistV2].self, forKey: .playlists) ?? [:]
        sources = try c.decodeIfPresent([String: SyncedSourceV2].self, forKey: .sources) ?? [:]
        providerPrefs = try c.decodeIfPresent([String: SyncedProviderPrefV2].self, forKey: .providerPrefs) ?? [:]
        favorites = try c.decodeIfPresent([String: SyncedFavoriteV2].self, forKey: .favorites) ?? [:]
        resumes = try c.decodeIfPresent([String: SyncedResumeV2].self, forKey: .resumes) ?? [:]
        recents = try c.decodeIfPresent([String: SyncedRecentV2].self, forKey: .recents) ?? [:]
        imported = try c.decodeIfPresent([String: SyncedImportedV2].self, forKey: .imported) ?? [:]
        tombstones = try c.decodeIfPresent([String: Date].self, forKey: .tombstones) ?? [:]
    }
    init() {}
    enum CodingKeys: String, CodingKey {
        case version, playlists, sources, providerPrefs
        case favorites, resumes, recents, imported, tombstones
    }
}

// MARK: - Pure logic

nonisolated enum SetupSyncLogicV2 {
    /// Per-profile stars (Dec 11, 2026): 200 a profile,
    /// 500 across all of them. A favorite is a couple of
    /// hundred bytes of JSON, so a full house stays around
    /// 100KB of the 1MB KVS budget (the whole document was
    /// 69KB the night this landed), and one heavy starrer
    /// cannot evict everyone else's list. A star past the
    /// cap stays on its own device, as history past its
    /// cap does - the cap bounds the document, never the
    /// store.
    static let favoriteCap = 500
    static let favoriteCapPerProfile = 200
    /// Per-profile history (Dec 10, 2026): 50 places a
    /// profile, 250 across all of them. A resume is a few
    /// hundred bytes of JSON, so the history half stays
    /// well under ~100KB of the 1MB KVS budget even with
    /// a full family - the old flat 200 would have let one
    /// profile evict everyone else's places.
    static let resumeCap = 250
    static let resumeCapPerProfile = 50
    static let recentCapPerProfile = 30
    static let recentCap = 150
    /// Imported: newest 500 travel. A giant playlist import
    /// stays whole on the device that imported it; KVS is
    /// 1MB for everything and this is its honest share.
    static let importedCap = 500
    static let tombstoneDays: Double = 180

    /// An address with every secret removed: URL
    /// password, and query parameters whose names say
    /// secret (password, token, key, auth, secret,
    /// credential, pass). The username stays — it is
    /// not a secret, and the fetch-time completion
    /// needs to know whose password to insert.
    static func sanitizedAddress(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.host != nil
        else { return trimmed }
        components.password = nil
        if let items = components.queryItems {
            let kept = items.filter { !isSecretParameter($0.name) }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        return components.string ?? trimmed
    }

    static func isSecretParameter(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["password", "passwd", "pass", "token", "secret",
                "api_key", "apikey", "auth", "credential", "key"]
            .contains { lower == $0 || lower.hasSuffix("_" + $0) }
    }

    /// The query username an Xtream address carries, if
    /// any — it becomes the Basic sign-in username when
    /// the row itself has none.
    static func queryUsername(_ raw: String) -> String? {
        URLComponents(string: raw)?.queryItems?
            .first { $0.name.lowercased() == "username" }?.value
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    static func hasSecret(_ raw: String) -> Bool {
        sanitizedAddress(raw) != raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// How many rows of one collection may vanish
    /// between two syncs and still read as deletions.
    /// One or two at a time is a person tidying up;
    /// three or more at once is a store that lost its
    /// rows (Dec 19, 2026: tvOS purged the Apple TV's
    /// data and every playlist "vanished" at once).
    /// Past the line the deletions are held back, not
    /// lost: the items stay in the merged document, the
    /// apply restores them here, and the diagnostics
    /// line says they were held. A deliberate clear-out
    /// of three or more between syncs is the accepted
    /// cost — it comes back once, and deleting again
    /// one or two at a time works as always.
    static let massLossThreshold = 3

    /// Stamp one collection: unchanged items keep the
    /// timestamp this device last synced them with,
    /// changed and new items are now (or their own
    /// row timestamp when the caller supplies one in
    /// `updatedAt` and `trustRowTimestamps`), and items
    /// the last document had that are gone become
    /// tombstones. No previous document, no tombstones:
    /// first sync absence is not deletion. And absence
    /// is not deletion either when the purge guard says
    /// this store cannot vouch for its rows
    /// (`allowTombstones` false), or when so many rows
    /// vanished at once that a purge is the likelier
    /// story (`massLossThreshold`): both hold the
    /// deletions back and count them in
    /// `suppressedDeletions` so the sync can say so.
    static func stamp<Item: SetupSyncItemV2>(
        current: [String: Item], previous: [String: Item]?,
        kind: String, now: Date, trustRowTimestamps: Bool = false,
        allowTombstones: Bool = true
    ) -> (items: [String: Item], tombstones: [String: Date],
          suppressedDeletions: Int) {
        var items: [String: Item] = [:]
        for (id, item) in current {
            var item = item
            if let old = previous?[id], item.sameFields(as: old) {
                item.updatedAt = old.updatedAt
            } else if previous != nil, !trustRowTimestamps {
                item.updatedAt = now
            }
            // First sync keeps the row's own dates, so a
            // years-old iPhone setup does not outrank a
            // TV edit made yesterday merely by syncing
            // today — and the union keeps both regardless.
            items[id] = item
        }
        var tombstones: [String: Date] = [:]
        var suppressed = 0
        if let previous {
            let missing = previous.keys.filter { current[$0] == nil }
            if !allowTombstones || missing.count >= massLossThreshold {
                suppressed = missing.count
            } else {
                for id in missing {
                    tombstones["\(kind)|\(id)"] = now
                }
            }
        }
        return (items, tombstones, suppressed)
    }

    /// Newest per id, tombstones honoured by time: a
    /// tombstone at or after the item removes it, an
    /// item newer than its tombstone (re-added) stays
    /// and the tombstone is spent.
    static func merge<Item: SetupSyncItemV2>(
        _ a: [String: Item], _ b: [String: Item],
        kind: String, tombstones: inout [String: Date]
    ) -> [String: Item] {
        var out = a
        for (id, item) in b {
            if let mine = out[id] {
                if item.updatedAt > mine.updatedAt { out[id] = item }
            } else {
                out[id] = item
            }
        }
        for (id, item) in Array(out) {
            let key = "\(kind)|\(id)"
            if let deletedAt = tombstones[key] {
                if deletedAt >= item.updatedAt {
                    out[id] = nil
                } else {
                    tombstones[key] = nil
                }
            }
        }
        return out
    }

    static func capped<Item: SetupSyncItemV2>(
        _ items: [String: Item], cap: Int
    ) -> [String: Item] {
        guard items.count > cap else { return items }
        let kept = items.values
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(cap)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.syncId, $0) })
    }

    /// Newest per profile first, then the total bound:
    /// one heavy watcher never evicts a child's places.
    static func cappedHistory<Item: SetupSyncItemV2>(
        _ items: [String: Item], perProfile: Int, total: Int,
        profileId: (String) -> String = {
            HistoryProfileV2.profileId(ofHistoryKey: $0)
        }
    ) -> [String: Item] {
        var byProfile: [String: [Item]] = [:]
        for item in items.values {
            byProfile[profileId(item.syncId), default: []].append(item)
        }
        let kept = byProfile.values.flatMap {
            $0.sorted { $0.updatedAt > $1.updatedAt }.prefix(perProfile)
        }
        return capped(
            Dictionary(uniqueKeysWithValues: kept.map { ($0.syncId, $0) }),
            cap: total)
    }

    /// The whole merge: this device's stamped state and
    /// the cloud's, unioned, tombstones combined
    /// (newest per key) and pruned, activity capped.
    static func merged(
        local: SetupSyncDocumentV2, cloud: SetupSyncDocumentV2,
        now: Date
    ) -> SetupSyncDocumentV2 {
        var tombstones = cloud.tombstones
        for (key, date) in local.tombstones {
            tombstones[key] = max(tombstones[key] ?? .distantPast, date)
        }
        let cutoff = now.addingTimeInterval(-tombstoneDays * 86_400)
        tombstones = tombstones.filter { $0.value > cutoff }
        var doc = SetupSyncDocumentV2()
        doc.playlists = merge(local.playlists, cloud.playlists,
                              kind: "playlist", tombstones: &tombstones)
        doc.sources = merge(local.sources, cloud.sources,
                            kind: "source", tombstones: &tombstones)
        doc.providerPrefs = merge(local.providerPrefs, cloud.providerPrefs,
                                  kind: "provider", tombstones: &tombstones)
        doc.favorites = cappedHistory(
            merge(local.favorites, cloud.favorites,
                  kind: "favorite", tombstones: &tombstones),
            perProfile: favoriteCapPerProfile, total: favoriteCap,
            profileId: { FavoriteProfileV2.profileId(ofFavoriteKey: $0) })
        doc.resumes = cappedHistory(
            merge(local.resumes, cloud.resumes,
                  kind: "resume", tombstones: &tombstones),
            perProfile: resumeCapPerProfile, total: resumeCap)
        doc.recents = cappedHistory(
            merge(local.recents, cloud.recents,
                  kind: "recent", tombstones: &tombstones),
            perProfile: recentCapPerProfile, total: recentCap)
        doc.imported = capped(
            merge(local.imported, cloud.imported,
                  kind: "imported", tombstones: &tombstones),
            cap: importedCap)
        doc.tombstones = tombstones
        return doc
    }
}

// MARK: - The engine

/// One synchronize: read this device's rows, stamp them
/// against the last document this device synced, merge
/// with the cloud's, apply the result here (upserts and
/// tombstoned deletions only — absence deletes
/// nothing), and write the merged document back to both
/// places when it changed. User-scale reads only; the
/// catalog is never touched except the purge a remote
/// source deletion owes, in the admin actor.
@MainActor
enum SetupSyncEngineV2 {
    static let cloudKey = "setup.v2"
    private static let snapshotKey = "setupSync.lastDocument.v2"

    /// The last synchronize in one line, for Settings →
    /// iCloud sync and Diagnostics (Dec 19, 2026: the
    /// next purge must be diagnosable from one screen,
    /// not from a theory).
    static let lastRunKey = "setupSync.lastRun.v2"
    /// The purge guard's mismatch alarm, when it fires.
    static let alarmKey = "setupSync.alarm.v2"

    /// One synchronize, under the purge guard
    /// (SetupPurgeGuardV2). Returns a short plain note
    /// for the sync summary when something a person
    /// would want to know happened — a restore, held
    /// deletions, a paused sync, the alarm — and nil
    /// for an ordinary round.
    @discardableResult
    static func synchronize(context: ModelContext, now: Date = Date()) -> String? {
        let store = NSUbiquitousKeyValueStore.default
        let previous = decode(UserDefaults.standard.data(forKey: snapshotKey))
        // An unread cloud document is UNKNOWN, never
        // empty: the key may simply not have downloaded
        // yet, and treating it as empty is how a fresh
        // store's samples-only document replaced the
        // household's (Dec 19, 2026).
        let cloudDoc = decode(store.data(forKey: cloudKey))
        let cloudKnown = cloudDoc != nil
        let cloud = cloudDoc ?? SetupSyncDocumentV2()
        let marker = readMarker()
        let storeCreatedAt = currentStoreCreatedAt()
        let recreated = SetupPurgeGuardV2.storeRecreated(
            markerStoreCreatedAt: marker?.storeCreatedAt,
            currentStoreCreatedAt: storeCreatedAt)
        let hasSyncedBefore = previous != nil || marker != nil
        // The tombstone decision needs no local counts:
        // a recreated store, or a device that has synced
        // before facing an unread document, cannot vouch
        // for missing rows.
        let mayTombstone = !(recreated || (!cloudKnown && hasSyncedBefore))
        let stamped = stampedLocal(
            context: context, previous: previous, now: now,
            allowTombstones: mayTombstone)
        let local = stamped.doc
        let userPlaylists = local.playlists.values
            .filter { !SetupPurgeGuardV2.isSampleSlug($0.slug) }.count
        let userSources = local.sources.values
            .filter { !SetupPurgeGuardV2.isSampleSlug($0.syncId) }.count
        let assessment = SetupPurgeGuardV2.assess(
            localUserPlaylists: userPlaylists,
            localPlaylists: local.playlists.count,
            localUserSources: userSources,
            localSources: local.sources.count,
            cloudKnown: cloudKnown, cloudPlaylists: cloud.playlists.count,
            hasPreviousSnapshot: previous != nil, marker: marker,
            storeRecreated: recreated, now: now)
        let merged = SetupSyncLogicV2.merged(local: local, cloud: cloud, now: now)
        let applied = apply(merged, context: context)
        if assessment.mayWrite, let data = try? JSONEncoder().encode(merged) {
            if store.data(forKey: cloudKey) != data {
                store.set(data, forKey: cloudKey)
            }
            if UserDefaults.standard.data(forKey: snapshotKey) != data {
                UserDefaults.standard.set(data, forKey: snapshotKey)
            }
            // The marker follows the merged truth — and
            // ONLY a published truth: a read-only round
            // (a purge, an unread document, the alarm)
            // must never rewrite the memory of what this
            // device had.
            writeMarker(SetupPurgeGuardV2.Marker(
                playlistCount: merged.playlists.values
                    .filter { !SetupPurgeGuardV2.isSampleSlug($0.slug) }.count,
                sourceCount: merged.sources.count,
                profileCount: (try? context.fetch(
                    FetchDescriptor<ViewingProfileV2>()))?.count ?? 0,
                storeCreatedAt: storeCreatedAt,
                docHash: SyncMergeV2.hash(
                    String(decoding: data, as: UTF8.self)),
                updatedAt: now))
        }
        // Diagnostics land in UserDefaults ONLY when the
        // line actually changes (Dec 19, 2026, the freeze
        // after the merge stack): ICloudSettingsSync
        // observes UserDefaults.didChangeNotification and
        // schedules a push for any change it did not make
        // itself, and the old line carried the current
        // time, so it differed on EVERY round — each round
        // scheduled the next, forever, a full sync per
        // second on the main actor. The app froze,
        // Settings spun untappably, and the constant
        // republishing could blow the stack mid-body in
        // Settings. The line is now built from facts only
        // (no clock — lastRunLine) and written only when
        // it differs from the stored one, and the alarm
        // key is touched only when it changes: a
        // steady-state round writes nothing here at all.
        let line = lastRunLine(
            storeCreatedAt: storeCreatedAt,
            storeRecreated: assessment.storeRecreated,
            cloudKnown: cloudKnown,
            cloudPlaylists: cloud.playlists.count,
            cloudSources: cloud.sources.count,
            restoredPlaylists: applied.playlists,
            restoredSources: applied.sources,
            suppressedDeletions: stamped.suppressedDeletions,
            mayWrite: assessment.mayWrite,
            alarm: assessment.mismatchAlarm)
        let defaults = UserDefaults.standard
        if defaults.string(forKey: lastRunKey) != line {
            defaults.set(line, forKey: lastRunKey)
        }
        if let alarm = assessment.mismatchAlarm {
            if defaults.string(forKey: alarmKey) != alarm {
                defaults.set(alarm, forKey: alarmKey)
            }
        } else if defaults.object(forKey: alarmKey) != nil {
            defaults.removeObject(forKey: alarmKey)
        }
        if let alarm = assessment.mismatchAlarm { return alarm }
        if applied.playlists > 0 || applied.sources > 0 {
            return "Restored \(applied.playlists) playlist"
                + (applied.playlists == 1 ? "" : "s")
                + " and \(applied.sources) source"
                + (applied.sources == 1 ? "" : "s") + " from iCloud."
        }
        if stamped.suppressedDeletions > 0 {
            return "\(stamped.suppressedDeletions) deletions were held back: "
                + "that many rows vanished at once, which reads as a "
                + "storage purge, not a clear-out."
        }
        if !assessment.mayWrite {
            return "Setup sync paused this round: the iCloud document "
                + "has not arrived yet, so nothing was published."
        }
        return nil
    }

    /// The diagnostics line for one round, from facts
    /// only — deliberately NO current time in it, so two
    /// rounds with the same facts produce the same line
    /// and the second writes nothing (see the freeze note
    /// in synchronize). Pure; pinned by
    /// SetupSyncDiagnosticsTests.
    nonisolated static func lastRunLine(
        storeCreatedAt: Date?, storeRecreated: Bool,
        cloudKnown: Bool, cloudPlaylists: Int, cloudSources: Int,
        restoredPlaylists: Int, restoredSources: Int,
        suppressedDeletions: Int, mayWrite: Bool, alarm: String?
    ) -> String {
        let created = storeCreatedAt.map {
            $0.formatted(date: .abbreviated, time: .standard)
        } ?? "unknown"
        var facts: [String] = [
            "Setup sync: store created \(created)"
                + (storeRecreated
                    ? " (recreated since the last sync — deletions held back)"
                    : ""),
            cloudKnown
                ? "iCloud document read (\(cloudPlaylists) playlists, \(cloudSources) sources)"
                : "iCloud document not available yet",
            "restored \(restoredPlaylists) playlists and \(restoredSources) sources here",
        ]
        if suppressedDeletions > 0 {
            facts.append("\(suppressedDeletions) deletions held back (rows vanished together — a purge reads the same as a clear-out, and a purge must not win)")
        }
        if !mayWrite {
            facts.append("sync is read-only this round: nothing was published to iCloud")
        }
        if let alarm { facts.append(alarm) }
        return facts.joined(separator: "; ") + "."
    }

    /// When the on-disk store file was created — a
    /// purge-and-recreate shows a younger file than the
    /// one the marker remembers. Best-effort: no file
    /// (tests, previews) proves nothing.
    private static func currentStoreCreatedAt() -> Date? {
        let url = RebuildSchema.storeURL
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        return attributes?[.creationDate] as? Date
    }

    private static func readMarker() -> SetupPurgeGuardV2.Marker? {
        guard let raw = KeychainHelper.setupMarkerRecord,
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(
            SetupPurgeGuardV2.Marker.self, from: data)
    }

    private static func writeMarker(_ marker: SetupPurgeGuardV2.Marker) {
        guard let data = try? JSONEncoder().encode(marker),
              let raw = String(data: data, encoding: .utf8) else { return }
        KeychainHelper.setupMarkerRecord = raw
    }

    private static func decode(_ data: Data?) -> SetupSyncDocumentV2? {
        data.flatMap { try? JSONDecoder().decode(SetupSyncDocumentV2.self, from: $0) }
    }

    // MARK: Local rows → stamped document

    private static func stampedLocal(
        context: ModelContext, previous: SetupSyncDocumentV2?, now: Date,
        allowTombstones: Bool = true
    ) -> (doc: SetupSyncDocumentV2, suppressedDeletions: Int) {
        var doc = SetupSyncDocumentV2()
        var tombstones: [String: Date] = [:]
        var suppressed = 0

        let playlists = (try? context.fetch(FetchDescriptor<PlaylistV2>())) ?? []
        var playlistItems: [String: SyncedPlaylistV2] = [:]
        for row in playlists {
            let item = playlistItem(row)
            playlistItems[item.syncId] = item
        }
        let p = SetupSyncLogicV2.stamp(
            current: playlistItems, previous: previous?.playlists,
            kind: "playlist", now: now,
            allowTombstones: allowTombstones)
        doc.playlists = p.items; tombstones.merge(p.tombstones) { max($0, $1) }
        suppressed += p.suppressedDeletions

        let sources = (try? context.fetch(FetchDescriptor<OnDemandSourceV2>())) ?? []
        var sourceItems: [String: SyncedSourceV2] = [:]
        for row in sources {
            sourceItems[row.id] = SyncedSourceV2(
                syncId: row.id, updatedAt: row.createdAt, typeRaw: row.typeRaw,
                name: row.name, isEnabled: row.isEnabled, mediaType: row.mediaType,
                licenseFilter: row.licenseFilter,
                licenseFilterQuery: row.licenseFilterQuery, notes: row.notes,
                playlistId: row.playlistId, collection: row.collection,
                kind: row.kind,
                apiBaseUrl: row.apiBaseUrl.map(SetupSyncLogicV2.sanitizedAddress),
                seedQueriesJSON: row.seedQueriesJSON, createdAt: row.createdAt,
                addedByProfileId: row.addedByProfileId)
        }
        let s = SetupSyncLogicV2.stamp(
            current: sourceItems, previous: previous?.sources,
            kind: "source", now: now,
            allowTombstones: allowTombstones)
        doc.sources = s.items; tombstones.merge(s.tombstones) { max($0, $1) }
        suppressed += s.suppressedDeletions

        let prefs = (try? context.fetch(FetchDescriptor<WatchProviderPrefV2>())) ?? []
        var prefItems: [String: SyncedProviderPrefV2] = [:]
        for row in prefs {
            let id = String(row.providerId)
            prefItems[id] = SyncedProviderPrefV2(
                syncId: id, updatedAt: now, providerId: row.providerId,
                name: row.name, isEnabled: row.isEnabled,
                lastSeenCategory: row.lastSeenCategory)
        }
        let v = SetupSyncLogicV2.stamp(
            current: prefItems, previous: previous?.providerPrefs,
            kind: "provider", now: now,
            allowTombstones: allowTombstones)
        doc.providerPrefs = v.items; tombstones.merge(v.tombstones) { max($0, $1) }
        suppressed += v.suppressedDeletions

        let favorites = (try? context.fetch(FetchDescriptor<FavoriteV2>())) ?? []
        var favoriteItems: [String: SyncedFavoriteV2] = [:]
        // Assigned rows only, as history: a legacy shared
        // row is the migration's, and syncing its bare id
        // back out would resurrect the shared table on a
        // device that already split it.
        for row in favorites where !row.profileId.isEmpty {
            favoriteItems[row.key] = SyncedFavoriteV2(
                syncId: row.key, updatedAt: row.createdAt, name: row.name,
                tvgId: row.tvgId, createdAt: row.createdAt)
        }
        let f = SetupSyncLogicV2.stamp(
            current: favoriteItems, previous: previous?.favorites,
            kind: "favorite", now: now, trustRowTimestamps: true,
            allowTombstones: allowTombstones)
        doc.favorites = f.items; tombstones.merge(f.tombstones) { max($0, $1) }
        suppressed += f.suppressedDeletions

        let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>())) ?? []
        var resumeItems: [String: SyncedResumeV2] = [:]
        for row in resumes where !row.profileId.isEmpty {
            resumeItems[row.key] = SyncedResumeV2(
                syncId: row.key, updatedAt: row.updatedAt,
                positionSeconds: row.positionSeconds,
                durationSeconds: row.durationSeconds, title: row.title,
                year: row.year,
                posterURL: SetupSyncLogicV2.sanitizedAddress(row.posterURL),
                group: row.group)
        }
        let r = SetupSyncLogicV2.stamp(
            current: resumeItems, previous: previous?.resumes,
            kind: "resume", now: now, trustRowTimestamps: true,
            allowTombstones: allowTombstones)
        doc.resumes = r.items; tombstones.merge(r.tombstones) { max($0, $1) }
        suppressed += r.suppressedDeletions

        let recents = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>())) ?? []
        var recentItems: [String: SyncedRecentV2] = [:]
        for row in recents where !row.profileId.isEmpty {
            recentItems[row.key] = SyncedRecentV2(
                syncId: row.key, updatedAt: row.watchedAt, name: row.name)
        }
        // trustRowTimestamps: watchedAt is the truth, and a
        // clear becomes tombstones stamped now, so clearing
        // on one device clears the other instead of the
        // other resurrecting the list.
        let w = SetupSyncLogicV2.stamp(
            current: recentItems, previous: previous?.recents,
            kind: "recent", now: now, trustRowTimestamps: true,
            allowTombstones: allowTombstones)
        doc.recents = w.items; tombstones.merge(w.tombstones) { max($0, $1) }
        suppressed += w.suppressedDeletions

        let imported = (try? context.fetch(FetchDescriptor<ImportedVideoV2>())) ?? []
        var importedItems: [String: SyncedImportedV2] = [:]
        for row in imported {
            importedItems[row.key] = SyncedImportedV2(
                syncId: row.key, updatedAt: row.importedAt,
                platformRaw: row.platformRaw, videoId: row.videoId,
                title: row.title,
                posterURL: SetupSyncLogicV2.sanitizedAddress(row.posterURL),
                durationSec: row.durationSec,
                watchURL: SetupSyncLogicV2.sanitizedAddress(row.watchURL),
                playlistKey: row.playlistKey, playlistTitle: row.playlistTitle,
                importedByProfileId: row.importedByProfileId)
        }
        let i = SetupSyncLogicV2.stamp(
            current: importedItems, previous: previous?.imported,
            kind: "imported", now: now,
            allowTombstones: allowTombstones)
        doc.imported = i.items; tombstones.merge(i.tombstones) { max($0, $1) }
        suppressed += i.suppressedDeletions


        doc.tombstones = tombstones
        return (doc, suppressed)
    }

    private static func playlistItem(_ row: PlaylistV2) -> SyncedPlaylistV2 {
        let url = SetupSyncLogicV2.sanitizedAddress(row.url)
        var authKind = row.authKindRaw
        var username = row.authUsername
        if authKind == PlaylistAuthKind.none.rawValue,
           SetupSyncLogicV2.hasSecret(row.url),
           let queryUser = SetupSyncLogicV2.queryUsername(row.url) {
            // The password lived in the address; the
            // synced definition carries the sign-in's
            // shape and username, never the password.
            authKind = PlaylistAuthKind.basic.rawValue
            username = queryUser
        }
        return SyncedPlaylistV2(
            syncId: url, updatedAt: row.createdAt, slug: row.slug,
            name: row.name, url: url, kindRaw: row.kindRaw,
            isEnabled: row.isEnabled, country: row.country,
            category: row.category,
            epgURL: SetupSyncLogicV2.sanitizedAddress(row.epgURL),
            epgLabel: row.epgLabel, authKindRaw: authKind,
            authUsername: username, vpnOnly: row.vpnOnly,
            refererOverride: row.refererOverride,
            userAgentOverride: row.userAgentOverride,
            createdAt: row.createdAt,
            addedByProfileId: row.addedByProfileId)
    }

    // MARK: Apply

    /// Applies the merged document; returns how many
    /// playlists and sources were INSERTED here — the
    /// restore count the purge guard reports (updating
    /// an existing row is not a restore).
    private static func apply(
        _ doc: SetupSyncDocumentV2, context: ModelContext
    ) -> (playlists: Int, sources: Int) {
        var changed = false
        var insertedPlaylists = 0
        var insertedSources = 0
        let container = context.container

        // Per-profile Recently Watched switches (Dec 19,
        // 2026): a profile whose Hide adult content in
        // Recently Watched is on never RECEIVES adult
        // resume / recent rows from sync either - the
        // recording ban is the profile's, not the
        // device's, so one device's looser moment cannot
        // reseed another's lists. A profile this device
        // has not applied yet defaults to the setting's
        // own default: on.
        let hideAdultByProfile: [String: Bool] = Dictionary(
            uniqueKeysWithValues: ((try? context.fetch(
                FetchDescriptor<ViewingProfileV2>())) ?? [])
                .map { ($0.id, $0.settings.hideAdultInRecentlyWatched) })
        func hidesAdultRecents(_ profileId: String) -> Bool {
            hideAdultByProfile[profileId] ?? true
        }
        // The doc's recent channels, classified once by
        // the same rule the Guide uses; a channel this
        // device's catalog does not hold cannot be
        // classified and is left alone.
        let recentKeyList = Array(Set(doc.recents.keys
            .map { HistoryProfileV2.contentKey(ofHistoryKey: $0) }))
        let recentChannels = recentKeyList.isEmpty ? [] : ((try? context.fetch(
            FetchDescriptor<ChannelV2>(
                predicate: #Predicate { recentKeyList.contains($0.key) }))) ?? [])
        let adultRecentKeys = Set(recentChannels
            .filter {
                AdultRecentsGuardV2.isAdultChannel(
                    categoryKeys: $0.categoryKeys)
            }
            .map(\.key))

        // Playlists: matched by sanitized address, local
        // slug always kept, a local address carrying its
        // own credentials never overwritten by the
        // sanitized synced one.
        let playlists = (try? context.fetch(FetchDescriptor<PlaylistV2>())) ?? []
        var byAddress: [String: PlaylistV2] = [:]
        for row in playlists {
            byAddress[SetupSyncLogicV2.sanitizedAddress(row.url)] = row
        }
        for (id, item) in doc.playlists {
            if let row = byAddress[id] {
                if row.name != item.name || row.kindRaw != item.kindRaw
                    || row.isEnabled != item.isEnabled || row.vpnOnly != item.vpnOnly
                    || row.country != item.country || row.category != item.category
                    || row.epgLabel != item.epgLabel
                    || row.refererOverride != item.refererOverride
                    || row.userAgentOverride != item.userAgentOverride {
                    row.name = item.name; row.kindRaw = item.kindRaw
                    row.isEnabled = item.isEnabled; row.vpnOnly = item.vpnOnly
                    row.country = item.country; row.category = item.category
                    row.epgLabel = item.epgLabel
                    row.refererOverride = item.refererOverride
                    row.userAgentOverride = item.userAgentOverride
                    changed = true
                }
                if SetupSyncLogicV2.sanitizedAddress(row.epgURL) != item.epgURL {
                    row.epgURL = item.epgURL; changed = true
                }
                // Sign-in shape only fills a gap: a device
                // that has its own sign-in keeps it.
                if row.authKind == .none, item.authKindRaw != PlaylistAuthKind.none.rawValue {
                    row.authKindRaw = item.authKindRaw
                    row.authUsername = item.authUsername
                    changed = true
                }
                // The adder only fills a gap: provenance
                // never changes hands.
                if row.addedByProfileId.isEmpty,
                   let adder = item.addedByProfileId, !adder.isEmpty {
                    row.addedByProfileId = adder
                    changed = true
                }
            } else {
                let slug = playlists.contains { $0.slug == item.slug }
                    ? "user-\(UUID().uuidString)" : item.slug
                let row = PlaylistV2(
                    slug: slug, name: item.name, url: item.url,
                    kind: PlaylistKind(rawValue: item.kindRaw) ?? .live,
                    isEnabled: item.isEnabled, country: item.country,
                    category: item.category, epgURL: item.epgURL,
                    epgLabel: item.epgLabel,
                    authKind: PlaylistAuthKind(rawValue: item.authKindRaw) ?? .none,
                    authUsername: item.authUsername, vpnOnly: item.vpnOnly,
                    refererOverride: item.refererOverride,
                    userAgentOverride: item.userAgentOverride,
                    createdAt: item.createdAt)
                row.addedByProfileId = item.addedByProfileId ?? ""
                context.insert(row)
                changed = true
                insertedPlaylists += 1
            }
        }
        for (key, _) in doc.tombstones where key.hasPrefix("playlist|") {
            let id = String(key.dropFirst("playlist|".count))
            if doc.playlists[id] == nil, let row = byAddress[id] {
                let slug = row.slug
                KeychainHelper.deletePlaylistSecret(forSlug: slug)
                context.delete(row)
                changed = true
                Task { _ = await SourceAdminService(container: container)
                    .purgePlaylist(slug: slug) }
            }
        }

        let sources = (try? context.fetch(FetchDescriptor<OnDemandSourceV2>())) ?? []
        let sourceById = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        for (id, item) in doc.sources {
            if let row = sourceById[id] {
                if row.name != item.name || row.isEnabled != item.isEnabled
                    || row.notes != item.notes {
                    row.name = item.name; row.isEnabled = item.isEnabled
                    row.notes = item.notes; changed = true
                }
                if row.addedByProfileId.isEmpty,
                   let adder = item.addedByProfileId, !adder.isEmpty {
                    row.addedByProfileId = adder
                    changed = true
                }
            } else {
                let row = OnDemandSourceV2(
                    id: item.syncId,
                    type: OnDemandSourceType(rawValue: item.typeRaw) ?? .archive_collection,
                    name: item.name, isEnabled: item.isEnabled,
                    mediaType: item.mediaType, licenseFilter: item.licenseFilter,
                    licenseFilterQuery: item.licenseFilterQuery, notes: item.notes,
                    playlistId: item.playlistId, collection: item.collection,
                    kind: item.kind, apiBaseUrl: item.apiBaseUrl,
                    seedQueriesJSON: item.seedQueriesJSON,
                    createdAt: item.createdAt)
                row.addedByProfileId = item.addedByProfileId ?? ""
                context.insert(row)
                changed = true
                insertedSources += 1
            }
        }
        for (key, _) in doc.tombstones where key.hasPrefix("source|") {
            let id = String(key.dropFirst("source|".count))
            if doc.sources[id] == nil, let row = sourceById[id] {
                context.delete(row); changed = true
                Task { _ = await SourceAdminService(container: container)
                    .purgeFilmSources(slug: id) }
            }
        }

        let prefs = (try? context.fetch(FetchDescriptor<WatchProviderPrefV2>())) ?? []
        let prefById = Dictionary(uniqueKeysWithValues: prefs.map { (String($0.providerId), $0) })
        for (id, item) in doc.providerPrefs {
            if let row = prefById[id] {
                if row.isEnabled != item.isEnabled || row.name != item.name {
                    row.isEnabled = item.isEnabled; row.name = item.name
                    changed = true
                }
            } else {
                context.insert(WatchProviderPrefV2(
                    providerId: item.providerId, name: item.name,
                    isEnabled: item.isEnabled,
                    lastSeenCategory: item.lastSeenCategory))
                changed = true
            }
        }

        let favorites = (try? context.fetch(FetchDescriptor<FavoriteV2>())) ?? []
        let favoriteByKey = Dictionary(uniqueKeysWithValues: favorites.map { ($0.key, $0) })
        for (id, item) in doc.favorites where favoriteByKey[id] == nil {
            // No stream address: it never travelled (see
            // the file header). The channel key finds the
            // channel in this device's own catalog; the
            // composite id says whose star it is. A legacy
            // bare id (the other device had not updated
            // yet) lands unassigned and the migration below
            // copies it to the standard profiles - never
            // the active one, who might be a child.
            context.insert(FavoriteV2(
                key: FavoriteProfileV2.channelKey(ofFavoriteKey: id),
                name: item.name, tvgId: item.tvgId,
                createdAt: item.createdAt,
                profileId: FavoriteProfileV2.profileId(ofFavoriteKey: id)))
            changed = true
        }
        for (key, _) in doc.tombstones where key.hasPrefix("favorite|") {
            let id = String(key.dropFirst("favorite|".count))
            if doc.favorites[id] == nil, let row = favoriteByKey[id] {
                context.delete(row); changed = true
            }
        }

        let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>())) ?? []
        let resumeByKey = Dictionary(uniqueKeysWithValues: resumes.map { ($0.key, $0) })
        for (id, item) in doc.resumes {
            if !AdultRecentsGuardV2.shouldRecordFilm(
                group: item.group,
                hideAdult: hidesAdultRecents(
                    HistoryProfileV2.profileId(ofHistoryKey: id))) {
                continue
            }
            if let row = resumeByKey[id] {
                if item.updatedAt > row.updatedAt {
                    row.positionSeconds = item.positionSeconds
                    row.durationSeconds = item.durationSeconds
                    row.updatedAt = item.updatedAt
                    row.title = item.title; row.year = item.year
                    row.posterURL = item.posterURL; row.group = item.group
                    changed = true
                }
            } else {
                // Composite id = profile + content. A
                // legacy bare id lands unassigned and the
                // launch migration gives it to the oldest
                // standard profile - never the active one,
                // who might be a child.
                context.insert(ResumePositionV2(
                    key: HistoryProfileV2.contentKey(ofHistoryKey: id),
                    positionSeconds: item.positionSeconds,
                    durationSeconds: item.durationSeconds,
                    updatedAt: item.updatedAt, title: item.title,
                    year: item.year, posterURL: item.posterURL,
                    group: item.group,
                    profileId: HistoryProfileV2.profileId(ofHistoryKey: id)))
                changed = true
            }
        }
        for (key, _) in doc.tombstones where key.hasPrefix("resume|") {
            let id = String(key.dropFirst("resume|".count))
            if doc.resumes[id] == nil, let row = resumeByKey[id] {
                context.delete(row); changed = true
            }
        }

        let recents = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>())) ?? []
        let recentByKey = Dictionary(uniqueKeysWithValues: recents.map { ($0.key, $0) })
        for (id, item) in doc.recents {
            if hidesAdultRecents(
                HistoryProfileV2.profileId(ofHistoryKey: id)),
               adultRecentKeys.contains(
                   HistoryProfileV2.contentKey(ofHistoryKey: id)) {
                continue
            }
            if let row = recentByKey[id] {
                if item.updatedAt > row.watchedAt {
                    row.watchedAt = item.updatedAt; row.name = item.name
                    changed = true
                }
            } else {
                context.insert(RecentlyWatchedV2(
                    key: HistoryProfileV2.contentKey(ofHistoryKey: id),
                    name: item.name, watchedAt: item.updatedAt,
                    profileId: HistoryProfileV2.profileId(ofHistoryKey: id)))
                changed = true
            }
        }
        for (key, _) in doc.tombstones where key.hasPrefix("recent|") {
            let id = String(key.dropFirst("recent|".count))
            if doc.recents[id] == nil, let row = recentByKey[id] {
                context.delete(row); changed = true
            }
        }

        let imported = (try? context.fetch(FetchDescriptor<ImportedVideoV2>())) ?? []
        let importedByKey = Dictionary(uniqueKeysWithValues: imported.map { ($0.key, $0) })
        for (id, item) in doc.imported where importedByKey[id] == nil {
            let row = ImportedVideoV2(
                platform: ImportedVideoPlatform(rawValue: item.platformRaw) ?? .youtube,
                videoId: item.videoId, title: item.title,
                posterURL: item.posterURL, durationSec: item.durationSec,
                watchURL: item.watchURL, playlistKey: item.playlistKey,
                playlistTitle: item.playlistTitle, importedAt: item.updatedAt)
            row.importedByProfileId = item.importedByProfileId ?? ""
            context.insert(row)
            changed = true
        }
        for (key, _) in doc.tombstones where key.hasPrefix("imported|") {
            let id = String(key.dropFirst("imported|".count))
            if doc.imported[id] == nil, let row = importedByKey[id] {
                context.delete(row); changed = true
            }
        }

        if changed { try? context.save(); CatalogInvalidationV2.shared.bump() }
        // Legacy shared stars that just arrived split now,
        // not at the next launch: the snapshot still holds
        // the bare ids, so the next stamped sync tombstones
        // them and the copies are the only truth left.
        FavoritesProfileV2.migrateSharedFavorites(context: context)
        return (insertedPlaylists, insertedSources)
    }
}
