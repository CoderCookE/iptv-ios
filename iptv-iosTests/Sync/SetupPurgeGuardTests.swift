// SetupPurgeGuardTests.swift
//
// The Dec 19, 2026 Apple TV data loss, pinned: tvOS
// purged the app's data while Eric was away; the TV
// relaunched on a fresh store, seeded Default and the
// samples, and setup sync treated the emptiness as
// truth. These tests pin the guard's distinctions —
// recreated store, unread document, mass disappearance,
// seed-only publish, the mismatch tripwire — and the
// restore a purged device is owed: populated document
// in, everything back, no tombstones out.

import Foundation
import Testing
@testable import iptv_ios

@Suite("Setup purge guard")
struct SetupPurgeGuardTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func day(_ n: Double) -> Date { t0.addingTimeInterval(n * 86_400) }

    private func playlist(_ url: String, slug: String,
                          updated: Date) -> SyncedPlaylistV2 {
        SyncedPlaylistV2(
            syncId: url, updatedAt: updated, slug: slug, name: "Panel",
            url: url, kindRaw: "both", isEnabled: true, country: "",
            category: "", epgURL: "", epgLabel: "", authKindRaw: "basic",
            authUsername: "eric", vpnOnly: false, refererOverride: "",
            userAgentOverride: "", createdAt: t0, addedByProfileId: nil)
    }

    private func marker(playlists: Int, storeCreated: Date?) -> SetupPurgeGuardV2.Marker {
        SetupPurgeGuardV2.Marker(
            playlistCount: playlists, sourceCount: 2, profileCount: 3,
            storeCreatedAt: storeCreated, docHash: "abc", updatedAt: day(10))
    }

    // MARK: - stamp: absence is not always deletion

    @Test("A guard that cannot vouch for the store produces no tombstones")
    func stampGuardBlocksTombstones() {
        let item = playlist("https://a.example/x.m3u", slug: "panel", updated: day(1))
        let held = SetupSyncLogicV2.stamp(
            current: [String: SyncedPlaylistV2](),
            previous: [item.syncId: item],
            kind: "playlist", now: day(5), allowTombstones: false)
        #expect(held.tombstones.isEmpty)
        #expect(held.suppressedDeletions == 1)
    }

    @Test("Three or more rows vanishing at once reads as a purge, not a clear-out")
    func stampMassLossHeldBack() {
        var previous: [String: SyncedPlaylistV2] = [:]
        for i in 0..<3 {
            let item = playlist("https://a.example/\(i).m3u",
                                slug: "p\(i)", updated: day(1))
            previous[item.syncId] = item
        }
        let held = SetupSyncLogicV2.stamp(
            current: [String: SyncedPlaylistV2](), previous: previous,
            kind: "playlist", now: day(5))
        #expect(held.tombstones.isEmpty)
        #expect(held.suppressedDeletions == 3)
        // One or two at a time still delete, as always.
        let two = SetupSyncLogicV2.stamp(
            current: [String: SyncedPlaylistV2](),
            previous: Dictionary(uniqueKeysWithValues:
                previous.values.prefix(2).map { ($0.syncId, $0) }),
            kind: "playlist", now: day(5))
        #expect(two.tombstones.count == 2)
        #expect(two.suppressedDeletions == 0)
    }

    // MARK: - assess: the guard's decisions

    @Test("A recreated store cannot tombstone, and an unread document cannot be overwritten")
    func assessRecreatedAndUnread() {
        let recreated = SetupPurgeGuardV2.assess(
            localUserPlaylists: 0, localPlaylists: 2,
            localUserSources: 0, localSources: 1,
            cloudKnown: true, cloudPlaylists: 4,
            hasPreviousSnapshot: true,
            marker: marker(playlists: 4, storeCreated: day(1)),
            storeRecreated: true, now: day(12))
        #expect(recreated.storeRecreated)
        #expect(!recreated.mayTombstone)
        #expect(recreated.mayWrite)

        let unread = SetupPurgeGuardV2.assess(
            localUserPlaylists: 0, localPlaylists: 2,
            localUserSources: 0, localSources: 1,
            cloudKnown: false, cloudPlaylists: 0,
            hasPreviousSnapshot: true,
            marker: marker(playlists: 4, storeCreated: day(1)),
            storeRecreated: false, now: day(12))
        #expect(!unread.mayWrite)
        #expect(!unread.mayTombstone)
        #expect(unread.mismatchAlarm == nil)
    }

    @Test("A seed-only device publishes nothing before its first download")
    func assessSeedOnlyWithheld() {
        let seed = SetupPurgeGuardV2.assess(
            localUserPlaylists: 0, localPlaylists: 2,
            localUserSources: 0, localSources: 1,
            cloudKnown: false, cloudPlaylists: 0,
            hasPreviousSnapshot: false, marker: nil,
            storeRecreated: false, now: day(12))
        #expect(seed.seedOnly)
        #expect(!seed.mayWrite)
        // A genuinely new household (nothing anywhere,
        // no samples either) may still write: that is
        // how the document is born.
        let fresh = SetupPurgeGuardV2.assess(
            localUserPlaylists: 0, localPlaylists: 0,
            localUserSources: 0, localSources: 0,
            cloudKnown: false, cloudPlaylists: 0,
            hasPreviousSnapshot: false, marker: nil,
            storeRecreated: false, now: day(12))
        #expect(fresh.mayWrite)
        #expect(!fresh.seedOnly)
    }

    @Test("Marker remembers playlists, store and cloud both say none: the tripwire fires and sync freezes")
    func assessMismatchAlarm() {
        let alarm = SetupPurgeGuardV2.assess(
            localUserPlaylists: 0, localPlaylists: 2,
            localUserSources: 0, localSources: 1,
            cloudKnown: true, cloudPlaylists: 0,
            hasPreviousSnapshot: true,
            marker: marker(playlists: 5, storeCreated: day(1)),
            storeRecreated: true, now: day(12))
        #expect(alarm.mismatchAlarm?.contains("5 playlists") == true)
        #expect(!alarm.mayWrite)
        #expect(!alarm.mayTombstone)
        // The user adding a source unfreezes it.
        let recovered = SetupPurgeGuardV2.assess(
            localUserPlaylists: 1, localPlaylists: 3,
            localUserSources: 0, localSources: 1,
            cloudKnown: true, cloudPlaylists: 0,
            hasPreviousSnapshot: true,
            marker: marker(playlists: 5, storeCreated: day(1)),
            storeRecreated: true, now: day(12))
        #expect(recovered.mismatchAlarm == nil)
        #expect(recovered.mayWrite)
    }

    @Test("Store recreation is a different creation date, and only that")
    func storeRecreatedDetection() {
        #expect(SetupPurgeGuardV2.storeRecreated(
            markerStoreCreatedAt: day(1), currentStoreCreatedAt: day(9)))
        #expect(!SetupPurgeGuardV2.storeRecreated(
            markerStoreCreatedAt: day(1), currentStoreCreatedAt: day(1)))
        #expect(!SetupPurgeGuardV2.storeRecreated(
            markerStoreCreatedAt: nil, currentStoreCreatedAt: day(9)))
        #expect(!SetupPurgeGuardV2.storeRecreated(
            markerStoreCreatedAt: day(1), currentStoreCreatedAt: nil))
    }

    // MARK: - The purge simulation

    @Test("Purge simulation: fresh store plus populated document restores everything and deletes nothing")
    func purgeRestore() {
        // The household document, as the phone last
        // published it.
        var cloud = SetupSyncDocumentV2()
        let panel = playlist("http://panel.example/get.php?username=eric",
                             slug: "panel", updated: day(1))
        cloud.playlists[panel.syncId] = panel
        cloud.sources["archive-1"] = SyncedSourceV2(
            syncId: "archive-1", updatedAt: day(1),
            typeRaw: "archive_collection", name: "Archive", isEnabled: true,
            mediaType: "both", licenseFilter: "", licenseFilterQuery: nil,
            notes: "", playlistId: nil, collection: "films", kind: nil,
            apiBaseUrl: nil, seedQueriesJSON: "[]", createdAt: day(1),
            addedByProfileId: nil)
        cloud.favorites["fav|p1|k1"] = SyncedFavoriteV2(
            syncId: "fav|p1|k1", updatedAt: day(2), name: "News",
            tvgId: "", createdAt: day(2))

        // The TV after the purge: samples only, and a
        // snapshot from before the purge survived (the
        // dangerous case — without the guard, stamping
        // against it tombstones the whole household).
        var localPrevious = SetupSyncDocumentV2()
        localPrevious.playlists = cloud.playlists
        localPrevious.sources = cloud.sources
        var freshLocal = SetupSyncDocumentV2()
        let sample = playlist("https://free.example/tv.m3u",
                              slug: "sample-freetv", updated: day(11))
        freshLocal.playlists[sample.syncId] = sample

        let stamped = SetupSyncLogicV2.stamp(
            current: freshLocal.playlists,
            previous: localPrevious.playlists,
            kind: "playlist", now: day(12), allowTombstones: false)
        #expect(stamped.tombstones.isEmpty)
        #expect(stamped.suppressedDeletions == 1)
        var local = freshLocal
        local.tombstones = stamped.tombstones

        let merged = SetupSyncLogicV2.merged(
            local: local, cloud: cloud, now: day(12))
        #expect(merged.playlists[panel.syncId] != nil)
        #expect(merged.playlists[sample.syncId] != nil)
        #expect(merged.sources["archive-1"] != nil)
        #expect(merged.favorites["fav|p1|k1"] != nil)
        #expect(merged.tombstones.isEmpty)
    }

    @Test("Marker round-trips and carries counts only")
    func markerRoundTrip() throws {
        let value = marker(playlists: 5, storeCreated: day(3))
        let data = try JSONEncoder().encode(value)
        let back = try JSONDecoder().decode(
            SetupPurgeGuardV2.Marker.self, from: data)
        #expect(back == value)
        #expect(back.playlistCount == 5)
        #expect(back.storeCreatedAt == day(3))
    }
}
