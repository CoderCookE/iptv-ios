// SeriesRegroupTests.swift
//
// The manual regroup (Eric, Dec 11, 2026 07:36 EST: "I
// can run the regroup manually"): ungrouped rows only,
// existing shows joined without losing their card, new
// shows created once across pages, counts honest, a
// second run a no-op over what is left. Written, not
// run - no Xcode here.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct SeriesRegroupTests {

    private func defaults() -> UserDefaults {
        let suite = UserDefaults(suiteName: "seriesRegroupTests")!
        suite.removePersistentDomain(forName: "seriesRegroupTests")
        return suite
    }

    @Test func regroupJoinsCreatesAndLeavesTheRest() async throws {
        let defaults = defaults()
        var grouping = SeriesGroupingStatusV2()
        grouping.ready = true
        SeriesGroupingStateV2.save(grouping, defaults: defaults)
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let greatKey = ShowIdentityV2.showKey(title: "Great Show", year: 2020)
        func add(_ key: String, _ title: String, kind: String = "tv") -> FilmV2 {
            let film = FilmV2(
                key: key, title: title, year: 2020, group: "Drama",
                kind: kind, nameSearch: title.lowercased(),
                isPlayable: true, primaryURL: "https://x.test/a.mp4",
                primaryFormat: "mp4")
            film.seriesStamped = true
            context.insert(film)
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://x.test/\(key).mp4",
                format: "mp4", sourceSlug: "panel", rank: 0,
                engineRaw: "avPlayer"))
            return film
        }
        // Already grouped under version 1, card and all.
        let anchor = add("a", "Great Show S01 E01")
        anchor.showKey = greatKey
        anchor.showTitle = "Great Show"
        anchor.season = 1
        anchor.episode = 1
        anchor.showEpisodeCount = 1
        anchor.showSeasonCount = 1
        let show = ShowV2(key: greatKey, title: "Great Show", year: 2020,
                          representativeFilmKey: "a")
        show.episodeCount = 1
        show.seasonCount = 1
        show.episodeRowCount = 1
        show.episodeCodes = "1001"
        context.insert(show)
        // Ungrouped: one joins, two make a show, one stays.
        _ = add("b", "Great Show 1x02")
        _ = add("c", "New Show Season 1 Episode 1")
        _ = add("d", "New Show Season 1 Episode 2")
        _ = add("e", "Loose Special")
        // A movie wearing the shape is never re-read.
        _ = add("f", "Big Film 1x04", kind: "movies")
        try context.save()

        let service = SeriesGroupingService(container: container)
        // Two-row pages, so the new show crosses a page
        // boundary and must still be created once.
        let status = await service.regroupUngrouped(
            fresh: true, pace: .unpaced(pageSize: 2), defaults: defaults)
        #expect(status.finished)
        #expect(status.before == 4)
        #expect(status.checked == 4)
        #expect(status.grouped == 3)
        #expect(status.newShows == 1)
        #expect(status.joinedExisting == 1)
        #expect(status.remaining == 1)
        #expect(status.version == ShowIdentityV2.version)
        #expect(!SeriesRegroupStateV2.hasCheckpoint(defaults: defaults))

        let read = ModelContext(container)
        func film(_ key: String) throws -> FilmV2 {
            try #require(read.fetch(FetchDescriptor<FilmV2>(
                predicate: #Predicate { $0.key == key })).first)
        }
        // The existing card kept its card and gained the count.
        #expect(try film("a").isCatalogCard)
        #expect(try film("a").showEpisodeCount == 2)
        #expect(try film("b").showKey == greatKey)
        #expect(try film("b").isCatalogCard == false)
        // The new show: first row in title order is the card.
        #expect(try film("c").isCatalogCard)
        #expect(try film("c").showEpisodeCount == 2)
        #expect(try film("d").isCatalogCard == false)
        #expect(try film("c").showKey == film("d").showKey)
        #expect(try film("e").isCatalogCard)
        #expect(try film("e").showKey.isEmpty)
        #expect(try film("f").showKey.isEmpty)
        #expect(try read.fetchCount(FetchDescriptor<ShowV2>()) == 2)

        // Again: only the leftover is re-read, nothing moves.
        let second = await service.regroupUngrouped(
            fresh: true, pace: .unpaced(pageSize: 2), defaults: defaults)
        #expect(second.before == 1)
        #expect(second.grouped == 0)
        #expect(second.remaining == 1)
    }

    @Test func refusedUntilReadyAndCheckpointsAreVersioned() async throws {
        let defaults = defaults()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SeriesGroupingService(container: container)
        let refused = await service.regroupUngrouped(
            fresh: true, pace: .unpaced(pageSize: 2), defaults: defaults)
        #expect(!refused.finished)
        #expect(refused.errorMessage != nil)

        // A checkpoint from older rules is not resumable:
        // its cursor already walked past titles the new
        // rules might read.
        var old = SeriesRegroupStatusV2(version: ShowIdentityV2.version - 1)
        old.before = 10
        SeriesRegroupStateV2.save(old, defaults: defaults)
        SeriesRegroupStateV2.saveCursor(
            title: "M", key: "k", defaults: defaults)
        #expect(!SeriesRegroupStateV2.hasCheckpoint(defaults: defaults))
        old.version = ShowIdentityV2.version
        SeriesRegroupStateV2.save(old, defaults: defaults)
        #expect(SeriesRegroupStateV2.hasCheckpoint(defaults: defaults))
        old.finished = true
        SeriesRegroupStateV2.save(old, defaults: defaults)
        #expect(!SeriesRegroupStateV2.hasCheckpoint(defaults: defaults))
    }
}
