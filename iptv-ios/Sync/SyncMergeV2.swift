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
