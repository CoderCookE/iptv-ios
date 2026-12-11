// TVOnDemandModel.swift
//
// One TV On Demand surface's derived state — M11c of
// the rebuild (docs/REBUILD.md B.7, the M11 slice
// plan): TVChannelListModel's discipline over the film
// catalog, for the same reasons and in the shared
// sources so the iOS tests pin it against an in-memory
// store.
//
// What it holds, and what it never holds:
//   - Rails as materialised FilmRow values, at most
//     TVFilmPaging.railLimit per rail, from
//     FilmCatalogService.railScan's bounded keys — one
//     byKeys for every rail's keys together, never a
//     fetch per rail and never the catalog. The rails
//     are FROZEN between boundaries in effect: they are
//     replaced only when the catalog key moves (a load
//     finishing, a source stamp moving, a filter
//     change — RailFreeze's named boundaries, TV
//     spelling), and a genre selection does not touch
//     them at all, so leaving a genre grid returns to
//     the rails exactly as they were.
//   - The grid as pages: FilmCatalogService.page slices
//     (whole mode, or one genre), appended as focus
//     nears the end. A 30k-title catalog materialises
//     sixty posters at a time.
//   - Counts from the scan (visible total, per-rail
//     totals, toggle-hidden), so capped surfaces say
//     their true size.
//
// The channel model's rules carry over: appearance
// gating per data version (tab switches and player
// dismissals re-run nothing; a cancelled rebuild does
// not mark), a debounce while a load is in flight (a
// rail scan over a growing store, once per landed
// playlist, is exactly the work nobody asked for), a
// reload never blanks what is on screen, and a page
// from a superseded grid is dropped by generation.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Combine
import Foundation
import SwiftData

/// One materialised TV rail: its posters and its true
/// size (the scan's count, which a capped rail must
/// not understate).
struct TVFilmRail: Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var rows: [FilmRow]
    var totalCount: Int
}

@MainActor
final class TVOnDemandModel: ObservableObject {
    @Published private(set) var genreRails: [TVFilmRail] = []
    @Published private(set) var decadeRails: [TVFilmRail] = []
    @Published private(set) var newlyAdded: [FilmRow] = []
    /// Visible titles in the current mode (the scan's
    /// count, before any genre narrowing).
    @Published private(set) var totalCount = 0
    @Published private(set) var toggleHiddenCount = 0
    /// The grid pages fetched so far, in title order.
    @Published private(set) var gridRows: [FilmRow] = []
    @Published private(set) var gridHasMore = false
    /// Bounded window (OnDemandWindowV2): focus paging
    /// used to append without a ceiling. At the TV
    /// ceiling an explicit, focusable Continue replaces
    /// the window; Back returns to the earlier stretch.
    @Published private(set) var gridCanGoBack = false
    var gridAtWindowCap: Bool {
        OnDemandWindowV2.atCap(
            heldCount: gridRows.count, hasMore: gridHasMore,
            maxHeld: OnDemandWindowV2.tvMaxHeld)
    }
    /// False until the first rebuild lands, so the tab
    /// can say "loading" instead of flashing an empty
    /// state it has not earned.
    @Published private(set) var hasLoadedOnce = false
    /// False until a rail scan (or its cache) has
    /// landed once: the grid paints first now, and the
    /// header must not say "0 titles" over a painted
    /// grid while the shelves are still being counted.
    @Published private(set) var hasScannedOnce = false

    /// This surface's own catalog service (the detail's
    /// sources / related reads run on it too).
    let catalog: FilmCatalogService
    private let gridPageSize: Int
    private let railLimit: Int

    private var railsGate = AppearanceGateV2()
    private var gridGate = AppearanceGateV2()
    /// The grid's paging state: the filter and genre its
    /// pages belong to, and the service's raw offset to
    /// resume from (per-row bookkeeping in the service —
    /// a slice that filled mid-page resumes exactly
    /// there).
    private var gridFilter: FilmLoadFilterV2?
    private var gridGenre: String?
    private var gridOffset = 0
    private var gridWindowStart = 0
    private var gridPreviousStarts: [Int] = []
    private var isPaging = false
    private var generation = 0
    /// Rail scans by catalog key (Dec 10 mode swap):
    /// the scan is the one whole-mode walk this tab
    /// does, and swapping Movies/TV used to pay it
    /// before ANYTHING painted, then pay it again
    /// swapping back. Rails are bounded shelves, so
    /// caching them per key is cheap; the key carries
    /// filter, load signals and stamps, so a refresh or
    /// toggle is a different key. Bounded to four.
    /// What the profile window already did in this
    /// model (ProfilePreloadV2), by filter signature:
    /// the tab adopts each finished half and owes only
    /// the rest.
    private var preloadedSignature: String?
    private var preloadGridDone = false
    private var preloadRailsDone = false
    private var preloadInFlight = false
    private var railsCache: [String: RailsSnapshot] = [:]
    private var railsCacheOrder: [String] = []

    private struct RailsSnapshot {
        var genreRails: [TVFilmRail]
        var decadeRails: [TVFilmRail]
        var newlyAdded: [FilmRow]
        var totalCount: Int
        var toggleHiddenCount: Int
    }

    init(
        container: ModelContainer,
        gridPageSize: Int = TVFilmPaging.gridPageSize,
        railLimit: Int = TVFilmPaging.railLimit
    ) {
        self.catalog = FilmCatalogService(container: container)
        self.gridPageSize = gridPageSize
        self.railLimit = railLimit
    }

    /// Rebuild what the keys say moved. `catalogKey` is
    /// the caller's signature of the true inputs (filter,
    /// load signals, source stamps, dedupe passes); the
    /// genre keys only the grid, so picking a genre never
    /// rescans the rails and clearing it never does
    /// either — each half has its own gate.
    func rebuild(
        catalogKey: String,
        filter: FilmLoadFilterV2,
        genre: String?,
        loadInFlight: Bool = false
    ) async {
        // Adoption (ProfilePreloadV2): same filter, no
        // genre - the window's finished halves are this
        // tab's, marked under the tab's own key so a
        // later load or toggle rebuilds for real. A half
        // still running is never duplicated: return, the
        // model publishes when it lands.
        if genre == nil, preloadedSignature == filter.signature {
            if preloadInFlight { return }
            if preloadGridDone { gridGate.markLoaded(catalogKey + "|genre:") }
            if preloadRailsDone { railsGate.markLoaded(catalogKey) }
            if preloadGridDone { hasLoadedOnce = true }
            preloadedSignature = nil
        }
        let railsStale = railsGate.shouldLoad(forKey: catalogKey)
        let gridKey = catalogKey + "|genre:" + (genre ?? "")
        let gridStale = gridGate.shouldLoad(forKey: gridKey)
        guard railsStale || gridStale else { return }
        if railsStale, railsCache[catalogKey] == nil {
            // A different catalog with no cached shelves:
            // the old mode's rails do not stand over the
            // new mode's grid while the scan runs.
            genreRails = []; decadeRails = []; newlyAdded = []
            totalCount = 0; hasScannedOnce = false
        }
        // THE GRID FIRST (Dec 10, Eric: empty on cold
        // launch, slow mode swap). This used to run the
        // rail scan - a whole-mode walk over up to a
        // million rows - BEFORE the first grid page, with
        // hasLoadedOnce false until both landed: a
        // spinner for as long as the walk took, over a
        // fully stored catalog, on every cold launch and
        // every Movies/TV swap. The grid is one bounded
        // indexed page; it paints, then the shelves fill
        // in behind it.
        if gridStale {
            await loadFirstGridPage(filter: filter, genre: genre)
            guard !Task.isCancelled else { return }
            gridGate.markLoaded(gridKey)
            hasLoadedOnce = true
        }
        if railsStale {
            if let cached = railsCache[catalogKey] {
                // An unchanged catalog seen before: the
                // swap back restores the shelves with no
                // walk at all.
                genreRails = cached.genreRails
                decadeRails = cached.decadeRails
                newlyAdded = cached.newlyAdded
                totalCount = cached.totalCount
                toggleHiddenCount = cached.toggleHiddenCount
                hasScannedOnce = true
                railsGate.markLoaded(catalogKey)
            } else {
                if loadInFlight {
                    // The channel model's debounce, for the
                    // scan only - the grid above was never
                    // debounced: the next key change cancels
                    // this task and restarts the wait, so
                    // scans run at most about once per two
                    // seconds during a load and once more
                    // with the final data.
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        return
                    }
                }
                let scan = await catalog.railScan(
                    filter: filter, perRailLimit: railLimit)
                guard !Task.isCancelled else { return }
                await applyRails(scan)
                guard !Task.isCancelled else { return }
                hasScannedOnce = true
                if railsCache[catalogKey] == nil {
                    railsCacheOrder.append(catalogKey)
                    while railsCacheOrder.count > 4 {
                        railsCache[railsCacheOrder.removeFirst()] = nil
                    }
                }
                railsCache[catalogKey] = RailsSnapshot(
                    genreRails: genreRails, decadeRails: decadeRails,
                    newlyAdded: newlyAdded, totalCount: totalCount,
                    toggleHiddenCount: toggleHiddenCount)
                railsGate.markLoaded(catalogKey)
            }
        }
        hasLoadedOnce = true
    }

    /// The profile window's On Demand halves, split so
    /// the budget can take the grid and leave the shelves
    /// (the rail scan is the one whole-mode walk here,
    /// and it never starts late - see ProfilePreloadV2).
    func preloadGrid(filter: FilmLoadFilterV2) async {
        preloadedSignature = filter.signature
        preloadGridDone = false
        preloadRailsDone = false
        preloadInFlight = true
        await loadFirstGridPage(filter: filter, genre: nil)
        preloadGridDone = true
        hasLoadedOnce = true
        preloadInFlight = false
    }

    func preloadRails(filter: FilmLoadFilterV2) async {
        guard preloadedSignature == filter.signature else { return }
        preloadInFlight = true
        let scan = await catalog.railScan(
            filter: filter, perRailLimit: railLimit)
        if !Task.isCancelled {
            await applyRails(scan)
            hasScannedOnce = true
            preloadRailsDone = true
        }
        preloadInFlight = false
    }

    /// Materialise every rail's keys in ONE byKeys (the
    /// keys overlap — a film is in a genre, a decade and
    /// maybe Newly added — so the fetch is over the
    /// union), then install the rails together: a reload
    /// never shows half of one catalog and half of the
    /// next.
    private func applyRails(_ scan: FilmRailScanResultV2) async {
        var union: [String] = []
        var seen: Set<String> = []
        for key in scan.genreRails.flatMap(\.keys)
            + scan.decadeRails.flatMap(\.keys)
            + scan.newlyAddedKeys
        where seen.insert(key).inserted {
            union.append(key)
        }
        let fetched = await catalog.byKeys(union)
        let byKey = Dictionary(
            fetched.rows.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        func rail(_ keys: FilmRailKeysV2) -> TVFilmRail {
            TVFilmRail(
                id: keys.id, title: keys.title,
                rows: keys.keys.compactMap { byKey[$0] },
                totalCount: keys.totalCount)
        }
        genreRails = scan.genreRails.map(rail).filter { !$0.rows.isEmpty }
        decadeRails = scan.decadeRails.map(rail).filter { !$0.rows.isEmpty }
        newlyAdded = scan.newlyAddedKeys.compactMap { byKey[$0] }
        totalCount = scan.totalCount
        toggleHiddenCount = scan.toggleHiddenCount
    }

    private func loadFirstGridPage(
        filter: FilmLoadFilterV2, genre: String?
    ) async {
        let slice = await catalog.page(
            filter: filter, offset: 0, limit: gridPageSize, genre: genre)
        guard !Task.isCancelled else { return }
        let rows = await catalog.byKeys(slice.keys)
        guard !Task.isCancelled else { return }
        generation += 1
        gridWindowStart = 0
        gridPreviousStarts = []
        gridCanGoBack = false
        gridFilter = filter
        gridGenre = genre
        gridOffset = slice.nextOffset
        gridRows = rows.rows
        gridHasMore = !slice.isExhausted && !slice.keys.isEmpty
    }

    /// The grid reports a poster appearing; one near the
    /// end of what is loaded asks for the next page, so
    /// the page is in hand before focus reaches the edge
    /// (the channel grid can wait for the last row — rows
    /// are tall; posters are not, and a focus stop that
    /// does not exist yet is a wall).
    func gridRowAppeared(_ key: String) {
        // The tail only, never a walk of everything
        // paged in so far — this runs per poster.
        if gridRows.suffix(12).contains(where: { $0.key == key }) {
            loadMoreGrid()
        }
    }

    /// Fetch and append the next grid page. One page in
    /// flight at a time; a page from a superseded grid
    /// (filter or genre changed under it) is dropped.
    func loadMoreGrid() {
        guard !isPaging, let filter = gridFilter,
              OnDemandWindowV2.canAppend(
                heldCount: gridRows.count, hasMore: gridHasMore,
                maxHeld: OnDemandWindowV2.tvMaxHeld) else { return }
        let limit = OnDemandWindowV2.appendLimit(
            heldCount: gridRows.count, pageSize: gridPageSize,
            maxHeld: OnDemandWindowV2.tvMaxHeld)
        guard limit > 0 else { return }
        let genre = gridGenre
        let offset = gridOffset
        let mine = generation
        isPaging = true
        Task {
            let slice = await catalog.page(
                filter: filter, offset: offset,
                limit: limit, genre: genre)
            let rows = await catalog.byKeys(slice.keys)
            isPaging = false
            guard mine == generation else { return }
            gridOffset = slice.nextOffset
            gridHasMore = !slice.isExhausted && !slice.keys.isEmpty
            // A title can only repeat if the store moved
            // under the offsets mid-walk; dropping the
            // repeat keeps ForEach identity honest.
            let held = Set(gridRows.map(\.key))
            gridRows.append(contentsOf: rows.rows.filter { !held.contains($0.key) })
        }
    }

    /// At the ceiling: replace the window with the next
    /// stretch, on an explicit focusable button — never
    /// under focus on its own.
    func continueGridWindow() {
        guard !isPaging, gridHasMore else { return }
        gridPreviousStarts.append(gridWindowStart)
        gridCanGoBack = true
        replaceGridWindow(start: gridOffset)
    }

    func previousGridWindow() {
        guard !isPaging, let start = gridPreviousStarts.popLast() else { return }
        gridCanGoBack = !gridPreviousStarts.isEmpty
        replaceGridWindow(start: start)
    }

    private func replaceGridWindow(start: Int) {
        guard let filter = gridFilter else { return }
        let genre = gridGenre
        generation += 1
        let mine = generation
        isPaging = true
        Task {
            let slice = await catalog.page(
                filter: filter, offset: start,
                limit: gridPageSize * 4, genre: genre)
            let rows = await catalog.byKeys(slice.keys)
            isPaging = false
            guard mine == generation, !rows.rows.isEmpty else { return }
            gridWindowStart = start
            gridOffset = slice.nextOffset
            gridHasMore = !slice.isExhausted && !slice.keys.isEmpty
            gridRows = rows.rows
        }
    }

    /// Film title search for the Search tab: the
    /// service's bounded search under the caller's
    /// filter, materialised in title order. Both modes
    /// are the caller's two calls — Search is not the
    /// On Demand tab and does not inherit its
    /// Movies/TV switch.
    func searchFilms(
        filter: FilmLoadFilterV2, query: String,
        limit: Int = TVFilmPaging.searchLimit
    ) async -> [FilmRow] {
        let result = await catalog.search(
            filter: filter, query: query, limit: limit)
        guard !result.keys.isEmpty else { return [] }
        return await catalog.byKeys(result.keys).rows
    }
}
