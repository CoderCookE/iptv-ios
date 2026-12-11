// SyncMergeV2.swift
//
// Per-record reconciliation for profiles and toggles
// (Eric, Dec 10, 2026 23:34-23:38 EST: "I renamed a
// profile, clicked sync now, but the name doesn't appear
// on the apple tv"; "clicking sync now doesn't change
// any of the sync data").
//
// The bug, exactly: Sync Now pulled FIRST under the
// "cloud wins" policy, so the cloud's old profile name
// overwrote the rename on the iPhone itself, and the
// push that followed faithfully pushed the old name
// back. The periodic 90-second pull could do the same.
// Profiles had no per-record timestamps at all - whole
// dictionary, whoever pulled last lost. Toggles were
// the same shape. SetupSyncV2 (sources, favorites,
// resume, providers) already merged per record with
// timestamps and tombstones; this brings profiles and
// toggles to the same contract:
//
//   - Every record carries when it last CHANGED, detected
//     by content hash against the last synced hash, so
//     every mutation site (rename, kind, PIN, approvals
//     in the settings JSON, any toggle) is covered
//     without trusting each site to remember a stamp.
//   - Merge is per record, newest wins. Concurrent edits
//     to DIFFERENT profiles or toggles both survive.
//     Concurrent edits to the SAME record: the later
//     clock wins, whole record - stated, not hidden.
//   - A tombstone newer than the record deletes it; an
//     edit newer than the tombstone wins back.
//   - Read-merge-write client-side, because KVS itself
//     is last-write-wins per key. Two devices writing
//     the same key in the same instant can still lose
//     one merge until the next sync re-merges from the
//     loser's local rows - the records are still on that
//     device, so the next sync restores them, as long as
//     that device syncs again. Per-record KVS keys or
//     CloudKit would close even that; costs in REBUILD.md.
//   - Clock skew: timestamps are device clocks. A device
//     minutes fast wins ties it should not; Apple devices
//     on automatic time make this a footnote, not a fix.

import Foundation

nonisolated struct SyncedProfileRecordV2: Equatable, Sendable {
    var id: String
    var name: String
    var settingsJSON: String
    var createdAt: Double
    var updatedAt: Double

    var contentHash: String {
        SyncMergeV2.hash(name + "\u{1}" + settingsJSON)
    }
}

nonisolated enum SyncMergeV2 {
    /// FNV-1a, stable across launches and devices
    /// (Swift's Hasher is seeded per process).
    static func hash(_ string: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        return String(value, radix: 16)
    }

    /// The stamp a local record carries into a merge:
    /// the recorded one when the content is what was last
    /// synced, now when it changed (or was never synced
    /// and differs from the cloud), the cloud's when the
    /// content already matches the cloud.
    static func localStamp(
        contentHash: String,
        recorded: (stamp: Double, hash: String)?,
        remote: (stamp: Double, hash: String)?,
        now: Double
    ) -> Double {
        if let recorded, recorded.hash == contentHash {
            return recorded.stamp
        }
        if recorded == nil, let remote, remote.hash == contentHash {
            return remote.stamp
        }
        return now
    }

    /// Profiles, per record. Returns the winners and the
    /// ids a newer tombstone deletes.
    static func mergeProfiles(
        local: [SyncedProfileRecordV2],
        remote: [SyncedProfileRecordV2],
        tombstones: [String: Double]
    ) -> (records: [SyncedProfileRecordV2], deleted: [String]) {
        var byId: [String: SyncedProfileRecordV2] = [:]
        for record in remote { byId[record.id] = record }
        for record in local {
            if let theirs = byId[record.id] {
                // Newest wins; an exact tie keeps local,
                // the device the user is standing at.
                if record.updatedAt >= theirs.updatedAt {
                    byId[record.id] = record
                }
            } else {
                byId[record.id] = record
            }
        }
        var deleted: [String] = []
        for (id, record) in byId {
            if let deletedAt = tombstones[id], deletedAt >= record.updatedAt {
                deleted.append(id)
            }
        }
        for id in deleted { byId[id] = nil }
        return (byId.values.sorted { $0.createdAt < $1.createdAt }, deleted.sorted())
    }

    /// One toggle key: newest wins, tie keeps local.
    static func toggleWinner(
        local: (value: String, stamp: Double),
        remote: (value: String, stamp: Double)?
    ) -> (value: String, stamp: Double) {
        guard let remote, remote.stamp > local.stamp else { return local }
        return remote
    }
}

/// The parent PIN, synced as its salted hash (Eric, Dec 10,
/// 2026 23:45: two PINs stay separate, but the parent PIN
/// should not drift per device). KVS carries only
/// "stamp|salt|hash", never the PIN; the Keychain stays the
/// local store. One household, simple rules: the first
/// device to sync a PIN wins the migration (a different
/// never-synced PIN on another device yields, plainly),
/// and after that the newest deliberate change wins. A
/// device with no PIN adopts the synced one.
nonisolated enum ParentPinSyncV2 {
    /// Winner record + stamp, or nil when nobody has a PIN.
    /// `recordedHash` is the hash of the local record at its
    /// last sync; nil means this device never synced one.
    static func winner(
        local: String?, recorded: (stamp: Double, hash: String)?,
        remote: (record: String, stamp: Double)?, now: Double
    ) -> (record: String, stamp: Double)? {
        guard let local, !local.isEmpty else { return remote }
        guard let remote else {
            // First sync ever: this device's PIN is the PIN.
            if let recorded, recorded.hash == SyncMergeV2.hash(local) {
                return (local, recorded.stamp)
            }
            return (local, now)
        }
        if local == remote.record { return remote }
        guard let recorded else { return remote }
        if recorded.hash != SyncMergeV2.hash(local) {
            return (local, now) // changed here since last sync
        }
        return remote.stamp >= recorded.stamp
            ? remote : (local, recorded.stamp)
    }
    static func encode(_ winner: (record: String, stamp: Double)) -> String {
        "\(winner.stamp)|\(winner.record)"
    }
    static func decode(_ raw: String?) -> (record: String, stamp: Double)? {
        guard let raw, let cut = raw.firstIndex(of: "|"),
              let stamp = Double(raw[..<cut]) else { return nil }
        let record = String(raw[raw.index(after: cut)...])
        return record.isEmpty ? nil : (record, stamp)
    }
}

/// Fresh install, profiles last (Eric, Dec 11, 2026
/// 08:53-08:55 EST: a fresh iPhone install synced the
/// playlists in but the profile gate showed only
/// Default; "the Eric profile does eventually show
/// up"). Sync was never broken and the merge above was
/// never the problem: on iPhone nothing started
/// ICloudSettingsSync until ContentView's task, which
/// runs only AFTER a profile is picked, so the gate
/// could not show a synced profile on a first launch
/// no matter how long he waited at it. Entering the
/// seeded Default was what started sync; one reconcile
/// then inserted the profiles and the playlists
/// together (profiles first), and the playlists only
/// LOOKED first because the Guide he was standing in
/// re-queries live while the picker was already behind
/// him. The TV never had it: its root starts sync
/// beside the gate and the gate's query refreshes.
///
/// The fix has three parts, and this file holds the
/// decisions so the tests can pin them: sync starts in
/// the gate (ICloudSettingsSync.startForProfileGate),
/// a device that looks fresh waits a bounded beat for
/// iCloud's first delivery before the picker settles,
/// and the seeded Default retires when real synced
/// profiles arrive and nobody ever used it.
///
/// What "untouched" means, from the actual model: still
/// named Default, settings still the factory
/// ProfileSettings (no kind, PIN, approvals, source
/// switches, hidden categories or toggle ever saved
/// into it - the seed snapshots an empty UserDefaults,
/// which is the factory settings exactly), no
/// favorites, recently-watched or resume rows under
/// its id, and no kids profile naming it as parent.
/// Anything else is a used profile and is kept whole,
/// duplicate-looking or not: an extra card is a
/// nuisance, a deleted profile is data loss.
nonisolated struct LocalProfileFactsV2: Equatable, Sendable {
    var id: String
    var name: String
    var settingsAreFactoryDefaults: Bool
    var hasActivity: Bool
    var isKidsParent: Bool
    /// This device seeded it (the marker
    /// ensureDefaultProfile writes), as opposed to a
    /// Default the household already knows.
    var seededOnThisDevice: Bool

    var isUntouchedDefault: Bool {
        name == "Default" && settingsAreFactoryDefaults
            && !hasActivity && !isKidsParent
    }
}

nonisolated enum SeededDefaultV2 {
    /// Retire this local Default now that the cloud's
    /// profiles are in hand? Only when a synced profile
    /// other than itself actually survives the merge
    /// (a tombstoned cloud leaves the seed standing -
    /// never zero profiles), and only when the seed is
    /// provably ours to retire: either iCloud has never
    /// seen it, or this device seeded it and the cloud
    /// copy is byte-for-byte the untouched row. A
    /// Default that traveled before the marker existed,
    /// or one another device edited, is kept: it may be
    /// a profile the household means to have, and
    /// deleting it would tombstone it everywhere.
    static func shouldRetire(
        _ facts: LocalProfileFactsV2,
        localContentHash: String,
        remote: [SyncedProfileRecordV2],
        tombstones: [String: Double]
    ) -> Bool {
        guard facts.isUntouchedDefault else { return false }
        let survivingOthers = remote.filter { record in
            record.id != facts.id
                && (tombstones[record.id] ?? -1) < record.updatedAt
        }
        guard !survivingOthers.isEmpty else { return false }
        guard let cloudCopy = remote.first(where: { $0.id == facts.id })
        else { return true }
        return facts.seededOnThisDevice
            && cloudCopy.contentHash == localContentHash
    }
}

/// The gate's bounded wait for iCloud's first delivery.
/// KVS downloads on the system's schedule, not the
/// app's: synchronize() asks, didChangeExternally
/// answers whenever it answers. A device with real
/// profiles never waits - it shows them and the live
/// observers fold in whatever arrives later. A device
/// with nothing but the untouched seed waits up to the
/// cap, because Default-only is exactly what a fresh
/// install with a full iCloud store looks like for the
/// first seconds; past the cap the picker shows anyway
/// and updates live when the profiles land. Never a
/// hostage, on either platform.
nonisolated enum InitialProfileSyncV2 {
    nonisolated static let waitCapSeconds: Double = 4
    nonisolated static let pollSeconds: Double = 0.2

    /// Nothing here but the seed (or nothing at all),
    /// and iCloud has not produced profiles yet.
    static func shouldWait(
        local: [LocalProfileFactsV2], cloudHasProfiles: Bool
    ) -> Bool {
        guard !cloudHasProfiles else { return false }
        return local.isEmpty
            || (local.count == 1 && local[0].isUntouchedDefault)
    }

    /// A seed-only device writes nothing to the profiles
    /// key while the cloud side is empty. The empty seed
    /// has nothing worth syncing, and writing it before
    /// KVS's first download lands puts a Default-only
    /// dictionary in a whole-key conflict with the
    /// household's real profiles - the one write in this
    /// engine that could lose them. The moment the seed
    /// is used (renamed, a toggle saved, a favorite) or
    /// a second profile exists, it syncs normally.
    static func withholdsSeedOnlyWrite(
        local: [LocalProfileFactsV2], cloudHasProfiles: Bool
    ) -> Bool {
        shouldWait(local: local, cloudHasProfiles: cloudHasProfiles)
            && !local.isEmpty
    }
}
