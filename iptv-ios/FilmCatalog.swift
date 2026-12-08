// FilmCatalog.swift
//
// Paged fetching for On Demand's film catalog — the counterpart
// of GuideCatalog.swift. OnDemandView used to hold every stored
// film in an @Query (tens of thousands of @Model objects on the
// main context, faulted in when the tab's body first evaluated).
// Now the catalog loads in pages (fetchLimit/fetchOffset over
// the same title sort the @Query used) into the view's @State,
// yielding between pages, so the tab renders its first page
// immediately and the rest of the catalog arrives behind it.
//
// The Settings filters are applied DURING the paging, not
// after it (Eric: "apply the filters from the settings before
// we do all the loading if possible"): each raw page is checked
// against FilmLoadFilter as it arrives, and only passing films
// are held — so the derived rebuild and its rails run over the
// visible set only, not the whole store. The checks are plain
// Swift over the stored projection fields (milestone 3), the
// same checks rebuildDerived used to run over the full catalog
// after loading it: source membership and the playable test
// read the stored sourcesJSON string, WEBM-only reads the
// stored isWebmOnlyStored flag. Local only is the one check
// with no stored projection — it decodes a film's sources,
// once per film per load, and only while the toggle is on
// (the same bargain rebuildDerived struck per rebuild). No
// multi-condition #Predicate anywhere: the fetch descriptor
// still carries only the title sort, exactly as before.

import Foundation
import SwiftData

/// The Settings state an On Demand catalog load applies up
/// front: the enabled sources for the active profile, the
/// Movies/TV mode, and the four Settings toggles (Local only,
/// Hide WEBM-only, Hide-no-playable-source, Adult visibility).
/// Search text is deliberately NOT part of it — search stays a
/// view over the loaded catalog. Built identically by the tab
/// (from its @AppStorage / @Query state) and by the launch
/// preload (from the store + UserDefaults, see
/// FilmPreloadBuilder), so what the preload warms is exactly
/// what the tab loads: the signature is the key the preload's
/// film page is adopted under, and the key a loaded catalog is
/// stale against when any of this state changes.
struct FilmLoadFilter: Equatable {
    var sourceIds: Set<String>
    /// "movies" or "tv" (VodFilm.mediaKind's values).
    var mode: String
    var localOnly: Bool
    var hideWebmOnly: Bool
    var hideUnplayable: Bool
    var adultVisible: Bool

    /// Stable identity of this filter state. A loaded catalog
    /// (or a warmed preload page) is valid only for the
    /// signature it was built under; any Settings change moves
    /// the signature and the catalog reloads under the new one.
    var signature: String {
        [
            sourceIds.sorted().joined(separator: ","),
            mode,
            localOnly ? "L1" : "L0",
            hideWebmOnly ? "W1" : "W0",
            hideUnplayable ? "U1" : "U0",
            adultVisible ? "A1" : "A0",
        ].joined(separator: "|")
    }

    /// Whether a film is in the loaded (visible) set: it
    /// belongs to an enabled source, matches the mode, is not
    /// Adult-hidden, and passes every playback toggle. The
    /// checks mirror rebuildDerived's pass 1 exactly — the
    /// rebuild still runs them over the held set (where they
    /// now pass), so what shows can never disagree with what
    /// loaded. The playable test reads the stored projection
    /// (FilmProjection.isPlayable, maintained by the model's
    /// write paths and the backfill's true diff): the routing
    /// definition — some source routes to AVPlayer or the VLC
    /// player — never a per-film decode here.
    func passes(_ film: VodFilm) -> Bool {
        guard film.hasSourceFromAnySlug(sourceIds) else { return false }
        guard film.mediaKind == mode else { return false }
        if !adultVisible, film.group == "Adult" { return false }
        return !isToggleHidden(film)
    }

    /// Whether a film passes the source / mode / Adult checks
    /// but is held back by a playback toggle — rebuildDerived's
    /// "hidden" definition, counted during the load so the
    /// catalog's "N titles hidden by filters" note survives
    /// filtering up front (the hidden films are never held, so
    /// the rebuild can no longer count them itself).
    func isToggleHidden(_ film: VodFilm) -> Bool {
        guard film.hasSourceFromAnySlug(sourceIds) else { return false }
        guard film.mediaKind == mode else { return false }
        if !adultVisible, film.group == "Adult" { return false }
        if hideUnplayable, !film.isPlayableStored { return true }
        if hideWebmOnly, film.isWebmOnlyStored { return true }
        if localOnly, !film.isPlayableInApp { return true }
        return false
    }
}

/// One filtered slice of the catalog: the passing films from a
/// run of raw store rows, how many toggle-hidden films the run
/// passed over, and where the scan resumes.
struct FilmPageSlice {
    var films: [VodFilm] = []
    var toggleHiddenCount: Int = 0
    /// Raw store rows consumed, as an offset into the
    /// title-sorted store — the next slice starts here.
    var nextOffset: Int = 0
    /// True when the scan reached the end of the store.
    var isExhausted: Bool = false
}

/// One filtered slice as VALUES — the same slice
/// `FilmCatalog.fetchFilteredPage` returns, but as the passing
/// films' keys (title order) instead of model objects, so it
/// can cross from the background catalog store (below) to the
/// view, which materialises just these keys on its own
/// context (FilmCatalog.fetchByKeys).
struct FilmSliceValues: Equatable {
    var keys: [String] = []
    var toggleHiddenCount: Int = 0
    var nextOffset: Int = 0
    var isExhausted: Bool = false
    /// Executor probe: whether the scan that produced this
    /// slice ran on the main thread. The store below is an
    /// actor, so this is false by construction; the tests
    /// assert it, because a ModelContext is not a thread —
    /// the assertion pins the EXECUTOR, which is what the
    /// Dec 8 Instruments trace indicted (see FilmCatalogStore).
    var ranOnMainThread: Bool = false
}

/// The filtered catalog scan, on an actor with its own
/// background ModelContext (the TmdbCacheStore /
/// ProjectionBackfillStore pattern).
///
/// Why this exists — the Dec 8 Instruments capture on the
/// build that already had the background PROJECTION backfill:
/// the main thread still hung ~14.6s with `FilmCatalog.fetch…`
/// frames on top and sqlite3BtreeInsert at 4.57s underneath.
/// The backfill store was never the problem (it IS an actor —
/// its work was off-main all along). The remaining cost was
/// this scan itself, running on the MAIN actor over the
/// view's main context: `fetchPage` sorts by title, and
/// VodFilm has no index on title, so every offset page makes
/// SQLite sort the whole table through a sorter B-tree —
/// the BtreeInsert / vdbeCompareMemStr / CFStringCompare
/// frames in the trace — and the plain-Swift filter pass then
/// walks the faulted @Model rows, all on Thread 1, once per
/// 2,000-film slice, for the whole ~30k-film store.
///
/// The scan logic here is FilmCatalog.fetchFilteredPage's,
/// unchanged — same raw paging, same filter, same counts —
/// moved to where the cost belongs. Only the page's worth of
/// keys crosses back; the view materialises those on its own
/// context by key (an indexed fetch, no sort).
actor FilmCatalogStore {

    private let modelContext: ModelContext

    /// Raw scan-page size inside one filtered pass — the same
    /// 2,000 the main-context scan used.
    private static let scanPageSize = 2000

    init(container: ModelContainer) {
        modelContext = ModelContext(container)
    }

    /// One filtered slice, scanned on this actor's executor
    /// over its own context. Mirrors
    /// FilmCatalog.fetchFilteredPage clause for clause.
    func filteredPage(
        filter: FilmLoadFilter,
        offset: Int,
        limit: Int = FilmCatalog.pageSize
    ) -> FilmSliceValues {
        var slice = FilmSliceValues(ranOnMainThread: Thread.isMainThread)
        var scanned = offset
        while slice.keys.count < limit {
            let page = rawPage(offset: scanned)
            guard !page.isEmpty else {
                slice.nextOffset = scanned
                slice.isExhausted = true
                return slice
            }
            scanned += page.count
            for film in page {
                guard filter.passes(film) else { continue }
                if filter.isToggleHidden(film) {
                    slice.toggleHiddenCount += 1
                    continue
                }
                slice.keys.append(film.key)
                if slice.keys.count >= limit { break }
            }
            if page.count < Self.scanPageSize {
                slice.nextOffset = scanned
                slice.isExhausted = true
                return slice
            }
        }
        slice.nextOffset = scanned
        return slice
    }

    /// One raw page of the store in title order — the same
    /// descriptor FilmCatalog.fetchPage uses.
    private func rawPage(offset: Int) -> [VodFilm] {
        var descriptor = FetchDescriptor<VodFilm>(
            sortBy: [SortDescriptor(\.title)])
        descriptor.fetchLimit = Self.scanPageSize
        descriptor.fetchOffset = offset
        return (try? modelContext.fetch(descriptor)) ?? []
    }
}

/// One FilmCatalogStore per container (the
/// ProjectionBackfillStores registry pattern).
enum FilmCatalogStores {

    private static let lock = NSLock()
    private static var stores: [ObjectIdentifier: FilmCatalogStore] = [:]

    static func store(for container: ModelContainer) -> FilmCatalogStore {
        lock.lock()
        defer { lock.unlock() }
        let id = ObjectIdentifier(container)
        if let existing = stores[id] { return existing }
        let created = FilmCatalogStore(container: container)
        stores[id] = created
        return created
    }
}

enum FilmCatalog {

    /// Rows per page. Larger than the Guide's page: On Demand's
    /// rails are built from the whole loaded catalog, so pages
    /// are sized to fill the catalog in a handful of fetches,
    /// each one bounded and separated by a yield.
    /// nonisolated: an immutable constant, read from
    /// nonisolated contexts (the default arguments of
    /// fetchPage / fetchFilteredPage below — default
    /// arguments are evaluated off the actor) — under the
    /// project's default MainActor isolation the unannotated
    /// constant was MainActor-isolated and those defaults
    /// couldn't reference it (Eric's build, Dec 8).
    nonisolated static let pageSize = 2000

    @MainActor
    static func fetchPage(offset: Int, limit: Int = pageSize, in context: ModelContext) -> [VodFilm] {
        var descriptor = FetchDescriptor<VodFilm>(
            sortBy: [SortDescriptor(\.title)]
        )
        descriptor.fetchLimit = limit
        descriptor.fetchOffset = offset
        return (try? context.fetch(descriptor)) ?? []
    }

    @MainActor
    static func count(in context: ModelContext) -> Int {
        (try? context.fetchCount(FetchDescriptor<VodFilm>())) ?? 0
    }

    /// Materialise films by key on the caller's context, in
    /// the KEYS' order — the receiving end of
    /// FilmCatalogStore's value slices. The fetch is an
    /// IN test over the unique key attribute (indexed: no
    /// sort, no sorter pass) and page-sized by construction —
    /// the caller passes one slice's keys. Keys with no row
    /// (deleted mid-load) are skipped; the slice's order is
    /// preserved by re-walking the keys.
    @MainActor
    static func fetchByKeys(_ keys: [String], in context: ModelContext) -> [VodFilm] {
        guard !keys.isEmpty else { return [] }
        var byKey: [String: VodFilm] = [:]
        byKey.reserveCapacity(keys.count)
        var index = 0
        while index < keys.count {
            let chunk = Set(keys[index..<min(index + 5000, keys.count)])
            let rows = (try? context.fetch(FetchDescriptor<VodFilm>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? []
            for row in rows { byKey[row.key] = row }
            index += chunk.count
        }
        return keys.compactMap { byKey[$0] }
    }

    /// Scan the store from `offset`, applying `filter` to each
    /// raw page as it arrives, until `limit` passing films have
    /// been collected or the store runs out. Raw rows are
    /// fetched in bounded pages (fetchLimit/fetchOffset, title
    /// sort — no predicate), so a restrictive filter over a
    /// huge store still costs one bounded fetch at a time, and
    /// the caller yields between slices. `scanPageSize` exists
    /// for the tests; production uses pageSize throughout.
    @MainActor
    static func fetchFilteredPage(
        filter: FilmLoadFilter,
        offset: Int,
        limit: Int = pageSize,
        scanPageSize: Int = pageSize,
        in context: ModelContext
    ) -> FilmPageSlice {
        var slice = FilmPageSlice(nextOffset: offset)
        while slice.films.count < limit {
            let raw = fetchPage(offset: slice.nextOffset, limit: scanPageSize, in: context)
            if raw.isEmpty {
                slice.isExhausted = true
                return slice
            }
            slice.nextOffset += raw.count
            for film in raw {
                if filter.passes(film) {
                    slice.films.append(film)
                } else if filter.isToggleHidden(film) {
                    slice.toggleHiddenCount += 1
                }
            }
            if raw.count < scanPageSize {
                slice.isExhausted = true
                return slice
            }
        }
        return slice
    }
}
