// FilmCatalogServiceTests.swift
//
// Milestone 3 of the rebuild (docs/REBUILD.md B.7): the
// film catalog service's guarantees, ported from v1's
// FilmCatalogStoreTests over fixtures mirroring theirs
// (same films, translated to records: kind stamped, sources
// as FilmSourceV2 rows, playability as the stored
// engineRaw roll-up).
//
// Pinned here:
//   - the filtered slice is exactly v1's visible set, with
//     toggle-hidden films counted, not held;
//   - paging is complete and non-overlapping — including
//     when a slice fills mid-page and when the scan page is
//     smaller than the slice limit (the two cases v1's
//     whole-page offset bookkeeping lost rows in; B.7
//     requires completeness, so v2 counts consumed rows);
//   - byKeys preserves key order and skips missing keys;
//   - sources come back in rank order;
//   - counts match v1's Settings semantics (distinct films
//     per source; the decades rule, ≥4, newest first);
//   - search returns the visible set's matches only.
//
// One deliberate divergence from v1's TEST file, documented
// so it is a decision and not a drift: v1's
// storeCountsToggleHiddenLikeTheMainScan expected WEBM /
// MKV films to be hidden by "Local only". That expectation
// predates the VLC routing landing (Dec 8, 5fbe9fcd) —
// under the routing at v1's final head, WEBM and MKV route
// to the VLC player, isPlayableInApp is true for them, and
// Local only (which reads exactly that definition) does
// NOT hide them. These tests pin the CURRENT semantics:
// Local only hides a film with no in-app-playable source
// (an OGV-only film), whatever its formats.
//
// The executor law has its own suite (FilmProbeTests).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct FilmCatalogServiceTests {

    // MARK: - Fixtures (mirroring v1's seed, plus an
    // unplayable OGV film v1's seed lacked)

    private func makeService() throws -> (FilmCatalogService, ModelContainer) {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)

        func film(_ key: String, _ title: String, year: Int,
                  group: String = "Movies", kind: String = "movies",
                  slug: String, format: String, engineRaw: String,
                  playable: Bool, webmOnly: Bool = false,
                  rank: Int) {
            context.insert(FilmV2(
                key: key, title: title, year: year, group: group,
                kind: kind,
                nameSearch: title.lowercased(),
                isPlayable: playable, isWebmOnly: webmOnly,
                primaryURL: "https://files.example/\(key).\(format)",
                primaryFormat: format))
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://files.example/\(key).\(format)",
                format: format, sourceSlug: slug, rank: rank,
                engineRaw: engineRaw))
        }

        film("a", "Alpha Film", year: 1994, slug: "v1", format: "mp4",
             engineRaw: "avPlayer", playable: true, rank: 0)
        film("b", "Beta Show", year: 1995, group: "TV Shows", kind: "tv",
             slug: "v1", format: "mp4", engineRaw: "avPlayer",
             playable: true, rank: 0)
        film("d", "Delta Film", year: 1990, slug: "off", format: "mp4",
             engineRaw: "avPlayer", playable: true, rank: 0)
        film("e", "Epsilon Film", year: 1999, slug: "v1", format: "webm",
             engineRaw: "vlc", playable: true, webmOnly: true, rank: 3)
        film("eta", "Eta Film", year: 2021, slug: "v1", format: "mkv",
             engineRaw: "vlc", playable: true, rank: 5)
        film("g", "Gamma Film", year: 2020, group: "Adult", slug: "v1",
             format: "mp4", engineRaw: "avPlayer", playable: true, rank: 0)
        film("o", "Omicron Film", year: 2023, slug: "v1", format: "ogv",
             engineRaw: "", playable: false, webmOnly: true, rank: 4)
        film("z", "Zeta Film", year: 2024, slug: "", format: "mp4",
             engineRaw: "avPlayer", playable: true, rank: 0)
        try context.save()
        return (FilmCatalogService(container: container), container)
    }

    private var defaultFilter: FilmLoadFilterV2 {
        FilmLoadFilterV2(sourceIds: ["v1"], mode: "movies", localOnly: false,
                         hideWebmOnly: false, hideUnplayable: true,
                         adultVisible: false)
    }

    // MARK: - The filtered slice

    @Test func sliceIsExactlyTheVisibleSet() async throws {
        let (service, _) = try makeService()
        let slice = await service.page(filter: defaultFilter, offset: 0)
        // a/e/eta pass outright; z passes on the slugless
        // rule; b is TV, d belongs to a switched-off source,
        // g is Adult-hidden; o passes source/mode/Adult and
        // is held back by Hide-unplayable alone — counted,
        // not held.
        #expect(slice.keys == ["a", "e", "eta", "z"])
        #expect(slice.toggleHiddenCount == 1)
        #expect(slice.isExhausted)
        // Offset is within the kind now (the mode is a predicate):
        // 7 movies walked, the TV row never read.
        #expect(slice.nextOffset == 7)
    }

    @Test func tvModeSelectsOnlyTV() async throws {
        let (service, _) = try makeService()
        var filter = defaultFilter; filter.mode = "tv"
        let slice = await service.page(filter: filter, offset: 0)
        #expect(slice.keys == ["b"])
        #expect(slice.toggleHiddenCount == 0)
    }

    @Test func adultVisibleAdmitsAdultFilms() async throws {
        let (service, _) = try makeService()
        var filter = defaultFilter; filter.adultVisible = true
        let slice = await service.page(filter: filter, offset: 0)
        #expect(slice.keys == ["a", "e", "eta", "g", "z"])
        #expect(slice.toggleHiddenCount == 1)
    }

    @Test func unplayableFilmShowsWhenEveryToggleIsOff() async throws {
        let (service, _) = try makeService()
        var filter = defaultFilter
        filter.hideUnplayable = false
        let slice = await service.page(filter: filter, offset: 0)
        // With nothing hiding it, the OGV film is in the
        // loaded set (its detail explains it can't play) —
        // v1's passes() definition.
        #expect(slice.keys == ["a", "e", "eta", "o", "z"])
        #expect(slice.toggleHiddenCount == 0)
    }

    @Test func localOnlyHidesOnlyTheUnplayable() async throws {
        let (service, _) = try makeService()
        var filter = defaultFilter
        filter.hideUnplayable = false
        filter.localOnly = true
        let slice = await service.page(filter: filter, offset: 0)
        // WEBM / MKV route to the VLC player, so they are
        // playable in the app and stay; only the OGV film is
        // held back. (See the file header for why this
        // differs from v1's pre-VLC test expectation.)
        #expect(slice.keys == ["a", "e", "eta", "z"])
        #expect(slice.toggleHiddenCount == 1)
    }

    @Test func hideWebmOnlyHidesWebmAndOgvFilms() async throws {
        let (service, _) = try makeService()
        var filter = defaultFilter
        filter.hideUnplayable = false
        filter.hideWebmOnly = true
        let slice = await service.page(filter: filter, offset: 0)
        #expect(slice.keys == ["a", "eta", "z"])
        #expect(slice.toggleHiddenCount == 2)
    }

    // MARK: - Paging completeness / non-overlap

    @Test func pagingIsCompleteAndNonOverlapping() async throws {
        let (service, _) = try makeService()
        var keys: [String] = []
        var hidden = 0
        var offset = 0
        while true {
            let slice = await service.page(
                filter: defaultFilter, offset: offset, limit: 2)
            keys.append(contentsOf: slice.keys)
            hidden += slice.toggleHiddenCount
            offset = slice.nextOffset
            if slice.isExhausted { break }
        }
        // The first slice fills MID-PAGE (a and e sit in one
        // raw page with b and d between them): the resume
        // must land exactly after e, or eta / z are lost.
        #expect(keys == ["a", "e", "eta", "z"])
        #expect(Set(keys).count == keys.count)
        #expect(hidden == 1)
        // Seven, not the store's eight rows: the offset is
        // within the kind (the mode is a predicate, as
        // sliceIsExactlyTheVisibleSet pins for one slice),
        // so the TV row is never walked by a Movies page.
        // This expectation still said 8 from before the
        // predicate landed (Dec 11, 2026, first CI run).
        #expect(offset == 7)
    }

    @Test func pagingAcrossSmallScanPagesIsComplete() async throws {
        let (service, _) = try makeService()
        var keys: [String] = []
        var offset = 0
        while true {
            let slice = await service.page(
                filter: defaultFilter, offset: offset, limit: 2,
                scanPageSize: 3)
            keys.append(contentsOf: slice.keys)
            offset = slice.nextOffset
            if slice.isExhausted { break }
        }
        #expect(keys == ["a", "e", "eta", "z"])
        #expect(Set(keys).count == keys.count)
    }

    // MARK: - Materialisation

    @Test func byKeysPreservesKeyOrderAndSkipsMissing() async throws {
        let (service, _) = try makeService()
        let result = await service.byKeys(["eta", "missing", "a", "z"])
        #expect(result.rows.map(\.key) == ["eta", "a", "z"])
        #expect(result.rows.first?.title == "Eta Film")
        let empty = await service.byKeys([])
        #expect(empty.rows.isEmpty)
    }

    @Test func sourcesComeBackInRankOrder() async throws {
        let (service, container) = try makeService()
        // A second source for a, WORSE ranked, inserted
        // after the primary: rank, not insertion order,
        // decides.
        let context = ModelContext(container)
        context.insert(FilmSourceV2(
            filmKey: "a", url: "https://files.example/a.m3u8",
            format: "m3u8", sourceSlug: "v1", rank: 1,
            engineRaw: "avPlayer"))
        try context.save()

        let result = await service.sources(forFilmKey: "a")
        #expect(result.sources.map(\.format) == ["mp4", "m3u8"])
        #expect(result.sources.map(\.rank) == [0, 1])
        let none = await service.sources(forFilmKey: "missing")
        #expect(none.sources.isEmpty)
    }

    // MARK: - Counts

    @Test func countsMatchSettingsSemantics() async throws {
        let (service, container) = try makeService()
        // A second v1 source for a (another URL) must not
        // double-count the film for v1; a source from "off"
        // adds a to off's count as well.
        let context = ModelContext(container)
        context.insert(FilmSourceV2(
            filmKey: "a", url: "https://mirror.example/a.mp4",
            format: "mp4", sourceSlug: "v1", rank: 0,
            engineRaw: "avPlayer"))
        context.insert(FilmSourceV2(
            filmKey: "a", url: "https://off.example/a.mp4",
            format: "mp4", sourceSlug: "off", rank: 0,
            engineRaw: "avPlayer"))
        try context.save()

        let counts = await service.counts()
        // v1: a, b, e, eta, g, o = 6 distinct films (a's
        // second v1 source counts once). off: d and a = 2.
        // z's slugless source contributes nothing.
        #expect(counts.titleCounts == ["v1": 6, "off": 2])
        // 1990s: a, b, d, e = 4. 2020s: eta, g, o, z = 4.
        // Both meet the ≥4 rule; newest first.
        #expect(counts.decadesPresent == ["2020s", "1990s"])
    }

    @Test func decadesRuleNeedsFourTitles() {
        #expect(FilmCatalogCounts.decadesPresent(
            yearCounts: [1980: 3, 1970: 4, 2020: 9]) == ["2020s", "1970s"])
        #expect(FilmCatalogCounts.decadesPresent(yearCounts: [:]) == [])
        #expect(FilmCatalogCounts.decadesPresent(yearCounts: [2000: 3]) == [])
    }

    // MARK: - Search

    @Test func searchReturnsVisibleMatchesInTitleOrder() async throws {
        let (service, _) = try makeService()
        let all = await service.search(filter: defaultFilter, query: "film")
        // Every title contains "Film" except Beta Show; of
        // those, g is Adult-hidden and o is toggle-hidden —
        // neither is in the loaded set, so neither is
        // searchable.
        #expect(all.keys == ["a", "e", "eta", "z"])
        let eta = await service.search(filter: defaultFilter, query: "eta")
        #expect(eta.keys == ["eta", "z"])
        let limited = await service.search(
            filter: defaultFilter, query: "eta", limit: 1)
        #expect(limited.keys == ["eta"])
        let none = await service.search(filter: defaultFilter, query: "western")
        #expect(none.keys.isEmpty)
    }
}
