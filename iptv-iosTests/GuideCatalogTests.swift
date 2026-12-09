// GuideCatalogTests.swift
//
// Tests for the Guide's two-stage catalog (see
// GuideCatalog.swift). The core guarantee is unchanged from
// the predicate era: for every filter, stage 1's key list is
// EXACTLY the list the old in-memory filter produced. The old
// filter logic is kept here as the reference implementation
// (`oldVisible`), copied from the pre-paging rebuildDerived,
// and both are run over one fixture set that exercises every
// clause. Stage 2 is pinned separately: it returns objects in
// key-list order, and paging over the key list is stable,
// non-overlapping, complete, and name-ordered. The scan's
// counts are compared against the old counts pass's semantics
// (base set, adult rule applied while counting).
//
// Fixture names all use the same casing so the in-memory sort
// and the scan's name sort agree deterministically.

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

    /// Stage 1's key list equals the old filter's list, the
    /// scan's matching count is that list's count, and stage 2
    /// materialises exactly the key list, in its order.
    private func expectMatchesOld(_ filter: GuideFilter, _ context: ModelContext) async {
        let scan = await GuideCatalog.scan(filter, in: context.container)
        #expect(scan.keys == oldVisible(filter))
        #expect(scan.matchingCount == scan.keys.count)
        let fetched = GuideCatalog.fetchAll(keys: scan.keys, in: context).map(\.key)
        #expect(fetched == scan.keys)
    }

    // MARK: - One test per filter clause

    @Test func baseFilterMatchesOld() async throws {
        let context = try makeContext()
        await expectMatchesOld(baseFilter(), context)
    }

    @Test func countryFilterMatchesOld() async throws {
        let context = try makeContext()
        var f = baseFilter(); f.country = "us"
        await expectMatchesOld(f, context)
        f.country = "uk"
        await expectMatchesOld(f, context)
        f.country = ""
        await expectMatchesOld(f, context)
    }

    @Test func categoryFilterMatchesOld() async throws {
        let context = try makeContext()
        var f = baseFilter(); f.category = "News"
        await expectMatchesOld(f, context)
        f.category = "Adult Swim"
        await expectMatchesOld(f, context)
    }

    @Test func adultHiddenExcludesExactAdultOnly() async throws {
        let context = try makeContext()
        var f = baseFilter(); f.adultVisible = false
        // Gamma (Adult) hidden; Delta (Adult Swim) still shown —
        // the exact-match case the padded keys exist for.
        await expectMatchesOld(f, context)
        let scan = await GuideCatalog.scan(f, in: context.container)
        #expect(scan.keys.contains("d"))
        // The counts pass applies the same adult rule: the
        // hidden Adult channel contributes to neither count,
        // but the base set still reports having adult channels.
        #expect(scan.countryCounts["uk"] == 1)
        #expect(scan.categoryCounts["Adult"] == nil)
        #expect(scan.categoryCounts["Adult Swim"] == 1)
        #expect(scan.hasAdultChannels)
    }

    @Test func onlyGuideDataMatchesOld() async throws {
        let context = try makeContext()
        var f = baseFilter(); f.onlyGuideData = true
        await expectMatchesOld(f, context)
    }

    @Test func hideUnplayableMatchesOld() async throws {
        let context = try makeContext()
        var f = baseFilter(); f.hideUnplayable = true
        await expectMatchesOld(f, context)
        let scan = await GuideCatalog.scan(f, in: context.container)
        #expect(!scan.keys.contains("d"))
    }

    @Test func favoritesOnlyMatchesOld() async throws {
        let context = try makeContext()
        var f = baseFilter(); f.favoritesOnly = true; f.favoriteKeys = ["e", "a"]
        await expectMatchesOld(f, context)
    }

    @Test func searchByNameMatchesOld() async throws {
        let context = try makeContext()
        var f = baseFilter(); f.searchQuery = "news"
        await expectMatchesOld(f, context)
        f.searchQuery = "ALPHA"
        await expectMatchesOld(f, context)
    }

    @Test func searchByProgrammeTvgKeyMatchesOld() async throws {
        let context = try makeContext()
        // "beta" is Beta's normalised tvg key (tvgId "beta@SD");
        // its name does not contain the query.
        var f = baseFilter(); f.searchQuery = "beta"
        f.programmeTvgKeys = ["beta"]
        await expectMatchesOld(f, context)
        let scan = await GuideCatalog.scan(f, in: context.container)
        #expect(scan.keys == ["b"])
    }

    @Test func combinedFiltersMatchOld() async throws {
        let context = try makeContext()
        var f = baseFilter()
        f.country = "us"; f.hideUnplayable = true; f.onlyGuideData = true
        await expectMatchesOld(f, context)
    }

    // MARK: - Counts

    @Test func scanCountsMatchOldCountsPass() async throws {
        let context = try makeContext()
        // Base filter: adult visible, so every p1 row counts.
        // (Fixture z belongs to playlist "off" and never counts.)
        let scan = await GuideCatalog.scan(baseFilter(), in: context.container)
        #expect(scan.total == 5)
        #expect(scan.countryCounts == ["us": 2, "uk": 2, "": 1])
        #expect(scan.categoryCounts == [
            "News": 1, "Sports": 1, "Adult": 1, "Adult Swim": 1, "Movies": 1,
        ])
        #expect(scan.hasAdultChannels)
        // Delta has no playable origin (empty streamURL, "[]").
        #expect(scan.hasUnplayableChannels)
        #expect(GuideCatalog.totalCount(slugs: ["p1"], in: context) == 5)
    }

    // MARK: - Paging and stage 2

    @Test func keyListPagesAreStableCompleteAndOrdered() async throws {
        let context = try makeContext()
        let filter = baseFilter()
        let scan = await GuideCatalog.scan(filter, in: context.container)
        let all = scan.keys
        #expect(all == oldVisible(filter))
        // Pages of two over the key list: concatenation is the
        // whole list, with no repeats and no reordering.
        var paged: [String] = []
        var index = 0
        while index < all.count {
            let end = min(index + 2, all.count)
            paged.append(contentsOf: all[index..<end])
            index = end
        }
        #expect(paged == all)
        #expect(Set(paged).count == paged.count)
        // Stage 2 fetches the first page's objects in list order.
        let firstPage = GuideCatalog.fetchChannels(
            keys: Array(all.prefix(2)), in: context)
        #expect(firstPage.map(\.key) == Array(all.prefix(2)))
    }

    @Test func stageTwoReturnsObjectsInKeyListOrder() throws {
        let context = try makeContext()
        // Deliberately NOT name order: stage 2 must follow the
        // key list it is given, not the store's order.
        let fetched = GuideCatalog.fetchChannels(keys: ["e", "a", "c"], in: context)
        #expect(fetched.map(\.key) == ["e", "a", "c"])
        // A key with no stored row is skipped, order preserved.
        let partial = GuideCatalog.fetchChannels(keys: ["c", "missing", "a"], in: context)
        #expect(partial.map(\.key) == ["c", "a"])
        #expect(GuideCatalog.fetchChannels(keys: [], in: context).isEmpty)
    }

    // MARK: - Guide redesign: country from Settings, category from the drawer

    @Test func settingsCountryMapping() {
        // The stored default's encoding, mapped by the one pure
        // function the Guide and the preload builder both use:
        // "" = all countries, "xx" = no country stored, else the
        // code itself.
        #expect(GuideSettingsCountry.filterValue(forDefaultCountry: "") == nil)
        #expect(GuideSettingsCountry.filterValue(forDefaultCountry: "xx") == "")
        #expect(GuideSettingsCountry.filterValue(forDefaultCountry: "uk") == "uk")
    }

    @Test func settingsCountryScanMatchesOld() async throws {
        // A filter whose country came from the Settings mapping
        // scans exactly like the old Guide state with that
        // country picked.
        let context = try makeContext()
        var f = baseFilter()
        f.country = GuideSettingsCountry.filterValue(forDefaultCountry: "uk")
        await expectMatchesOld(f, context)
        f.country = GuideSettingsCountry.filterValue(forDefaultCountry: "xx")
        await expectMatchesOld(f, context)
        f.country = GuideSettingsCountry.filterValue(forDefaultCountry: "")
        await expectMatchesOld(f, context)
    }

    @Test func drawerCategorySelectionMatchesOld() async throws {
        // The drawer writes the same selectedCategory the chips
        // wrote, so the filter it produces is the same field on
        // the same filter value: for EVERY fixture category, the
        // scan equals the old in-memory filter.
        let context = try makeContext()
        for category in ["News", "Sports", "Movies", "Adult", "Adult Swim"] {
            var f = baseFilter()
            f.category = category
            await expectMatchesOld(f, context)
        }
    }

    // MARK: - Empty state: guide-data-blocked count + variant

    @Test func scanCountsGuideDataBlockedRows() async throws {
        let context = try makeContext()
        // Only guide data on: a/c/e carry guide data and match;
        // b and d pass every other clause and are excluded by
        // the guide-data clause alone — the blocked count is 2.
        var f = baseFilter(); f.onlyGuideData = true
        let scan = await GuideCatalog.scan(f, in: context.container)
        #expect(scan.keys == ["a", "e", "c"])
        #expect(scan.guideDataBlockedCount == 2)
        // Another clause narrowing first: with country uk, c
        // (guide data) still matches and only d is blocked.
        f.country = "uk"
        let ukScan = await GuideCatalog.scan(f, in: context.container)
        #expect(ukScan.keys == ["c"])
        #expect(ukScan.guideDataBlockedCount == 1)
        // A row failing ANOTHER clause is never counted as
        // guide-blocked: searching "news" leaves only a, which
        // has guide data — nothing is blocked.
        var s = baseFilter(); s.onlyGuideData = true; s.searchQuery = "news"
        let searchScan = await GuideCatalog.scan(s, in: context.container)
        #expect(searchScan.keys == ["a"])
        #expect(searchScan.guideDataBlockedCount == 0)
    }

    @Test func scanGuideDataBlockedIsZeroWhenToggleOff() async throws {
        let context = try makeContext()
        // The clause excludes nothing when the toggle is off,
        // even though b and d have no guide data.
        let scan = await GuideCatalog.scan(baseFilter(), in: context.container)
        #expect(scan.guideDataBlockedCount == 0)
        #expect(scan.keys.count == 5)
    }

    @Test func emptyStateLoadVariantWhenGuideNeverLoaded() {
        // (a) Only guide data + EPG never loaded + the clause
        // genuinely blocking rows → the Load variant.
        #expect(GuideEmptyState.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 29_379, loadInFlight: false) == .loadGuideData)
    }

    @Test func emptyStatePlainVariantOnceGuideHasLoaded() {
        // (b) Same emptiness, but a guide load HAS completed:
        // the empty Guide is a filter result — plain form, no
        // button.
        #expect(GuideEmptyState.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: false,
            guideDataBlockedCount: 29_379, loadInFlight: false) == .plain)
    }

    @Test func emptyStatePlainVariantForOtherFilters() {
        // (c) Empty for other reasons: toggle off, or the
        // clause blocking nothing (other filters empty the
        // Guide anyway — loading the guide would change
        // nothing), or channels actually match.
        #expect(GuideEmptyState.kind(
            matchingCount: 0, onlyGuideData: false, epgNeverLoaded: true,
            guideDataBlockedCount: 10, loadInFlight: false) == .plain)
        #expect(GuideEmptyState.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 0, loadInFlight: false) == .plain)
        #expect(GuideEmptyState.kind(
            matchingCount: 3, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 10, loadInFlight: false) == .plain)
    }

    /// The Settings country scan: sorted unique codes (""
    /// included — the picker labels it), gathered OFF the
    /// main thread even when requested from this @MainActor
    /// suite — the executor probe is recorded inside the
    /// scan, so a regression to a @MainActor walk over the
    /// caller's context fails here.
    @Test func countryCodesAreSortedUniqueAndOffMain() async throws {
        let context = try makeContext()
        let codes = await GuideCatalog.countryCodes(in: context.container)
        #expect(codes == ["", "uk", "us"])
        #expect(GuideCatalog.countryScanProbe.lastRunOnMainThread == false)
    }

    /// The stage-1 scan's executor: the probe is recorded
    /// inside every chunk's fetch/map closure, and this suite
    /// is @MainActor — the same caller context as
    /// GuideView.rebuildDerived. Under the project's default
    /// MainActor isolation, a merely `nonisolated` scan
    /// inherits that executor and its chunks run on the main
    /// thread (Eric's trace, Dec 8: repeated 0.6–1.3s hangs,
    /// one per chunk); the scan's @concurrent attribute is
    /// what this assertion stands guard over.
    @Test func scanRunsOffMainThread() async throws {
        let context = try makeContext()
        let scan = await GuideCatalog.scan(baseFilter(), in: context.container)
        #expect(scan.keys == oldVisible(baseFilter()))
        #expect(GuideCatalog.scanProbe.lastRunOnMainThread == false)
    }

    // MARK: - Scan cache key

    /// The cache key is the scan's true input set: equal
    /// inputs + equal store signals → equal keys (the second
    /// rebuild reuses the scan); any input or signal that can
    /// change the result changes the key.
    @Test func scanCacheKeyTracksTheScansTrueInputs() {
        let base = baseFilter()
        let key = GuideScanCacheKey(filter: base, refreshEpoch: 3, refreshCompleted: -1)
        #expect(key == GuideScanCacheKey(filter: base, refreshEpoch: 3, refreshCompleted: -1))
        // Store signals: a load completing, or progress
        // moving mid-load (the store grew), re-keys.
        #expect(key != GuideScanCacheKey(filter: base, refreshEpoch: 4, refreshCompleted: -1))
        #expect(key != GuideScanCacheKey(filter: base, refreshEpoch: 3, refreshCompleted: 5000))
        // Filter inputs the scan reads re-key.
        var bySearch = base; bySearch.searchQuery = "news"
        #expect(key != GuideScanCacheKey(filter: bySearch, refreshEpoch: 3, refreshCompleted: -1))
        var byCategory = base; byCategory.category = "News"
        #expect(key != GuideScanCacheKey(filter: byCategory, refreshEpoch: 3, refreshCompleted: -1))
        var byToggle = base; byToggle.onlyGuideData = true
        #expect(key != GuideScanCacheKey(filter: byToggle, refreshEpoch: 3, refreshCompleted: -1))
    }

    /// The favourite set is a scan input ONLY through the
    /// favourites filter: with the filter off, a favourite
    /// toggle leaves the key unchanged (no rescan — the
    /// result cannot differ); with it on, the toggle
    /// re-keys (the visible set genuinely changed).
    @Test func scanCacheKeyIgnoresFavouritesWhileTheFilterIsOff() {
        var filter = baseFilter()
        filter.favoritesOnly = false
        filter.favoriteKeys = ["a"]
        let before = GuideScanCacheKey(filter: filter, refreshEpoch: 0, refreshCompleted: -1)
        filter.favoriteKeys = ["a", "b"]
        #expect(before == GuideScanCacheKey(filter: filter, refreshEpoch: 0, refreshCompleted: -1))
        filter.favoritesOnly = true
        let onBefore = GuideScanCacheKey(filter: filter, refreshEpoch: 0, refreshCompleted: -1)
        filter.favoriteKeys = ["a"]
        #expect(onBefore != GuideScanCacheKey(filter: filter, refreshEpoch: 0, refreshCompleted: -1))
    }

    /// The cache itself: a stored scan is returned only for
    /// its own key, and the applied marker tracks exactly
    /// one key at a time.
    @Test func scanCacheStoresAndAppliesByKey() {
        let cache = GuideScanCache()
        let key = GuideScanCacheKey(filter: baseFilter(), refreshEpoch: 1, refreshCompleted: -1)
        let other = GuideScanCacheKey(filter: baseFilter(), refreshEpoch: 2, refreshCompleted: -1)
        #expect(cache.result(for: key) == nil)
        #expect(!cache.isApplied(key))
        var result = GuideScanResult()
        result.keys = ["a", "b"]
        cache.store(result, for: key)
        #expect(cache.result(for: key)?.keys == ["a", "b"])
        #expect(cache.result(for: other) == nil)
        cache.markApplied(key)
        #expect(cache.isApplied(key))
        #expect(!cache.isApplied(other))
    }

    @Test func emptyStateLoadVariantHiddenWhileLoadInFlight() {
        // (d, decision half) While the load the button would
        // start is already running, the variant is plain — the
        // progress surface owns that state. The button half is
        // by construction: the empty state's "Load guide data"
        // and the offer bar's "Load" both call the one
        // GuideView.startMissingLoad() (channels then guide,
        // the tracked job), so they cannot run different flows.
        #expect(GuideEmptyState.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 10, loadInFlight: true) == .plain)
    }
}
