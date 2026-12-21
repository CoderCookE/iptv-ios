// GuideCatalogServiceTests.swift
//
// Milestone 3 of the rebuild (docs/REBUILD.md B.7): the
// Guide catalog service's guarantees, ported from v1's
// GuideCatalogTests. The core one is unchanged from the
// predicate era: for every filter, stage 1's key list is
// EXACTLY the list the old in-memory filter produced. The
// old filter logic is kept here as the reference
// implementation (`oldVisible`), copied from v1's test
// (itself the pre-paging rebuildDerived), and both run over
// one fixture set that exercises every clause. Stage 2 is
// pinned separately: rows come back in key-list order, and
// paging over the key list is stable, non-overlapping and
// complete. The scan's counts are compared against v1's
// counts-pass semantics (base set, adult rule applied while
// counting), the scan cache against the A.3 rule (keyed by
// the scan's true inputs; favourites excluded while the
// filter is off), and the window / search entry points
// against v1's GuideProgrammeWindow behaviour.
//
// The executor law has its own suite (GuideProbeTests).
//
// Fixture names all use the same casing so the in-memory
// sort and the scan's name sort agree deterministically.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct GuideCatalogServiceTests {

    // MARK: - Fixtures

    /// The fixture rows as plain values, for the reference
    /// filter. `cats` is the category list the stored
    /// categoryKeys string encodes.
    private struct Fixture {
        var key: String
        var slug: String
        var name: String
        var cats: [String]
        var country: String
        var playable: Bool
        var hasGuideData: Bool
        var tvgKey: String
    }

    private static let fixtures: [Fixture] = [
        Fixture(key: "a", slug: "p1", name: "Alpha News",
                cats: ["News"], country: "us", playable: true,
                hasGuideData: true, tvgKey: "alpha.us"),
        Fixture(key: "b", slug: "p1", name: "Beta Sports",
                cats: ["Sports"], country: "us", playable: true,
                hasGuideData: false, tvgKey: "beta"),
        Fixture(key: "c", slug: "p1", name: "Gamma Adult",
                cats: ["Adult"], country: "uk", playable: true,
                hasGuideData: true, tvgKey: "gamma.uk"),
        Fixture(key: "d", slug: "p1", name: "Delta Swim",
                cats: ["Adult Swim"], country: "uk", playable: false,
                hasGuideData: false, tvgKey: "delta.uk"),
        Fixture(key: "e", slug: "p1", name: "Epsilon Movies",
                cats: ["Movies"], country: "", playable: true,
                hasGuideData: true, tvgKey: "eps"),
        Fixture(key: "z", slug: "off", name: "Zeta News",
                cats: ["News"], country: "us", playable: true,
                hasGuideData: true, tvgKey: "zeta"),
    ]

    private func makeService() throws -> (GuideCatalogService, ModelContainer) {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        for fixture in Self.fixtures {
            context.insert(ChannelV2(
                key: fixture.key,
                playlistSlug: fixture.slug,
                name: fixture.name,
                tvgId: fixture.key == "b" ? "beta@SD" : fixture.tvgKey,
                country: fixture.country,
                primaryStreamURL: fixture.playable
                    ? "https://x/\(fixture.key).m3u8" : "",
                hasGuideData: fixture.hasGuideData,
                isPlayable: fixture.playable,
                categoryKeys: IngestProjection.paddedKeys(fixture.cats),
                nameSearch: fixture.name.lowercased(),
                tvgKey: fixture.tvgKey))
        }
        try context.save()
        return (GuideCatalogService(container: container), container)
    }

    /// The OLD in-memory filter (v1's reference, from the
    /// pre-paging rebuildDerived), verbatim in behaviour.
    private func oldVisible(_ filter: GuideFilterV2) -> [String] {
        let slugs = Set(filter.slugs)
        let favorites = Set(filter.favoriteKeys)
        let query = filter.searchQuery
        return Self.fixtures
            .filter { slugs.contains($0.slug) }
            .filter { channel in
                if !filter.adultVisible, channel.cats.contains("Adult") { return false }
                if filter.favoritesOnly, !favorites.contains(channel.key) { return false }
                if filter.onlyGuideData, !channel.hasGuideData { return false }
                if filter.hideUnplayable, !channel.playable { return false }
                if let country = filter.country, channel.country != country { return false }
                if let category = filter.category, !channel.cats.contains(category) { return false }
                if !query.isEmpty {
                    let nameMatch = channel.name.localizedCaseInsensitiveContains(query)
                    let programmeMatch = filter.programmeTvgKeys.contains(channel.tvgKey)
                    if !nameMatch && !programmeMatch { return false }
                }
                return true
            }
            .sorted { $0.name < $1.name }
            .map(\.key)
    }

    private func baseFilter() -> GuideFilterV2 {
        var filter = GuideFilterV2(
            slugs: ["p1"], hideUnplayable: false, adultVisible: true)
        // Pin the restriction explicitly: the filter's
        // default is KidsRestrictionV2.current(), which
        // reads live profile state from UserDefaults, so a
        // parallel suite with a kids profile momentarily
        // active fences out every fixture and the scan
        // comes back empty (countryFilterMatchesOld flaked
        // exactly this way on PR #21's CI, Dec 19, 2026).
        // Sibling suites pin KidsRestrictionV2() the same
        // way (CategoryActionsTests, TonightDec10ParityTests).
        filter.kidsRestriction = KidsRestrictionV2()
        return filter
    }

    /// Stage 1's key list equals the old filter's list, and
    /// stage 2 materialises exactly the key list, in order.
    private func expectMatchesOld(
        _ filter: GuideFilterV2, _ service: GuideCatalogService
    ) async {
        let scan = await service.scan(filter)
        #expect(scan.keys == oldVisible(filter))
        #expect(scan.matchingCount == scan.keys.count)
        #expect(scan.fromCache == false)
        let page = await service.page(keys: scan.keys, limit: 100)
        #expect(page.rows.map(\.key) == scan.keys)
    }

    // MARK: - One test per filter clause

    @Test func baseFilterMatchesOld() async throws {
        let (service, _) = try makeService()
        await expectMatchesOld(baseFilter(), service)
    }

    @Test func countryFilterMatchesOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter(); filter.country = "uk"
        await expectMatchesOld(filter, service)
    }

    @Test func categoryFilterMatchesOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter(); filter.category = "News"
        await expectMatchesOld(filter, service)
    }

    @Test func adultHiddenExcludesExactAdultOnly() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter(); filter.adultVisible = false
        let scan = await service.scan(filter)
        #expect(scan.keys == oldVisible(filter))
        // The exact-"Adult" channel is hidden; "Adult Swim"
        // is a different category and stays.
        #expect(!scan.keys.contains("c"))
        #expect(scan.keys.contains("d"))
    }

    @Test func onlyGuideDataMatchesOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter(); filter.onlyGuideData = true
        await expectMatchesOld(filter, service)
    }

    @Test func hideUnplayableMatchesOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter(); filter.hideUnplayable = true
        await expectMatchesOld(filter, service)
    }

    @Test func favoritesOnlyMatchesOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter()
        filter.favoritesOnly = true
        filter.favoriteKeys = ["a", "c", "missing"]
        await expectMatchesOld(filter, service)
    }

    @Test func searchByNameMatchesOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter(); filter.searchQuery = "news"
        await expectMatchesOld(filter, service)
    }

    @Test func searchByProgrammeTvgKeyMatchesOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter()
        filter.searchQuery = "no channel is named this"
        filter.programmeTvgKeys = ["beta"]
        await expectMatchesOld(filter, service)
    }

    @Test func combinedFiltersMatchOld() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter()
        filter.country = "uk"
        filter.adultVisible = false
        filter.hideUnplayable = true
        filter.onlyGuideData = true
        await expectMatchesOld(filter, service)
    }

    // MARK: - Counts (the scan's byproducts)

    @Test func scanCountsMatchOldCountsPass() async throws {
        let (service, _) = try makeService()
        // Base filter: adult visible, so every p1 row counts.
        // (Fixture z belongs to playlist "off" and never
        // counts.)
        let scan = await service.scan(baseFilter())
        #expect(scan.total == 5)
        #expect(scan.countryCounts == ["us": 2, "uk": 2, "": 1])
        #expect(scan.categoryCounts == [
            "News": 1, "Sports": 1, "Adult": 1, "Adult Swim": 1, "Movies": 1,
        ])
        #expect(scan.hasAdultChannels)
        // Delta has no playable origin.
        #expect(scan.hasUnplayableChannels)
    }

    @Test func scanCountsApplyTheAdultRuleWhileCounting() async throws {
        let (service, _) = try makeService()
        var filter = baseFilter(); filter.adultVisible = false
        let scan = await service.scan(filter)
        // The hidden adult channel contributes to NEITHER
        // dictionary, but hasAdultChannels is still set.
        #expect(scan.countryCounts == ["us": 2, "uk": 1, "": 1])
        #expect(scan.categoryCounts == [
            "News": 1, "Sports": 1, "Adult Swim": 1, "Movies": 1,
        ])
        #expect(scan.hasAdultChannels)
        #expect(scan.total == 5)
    }

    @Test func scanCountsGuideDataBlockedRows() async throws {
        let (service, _) = try makeService()
        // Only guide data on: a/c/e carry guide data and
        // match; b and d pass every other clause and are
        // excluded by the guide-data clause alone — the
        // blocked count is 2.
        var filter = baseFilter(); filter.onlyGuideData = true
        let scan = await service.scan(filter)
        #expect(scan.keys == ["a", "e", "c"])
        #expect(scan.guideDataBlockedCount == 2)
        // Another clause narrowing first: with country uk, c
        // (guide data) still matches and only d is blocked.
        filter.country = "uk"
        let ukScan = await service.scan(filter)
        #expect(ukScan.keys == ["c"])
        #expect(ukScan.guideDataBlockedCount == 1)
        // A row failing ANOTHER clause is never counted as
        // guide-blocked: searching "news" leaves only a,
        // which has guide data — nothing is blocked.
        var search = baseFilter()
        search.onlyGuideData = true
        search.searchQuery = "news"
        let searchScan = await service.scan(search)
        #expect(searchScan.keys == ["a"])
        #expect(searchScan.guideDataBlockedCount == 0)
    }

    @Test func scanGuideDataBlockedIsZeroWhenToggleOff() async throws {
        let (service, _) = try makeService()
        let scan = await service.scan(baseFilter())
        #expect(scan.guideDataBlockedCount == 0)
        #expect(scan.keys.count == 5)
    }

    // MARK: - Stage 2 paging

    @Test func stageTwoReturnsRowsInKeyListOrder() async throws {
        let (service, _) = try makeService()
        // Deliberately NOT name order: stage 2 must follow
        // the key list it is given, not the store's order.
        let fetched = await service.page(keys: ["e", "a", "c"], limit: 100)
        #expect(fetched.rows.map(\.key) == ["e", "a", "c"])
        // A key with no stored row is skipped, order
        // preserved; an empty list pages to nothing.
        let partial = await service.page(keys: ["c", "missing", "a"], limit: 100)
        #expect(partial.rows.map(\.key) == ["c", "a"])
        let empty = await service.page(keys: [], limit: 100)
        #expect(empty.rows.isEmpty)
    }

    @Test func keyListPagesAreCompleteNonOverlappingAndOrdered() async throws {
        let (service, _) = try makeService()
        let scan = await service.scan(baseFilter())
        let all = scan.keys
        #expect(all == oldVisible(baseFilter()))
        // Pages of two over the key list: concatenation is
        // the whole list, with no repeats and no reordering.
        var paged: [String] = []
        var offset = 0
        while offset < all.count {
            let page = await service.page(keys: all, offset: offset, limit: 2)
            paged.append(contentsOf: page.rows.map(\.key))
            offset += 2
        }
        #expect(paged == all)
        #expect(Set(paged).count == paged.count)
    }

    // MARK: - The scan cache (A.3)

    @Test func scanCacheReusesUnchangedInputs() async throws {
        let (service, container) = try makeService()
        let first = await service.scan(baseFilter())
        #expect(first.fromCache == false)
        #expect(first.keys.count == 5)

        // The store changes under the scan (a new p1
        // channel lands), but the scan's inputs do not — the
        // cached result is returned and the new channel is
        // NOT in it: proof the store was not re-read.
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "n", playlistSlug: "p1", name: "New Channel",
            primaryStreamURL: "https://x/n.m3u8", isPlayable: true,
            categoryKeys: IngestProjection.paddedKeys(["News"]),
            nameSearch: "new channel", tvgKey: "new"))
        try context.save()

        let second = await service.scan(baseFilter())
        #expect(second.fromCache == true)
        #expect(second.keys == first.keys)

        // A refresh signal moves the key: the next scan
        // re-reads the store and sees the new channel.
        let third = await service.scan(baseFilter(), refreshEpoch: 1)
        #expect(third.fromCache == false)
        #expect(third.keys.contains("n"))
        #expect(third.keys.count == 6)
    }

    @Test func scanCacheKeyAlwaysReadsFavouritesForThePinnedCount() async throws {
        let (service, _) = try makeService()
        _ = await service.scan(baseFilter())
        // Dec 10, 2026: Favorites is a category, and every
        // scan carries its pinned count — so starring IS a
        // true input now, even with another category
        // selected. The re-scan filters the held light
        // rows, not the store, and the count moves.
        var starred = baseFilter()
        starred.favoriteKeys = ["a"]
        let rescanned = await service.scan(starred)
        #expect(rescanned.fromCache == false)
        #expect(rescanned.favoritesCount == 1)
        // With the filter ON, the favourite set is a true
        // input: changing it re-scans.
        var on = baseFilter()
        on.favoritesOnly = true
        on.favoriteKeys = ["a"]
        let first = await service.scan(on)
        #expect(first.fromCache == false)
        #expect(first.keys == ["a"])
        on.favoriteKeys = ["a", "c"]
        let second = await service.scan(on)
        #expect(second.fromCache == false)
        #expect(second.keys == ["a", "c"])
    }

    @Test func recentsLoadMostRecentFirstThroughEveryNarrowingFilter() async throws {
        // Eric, Dec 11, 2026: the category was there and
        // the rows were not. Watched: d (unplayable flag,
        // no guide data, uk), b (no guide data), z (a
        // switched-off source). Country, Only guide data
        // and hide-unplayable all on: the rows still load,
        // in recency order, and the count from an ordinary
        // scan predicts them exactly.
        let (service, _) = try makeService()
        var filter = GuideFilterV2(
            slugs: ["p1"], country: "us", onlyGuideData: true,
            hideUnplayable: true, adultVisible: false,
            recentlyViewedKeys: ["d", "b", "z"])
        // Same pin as baseFilter(): never inherit the live
        // KidsRestrictionV2.current() in a test.
        filter.kidsRestriction = KidsRestrictionV2()
        let ordinary = await service.scan(filter)
        #expect(ordinary.recentlyViewedCount == 2)
        #expect(ordinary.recentlyViewedPresent == 2)
        filter.recentlyViewedOnly = true
        let scan = await service.scan(filter)
        #expect(scan.keys == ["d", "b"])
        let page = await service.page(keys: scan.keys, offset: 0, limit: 10)
        #expect(page.rows.map(\.key) == ["d", "b"])
    }

    // MARK: - Programme window and search

    private func seedProgrammes(_ container: ModelContainer) throws {
        let context = ModelContext(container)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func programme(_ channel: String, _ title: String,
                       _ startOffset: TimeInterval, _ duration: TimeInterval) {
            context.insert(ProgrammeV2(
                channelId: channel, title: title,
                start: base.addingTimeInterval(startOffset),
                end: base.addingTimeInterval(startOffset + duration)))
        }
        // alpha.us: two programmes inside the window, in
        // start order; one entirely before it.
        programme("alpha.us", "Morning News", 0, 1800)
        programme("alpha.us", "Midday News", 1800, 1800)
        programme("alpha.us", "Yesterday's News", -7200, 1800)
        // beta: one programme straddling the window start,
        // one starting after the 2-hour window ends.
        programme("beta", "Early Show", -900, 1800)
        programme("beta", "Late Show", 9000, 1800)
        try context.save()
    }

    @Test func windowFetchGroupsSortsAndBoundsByWindow() async throws {
        let (service, container) = try makeService()
        try seedProgrammes(container)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let result = await service.window(
            channelIds: ["alpha.us", "beta", "eps"],
            windowStart: base, hoursShown: 2)
        #expect(result.programmesByChannel["alpha.us"]?.map(\.title)
            == ["Morning News", "Midday News"])
        #expect(result.programmesByChannel["beta"]?.map(\.title) == ["Early Show"])
        // A channel with nothing in the window has no entry.
        #expect(result.programmesByChannel["eps"] == nil)
        // An empty channel set fetches nothing.
        let empty = await service.window(
            channelIds: [], windowStart: base, hoursShown: 2)
        #expect(empty.programmesByChannel.isEmpty)
    }

    @Test func programmeSearchReturnsMatchingChannelIds() async throws {
        let (service, container) = try makeService()
        try seedProgrammes(container)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let result = await service.searchProgrammes(
            query: "News", windowStart: base,
            windowEnd: base.addingTimeInterval(7200))
        // Both in-window News programmes are alpha.us's; the
        // out-of-window one does not widen the result.
        #expect(result.channelIds == ["alpha.us"])
        let none = await service.searchProgrammes(
            query: "Cooking", windowStart: base,
            windowEnd: base.addingTimeInterval(7200))
        #expect(none.channelIds.isEmpty)
    }
}
