// TVChannelListModel.swift
//
// One TV channel surface's derived state — M11b of the
// rebuild (docs/REBUILD.md B.7, the M11 slice plan): the
// scan + paging discipline the iPhone Guide keeps in
// GuideContentViewV2's @State caches, as a model the TV
// Guide and the TV Search tab each own an instance of,
// so the two tabs cannot fork the filter, paging or
// appearance-gating logic between them.
//
// Why a model here and @State on iPhone: the iPhone has
// ONE Guide surface, so its caches can live in the view.
// The TV has two surfaces over the same catalog with
// different filters, and each needs its own scan cache
// (GuideCatalogService caches one scan — sharing a
// service would make Guide and Search evict each other
// on every tab switch), its own key list and its own
// pages. That is an object, not a copy-paste.
//
// The rules are the iPhone Guide's, kept:
//   - No @Query over catalog tables, no @Model objects:
//     GuideCatalogService values only (stage-1 scan with
//     counts as byproducts, stage-2 pages over the key
//     list), rebuilt once per data change via a key of
//     the derivation's true inputs — never per body
//     evaluation (A.3, B.4).
//   - Appearance gating: a rebuild for the key already
//     loaded is a no-op, so tab switches and player
//     dismissals re-run nothing; a cancelled rebuild
//     does not mark, so the next appearance retries.
//   - While a load is in flight, rebuilds debounce: the
//     key moves as playlists land, and an undebounced
//     rebuild would rescan once per playlist over a
//     growing store.
//   - A reload never blanks what is on screen: rows are
//     replaced only when the new scan and its first page
//     are both in hand.
//   - Paging appends slices of the CURRENT key list; a
//     page that lands after a filter change replaced
//     that list is dropped by generation, never appended
//     to a list it does not belong to.
//
// Shared sources, not iptv-tv/, for TVGuideLogic's
// reason: the iOS test target pins it against an
// in-memory store. Nothing here is tvOS-shaped except
// the name and the filters its callers build.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Combine
import Foundation
import SwiftData

@MainActor
final class TVChannelListModel: ObservableObject {
    /// The pages fetched so far, in scan order. The full
    /// match set is `matchingCount` keys; this is only
    /// what has been paged in — a 100k-channel playlist
    /// materialises a page at a time, as focus reaches
    /// the end of the loaded rows.
    @Published private(set) var rows: [ChannelRow] = []
    /// Bumped in the same pass that assigns or appends
    /// rows — the programme window signature's catalog
    /// version (equal version, same rows, by
    /// construction; the iPhone grid's rule).
    @Published private(set) var channelsVersion = 0
    /// Channels held by the enabled playlists, before
    /// filters (the scan's byproduct).
    @Published private(set) var total = 0
    /// Rows matching the full filter.
    @Published private(set) var matchingCount = 0
    /// The category menu's entries, from the scan's
    /// counts (adult rule already applied while
    /// counting, in the service).
    @Published private(set) var categories: [(name: String, count: Int)] = []
    /// Slugs carrying each category, for hiding a merged
    /// category in Settings' per-playlist store.
    @Published private(set) var categorySlugs: [String: [String]] = [:]
    /// Facts the empty-state wording needs, from the scan.
    @Published private(set) var hasAdultChannels = false
    /// Adult categories by stored name, before filters —
    /// the menu accounts for any not listed (Dec 10, 2026).
    @Published private(set) var adultCategoryNames: [String] = []
    @Published private(set) var adultCategoryBlockers: [String: [String]] = [:]
    @Published private(set) var categoriesHiddenByReason: [String: Int] = [:]
    @Published private(set) var guideDataCount = 0
    @Published private(set) var guideDataBlockedCount = 0
    @Published private(set) var hasUnplayableChannels = false
    /// Live categories the current filters leave empty —
    /// said in the footer, never silently shorter than
    /// Settings (Eric, Dec 10).
    @Published private(set) var categoriesHiddenByFilters = 0
    /// The Favorites category's count (Dec 10, 2026).
    @Published private(set) var favoritesCount = 0
    @Published private(set) var recentlyViewedCount = 0
    @Published private(set) var recentsPresent = 0
    @Published private(set) var recentsHeldBack = 0
    @Published private(set) var hasMorePages = false
    /// False until the first rebuild lands, so a tab can
    /// say "loading" instead of flashing an empty state
    /// it has not earned yet.
    @Published private(set) var hasLoadedOnce = false

    /// This surface's own catalog service (its own scan
    /// cache — see the file header). The programme window
    /// fetch runs on it too.
    let catalog: GuideCatalogService
    private let pageSize: Int

    private var keys: [String] = []
    /// How many of `keys` the loaded pages consumed,
    /// tracked apart from rows.count: a channel deleted
    /// between scan and page fetch shortens the page, and
    /// the next page must still start after the consumed
    /// keys (the iPhone Guide's rule).
    private var keysLoaded = 0
    private var isPaging = false
    /// Bumped whenever a rebuild replaces the key list,
    /// so an in-flight page from the old list can tell.
    private var generation = 0
    private var rebuildGate = AppearanceGateV2()
    /// The filter the last landed rebuild applied: only a
    /// load tick under the SAME filter debounces (Dec 10,
    /// 2026, the iPhone category-delay fix, same shape
    /// here — a category pick must never sit out the load
    /// debounce).
    private var lastAppliedFilter: GuideFilterV2?
    /// The filter the profile window ran (or is running)
    /// in this very model (ProfilePreloadV2). The tab's
    /// first rebuild for that filter adopts it instead
    /// of rescanning; a different filter, or any later
    /// data change, rebuilds for real.
    private var preloadedFilter: GuideFilterV2?
    private var preloadInFlight = false

    init(container: ModelContainer, pageSize: Int = GuideCatalogConstants.pageSize) {
        self.catalog = GuideCatalogService(container: container)
        self.pageSize = pageSize
    }

    /// Rebuild from the store for one data version. `key`
    /// is the caller's signature of the true inputs (load
    /// signals, filter, slugs, favourites count); the
    /// gate makes a repeat of the same key free.
    func rebuild(
        key: String,
        filter: GuideFilterV2,
        refreshEpoch: Int,
        loadProgressTick: Int,
        loadInFlight: Bool = false
    ) async {
        // Adoption, before the gate: the preload's key
        // is not the tab's key (the tab's carries load
        // signals the gate could not know), so the FILTER
        // is the identity - matched the signature's way,
        // because favorite keys arrive in set order here
        // and fetch order there. Still running: return
        // without marking, the model publishes when it
        // lands and a later key change re-checks. Landed:
        // consume it and mark the tab's key, so the next
        // load tick rescans exactly as it always did.
        if !key.hasPrefix("preload|"), let preloaded = preloadedFilter,
           preloaded.kidsRestriction == filter.kidsRestriction,
           GuidePreloadSignatureV2(profileId: nil, filter: preloaded)
               .matches(filter) {
            if preloadInFlight { return }
            if hasLoadedOnce {
                preloadedFilter = nil
                rebuildGate.markLoaded(key)
                return
            }
        } else if !key.hasPrefix("preload|"), !preloadInFlight {
            // A different filter than the window warmed -
            // a manual category pick, above all - consumes
            // the preload offer for good (Dec 11, 2026,
            // stuck on Favorites): adoption can never
            // resurrect the landing scan later in the
            // session, whatever ticks arrive.
            preloadedFilter = nil
        }
        guard rebuildGate.shouldLoad(forKey: key) else { return }
        if loadInFlight, lastAppliedFilter == filter {
            // The iPhone Guide's debounce: this task is
            // cancelled and restarted by the next key
            // change, so rebuilds happen at most about once
            // per two seconds during a load, channels still
            // pop in as playlists land, and the finished
            // signal rebuilds once more with the final data.
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return
            }
        }
        let result = await catalog.scan(
            filter,
            refreshEpoch: refreshEpoch,
            refreshCompleted: loadProgressTick)
        // A scan that finishes after a newer rebuild
        // started belongs to a stale filter — discard it
        // (and do not mark the gate: the newer task owns
        // its own key).
        guard !Task.isCancelled else { return }
        let firstKeyCount = min(pageSize, result.keys.count)
        let pageStarted = Date()
        let firstPage = await catalog.page(
            keys: result.keys, offset: 0, limit: firstKeyCount)
        guard !Task.isCancelled else { return }
        GuideScanTimingV2.note(GuideScanTimingV2.line(
            selection: GuideScanTimingV2.selection(filter),
            result: result,
            pageMilliseconds: Int(
                Date().timeIntervalSince(pageStarted) * 1000)))
        lastAppliedFilter = filter
        apply(result, firstPage: firstPage.rows, pageKeyCount: firstKeyCount)
        rebuildGate.markLoaded(key)
    }

    /// The profile window's core, in this model: the
    /// same rebuild the tab would have owed on landing,
    /// run behind the loading screen instead.
    func preload(filter: GuideFilterV2) async {
        preloadedFilter = filter
        preloadInFlight = true
        await rebuild(
            // Unique per run: a second profile with the
            // same sources must rescan, not meet the gate.
            key: "preload|" + UUID().uuidString,
            filter: filter, refreshEpoch: 0, loadProgressTick: 0)
        preloadInFlight = false
    }

    private func apply(
        _ result: GuideScanResultV2, firstPage: [ChannelRow], pageKeyCount: Int
    ) {
        generation += 1
        total = result.total
        matchingCount = result.matchingCount
        hasAdultChannels = result.hasAdultChannels
        adultCategoryNames = result.adultCategoryNames
        adultCategoryBlockers = result.adultCategoryBlockers
        categoriesHiddenByReason = result.categoriesHiddenByReason
        guideDataCount = result.guideDataCount
        guideDataBlockedCount = result.guideDataBlockedCount
        hasUnplayableChannels = result.hasUnplayableChannels
        categories = TVGuideFilterLogic.categories(from: result.categoryCounts)
        categorySlugs = result.categorySlugs
        categoriesHiddenByFilters = result.categoriesHiddenByFilters
        favoritesCount = result.favoritesCount
        recentlyViewedCount = result.recentlyViewedCount
        recentsPresent = result.recentlyViewedPresent
        recentsHeldBack = result.recentlyViewedHeldBack
        keys = result.keys
        keysLoaded = pageKeyCount
        rows = firstPage
        hasMorePages = keysLoaded < keys.count
        hasLoadedOnce = true
        channelsVersion += 1
    }

    /// The grid reports a row appearing; the last loaded
    /// row asks for the next page (the iPhone grid's
    /// infinite scroll, driven by focus travel on TV —
    /// rows appear as the focus engine scrolls them in).
    func rowAppeared(_ key: String) {
        if key == rows.last?.key { loadMore() }
    }

    /// Fetch and append the next page of the current key
    /// list. One page in flight at a time; a page from a
    /// superseded list is dropped.
    func loadMore() {
        guard hasMorePages, keysLoaded < keys.count, !isPaging else { return }
        let listKeys = keys
        let start = keysLoaded
        let end = min(start + pageSize, listKeys.count)
        let mine = generation
        keysLoaded = end
        isPaging = true
        Task {
            let page = await catalog.page(
                keys: listKeys, offset: start, limit: end - start)
            isPaging = false
            guard mine == generation else { return }
            hasMorePages = keysLoaded < keys.count
            guard !page.rows.isEmpty else { return }
            rows.append(contentsOf: page.rows)
            channelsVersion += 1
        }
    }

    /// Programme-title search support, the iPhone Guide's
    /// bounded window (-2h/+14h, title matching): the
    /// normalised channel ids to feed the filter's
    /// programmeTvgKeys, so searching a programme name
    /// finds the channel showing it. The caller debounces
    /// keystrokes; this is one service call.
    func programmeTvgKeys(query: String, now: Date = Date()) async -> Set<String> {
        let result = await catalog.searchProgrammes(
            query: query,
            windowStart: now.addingTimeInterval(-2 * 3600),
            windowEnd: now.addingTimeInterval(14 * 3600))
        return result.channelIds
    }
}
