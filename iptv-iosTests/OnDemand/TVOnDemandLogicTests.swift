// TVOnDemandLogicTests.swift
//
// M11c of the rebuild (docs/REBUILD.md B.7, the M11
// slice plan): the Apple TV On Demand logic, the
// bounded rail scan and the tab's model, pinned from
// the iOS test target — which is why all three live in
// the shared sources.
//
// What is pinned:
//   - The accumulator keeps the iPhone rail rules under
//     a cap: canonical genre order, scan (title) order
//     inside a rail, true counts past the cap, the
//     four-title decade threshold, Newly added as a
//     running top-twenty that a late old film cannot
//     enter and a late new one can.
//   - Filters: only what the TV has controls for;
//     unplayable always hidden, WEBM visible.
//   - Labels and decisions: resume only past the resume
//     rules' threshold, source names over slugs, engine
//     language, VLC seeks clamped and never guessed,
//     session routing with the honest-refusal fallback,
//     the missing-load offer, search sections, imported
//     resume rows left out of TV Continue Watching.
//   - The model against a real in-memory store: rails
//     capped with true counts, the grid paged whole and
//     per genre without repeats, a genre pick never
//     rescanning the rails, appearance gating, bounded
//     film search in the visible set only.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct TVOnDemandLogicTests {

    private func scanRow(
        _ key: String, title: String, year: Int = 0, genres: String = ""
    ) -> FilmRailScanRowV2 {
        FilmRailScanRowV2(key: key, title: title, year: year, genreKeys: genres)
    }

    // MARK: - The bounded accumulator

    @Test func railsCapKeysAndKeepTrueCounts() {
        var accumulator = FilmRailAccumulatorV2(perRailLimit: 2)
        // Title order, as the service's pages arrive.
        accumulator.add(scanRow("a", title: "Alpha", year: 1994, genres: ";Drama;Action;"))
        accumulator.add(scanRow("b", title: "Beta", year: 1995, genres: ";Action;"))
        accumulator.add(scanRow("c", title: "Gamma", year: 1999, genres: ";Action;"))
        accumulator.add(scanRow("d", title: "Delta", year: 1991, genres: ";Comedy;"))
        accumulator.add(scanRow("e", title: "Epsilon", year: 2024, genres: ";NotAGenre;"))
        let result = accumulator.finish()

        #expect(result.totalCount == 5)
        // Canonical order (Action before Comedy before
        // Drama), capped keys, uncapped counts, and a
        // non-canonical genre earns no rail.
        #expect(result.genreRails.map(\.id) == ["Action", "Comedy", "Drama"])
        #expect(result.genreRails[0].keys == ["a", "b"])
        #expect(result.genreRails[0].totalCount == 3)
        // The 1990s have four titles and earn a rail; the
        // 2020s have one and do not.
        #expect(result.decadeRails.map(\.id) == ["1990s"])
        #expect(result.decadeRails[0].keys == ["a", "b"])
        #expect(result.decadeRails[0].totalCount == 4)
        // Newest year first.
        #expect(result.newlyAddedKeys == ["e", "c", "b", "a", "d"])
    }

    @Test func newlyAddedIsARunningTopTwenty() {
        var accumulator = FilmRailAccumulatorV2()
        for index in 0..<25 {
            accumulator.add(scanRow(
                "k\(index)", title: "Film \(index)", year: 2000 + index))
        }
        // A late old film cannot enter; a late new one
        // takes the front and pushes the tail out.
        accumulator.add(scanRow("old", title: "Ancient", year: 1930))
        var keys = accumulator.finish().newlyAddedKeys
        #expect(keys.count == OnDemandRailBuilderV2.newlyAddedLimit)
        #expect(!keys.contains("old"))
        #expect(keys.first == "k24")
        accumulator.add(scanRow("new", title: "Premiere", year: 2026))
        keys = accumulator.finish().newlyAddedKeys
        #expect(keys.first == "new")
        #expect(keys.count == OnDemandRailBuilderV2.newlyAddedLimit)
        #expect(accumulator.finish().totalCount == 27)
    }

    @Test func newlyAddedTiesBreakByTitleThenKey() {
        var accumulator = FilmRailAccumulatorV2()
        accumulator.add(scanRow("z", title: "beta", year: 2020))
        accumulator.add(scanRow("y", title: "Alpha", year: 2020))
        accumulator.add(scanRow("x", title: "Alpha", year: 2020))
        accumulator.add(scanRow("w", title: "Undated", year: 0))
        // Year 0 sorts last, as the iPhone rail has it.
        #expect(accumulator.finish().newlyAddedKeys == ["x", "y", "z", "w"])
    }

    // MARK: - Filters

    @Test func tvAppliesOnlyFiltersItHasControlsFor() {
        let filter = TVFilmFilterLogic.filter(
            sourceIds: ["v1"], mode: "tv", adultVisible: false)
        #expect(filter.mode == "tv")
        #expect(filter.hideUnplayable)
        // The iPhone defaults when no toggle is passed;
        // since M11d the stored toggles apply
        // (SettingsOrganizationV2Tests).
        #expect(!filter.localOnly)
        #expect(!filter.hideWebmOnly)
        #expect(!filter.adultVisible)
        // Anything that is not "tv" is movies — a stale
        // defaults value cannot empty the tab.
        #expect(TVFilmFilterLogic.filter(
            sourceIds: [], mode: "nonsense", adultVisible: true).mode == "movies")
    }

    // MARK: - Labels and decisions

    @Test func resumeLabelFollowsTheResumeRules() {
        #expect(TVFilmDetailLogic.resumeLabel(positionSeconds: nil) == nil)
        #expect(TVFilmDetailLogic.resumeLabel(positionSeconds: 5) == nil)
        #expect(TVFilmDetailLogic.resumeLabel(positionSeconds: 4_320)
            == "Resume at 1h 12m")
        #expect(TVFilmDetailLogic.resumeLabel(positionSeconds: 600)
            == "Resume at 10m")
    }

    @Test func sourceAndEngineLabelsSpeakCouch() {
        let names = ["user-123": "My Panel"]
        #expect(TVFilmDetailLogic.sourceName(slug: "user-123", namesBySlug: names)
            == "My Panel")
        #expect(TVFilmDetailLogic.sourceName(slug: "other", namesBySlug: names)
            == "other")
        #expect(TVFilmDetailLogic.sourceName(slug: "", namesBySlug: names)
            == "Imported")
        #expect(TVFilmDetailLogic.engineLabel(engineRaw: "avPlayer") == "Native player")
        #expect(TVFilmDetailLogic.engineLabel(engineRaw: "vlc") == "VLC player")
        #expect(TVFilmDetailLogic.engineLabel(engineRaw: "")
            == "No player for this format")
        #expect(TVFilmDetailLogic.gridTitle(genre: "Drama", mode: "movies") == "Drama")
        #expect(TVFilmDetailLogic.gridTitle(genre: nil, mode: "tv") == "All shows")
        #expect(TVFilmDetailLogic.gridTitle(genre: nil, mode: "movies") == "All titles")
    }

    @Test func vlcSeeksClampAndNeverGuess() {
        #expect(TVFilmTransportLogic.seekTarget(
            position: 100, delta: 30, duration: 600) == 130)
        #expect(TVFilmTransportLogic.seekTarget(
            position: 10, delta: -30, duration: 600) == 0)
        #expect(TVFilmTransportLogic.seekTarget(
            position: 590, delta: 30, duration: 600) == 600)
        // No duration, no seek — a fraction of nothing is
        // a jump to a made-up place.
        #expect(TVFilmTransportLogic.seekTarget(
            position: 100, delta: 30, duration: 0) == nil)
        #expect(TVFilmTransportLogic.seekFraction(
            position: 100, delta: 30, duration: .nan) == nil)
        #expect(TVFilmTransportLogic.seekFraction(
            position: 270, delta: 30, duration: 600) == 0.5)
        #expect(TVFilmTransportLogic.progressLabel(
            position: 4_320, duration: 7_500) == "1h 12m of 2h 5m")
        #expect(TVFilmTransportLogic.progressLabel(
            position: 10, duration: 0) == nil)
    }

    @Test func presentationRoutingIsTheSessionRuleWithTheRefusalFallback() {
        func source(
            _ url: String, format: String, engine: PlaybackEngine?
        ) -> FilmPlaySourceV2 {
            FilmPlaySourceV2(
                url: url, format: format, sourceSlug: "v1",
                referer: "", userAgent: "", authorization: "", engine: engine)
        }
        let mkv = source("https://x.example/a.mkv", format: "mkv", engine: .vlc)
        let mp4 = source("https://x.example/a.mp4", format: "mp4", engine: .avPlayer)
        let ogv = source("https://x.example/a.ogv", format: "ogv", engine: nil)
        // Native first (Dec 11, 2026, superseding the
        // first-playable-in-try-order rule this test was
        // written against — PlaybackSessionV2Tests pins
        // the same change): hardware decode beats rank,
        // so an MKV ranked above an MP4 still opens the
        // native player, especially on an A8.
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [ogv, mkv, mp4], preferredSourceURL: nil) == .avPlayer)
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [mp4, mkv], preferredSourceURL: nil) == .avPlayer)
        // Nothing native: first playable in try order.
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [ogv, mkv], preferredSourceURL: nil) == .vlc)
        // The named source goes first, so it decides —
        // naming the MKV in Play from still gets VLC.
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [mp4, mkv], preferredSourceURL: mkv.url) == .vlc)
        // A name that names nothing here, or names a
        // source no player can open, decides nothing:
        // native first still applies, never a silent fall
        // back to first-playable.
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [mkv, mp4],
            preferredSourceURL: "https://x.example/gone.mkv") == .avPlayer)
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [ogv, mkv, mp4],
            preferredSourceURL: ogv.url) == .avPlayer)
        // Nothing routes: the native model, whose refusal
        // wording is the honest answer.
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [ogv], preferredSourceURL: nil) == .avPlayer)
        #expect(TVFilmRoutingLogic.presentationEngine(
            sources: [], preferredSourceURL: nil) == .avPlayer)
    }

    @Test func missingLoadOfferAndSearchSections() {
        #expect(TVFilmLoadLogic.shouldOffer(
            missingPlaylists: 1, missingArchiveSources: 0,
            dismissed: false, loadInFlight: false))
        #expect(TVFilmLoadLogic.shouldOffer(
            missingPlaylists: 0, missingArchiveSources: 2,
            dismissed: false, loadInFlight: false))
        #expect(!TVFilmLoadLogic.shouldOffer(
            missingPlaylists: 0, missingArchiveSources: 0,
            dismissed: false, loadInFlight: false))
        #expect(!TVFilmLoadLogic.shouldOffer(
            missingPlaylists: 1, missingArchiveSources: 0,
            dismissed: true, loadInFlight: false))
        #expect(!TVFilmLoadLogic.shouldOffer(
            missingPlaylists: 1, missingArchiveSources: 0,
            dismissed: false, loadInFlight: true))
        #expect(TVFilmLoadLogic.offerTitle(
            missingPlaylists: 1, missingArchiveSources: 0)
            == "1 source hasn't been loaded yet")
        #expect(TVFilmLoadLogic.offerTitle(
            missingPlaylists: 1, missingArchiveSources: 2)
            == "3 sources haven't been loaded yet")

        #expect(TVSearchSectionsLogic.sections(channelCount: 3, filmCount: 2)
            == [.channels, .films])
        #expect(TVSearchSectionsLogic.sections(channelCount: 0, filmCount: 2)
            == [.films])
        #expect(TVSearchSectionsLogic.sections(channelCount: 3, filmCount: 0)
            == [.channels])
        #expect(TVSearchSectionsLogic.sections(channelCount: 0, filmCount: 0)
            .isEmpty)
    }

    @Test func continueWatchingLeavesImportedRowsOut() {
        func entry(_ key: String, _ seconds: Double) -> ResumeSnapshotV2 {
            ResumeSnapshotV2(
                key: key, title: key, year: 0, posterURL: "", group: "",
                positionSeconds: 600, durationSeconds: 3_600,
                updatedAt: Date(timeIntervalSince1970: seconds))
        }
        let entries = TVContinueWatchingLogic.filmEntries([
            entry("yt|abc", 300), entry("film-b", 200),
            entry("vimeo|1", 400), entry("film-a", 100),
        ])
        // Films only, newest first; the imported rows are
        // untouched in the store, just not posters here.
        #expect(entries.map(\.key) == ["film-b", "film-a"])
    }
}

// MARK: - The model against a store

@Suite(.serialized)
@MainActor
struct TVOnDemandModelTests {

    /// Seven movies (five Action across the 1990s, one
    /// Comedy, one unplayable), one show, one film on a
    /// switched-off source, one adult — enough to see
    /// caps, counts, paging and the visible set.
    private func seed() throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func film(
            _ key: String, _ title: String, year: Int,
            kind: String = "movies", group: String = "Movies",
            genres: String = "", slug: String = "v1",
            playable: Bool = true
        ) {
            context.insert(FilmV2(
                key: key, title: title, year: year, group: group,
                kind: kind, genreKeys: genres,
                nameSearch: title.lowercased(), isPlayable: playable,
                primaryURL: "https://files.example/\(key).mp4",
                primaryFormat: "mp4"))
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://files.example/\(key).mp4",
                format: playable ? "mp4" : "ogv", sourceSlug: slug,
                rank: 0, engineRaw: playable ? "avPlayer" : ""))
        }
        film("a", "Alpha Strike", year: 1994, genres: ";Action;")
        film("b", "Beta Strike", year: 1995, genres: ";Action;")
        film("c", "Gamma Strike", year: 1999, genres: ";Action;")
        film("d", "Delta Strike", year: 1991, genres: ";Action;")
        film("e", "Epsilon Strike", year: 2024, genres: ";Action;")
        film("f", "Funny Business", year: 2020, genres: ";Comedy;")
        film("o", "Omicron", year: 2023, playable: false)
        film("s", "Strike Squad", year: 2022, kind: "tv", genres: ";Action;")
        film("x", "Xenon", year: 2021, slug: "off")
        film("g", "Grown Up", year: 2020, group: "Adult")
        try context.save()
        return container
    }

    private func filter(mode: String = "movies") -> FilmLoadFilterV2 {
        TVFilmFilterLogic.filter(
            sourceIds: ["v1"], mode: mode, adultVisible: false)
    }

    @Test func railsCapAndGridPagesThroughTheService() async throws {
        let model = TVOnDemandModel(
            container: try seed(), gridPageSize: 2, railLimit: 3)
        #expect(!model.hasLoadedOnce)
        await model.rebuild(catalogKey: "all", filter: filter(), genre: nil)
        #expect(model.hasLoadedOnce)
        // Six visible movies; the unplayable one counted,
        // the show / switched-off / adult ones absent.
        #expect(model.totalCount == 6)
        #expect(model.toggleHiddenCount == 1)
        #expect(model.genreRails.map(\.id) == ["Action", "Comedy"])
        #expect(model.genreRails[0].rows.count == 3)
        #expect(model.genreRails[0].totalCount == 5)
        #expect(model.decadeRails.map(\.id) == ["1990s"])
        #expect(model.newlyAdded.first?.key == "e")
        // First grid page only, title order.
        #expect(model.gridRows.map(\.key) == ["a", "b"])
        #expect(model.gridHasMore)

        model.loadMoreGrid()
        for _ in 0..<100 where model.gridRows.count < 4 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(model.gridRows.map(\.key) == ["a", "b", "d", "e"])
        model.loadMoreGrid()
        for _ in 0..<100 where model.gridRows.count < 6 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        // Title order to the end, no repeats, no more.
        #expect(model.gridRows.map(\.key) == ["a", "b", "d", "e", "f", "c"])
        #expect(!model.gridHasMore)
    }

    @Test func genrePickPagesTheGenreWithoutRescanningRails() async throws {
        let model = TVOnDemandModel(
            container: try seed(), gridPageSize: 2, railLimit: 3)
        await model.rebuild(catalogKey: "all", filter: filter(), genre: nil)
        let rails = model.genreRails

        await model.rebuild(
            catalogKey: "all", filter: filter(), genre: "Action")
        // Same catalog key: the rails are the same values,
        // not a rescan that happens to agree.
        #expect(model.genreRails == rails)
        #expect(model.gridRows.map(\.key) == ["a", "b"])
        model.loadMoreGrid()
        for _ in 0..<100 where model.gridRows.count < 4 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        model.loadMoreGrid()
        for _ in 0..<100 where model.gridRows.count < 5 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        // The genre walk is exactly the genre — the Comedy
        // film between them in title order never appears,
        // and no row is skipped or repeated at a page edge.
        #expect(model.gridRows.map(\.key) == ["a", "b", "d", "e", "c"])
        #expect(!model.gridHasMore)

        // The same key and genre again: a tab switch back
        // re-runs nothing.
        await model.rebuild(
            catalogKey: "all", filter: filter(), genre: "Action")
        #expect(model.gridRows.count == 5)
    }

    @Test func modeAndSearchReadTheVisibleSetOnly() async throws {
        let model = TVOnDemandModel(container: try seed())
        await model.rebuild(
            catalogKey: "tv", filter: filter(mode: "tv"), genre: nil)
        #expect(model.totalCount == 1)
        #expect(model.gridRows.map(\.key) == ["s"])

        // "strike" matches five movies and the show; the
        // unplayable, switched-off and adult rows are not
        // in the visible set and are not searchable.
        let movies = await model.searchFilms(filter: filter(), query: "strike")
        #expect(movies.map(\.key) == ["a", "b", "d", "e", "c"])
        let shows = await model.searchFilms(
            filter: filter(mode: "tv"), query: "strike")
        #expect(shows.map(\.key) == ["s"])
        let hidden = await model.searchFilms(filter: filter(), query: "omicron")
        #expect(hidden.isEmpty)
        // The bound is the caller's.
        let capped = await model.searchFilms(
            filter: filter(), query: "strike", limit: 2)
        #expect(capped.count == 2)
    }

    @Test func railScanRunsOffTheMainThread() async throws {
        let container = try seed()
        let scan = await FilmCatalogService(container: container)
            .railScan(filter: filter())
        #expect(!scan.ranOnMainThread)
        #expect(scan.totalCount == 6)
    }
}
