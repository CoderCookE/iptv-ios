// GlobalSearchV2.swift
//
// One search, everywhere (Eric, Dec 10, 2026, 18:59 EST:
// "Should it be maybe a global search for Movies TV and
// Live, but it just puts whatever category you are in
// first?"). Yes. The evening's earlier fixes made each
// tab's search honest — the Guide whole-catalog by name,
// category, guide id and programme; On Demand a
// kind-plus-anchor store predicate, never a million-row
// walk — but each tab still only answered for itself, so
// typing a film title in the Guide (or WABC in Movies)
// was still a wrong-door empty answer.
//
// This file is the shared engine every surface runs:
// iPhone Guide, iPhone On Demand, the TV Search tab. It
// owns no matching rules of its own. Live is
// GuideCatalogService.scan with the query in the filter
// (hidden categories, the adult rule, hide-unplayable and
// source toggles hold; category/country/favourites/
// Only-guide-data paused, as that fix shipped), programme
// titles joining through the same bounded window search.
// Movies and TV Shows are FilmCatalogService.search per
// kind (source toggles, hidden VOD categories, adult and
// playback toggles in the filter, as that fix shipped).
//
// Ordering, exactly: the section you searched FROM is
// first, then the rest in a fixed order —
//   from Live:      Live, Movies, TV Shows
//   from Movies:    Movies, TV Shows, Live
//   from TV Shows:  TV Shows, Movies, Live
// and inside Live, when a category was selected where you
// searched from, that category's matches come first (name
// order inside each part; the scan does it, and says how
// many of the keys are the category's, so the surface can
// mark them). On Demand has no selected category on
// iPhone (rails, not a category pick), so mode-first is
// the whole of it there; a title's group still matches
// the query words, as before.
//
// Performance, the part that must not regress: the three
// sections run CONCURRENTLY and publish as they land.
// Live is held light rows in the guide actor; the film
// kinds each get their OWN FilmCatalogService instance
// here, so a movie search is never queued behind the TV
// search, and neither is ever queued behind On Demand's
// catalog rebuild paging itself in (the actor that made
// an exact title take minutes). Live publishes its
// name/category/id matches first and only then checks
// programme titles, republishing if they add channels —
// programmes never gate the rows, the rule the Guide grid
// already lives by. Everything is bounded: Live keeps
// the scan's key list (tens of thousands at worst, the
// Guide's own shape) and materialises a page at a time;
// each film kind fetches at most `filmFetchLimit` keys
// and says so when it hits the cap instead of inventing a
// total it did not count.
//
// Search is an OVERLAY over browse state it never touches:
// the surfaces keep their category/mode/filters/scroll
// underneath and this model holds only the query's own
// results, so cancelling is dropping the overlay, not
// restoring anything.

import Combine
import Foundation
import SwiftData

/// One section of a global search.
nonisolated enum GlobalSearchSectionV2: String, CaseIterable, Equatable, Hashable, Sendable {
    case live
    case movies
    case tvShows

    var title: String {
        switch self {
        case .live: return "Live"
        case .movies: return "Movies"
        case .tvShows: return "TV Shows"
        }
    }

    /// The stored film kind, for the two film sections.
    var filmKind: String? {
        switch self {
        case .live: return nil
        case .movies: return "movies"
        case .tvShows: return "tv"
        }
    }
}

/// Where a search was typed: the section that goes first,
/// and the live category selected there (nil from On
/// Demand, nil when the Guide shows all categories).
nonisolated struct GlobalSearchOriginV2: Equatable, Hashable, Sendable {
    var section: GlobalSearchSectionV2
    var liveCategory: String? = nil
    /// Searched from the Guide's Favorites category: the
    /// favourites' matches lead Live instead (Dec 10,
    /// 2026 — Favorites is a category, so context-first
    /// extends to it without a special case in the UI).
    var favoritesFirst: Bool = false

    /// The section order, pure so the tests pin it: yours
    /// first, then the fixed remainder (see file header).
    var sectionOrder: [GlobalSearchSectionV2] {
        switch section {
        case .live: return [.live, .movies, .tvShows]
        case .movies: return [.movies, .tvShows, .live]
        case .tvShows: return [.tvShows, .movies, .live]
        }
    }
}

/// One section's honest state. `checkingProgrammes` is
/// Live-only: rows are already up, programme-title
/// matches may still join them.
nonisolated enum GlobalSearchSectionStatusV2: Equatable, Sendable {
    case searching
    case checkingProgrammes
    case done
}

/// Everything one query has produced so far. Sections
/// land independently into this one value; a section
/// still searching never blanks or delays a landed one.
nonisolated struct GlobalSearchResultsV2: Equatable, Sendable {
    var query: String = ""
    var origin = GlobalSearchOriginV2(section: .live)

    var liveStatus: GlobalSearchSectionStatusV2 = .searching
    /// The scan's whole key list, category-first; rows are
    /// materialised a page at a time from it.
    var liveKeys: [String] = []
    var liveRows: [ChannelRow] = []
    /// Keys the materialised pages have consumed (a row
    /// deleted mid-search shortens a page; the Guide's rule).
    var liveKeysLoaded: Int = 0
    /// How many of `liveKeys` (from the front) are the
    /// origin's own (its category's, or the favourites')
    /// — what the surface marks.
    var livePreferredCount: Int = 0

    /// Programming (Dec 10, 2026): stored EPG programmes
    /// matching the query, their own section under
    /// Channels - programme matches no longer smuggle
    /// channels into the channel list, which is how a
    /// search for a film title used to answer with
    /// unexplained channels. Lives with Live, so
    /// context-first ordering is unchanged: from Live it
    /// follows Channels, from Movies/TV it stays at the
    /// end with Live.
    var programming = ProgrammingSearchResultV2()
    var programmingShown: Int = GlobalSearchConstantsV2.programmingPageSize

    var moviesStatus: GlobalSearchSectionStatusV2 = .searching
    var movieRows: [FilmRow] = []
    var moviesCapped: Bool = false
    var moviesShown: Int = GlobalSearchConstantsV2.filmPageSize

    var tvStatus: GlobalSearchSectionStatusV2 = .searching
    var tvRows: [FilmRow] = []
    var tvCapped: Bool = false
    var tvShown: Int = GlobalSearchConstantsV2.filmPageSize

    func status(of section: GlobalSearchSectionV2) -> GlobalSearchSectionStatusV2 {
        switch section {
        case .live: return liveStatus
        case .movies: return moviesStatus
        case .tvShows: return tvStatus
        }
    }

    /// True when every section has landed (programme
    /// checking counts as landed rows, not as done).
    var isComplete: Bool {
        liveStatus == .done && moviesStatus == .done && tvStatus == .done
    }

    var hasAnyRows: Bool {
        !liveRows.isEmpty || !programming.rows.isEmpty
            || !movieRows.isEmpty || !tvRows.isEmpty
    }

    /// Reveal another page of a film section's fetched
    /// rows. Pure and bounded by what was fetched.
    mutating func showMoreFilms(_ section: GlobalSearchSectionV2) {
        switch section {
        case .live:
            break // Live pages through the service; the model does it.
        case .movies:
            moviesShown = min(
                movieRows.count,
                moviesShown + GlobalSearchConstantsV2.filmPageSize)
        case .tvShows:
            tvShown = min(
                tvRows.count,
                tvShown + GlobalSearchConstantsV2.filmPageSize)
        }
    }
}

enum GlobalSearchConstantsV2 {
    /// Channel rows materialised per Live page.
    nonisolated static let livePageSize = 50
    /// Keys one film kind fetches per query. The predicate
    /// search stops at the cap, so a common word over
    /// 1.17M rows is bounded work; the surface says
    /// "first 300" rather than a total nobody counted,
    /// and adding a word is the way narrower.
    nonisolated static let filmFetchLimit = 300
    /// Posters revealed at a time.
    nonisolated static let filmPageSize = 24
    /// Programme rows revealed at a time.
    nonisolated static let programmingPageSize = 25
    /// The debounce every surface settles a query with —
    /// On Demand's shipped 250ms.
    nonisolated static let debounceNanoseconds: UInt64 = 250_000_000
}

/// What one global search is built from: the two catalog
/// filters exactly as the surface's browse state spells
/// them (the model stamps the query and each film kind
/// in), plus the guide store signals so the held light
/// rows invalidate on the same contract as the Guide's.
nonisolated struct GlobalSearchInputsV2: Sendable {
    var origin: GlobalSearchOriginV2
    var guideFilter: GuideFilterV2
    var filmFilter: FilmLoadFilterV2
    var refreshEpoch: Int = 0
    var refreshCompleted: Int = -1
}

/// The engine one surface owns. Main-actor only for the
/// publishing; every store read is in a catalog actor.
@MainActor
final class GlobalSearchModelV2: ObservableObject {
    @Published private(set) var results = GlobalSearchResultsV2()

    /// The guide service — the surface's own when it has
    /// one (the iPhone Guide passes its catalog, so the
    /// search filters the light rows already held there),
    /// else this model's, held across queries so only the
    /// first search from On Demand reads the channel table.
    let guide: GuideCatalogService
    /// One film service per kind (see file header): the
    /// kinds cannot queue behind each other or behind a
    /// tab's catalog rebuild.
    private let movies: FilmCatalogService
    private let tv: FilmCatalogService
    /// Bumped per query; a superseded section that lands
    /// late is dropped, never published over a newer query.
    private var generation = 0

    init(container: ModelContainer, guide: GuideCatalogService? = nil) {
        self.guide = guide ?? GuideCatalogService(container: container)
        movies = FilmCatalogService(container: container)
        tv = FilmCatalogService(container: container)
    }

    /// Drop the query's results (cancel). Browse state was
    /// never in here, so there is nothing else to undo.
    func clear() {
        generation += 1
        results = GlobalSearchResultsV2()
    }

    /// Run one settled query: three sections concurrently,
    /// each publishing the moment it lands. Callers
    /// debounce and key their task on the text, so a newer
    /// keystroke cancels this whole run.
    func run(query: String, inputs: GlobalSearchInputsV2) async {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            clear()
            return
        }
        generation += 1
        let mine = generation
        var fresh = GlobalSearchResultsV2()
        fresh.query = query
        fresh.origin = inputs.origin
        results = fresh
        async let live: Void = searchLive(
            query: query, inputs: inputs, generation: mine)
        async let moviesDone: Void = searchFilms(
            .movies, service: movies, query: query,
            inputs: inputs, generation: mine)
        async let tvDone: Void = searchFilms(
            .tvShows, service: tv, query: query,
            inputs: inputs, generation: mine)
        _ = await (live, moviesDone, tvDone)
    }

    private func searchLive(
        query: String, inputs: GlobalSearchInputsV2, generation mine: Int
    ) async {
        var filter = inputs.guideFilter
        filter.searchQuery = query
        filter.programmeTvgKeys = []
        // The origin category orders Live; it never narrows
        // it (the scan pauses the category clause under a
        // search and reads it only for the ordering).
        filter.category = inputs.origin.liveCategory
        // Same for Favorites: under a search the scan
        // pauses the favourites clause and reads the flag
        // only to lead Live with the favourites' matches.
        filter.favoritesOnly = inputs.origin.favoritesFirst
        guard !filter.slugs.isEmpty else {
            if mine == generation { results.liveStatus = .done }
            return
        }
        let scan = await guide.scan(
            filter, refreshEpoch: inputs.refreshEpoch,
            refreshCompleted: inputs.refreshCompleted)
        guard mine == generation, !Task.isCancelled else { return }
        await publishLive(
            scan, status: .checkingProgrammes, generation: mine)
        guard mine == generation, !Task.isCancelled else { return }
        // Programming, after the channel rows are already
        // up (programmes never gate the rows): the stored
        // guide, title and description, visible channels
        // only. The filter handed over still carries the
        // query and the origin category; the service
        // pauses narrowing itself, by the scan's rule.
        let programming = await guide.searchProgramming(
            query: query, filter: filter,
            refreshEpoch: inputs.refreshEpoch,
            refreshCompleted: inputs.refreshCompleted)
        guard mine == generation, !Task.isCancelled else { return }
        results.programming = programming
        results.liveStatus = .done
    }

    private func publishLive(
        _ scan: GuideScanResultV2,
        status: GlobalSearchSectionStatusV2,
        generation mine: Int
    ) async {
        let page = await guide.page(
            keys: scan.keys, offset: 0,
            limit: GlobalSearchConstantsV2.livePageSize)
        guard mine == generation, !Task.isCancelled else { return }
        results.liveKeys = scan.keys
        results.liveRows = page.rows
        results.liveKeysLoaded = min(
            GlobalSearchConstantsV2.livePageSize, scan.keys.count)
        results.livePreferredCount = scan.searchPreferredCount
        results.liveStatus = status
    }

    private func searchFilms(
        _ section: GlobalSearchSectionV2,
        service: FilmCatalogService,
        query: String, inputs: GlobalSearchInputsV2, generation mine: Int
    ) async {
        guard let kind = section.filmKind else { return }
        var filter = inputs.filmFilter
        filter.mode = kind
        guard !filter.sourceIds.isEmpty else {
            if mine == generation { markDone(section) }
            return
        }
        let found = await service.search(
            filter: filter, query: query,
            limit: GlobalSearchConstantsV2.filmFetchLimit)
        guard mine == generation, !Task.isCancelled else { return }
        let rows = await service.byKeys(found.keys).rows
        guard mine == generation, !Task.isCancelled else { return }
        let capped = found.keys.count >= GlobalSearchConstantsV2.filmFetchLimit
        switch section {
        case .live:
            break
        case .movies:
            results.movieRows = rows
            results.moviesCapped = capped
            results.moviesStatus = .done
        case .tvShows:
            results.tvRows = rows
            results.tvCapped = capped
            results.tvStatus = .done
        }
    }

    private func markDone(_ section: GlobalSearchSectionV2) {
        switch section {
        case .live: results.liveStatus = .done
        case .movies: results.moviesStatus = .done
        case .tvShows: results.tvStatus = .done
        }
    }

    /// Another page of Live rows from the held key list.
    func showMoreLive() async {
        let mine = generation
        let keys = results.liveKeys
        let start = results.liveKeysLoaded
        guard start < keys.count else { return }
        results.liveKeysLoaded = min(
            keys.count, start + GlobalSearchConstantsV2.livePageSize)
        let page = await guide.page(
            keys: keys, offset: start,
            limit: GlobalSearchConstantsV2.livePageSize)
        guard mine == generation else { return }
        results.liveRows.append(contentsOf: page.rows)
    }

    func showMoreProgramming() {
        results.programmingShown = min(
            results.programming.rows.count,
            results.programmingShown
                + GlobalSearchConstantsV2.programmingPageSize)
    }

    func showMoreFilms(_ section: GlobalSearchSectionV2) {
        results.showMoreFilms(section)
    }
}

/// Programming rows' shared wording, both platforms:
/// "On now · 8:00-9:00 PM · WABC" or "9:00-10:00 PM ·
/// WABC" (with the weekday when it is not today - the
/// stored guide reaches ~12 hours, so late-evening
/// searches cross midnight), and the section's honest
/// empty/count lines.
nonisolated enum ProgrammingTextV2 {
    nonisolated static func timeLine(
        _ row: ProgrammingRowV2, now: Date = Date()
    ) -> String {
        let time = "\(row.start.formatted(date: .omitted, time: .shortened))–\(row.end.formatted(date: .omitted, time: .shortened))"
        let day = Calendar.current.isDate(row.start, inSameDayAs: now)
            ? "" : row.start.formatted(.dateTime.weekday(.abbreviated)) + " "
        let when = row.isOnNow(at: now) ? "On now · \(time)" : "\(day)\(time)"
        return "\(when) · \(row.channel.name)"
    }

    nonisolated static func countLine(
        _ result: ProgrammingSearchResultV2, searching: Bool
    ) -> String {
        if searching { return "Checking the guide…" }
        if !result.hasGuideData { return "No guide data yet" }
        let through = result.guideThrough.map {
            " · guide through \($0.formatted(date: .omitted, time: .shortened))"
        } ?? ""
        return result.capped
            ? "first \(result.rows.count) — add a word to narrow\(through)"
            : "\(result.matchedCount) programme\(result.matchedCount == 1 ? "" : "s")\(through)"
    }

    nonisolated static func emptyLine(
        _ result: ProgrammingSearchResultV2
    ) -> String {
        result.hasGuideData
            ? "No programmes match in the guide data we hold."
            : "No guide data yet — load a playlist's guide and programmes will search here."
    }
}
