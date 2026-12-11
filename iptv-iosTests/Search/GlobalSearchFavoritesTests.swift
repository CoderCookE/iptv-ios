// GlobalSearchFavoritesTests.swift
//
// Eric, Dec 10, 2026, three asks in six minutes: global
// search with your category first (18:59), Favorites as
// a Guide category (19:01), and the XXX Adult category
// that never shows (19:04). Written, not run (no Xcode
// on the build machine): run this suite first.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct GlobalSearchFavoritesTests {

    // MARK: - Ordering, pure

    @Test func yourSectionFirstThenTheFixedRemainder() {
        #expect(GlobalSearchOriginV2(section: .live).sectionOrder
            == [.live, .movies, .tvShows])
        #expect(GlobalSearchOriginV2(section: .movies).sectionOrder
            == [.movies, .tvShows, .live])
        #expect(GlobalSearchOriginV2(section: .tvShows).sectionOrder
            == [.tvShows, .movies, .live])
    }

    @Test func sectionsLandIndependentlyAndShowMoreIsBounded() {
        var results = GlobalSearchResultsV2()
        results.query = "abc"
        // Live landed, films still running: not complete,
        // and Live's state is its own.
        results.liveStatus = .done
        results.liveKeys = ["wabc"]
        #expect(!results.isComplete)
        #expect(results.status(of: .movies) == .searching)
        results.moviesStatus = .done
        results.tvStatus = .done
        #expect(results.isComplete)
        // Show more never reveals past what was fetched.
        results.moviesShown = GlobalSearchConstantsV2.filmPageSize
        results.showMoreFilms(.movies)
        #expect(results.moviesShown == 0)
    }

    @Test func favoritesIsOneStateNotTwoSwitches() {
        let favorites = GuideFavoritesCategoryV2.state(
            pickingFavorites: true, category: "News")
        #expect(favorites.category == nil && favorites.favoritesOnly)
        let news = GuideFavoritesCategoryV2.state(
            pickingFavorites: false, category: "News")
        #expect(news.category == "News" && !news.favoritesOnly)
        let all = GuideFavoritesCategoryV2.state(
            pickingFavorites: false, category: nil)
        #expect(all.category == nil && !all.favoritesOnly)
        // Empty teaches; filtered stars are named, not denied.
        #expect(GuideFavoritesCategoryV2.emptyMessage(
            favoritesSelected: true, storedFavorites: 0,
            starHowTo: "Tap the star")?.contains("Tap the star") == true)
        #expect(GuideFavoritesCategoryV2.emptyMessage(
            favoritesSelected: true, storedFavorites: 3,
            starHowTo: "Tap the star")?.contains("3 favorites") == true)
        #expect(GuideFavoritesCategoryV2.emptyMessage(
            favoritesSelected: false, storedFavorites: 0,
            starHowTo: "Tap the star") == nil)
    }

    @Test func adultDefinitionCompoundNamesAndAdultSwim() {
        #expect(AdultCategoryV2.isAdult("Adult"))
        #expect(AdultCategoryV2.isAdult("XXX | Adult"))
        #expect(AdultCategoryV2.isAdult("Adult XXX"))
        #expect(AdultCategoryV2.isAdult("18+ Movies"))
        #expect(AdultCategoryV2.isAdult("NSFW"))
        #expect(!AdultCategoryV2.isAdult("Adult Swim"))
        #expect(!AdultCategoryV2.isAdult("USA | Movies"))
        #expect(!AdultCategoryV2.isAdult("News"))
    }

    // MARK: - One store, every surface's questions

    private func makeStore() throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(_ key: String, _ name: String, _ cats: [String],
                     tvgKey: String = "", slug: String = "river") {
            context.insert(ChannelV2(
                key: key, playlistSlug: slug, name: name, country: "us",
                primaryStreamURL: "https://x.example/\(key).m3u8",
                hasGuideData: true, isPlayable: true,
                categoryKeys: IngestProjection.paddedKeys(cats),
                nameSearch: name.lowercased(), tvgKey: tvgKey))
        }
        channel("wabc", "USA | ABC New York WABC", ["USA | Locals"],
                tvgKey: "WABC.us")
        // Alphabetically first, but not in News.
        channel("aaa", "AAA ABC", ["USA | Locals"])
        channel("zzz", "ZZZ ABC", ["News"])
        channel("espn", "ESPN", ["Sports"], tvgKey: "ESPN.us")
        channel("starred", "Starred Secret", ["Hidden Corner"])
        channel("unstarred", "Unstarred Secret", ["Hidden Corner"])
        channel("afterdark", "After Dark", ["XXX | Adult"])
        channel("swim", "Cartoon Block", ["Adult Swim"])
        channel("offstar", "Off Source Star", ["News"], slug: "off")
        context.insert(ProgrammeV2(
            channelId: "ESPN.us", title: "Zebra Crossing Special",
            start: Date().addingTimeInterval(-600),
            end: Date().addingTimeInterval(3600)))
        func film(_ key: String, _ title: String, kind: String,
                  group: String = "Movies | Drama", year: Int = 2024) {
            context.insert(FilmV2(
                key: key, title: title, year: year, group: group,
                kind: kind, nameSearch: title.lowercased(),
                isPlayable: true,
                primaryURL: "https://x.example/\(key).mp4",
                primaryFormat: "mp4"))
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://x.example/\(key).mp4",
                format: "mp4", sourceSlug: "river", rank: 0,
                engineRaw: "avPlayer"))
        }
        film("zebra", "Zebra Crossing", kind: "movies")
        film("zebratv", "Zebra Crossing Chronicles", kind: "tv",
             group: "Series | Drama")
        film("abcmovie", "The ABC Murders", kind: "movies")
        film("zebraadult", "Zebra After Dark", kind: "movies",
             group: "XXX | Adult")
        for i in 0..<320 {
            film("common\(i)", "Commonword Film \(i)", kind: "movies")
        }
        try context.save()
        return container
    }

    private func guideFilter(adult: Bool = false) -> GuideFilterV2 {
        GuideFilterV2(
            slugs: ["river"],
            favoriteKeys: ["starred", "espn", "offstar"],
            hideUnplayable: true, adultVisible: adult,
            hiddenCategories: ["river": ["Hidden Corner"]])
    }

    private func inputs(
        _ origin: GlobalSearchOriginV2, adult: Bool = false
    ) -> GlobalSearchInputsV2 {
        GlobalSearchInputsV2(
            origin: origin,
            guideFilter: guideFilter(adult: adult),
            filmFilter: FilmLoadFilterV2(
                sourceIds: ["river"], mode: "movies", localOnly: false,
                hideWebmOnly: false, hideUnplayable: true,
                adultVisible: adult))
    }

    @Test func wabcAndExactTitleAcrossSections() async throws {
        let model = GlobalSearchModelV2(container: try makeStore())
        await model.run(query: "WABC", inputs: inputs(
            GlobalSearchOriginV2(section: .movies)))
        // Typed in Movies, answered by Live anyway.
        #expect(model.results.liveRows.map(\.key) == ["wabc"])
        #expect(model.results.isComplete)
        await model.run(query: "Zebra Crossing", inputs: inputs(
            GlobalSearchOriginV2(section: .live)))
        // The exact title, the show, and the programme —
        // one query, every section. Programming is its
        // OWN section (Dec 10, 2026, after this test was
        // written: "programme matches no longer smuggle
        // channels into the channel list, which is how a
        // search for a film title used to answer with
        // unexplained channels"), so no channel answers
        // a query no name, category or guide id contains,
        // and the programme arrives named, on its channel.
        #expect(model.results.movieRows.map(\.key) == ["zebra"])
        #expect(model.results.tvRows.map(\.key) == ["zebratv"])
        #expect(model.results.liveRows.isEmpty)
        #expect(model.results.programming.rows.map(\.title)
            == ["Zebra Crossing Special"])
        #expect(model.results.programming.rows.map(\.channel.key) == ["espn"])
        #expect(model.results.programming.matchedCount == 1)
    }

    @Test func categoryAndFavoritesLeadLive() async throws {
        let model = GlobalSearchModelV2(container: try makeStore())
        await model.run(query: "abc", inputs: inputs(
            GlobalSearchOriginV2(section: .live, liveCategory: "News")))
        // ZZZ before AAA: News was where it was typed.
        #expect(model.results.liveRows.first?.key == "zzz")
        #expect(model.results.livePreferredCount == 1)
        #expect(model.results.movieRows.map(\.key) == ["abcmovie"])
        // From Favorites, the favourite's match leads even
        // though its name is not first.
        await model.run(query: "secret espn", inputs: inputs(
            GlobalSearchOriginV2(section: .live)))
        #expect(model.results.liveRows.isEmpty) // every word must match
        await model.run(query: "e", inputs: inputs(
            GlobalSearchOriginV2(section: .live, favoritesFirst: true)))
        let preferred = model.results.liveRows
            .prefix(model.results.livePreferredCount).map(\.key)
        #expect(Set(preferred).isSubset(of: ["starred", "espn"]))
        #expect(model.results.livePreferredCount > 0)
    }

    @Test func filtersHoldAndResultsAreBounded() async throws {
        let model = GlobalSearchModelV2(container: try makeStore())
        // Hidden category: the unstarred channel never
        // appears, the starred one does (starring is more
        // specific), adult stays out everywhere.
        await model.run(query: "secret", inputs: inputs(
            GlobalSearchOriginV2(section: .live)))
        #expect(model.results.liveRows.map(\.key) == ["starred"])
        await model.run(query: "zebra", inputs: inputs(
            GlobalSearchOriginV2(section: .movies)))
        #expect(!model.results.movieRows.map(\.key).contains("zebraadult"))
        await model.run(query: "after dark", inputs: inputs(
            GlobalSearchOriginV2(section: .live)))
        #expect(model.results.liveRows.isEmpty)
        // The cap is a cap, and it says so.
        await model.run(query: "commonword", inputs: inputs(
            GlobalSearchOriginV2(section: .movies)))
        #expect(model.results.movieRows.count
            == GlobalSearchConstantsV2.filmFetchLimit)
        #expect(model.results.moviesCapped)
    }

    @Test func favoritesCountPredictsTheTapAndAdultToggle() async throws {
        let container = try makeStore()
        let service = GuideCatalogService(container: container)
        var filter = guideFilter()
        let browse = await service.scan(filter)
        // Starred (hidden category, exempt) + ESPN; the
        // switched-off source's star is not in the slugs.
        #expect(browse.favoritesCount == 2)
        #expect(browse.hasAdultChannels)
        #expect(!browse.keys.contains("afterdark"))
        #expect(browse.keys.contains("swim"))
        filter.favoritesOnly = true
        let favorites = await service.scan(filter)
        #expect(favorites.keys.count == browse.favoritesCount)
        // Name order, like every category.
        #expect(favorites.keys == ["espn", "starred"])
        // One toggle, and XXX | Adult is a category under
        // its own name.
        var adult = guideFilter(adult: true)
        adult.category = "XXX | Adult"
        #expect(await service.scan(adult).keys == ["afterdark"])
    }

    @Test func searchNeverTouchesBrowseState() async throws {
        let container = try makeStore()
        let guide = GuideCatalogService(container: container)
        var browse = guideFilter()
        browse.category = "News"
        let before = await guide.scan(browse)
        let model = GlobalSearchModelV2(container: container, guide: guide)
        await model.run(query: "abc", inputs: inputs(
            GlobalSearchOriginV2(section: .live, liveCategory: "News")))
        model.clear()
        // Cancel is dropping the overlay: the browse scan
        // is the same keys, from held rows.
        #expect(model.results.query.isEmpty)
        #expect(await guide.scan(browse).keys == before.keys)
    }
}
