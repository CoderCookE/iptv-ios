// SearchAndResumeLoopTests.swift
//
// Eric, Dec 10, 2026, one evening, four reports: the
// flashing "Resumed at 0" banner (18:40), the category
// panel closing before the menu changed (18:42), search
// matching nothing — an exact movie title and WABC
// (18:53/18:55) — and cancel landing back on All titles
// (18:55). Written, not run (no Xcode on the build
// machine): run this suite first.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct SearchAndResumeLoopTests {

    // MARK: - Checkpoint integrity and bounded failure

    private func marker() -> IngestCheckpointV2 {
        var marker = IngestCheckpointV2(
            slug: "panel", work: .playlist, phase: "reading",
            identityHash: "abc", startedAt: Date())
        marker.fetchedAt = Date()
        marker.hasPayload = true
        marker.payloadBytes = 10_000
        marker.entriesTotal = 1_215_873
        marker.entriesDone = 55_000
        marker.byteOffset = 500
        marker.seenBytes = 120
        return marker
    }

    @Test func consistentCheckpointResumesInconsistentIsDiscarded() {
        let now = Date()
        #expect(IngestResumeDecisionV2.decide(
            marker: marker(), identityHash: "abc",
            payloadUsable: true, now: now) == .resume)
        // Count moved, offset did not: torn or frozen.
        var torn = marker(); torn.byteOffset = 0
        #expect(IngestResumeDecisionV2.decide(
            marker: torn, identityHash: "abc",
            payloadUsable: true, now: now) == .restartUnusable)
        // Offset past the payload.
        var past = marker(); past.byteOffset = 99_999
        #expect(IngestResumeDecisionV2.decide(
            marker: past, identityHash: "abc",
            payloadUsable: true, now: now) == .restartUnusable)
        // Committed chunks with no seen keys would delete
        // their own rows at finish().
        var keyless = marker(); keyless.seenBytes = 0
        #expect(IngestResumeDecisionV2.decide(
            marker: keyless, identityHash: "abc",
            payloadUsable: true, now: now) == .restartUnusable)
        // The same wall three times is a loop, not a resume.
        var capped = marker()
        capped.failedAttempts = IngestCheckpointV2.failedAttemptCap
        #expect(IngestResumeDecisionV2.decide(
            marker: capped, identityHash: "abc",
            payloadUsable: true, now: now) == .restartUnusable)
        // A fresh kept file at the start is consistent.
        var fresh = marker()
        fresh.entriesDone = 0; fresh.byteOffset = 0; fresh.seenBytes = 0
        #expect(fresh.isConsistent)
    }

    @Test func progressNeverGoesBackwardOrStrobes() {
        var gate = LoadProgressPublishGateV2()
        let start = Date()
        func reading(_ done: Int, inFlight: Int = 5_000)
            -> SourceLoadProgressV2 {
            SourceLoadProgressV2(
                stage: .loadingChannels, phase: .reading,
                channelsStored: done, entriesInFlight: inFlight,
                channelsTotal: 1_215_873)
        }
        // offer is mutating, so readings are hoisted out
        // of #expect (CI, Dec 11, 2026).
        var offered = gate.offer(reading(55_000), now: start)
        #expect(offered != nil)
        // An out-of-order straggler behind the count is
        // dropped, never shown.
        offered = gate.offer(
            reading(50_000), now: start.addingTimeInterval(10))
        #expect(offered == nil)
        offered = gate.offer(
            reading(0), now: start.addingTimeInterval(20))
        #expect(offered == nil)
        // Forward still publishes.
        offered = gate.offer(
            reading(60_000), now: start.addingTimeInterval(30))
        #expect(offered != nil)
        // A new load starts from finish()'s reset.
        gate.reset()
        offered = gate.offer(reading(0), now: start)
        #expect(offered != nil)
    }

    @Test func searchLogicPinsEricsWords() {
        let haystack = GuideSearchLogicV2.haystack(
            nameSearch: "usa | abc new york wabc",
            categoryKeys: ";USA | ABC Locals;",
            tvgKey: "WABC.us")
        #expect(GuideSearchLogicV2.matches(
            tokens: GuideSearchLogicV2.tokens("WABC"), haystack: haystack))
        #expect(GuideSearchLogicV2.matches(
            tokens: GuideSearchLogicV2.tokens("abc locals"),
            haystack: haystack))
        #expect(GuideSearchLogicV2.matches(
            tokens: GuideSearchLogicV2.tokens("USA | nbc"),
            haystack: GuideSearchLogicV2.haystack(
                nameSearch: "nbc east",
                categoryKeys: ";USA | NBC Locals;", tvgKey: "")))
        #expect(!GuideSearchLogicV2.matches(
            tokens: GuideSearchLogicV2.tokens("wabc sports"),
            haystack: haystack))
    }

    // MARK: - Guide search, whole catalog

    private func guideStore() throws -> GuideCatalogService {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(_ key: String, _ name: String, _ cats: [String],
                     tvgKey: String = "", guide: Bool = false) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "river", name: name,
                country: "us",
                primaryStreamURL: "https://x.example/\(key).m3u8",
                hasGuideData: guide, isPlayable: true,
                categoryKeys: IngestProjection.paddedKeys(cats),
                nameSearch: name.lowercased(), tvgKey: tvgKey))
        }
        channel("wabc", "USA | ABC New York WABC", ["USA | ABC Locals"],
                tvgKey: "WABC.us")
        // WABC only in the guide id, not the name.
        channel("ny7", "Channel Seven New York", ["USA | Locals"],
                tvgKey: "WABC-DT.us")
        channel("hbo", "HBO East", ["USA | Movies"], guide: true)
        channel("espn", "ESPN", ["USA | Sports"], guide: true)
        try context.save()
        return GuideCatalogService(container: container)
    }

    @Test func wabcFoundFromAnotherCategoryWithFiltersOn() async throws {
        let service = try guideStore()
        // Eric's exact seat: another category selected,
        // Only guide data and favourites narrowing.
        var filter = GuideFilterV2(
            slugs: ["river"], country: "uk",
            category: "USA | Sports", favoritesOnly: true,
            favoriteKeys: ["espn"], onlyGuideData: true,
            hideUnplayable: true)
        filter.searchQuery = "WABC"
        let found = await service.scan(filter)
        #expect(Set(found.keys) == ["wabc", "ny7"])
        // The category itself matches, though no name says it.
        filter.searchQuery = "movies"
        #expect(await service.scan(filter).keys == ["hbo"])
        // Programme titles still join.
        filter.searchQuery = "some programme words"
        filter.programmeTvgKeys = ["WABC.us"]
        #expect(await service.scan(filter).keys == ["wabc"])
        // Cancel: the same category, from held rows, no
        // state destroyed.
        filter.searchQuery = ""
        filter.programmeTvgKeys = []
        filter.country = nil; filter.favoritesOnly = false
        filter.onlyGuideData = false
        #expect(await service.scan(filter).keys == ["espn"])
    }

    @Test func categoryChangeFiltersHeldRowsUntilALoadSignal() async throws {
        let service = try guideStore()
        var filter = GuideFilterV2(slugs: ["river"], hideUnplayable: true)
        #expect(await service.scan(filter).total == 4)
        // A category tap under the same signals reads the
        // held rows (the store is not re-fetched — pinned
        // by the result cache's own contract in
        // GuideCatalogServiceTests; here, the answer is
        // simply the category, at once).
        filter.category = "USA | Movies"
        #expect(await service.scan(filter).keys == ["hbo"])
        filter.category = "USA | Sports"
        #expect(await service.scan(filter).keys == ["espn"])
    }

    // MARK: - On Demand exact title

    @Test func exactTitleYearAndUnenrichedRowFound() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        // Unenriched Xtream shape: no poster, no TMDB, the
        // year stripped into its own field at ingest, a
        // quality word still in the stored title, and a
        // name deep in the alphabet behind filler.
        for i in 0..<300 {
            context.insert(FilmV2(
                key: "f\(i)", title: "Aardvark Filler \(i)", year: 2001,
                group: "Movies | Drama", kind: "movies",
                nameSearch: "aardvark filler \(i)", isPlayable: true,
                primaryURL: "https://x.example/f\(i).mp4",
                primaryFormat: "mp4"))
            context.insert(FilmSourceV2(
                filmKey: "f\(i)", url: "https://x.example/f\(i).mp4",
                format: "mp4", sourceSlug: "river", rank: 0,
                engineRaw: "avPlayer"))
        }
        context.insert(FilmV2(
            key: "z", title: "Zebra Crossing 4K", year: 2024,
            group: "Movies | Thriller", kind: "movies",
            nameSearch: "zebra crossing 4k", isPlayable: true,
            primaryURL: "https://x.example/z.mp4",
            primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: "z", url: "https://x.example/z.mp4",
            format: "mp4", sourceSlug: "river", rank: 0,
            engineRaw: "avPlayer"))
        try context.save()
        let service = FilmCatalogService(container: container)
        let filter = FilmLoadFilterV2(
            sourceIds: ["river"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true,
            adultVisible: false)
        #expect(await service.search(
            filter: filter, query: "Zebra Crossing").keys == ["z"])
        #expect(await service.search(
            filter: filter, query: "Zebra Crossing (2024)").keys == ["z"])
        #expect(await service.search(
            filter: filter, query: "crossing zebra").keys == ["z"])
        #expect(await service.search(
            filter: filter, query: "no such title").keys.isEmpty)
    }
}
