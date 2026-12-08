// GuideCatalogTests.swift
//
// Tests for the Guide's paged catalog fetches (see
// GuideCatalog.swift). The core guarantee: for every filter, the
// predicate fetch returns EXACTLY the rows the old in-memory
// filter returned. The old filter logic is kept here as the
// reference implementation (`oldVisible`), copied from the
// pre-paging rebuildDerived, and both are run over one fixture
// set that exercises every clause. Paging is pinned separately:
// pages are stable, non-overlapping, complete, and name-ordered.
//
// Fixture names all use the same casing so the in-memory sort
// and the store's name sort agree deterministically.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@MainActor
struct GuideCatalogTests {

    // MARK: - Fixtures

    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: GuideChannel.self, configurations: config)
        let context = ModelContext(container)
        let fixtures: [GuideChannel] = [
            GuideChannel(key: "a", playlistSlug: "p1", name: "Alpha News",
                         tvgId: "alpha.us", categories: ["News"], country: "us",
                         streamURL: "https://x/a.m3u8", hasGuideData: true),
            GuideChannel(key: "b", playlistSlug: "p1", name: "Beta Sports",
                         tvgId: "beta@SD", categories: ["Sports"], country: "us",
                         streamURL: "", originsJSON: "[{\"url\":\"https://x/b.m3u8\"}]",
                         hasGuideData: false),
            GuideChannel(key: "c", playlistSlug: "p1", name: "Gamma Adult",
                         tvgId: "gamma.uk", categories: ["Adult"], country: "uk",
                         streamURL: "https://x/c.m3u8", hasGuideData: true),
            GuideChannel(key: "d", playlistSlug: "p1", name: "Delta Swim",
                         tvgId: "delta.uk", categories: ["Adult Swim"], country: "uk",
                         streamURL: "", originsJSON: "[]", hasGuideData: false),
            GuideChannel(key: "e", playlistSlug: "p1", name: "Epsilon Movies",
                         tvgId: "eps", categories: ["Movies"], country: "",
                         streamURL: "https://x/e.m3u8", hasGuideData: true),
            GuideChannel(key: "z", playlistSlug: "off", name: "Zeta News",
                         tvgId: "zeta", categories: ["News"], country: "us",
                         streamURL: "https://x/z.m3u8", hasGuideData: true),
        ]
        for channel in fixtures { context.insert(channel) }
        try context.save()
        return context
    }

    private var allFixtures: [GuideChannel] {
        // The same rows, rebuilt in memory for the reference
        // filter (fresh objects; only stored values are read).
        [
            GuideChannel(key: "a", playlistSlug: "p1", name: "Alpha News",
                         tvgId: "alpha.us", categories: ["News"], country: "us",
                         streamURL: "https://x/a.m3u8", hasGuideData: true),
            GuideChannel(key: "b", playlistSlug: "p1", name: "Beta Sports",
                         tvgId: "beta@SD", categories: ["Sports"], country: "us",
                         streamURL: "", originsJSON: "[{\"url\":\"https://x/b.m3u8\"}]",
                         hasGuideData: false),
            GuideChannel(key: "c", playlistSlug: "p1", name: "Gamma Adult",
                         tvgId: "gamma.uk", categories: ["Adult"], country: "uk",
                         streamURL: "https://x/c.m3u8", hasGuideData: true),
            GuideChannel(key: "d", playlistSlug: "p1", name: "Delta Swim",
                         tvgId: "delta.uk", categories: ["Adult Swim"], country: "uk",
                         streamURL: "", originsJSON: "[]", hasGuideData: false),
            GuideChannel(key: "e", playlistSlug: "p1", name: "Epsilon Movies",
                         tvgId: "eps", categories: ["Movies"], country: "",
                         streamURL: "https://x/e.m3u8", hasGuideData: true),
            GuideChannel(key: "z", playlistSlug: "off", name: "Zeta News",
                         tvgId: "zeta", categories: ["News"], country: "us",
                         streamURL: "https://x/z.m3u8", hasGuideData: true),
        ]
    }

    /// The OLD in-memory filter (pre-paging rebuildDerived),
    /// verbatim in behaviour. Reference for every comparison.
    private func oldVisible(_ filter: GuideFilter) -> [String] {
        let slugs = Set(filter.slugs)
        let favorites = Set(filter.favoriteKeys)
        let query = filter.searchQuery
        return allFixtures
            .filter { slugs.contains($0.playlistSlug) }
            .filter { channel in
                let cats = channel.categories
                if !filter.adultVisible, cats.contains("Adult") { return false }
                if filter.favoritesOnly, !favorites.contains(channel.key) { return false }
                if filter.onlyGuideData, !channel.hasGuideData { return false }
                if filter.hideUnplayable, !channel.hasPlayableOrigin { return false }
                if let country = filter.country, channel.country != country { return false }
                if let category = filter.category, !cats.contains(category) { return false }
                if !query.isEmpty {
                    let nameMatch = channel.name.localizedCaseInsensitiveContains(query)
                    let programmeMatch = filter.programmeTvgKeys.contains(
                        EpgParser.normalizeChannelId(channel.tvgId))
                    if !nameMatch && !programmeMatch { return false }
                }
                return true
            }
            .sorted { $0.name < $1.name }
            .map(\.key)
    }

    private func baseFilter() -> GuideFilter {
        GuideFilter(slugs: ["p1"], hideUnplayable: false, adultVisible: true)
    }

    private func expectMatchesOld(_ filter: GuideFilter, _ context: ModelContext) {
        let fetched = GuideCatalog.fetchAll(filter, in: context).map(\.key)
        #expect(fetched == oldVisible(filter))
        #expect(GuideCatalog.count(filter, in: context) == fetched.count)
    }

    // MARK: - One test per filter clause

    @Test func baseFilterMatchesOld() throws {
        let context = try makeContext()
        expectMatchesOld(baseFilter(), context)
    }

    @Test func countryFilterMatchesOld() throws {
        let context = try makeContext()
        var f = baseFilter(); f.country = "us"
        expectMatchesOld(f, context)
        f.country = "uk"
        expectMatchesOld(f, context)
        f.country = ""
        expectMatchesOld(f, context)
    }

    @Test func categoryFilterMatchesOld() throws {
        let context = try makeContext()
        var f = baseFilter(); f.category = "News"
        expectMatchesOld(f, context)
        f.category = "Adult Swim"
        expectMatchesOld(f, context)
    }

    @Test func adultHiddenExcludesExactAdultOnly() throws {
        let context = try makeContext()
        var f = baseFilter(); f.adultVisible = false
        // Gamma (Adult) hidden; Delta (Adult Swim) still shown —
        // the exact-match case the padded keys exist for.
        expectMatchesOld(f, context)
        #expect(GuideCatalog.fetchAll(f, in: context).map(\.key).contains("d"))
    }

    @Test func onlyGuideDataMatchesOld() throws {
        let context = try makeContext()
        var f = baseFilter(); f.onlyGuideData = true
        expectMatchesOld(f, context)
    }

    @Test func hideUnplayableMatchesOld() throws {
        let context = try makeContext()
        var f = baseFilter(); f.hideUnplayable = true
        expectMatchesOld(f, context)
        #expect(!GuideCatalog.fetchAll(f, in: context).map(\.key).contains("d"))
    }

    @Test func favoritesOnlyMatchesOld() throws {
        let context = try makeContext()
        var f = baseFilter(); f.favoritesOnly = true; f.favoriteKeys = ["e", "a"]
        expectMatchesOld(f, context)
    }

    @Test func searchByNameMatchesOld() throws {
        let context = try makeContext()
        var f = baseFilter(); f.searchQuery = "news"
        expectMatchesOld(f, context)
        f.searchQuery = "ALPHA"
        expectMatchesOld(f, context)
    }

    @Test func searchByProgrammeTvgKeyMatchesOld() throws {
        let context = try makeContext()
        // "beta" is Beta's normalised tvg key (tvgId "beta@SD");
        // its name does not contain the query.
        var f = baseFilter(); f.searchQuery = "beta"
        f.programmeTvgKeys = ["beta"]
        expectMatchesOld(f, context)
        #expect(GuideCatalog.fetchAll(f, in: context).map(\.key) == ["b"])
    }

    @Test func combinedFiltersMatchOld() throws {
        let context = try makeContext()
        var f = baseFilter()
        f.country = "us"; f.hideUnplayable = true; f.onlyGuideData = true
        expectMatchesOld(f, context)
    }

    // MARK: - Paging

    @Test func pagesAreStableCompleteAndOrdered() throws {
        let context = try makeContext()
        let filter = baseFilter()
        let all = GuideCatalog.fetchAll(filter, in: context).map(\.key)
        var paged: [String] = []
        var offset = 0
        while true {
            let page = GuideCatalog.fetchPage(filter, offset: offset, limit: 2, in: context)
            if page.isEmpty { break }
            paged.append(contentsOf: page.map(\.key))
            offset += page.count
        }
        #expect(paged == all)
        #expect(Set(paged).count == paged.count)
        #expect(GuideCatalog.totalCount(slugs: ["p1"], in: context) == 5)
    }
}
