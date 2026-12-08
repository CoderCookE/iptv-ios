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
