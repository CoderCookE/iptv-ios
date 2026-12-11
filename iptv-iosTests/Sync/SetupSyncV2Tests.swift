// SetupSyncV2Tests.swift
//
// M11d shared iCloud sync: the merge must never clobber.
// Pinned here — first-sync union both ways (samples-only
// TV vs real iPhone), tombstoned deletions and re-adds,
// newest-per-item, secret sanitization, fetch-time
// credential completion, caps and pruning.

import Foundation
import Testing
@testable import iptv_ios

@Suite("Setup sync merge")
struct SetupSyncV2Tests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func day(_ n: Double) -> Date { t0.addingTimeInterval(n * 86_400) }

    private func playlist(_ url: String, slug: String = "s1",
                          name: String = "Panel", updated: Date) -> SyncedPlaylistV2 {
        SyncedPlaylistV2(
            syncId: url, updatedAt: updated, slug: slug, name: name, url: url,
            kindRaw: "both", isEnabled: true, country: "", category: "",
            epgURL: "", epgLabel: "", authKindRaw: "basic", authUsername: "eric",
            vpnOnly: false, refererOverride: "", userAgentOverride: "",
            createdAt: t0)
    }

    @Test("Secrets leave the address; the username and shape stay")
    func sanitize() {
        let raw = "http://panel.example:8080/get.php?username=eric&password=hunter2&type=m3u_plus&output=m3u8"
        let clean = SetupSyncLogicV2.sanitizedAddress(raw)
        #expect(!clean.contains("hunter2"))
        #expect(clean.contains("username=eric"))
        #expect(clean.contains("type=m3u_plus"))
        #expect(SetupSyncLogicV2.queryUsername(raw) == "eric")
        #expect(SetupSyncLogicV2.hasSecret(raw))
        #expect(!SetupSyncLogicV2.sanitizedAddress("https://x.example/list.m3u?token=abc123").contains("abc123"))
        #expect(SetupSyncLogicV2.sanitizedAddress("https://x.example/list.m3u") == "https://x.example/list.m3u")
    }

    @Test("The Keychain secret goes back in at fetch time, panel endpoints only")
    func completion() {
        let auth = KeychainHelper.authorizationHeader(
            kind: .basic, username: "eric", secret: "hunter2")
        let synced = URL(string: "http://panel.example/get.php?username=eric&type=m3u_plus")!
        let done = XtreamURL.completingQueryCredentials(synced, authorization: auth)
        #expect(done.absoluteString.contains("password=hunter2"))
        let epg = URL(string: "http://panel.example/xmltv.php?username=eric")!
        #expect(XtreamURL.completingQueryCredentials(epg, authorization: auth)
                .absoluteString.contains("password="))
        // Already credentialed, and non-panel: untouched.
        let full = URL(string: "http://panel.example/get.php?username=eric&password=old")!
        #expect(XtreamURL.completingQueryCredentials(full, authorization: auth) == full)
        let other = URL(string: "https://x.example/list.m3u?username=eric")!
        #expect(XtreamURL.completingQueryCredentials(other, authorization: auth) == other)
        #expect(XtreamURL.completingQueryCredentials(synced, authorization: nil) == synced)
    }

    @Test("First sync is a union: samples-only TV wipes nothing, either way")
    func firstSyncUnion() {
        var tv = SetupSyncDocumentV2()
        tv.playlists["https://free.example/tv.m3u"] =
            playlist("https://free.example/tv.m3u", slug: "sample-free", updated: day(30))
        var phone = SetupSyncDocumentV2()
        phone.playlists["http://panel.example/get.php?username=eric"] =
            playlist("http://panel.example/get.php?username=eric", updated: day(1))
        phone.favorites["k1"] = SyncedFavoriteV2(
            syncId: "k1", updatedAt: day(2), name: "News", tvgId: "", createdAt: day(2))
        for merged in [SetupSyncLogicV2.merged(local: tv, cloud: phone, now: day(31)),
                       SetupSyncLogicV2.merged(local: phone, cloud: tv, now: day(31))] {
            #expect(merged.playlists.count == 2)
            #expect(merged.favorites.count == 1)
            #expect(merged.tombstones.isEmpty)
        }
    }

    @Test("No previous document means no tombstones; a vanished row after one does")
    func tombstoneGeneration() {
        let item = playlist("https://a.example/x.m3u", updated: day(1))
        // Typed empty dictionary: with no previous document
        // either, nothing pins stamp's generic Item and it
        // defaults to Any (CI, Dec 11, 2026).
        let first = SetupSyncLogicV2.stamp(
            current: [String: SyncedPlaylistV2](), previous: nil,
            kind: "playlist", now: day(5))
        #expect(first.tombstones.isEmpty)
        let later = SetupSyncLogicV2.stamp(
            current: [:], previous: [item.syncId: item],
            kind: "playlist", now: day(5))
        #expect(later.tombstones["playlist|\(item.syncId)"] == day(5))
    }

    @Test("Deletion propagates, re-adding after it wins back, no resurrection")
    func deletionAndReadd() {
        let url = "https://a.example/x.m3u"
        var cloud = SetupSyncDocumentV2()
        cloud.playlists[url] = playlist(url, updated: day(1))
        var local = SetupSyncDocumentV2()
        local.tombstones["playlist|\(url)"] = day(5)
        let deleted = SetupSyncLogicV2.merged(local: local, cloud: cloud, now: day(6))
        #expect(deleted.playlists.isEmpty)
        // The other device still holding the old copy
        // cannot resurrect it.
        let again = SetupSyncLogicV2.merged(local: cloud, cloud: deleted, now: day(7))
        #expect(again.playlists.isEmpty)
        // Deliberately re-added later: the item wins and
        // the tombstone is spent.
        var readded = SetupSyncDocumentV2()
        readded.playlists[url] = playlist(url, updated: day(9))
        let back = SetupSyncLogicV2.merged(local: readded, cloud: deleted, now: day(10))
        #expect(back.playlists[url] != nil)
        #expect(back.tombstones["playlist|\(url)"] == nil)
    }

    @Test("Newest edit wins per item; unchanged keeps its timestamp")
    func newestWins() {
        let url = "https://a.example/x.m3u"
        var a = SetupSyncDocumentV2()
        a.playlists[url] = playlist(url, name: "Old", updated: day(1))
        var b = SetupSyncDocumentV2()
        b.playlists[url] = playlist(url, slug: "other-device", name: "Renamed", updated: day(3))
        #expect(SetupSyncLogicV2.merged(local: a, cloud: b, now: day(4))
                .playlists[url]?.name == "Renamed")
        // Slug alone is not an edit.
        let stamped = SetupSyncLogicV2.stamp(
            current: [url: playlist(url, slug: "mine", name: "Old", updated: day(9))],
            previous: a.playlists, kind: "playlist", now: day(9))
        #expect(stamped.items[url]?.updatedAt == day(1))
    }

    @Test("Activity caps and tombstone pruning keep KVS small")
    func caps() {
        var doc = SetupSyncDocumentV2()
        // Composite ids across three profiles (Dec 11,
        // 2026): 200 a profile, 500 across the house.
        for i in 0..<600 {
            let id = FavoriteProfileV2.key(
                profileId: "p\(i % 3)", channelKey: "k\(i)")
            doc.favorites[id] = SyncedFavoriteV2(
                syncId: id, updatedAt: day(Double(i)), name: "C\(i)",
                tvgId: "", createdAt: day(Double(i)))
        }
        doc.tombstones["favorite|ancient"] = day(0)
        let merged = SetupSyncLogicV2.merged(
            local: doc, cloud: SetupSyncDocumentV2(), now: day(600))
        #expect(merged.favorites.count == SetupSyncLogicV2.favoriteCap)
        #expect(merged.favorites[FavoriteProfileV2.key(
            profileId: "p2", channelKey: "k599")] != nil)
        #expect(merged.tombstones["favorite|ancient"] == nil)
    }

    @Test("Resume newest position wins")
    func resume() {
        func resume(_ pos: Double, _ at: Date) -> SyncedResumeV2 {
            SyncedResumeV2(syncId: "film|1", updatedAt: at, positionSeconds: pos,
                           durationSeconds: 3600, title: "Sita", year: 2008,
                           posterURL: "", group: "")
        }
        var tv = SetupSyncDocumentV2(); tv.resumes["film|1"] = resume(1800, day(5))
        var phone = SetupSyncDocumentV2(); phone.resumes["film|1"] = resume(600, day(2))
        #expect(SetupSyncLogicV2.merged(local: phone, cloud: tv, now: day(6))
                .resumes["film|1"]?.positionSeconds == 1800)
    }
}
