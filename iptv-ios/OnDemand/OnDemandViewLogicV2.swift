// OnDemandViewLogicV2.swift
//
// On Demand's pure view logic — Milestone 5 of the
// rebuild (docs/REBUILD.md B.7): v1's OnDemandView
// derivations, rebuilt over FilmRow values and the v2
// services, with the parts Part A indicted removed:
//
//   - The derived catalog is built from HELD FilmRow
//     values only — never from @Model objects, never in
//     a view body (A.3.1's class: FilmDetailView's
//     related-films walk was the first recorded
//     instance). The view drives the rebuild from a
//     `.task(id:)` and renders what this file computed.
//   - Rails render from a RailFreezeV2 (v1's RailFreeze,
//     A.3.3, carried over): the visible rail membership
//     is computed at a boundary and frozen between
//     boundaries, so a background pass landing mid-scroll
//     cannot move rows under the user's finger. The
//     boundaries are v1's, named in B.7: appearance-gate
//     reload, pull-to-refresh / explicit refresh,
//     missing-sources load completion, and DEDUPE
//     COMPLETION. The A–Z grid and search read live
//     (they are the paging surface itself), and Continue
//     Watching reads live — v1's named exceptions.
//   - Genre rails read the STORED genreKeys (ingest
//     mapped the group label through FilmGenresV2 at
//     write time, M2) — there is no read-time group
//     fallback to compute.
//   - The two-key signature split is v1's: the catalog
//     key excludes the search text (typing must not
//     rebuild the catalog), the full key includes it
//     (search re-filters only, through
//     FilmCatalogService.search + byKeys).
//
// What is NOT here, by milestone: the imported-videos
// rail is M9e's step. Playback is M7: the detail sheet
// this logic feeds has no Play button.
//
// M9d added the TMDB surfaces to the frozen set:
// Featured / Trending / curated carry TmdbTitleV2
// values from the boundary warm (cache-only — the
// EnrichmentService's warm step), For you and Highest
// rated carry library FilmRows scored by pure
// functions below over the warm's outputs (trending
// genre names, cached ratings). Nothing here fetches.

import Foundation

// MARK: - RailFreeze (A.3.3, carried over)

/// A value frozen between rebuild boundaries. The view
/// holds one per frozen surface; `current` is what
/// renders, and it changes ONLY when the view calls
/// `refresh` at a named boundary (see the file header).
/// Between boundaries the underlying data may change
/// freely — the frozen value does not.
/// Whether a rail renders at all (Dec 11, 2026, Eric:
/// "hide any empty rails"). A rail with zero VISIBLE
/// items once its fence and filters have settled does
/// not render - no header, no empty shelf. A rail still
/// loading is not empty: it renders its loading state
/// until it settles. In a kids profile, once the fence
/// actually filters, most rails settle empty - this is
/// what makes a kids On Demand feel like a kids On
/// Demand instead of a wall of bare headers.
nonisolated enum RailVisibilityV2 {
    static func shouldShow(visibleCount: Int, settled: Bool) -> Bool {
        visibleCount > 0 || !settled
    }
}

struct RailFreezeV2<Frozen: Equatable>: Equatable {
    private(set) var current: Frozen?

    /// Compute and install a new frozen value. Called at
    /// boundaries only.
    mutating func refresh(_ compute: () -> Frozen) {
        current = compute()
    }

    /// Drop the frozen value (a filter change: the next
    /// render must not show the old filter's rails while
    /// the new catalog loads).
    mutating func invalidate() {
        current = nil
    }
}

// MARK: - Rails

/// One rail of films: a stable id, a display title, and
/// its rows in display order. The id is the bare rail
/// name — the genre name, the decade label — because
/// that is the string v1's HiddenRailSet stores for the
/// per-rail Settings toggles, so a hidden id names
/// exactly the rail built here.
struct FilmRailV2: Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var rows: [FilmRow]

    var isEmpty: Bool { rows.isEmpty }
}

/// One curated TMDB list as a rail: the list identity
/// (its rawValue is the id Settings' HiddenRailSet
/// stores for the per-list toggles) and its titles, in
/// the list's own order.
struct TmdbCuratedRailV2: Equatable, Identifiable, Sendable {
    var list: TmdbCuratedListV2
    var titles: [TmdbTitleV2]

    var id: String { list.rawValue }
    var title: String { list.label }
}

/// The frozen rail set On Demand renders: the library
/// rails (genre, decade, Newly added) derived from the
/// held rows, plus — since M9d — the TMDB surfaces,
/// filled from the same boundary's warm outputs. All
/// of it is computed in one pass at a boundary.
struct OnDemandRailsV2: Equatable, Sendable {
    var genreRails: [FilmRailV2] = []
    var decadeRails: [FilmRailV2] = []
    var newlyAdded: [FilmRow] = []
    /// The featured hero: the warm's first trending
    /// title, when there is one.
    var featured: TmdbTitleV2?
    /// Trending titles (TMDB values, not library rows).
    var trending: [TmdbTitleV2] = []
    /// For you: library rows scored by trending genres.
    var suggestions: [FilmRow] = []
    /// The mode's curated lists that came back non-empty.
    var curated: [TmdbCuratedRailV2] = []
    /// Highest rated: library rows with a cached rating.
    var highestRated: [FilmRow] = []
    /// Film key → cached TMDB rating, for the cards
    /// that show one (Highest rated; the detail reads
    /// its own details instead).
    var ratingsByKey: [String: Double] = [:]

    static let empty = OnDemandRailsV2()
}

/// Pure rail derivations over held FilmRow values.
nonisolated enum OnDemandRailBuilderV2 {

    /// How many titles a decade needs to earn a rail
    /// (v1's rule, also FilmCatalogCounts' threshold).
    static let decadeMinimum = 4
    /// Newly added shows at most this many (v1's rule).
    static let newlyAddedLimit = 20

    /// The genres a row carries, parsed from its stored
    /// padded genreKeys (";Action;Drama;").
    static func genres(of row: FilmRow) -> [String] {
        row.genreKeys.split(separator: ";").map(String.init)
    }

    /// Genre rails in canonical order (FilmGenresV2's
    /// twelve), rows title-sorted inside each rail.
    /// Genres outside the canonical twelve do not get
    /// rails (ingest only stores canonical names plus,
    /// after a dedupe union, any non-canonical stragglers
    /// — v1's rails were the canonical set too).
    static func genreRails(rows: [FilmRow]) -> [FilmRailV2] {
        var byGenre: [String: [FilmRow]] = [:]
        for row in rows {
            for genre in genres(of: row) where FilmGenresV2.canonical.contains(genre) {
                byGenre[genre, default: []].append(row)
            }
        }
        return FilmGenresV2.canonical.compactMap { genre in
            guard let members = byGenre[genre], !members.isEmpty else { return nil }
            return FilmRailV2(
                id: genre, title: genre,
                rows: members.sorted(by: titleOrder))
        }
    }

    /// Decade rails: year buckets with at least
    /// `decadeMinimum` titles, newest decade first, rows
    /// title-sorted inside. Year-0 rows belong to no
    /// decade.
    static func decadeRails(rows: [FilmRow]) -> [FilmRailV2] {
        var byDecade: [Int: [FilmRow]] = [:]
        for row in rows where row.year > 0 {
            byDecade[(row.year / 10) * 10, default: []].append(row)
        }
        return byDecade.keys.sorted(by: >).compactMap { start in
            guard let members = byDecade[start], members.count >= decadeMinimum
            else { return nil }
            return FilmRailV2(
                id: "\(start)s", title: "\(start)s",
                rows: members.sorted(by: titleOrder))
        }
    }

    /// Newly added: newest year first, title ascending
    /// inside a year, capped at `newlyAddedLimit`.
    static func newlyAdded(rows: [FilmRow]) -> [FilmRow] {
        Array(rows.sorted {
            if $0.year != $1.year { return $0.year > $1.year }
            return titleOrder($0, $1)
        }.prefix(newlyAddedLimit))
    }

    /// All three frozen surfaces in one pass.
    static func rails(rows: [FilmRow], perRailLimit: Int? = nil) -> OnDemandRailsV2 {
        // A rail is a shelf, not the catalog: at 1.17M
        // rows an uncapped genre rail is hundreds of
        // thousands of cards. The grid and search carry
        // the whole set; rails carry a bounded front.
        func capped(_ rails: [FilmRailV2]) -> [FilmRailV2] {
            guard let perRailLimit else { return rails }
            return rails.map {
                FilmRailV2(id: $0.id, title: $0.title,
                           rows: Array($0.rows.prefix(perRailLimit)))
            }
        }
        return OnDemandRailsV2(
            genreRails: capped(genreRails(rows: rows)),
            decadeRails: capped(decadeRails(rows: rows)),
            newlyAdded: newlyAdded(rows: rows))
    }

    /// The suggestion rail's cap (v1's rule).
    static let suggestionLimit = 20
    /// The highest-rated rail's cap (v1's rule).
    static let highestRatedLimit = 20

    /// For you: library films scored by how many of
    /// their genres are trending right now — the genres
    /// the warm resolved for each film, falling back to
    /// the row's stored genres — best first, title
    /// order inside a score. (v1 also scored trending
    /// providers; v2's service does not surface
    /// per-film sightings as values, so the rail runs
    /// on the genre signal, v1's primary one. No
    /// trending genres, no rail.)
    static func suggestions(
        rows: [FilmRow],
        genresByFilmKey: [String: [String]],
        trendingGenreNames: [String]
    ) -> [FilmRow] {
        guard !trendingGenreNames.isEmpty else { return [] }
        let trending = Set(trendingGenreNames)
        let scored: [(row: FilmRow, score: Int)] = rows.compactMap { row in
            let names = genresByFilmKey[row.key] ?? genres(of: row)
            let overlap = names.filter { trending.contains($0) }.count
            return overlap > 0 ? (row: row, score: overlap) : nil
        }
        return Array(scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return titleOrder($0.row, $1.row)
        }.prefix(suggestionLimit).map(\.row))
    }

    /// Highest rated: library films with a cached TMDB
    /// rating, best first, title order on ties. Films
    /// without a cached rating never appear — the rail
    /// is built only from what enrichment cached.
    static func highestRated(
        rows: [FilmRow], ratings: [String: Double]
    ) -> [FilmRow] {
        Array(rows.filter { (ratings[$0.key] ?? 0) > 0 }.sorted {
            let a = ratings[$0.key] ?? 0
            let b = ratings[$1.key] ?? 0
            if a != b { return a > b }
            return titleOrder($0, $1)
        }.prefix(highestRatedLimit))
    }

    /// The title order rails and the grid share: title
    /// ascending (case-insensitive), key as the tiebreak
    /// so the order is total and paging is stable.
    static func titleOrder(_ a: FilmRow, _ b: FilmRow) -> Bool {
        let byTitle = a.title.localizedCaseInsensitiveCompare(b.title)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return a.key < b.key
    }
}

// MARK: - TMDB ↔ library matching

/// Whether a TMDB title is one of the library's films:
/// cleaned titles equal, years equal or either side
/// unknown, kinds agreeing. The TMDB rails use it to
/// mark "In your library" and to hand the title sheet
/// the library row behind a TMDB card — the sheet
/// itself never pretends to Play.
/// nonisolated (Dec 10 mode swap): the index is built
/// over the whole held mode — a million cleanTitle
/// regex passes at Riverman scale — and it ran on the
/// MAIN actor at every rebuild boundary, which is a
/// large part of why swapping Movies/TV felt frozen.
/// Pure values in, pure values out; the view builds it
/// detached.
nonisolated enum TmdbLibraryMatchV2 {

    static func match(for title: TmdbTitleV2, among rows: [FilmRow]) -> FilmRow? {
        let wanted = normalized(title.displayTitle)
        return rows.first { row in
            guard (row.kind == "tv") == (title.resolvedMediaKind == "tv") else { return false }
            guard row.year == title.year || row.year == 0 || title.year == 0
            else { return false }
            return normalized(row.matchTitle) == wanted
        }
    }

    /// The comparison form: v1's cleanTitle rule (the
    /// service's one spelling), then the decorations a
    /// panel adds and TMDB never has (Dec 10, 2026 - a
    /// missed match is now a HIDDEN title under Hide
    /// titles with no playable source, so this had to get
    /// better, conservatively): a leading language or
    /// country tag only when a separator proves it is one
    /// ("EN - Dune", "US: Dune" - never a bare first word,
    /// so "Us" and "It" survive), accents folded,
    /// punctuation to spaces, trailing quality and
    /// edition tokens dropped. Year and kind still have
    /// to agree in the caller; nothing here guesses across
    /// a different title.
    static func normalized(_ title: String) -> String {
        var text = TmdbServiceV2.cleanTitle(title)
        if let tag = text.range(
            of: "^[A-Za-z]{2,3}\\s*[-|:]\\s*",
            options: .regularExpression) {
            text = String(text[tag.upperBound...])
        }
        var tokens = text
            .folding(options: [.diacriticInsensitive, .caseInsensitive],
                     locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let trailing: Set<String> = [
            "hd", "fhd", "uhd", "sd", "4k", "8k", "1080p", "720p",
            "480p", "hevc", "h265", "h264", "bluray", "webrip",
            "web", "dl", "remux", "extended", "unrated",
        ]
        while tokens.count > 1, let last = tokens.last,
              trailing.contains(last) {
            tokens.removeLast()
        }
        return tokens.joined(separator: " ")
    }

    /// An index over the library for repeated lookups —
    /// "kind|normalized title" → the rows carrying it —
    /// built ONCE at a rebuild boundary and held by the
    /// view, so rendering a TMDB rail is dictionary
    /// lookups, never a per-card scan of the catalog.
    static func index(rows: [FilmRow]) -> [String: [FilmRow]] {
        var out: [String: [FilmRow]] = [:]
        for row in rows {
            out["\(row.kind)|\(normalized(row.matchTitle))", default: []].append(row)
        }
        return out
    }

    /// The indexed lookup: same rule as match(for:among:)
    /// — the year's leniency is decided among the few
    /// rows sharing the title.
    static func match(
        for title: TmdbTitleV2, in index: [String: [FilmRow]]
    ) -> FilmRow? {
        let kind = title.resolvedMediaKind == "tv" ? "tv" : "movies"
        let candidates = index["\(kind)|\(normalized(title.displayTitle))"] ?? []
        return candidates.first {
            $0.year == title.year || $0.year == 0 || title.year == 0
        }
    }
}

/// Hide titles with no playable source, applied to a
/// TMDB rail (Dec 10, 2026, Eric: "the hide titles with
/// no playable source doesn't seem to work" - "The TMDB
/// Rails titles"). It worked exactly where it was wired
/// and nowhere else: the library grid's filter (in the
/// signature, persisted per profile), where a source-less
/// title cannot appear anyway and unknown extensions now
/// route to VLC, so almost nothing is unplayable there.
/// The rails, fetching for the first time that evening,
/// never consulted it - a TMDB title with no library
/// match IS a title with no playable source, and showed
/// anyway.
///
/// Semantics now: ON, a rail shows only titles matched
/// in the library with a playable source, says how many
/// it hid, and an emptied rail says so instead of
/// vanishing. OFF, everything shows, not-in-library
/// badged. While the match read is still in flight the
/// rail says it is checking - hiding everything for a
/// second and calling it "none in your library" would
/// be a lie with a short life.
nonisolated struct TmdbRailVisibilityV2: Equatable, Sendable {
    var shown: [TmdbTitleV2] = []
    var matchedCount = 0
    var total = 0
    var checkingLibrary = false
    var hideUnplayable = false

    var hiddenCount: Int { hideUnplayable && !checkingLibrary ? total - matchedCount : 0 }

    /// The line under the rail's title, or nil when there
    /// is nothing to explain.
    var note: String? {
        if checkingLibrary { return "Checking your library…" }
        guard total > 0 else { return nil }
        if hideUnplayable {
            if matchedCount == 0 {
                return "None of these \(total) are in your library with a playable source (Hide titles with no playable source is on)."
            }
            return hiddenCount > 0
                ? "\(matchedCount) of \(total) in your library · \(hiddenCount) hidden"
                : nil
        }
        return "\(matchedCount) of \(total) in your library"
    }

    static func decide(
        titles: [TmdbTitleV2], hideUnplayable: Bool,
        matchesLoaded: Bool,
        isPlayableMatch: (TmdbTitleV2) -> Bool
    ) -> TmdbRailVisibilityV2 {
        guard matchesLoaded else {
            // Off needs no matches to render; on must not
            // pretend an unanswered question is a no.
            return TmdbRailVisibilityV2(
                shown: hideUnplayable ? [] : titles,
                total: titles.count,
                checkingLibrary: hideUnplayable,
                hideUnplayable: hideUnplayable)
        }
        let matched = titles.filter(isPlayableMatch)
        return TmdbRailVisibilityV2(
            shown: hideUnplayable ? matched : titles,
            matchedCount: matched.count,
            total: titles.count,
            hideUnplayable: hideUnplayable)
    }

    /// The hero under the same rule: the first trending
    /// title the setting allows, so Featured never
    /// showcases a title the rails below are hiding.
    static func featured(
        trending: [TmdbTitleV2], hideUnplayable: Bool,
        matchesLoaded: Bool,
        isPlayableMatch: (TmdbTitleV2) -> Bool
    ) -> TmdbTitleV2? {
        decide(titles: trending, hideUnplayable: hideUnplayable,
               matchesLoaded: matchesLoaded,
               isPlayableMatch: isPlayableMatch).shown.first
    }
}

// MARK: - The TMDB rails, independent of the catalog

/// Featured / Trending / the curated lists and the
/// honest state of getting them (Dec 10, 2026, Eric:
/// "I don't see any of the TMDB rails at the top").
/// They were absent for two stacked reasons, and this
/// type is the shape that cannot repeat either:
///
///   - NOTHING EVER FETCHED THEM. The only caller that
///     filled the rails was EnrichmentService.warm,
///     which is cache-only by construction
///     (cachedTrending / cachedCuratedList) — and the
///     cache-first fetchers, TmdbServiceV2.trending and
///     curatedList, had no callers at all in the tree.
///     The cache they read was never populated, so the
///     rails were empty on every device, however long
///     anything ran. TmdbServiceV2.railLists is that
///     missing caller now.
///   - THEY SAT BEHIND THE WHOLE CATALOG. The warm ran
///     at the END of rebuildCatalog — after paging
///     every stored film (1.17M at Riverman scale), a
///     whole-catalog rail build and library index, and
///     an enrichment read over every held row — and any
///     load tick cancelled the rebuild and restarted it
///     from offset zero, so on a day of loads the end
///     was never reached anyway.
///
/// The TMDB rails depend on the mode and the key, not
/// on the catalog: five cache-first list reads (24h
/// TTL, stale fallback, throttled in the service).
/// The view loads them in their own task, renders them
/// at the top, and matches them against the library
/// with one indexed title fetch — never the held
/// catalog, never enrichment. For you and Highest
/// rated stay library rails in the frozen set; they
/// genuinely are about the held rows.
nonisolated struct OnDemandTmdbRailsV2: Equatable, Sendable {
    nonisolated enum Status: Equatable, Sendable {
        /// The task has not run yet.
        case notStarted
        /// No TMDB key in the Keychain.
        case noKey
        /// The list reads are in flight.
        case loading
        /// Lists are in hand (at least one non-empty).
        case loaded
        /// A key exists and every list came back empty:
        /// TMDB unreachable with nothing cached, or a
        /// key TMDB rejects. Said, never silent.
        case unavailable
    }

    /// The mode these rails are for ("movies" / "tv");
    /// a mode swap never renders the other mode's lists.
    var mode: String = ""
    var status: Status = .notStarted
    var trending: [TmdbTitleV2] = []
    var curated: [TmdbCuratedRailV2] = []

    /// The hero: the first trending title, when there
    /// is one.
    var featured: TmdbTitleV2? { trending.first }

    var hasRails: Bool { !trending.isEmpty || !curated.isEmpty }

    /// Every title on the rails, for the one bounded
    /// library-match fetch.
    var allTitles: [TmdbTitleV2] {
        trending + curated.flatMap(\.titles)
    }

    /// The finished read: rails when anything came
    /// back, the named unavailable state when nothing
    /// did — an empty result is an answer to show, not
    /// a section to drop.
    static func finished(
        mode: String,
        trending: [TmdbTitleV2],
        curated: [TmdbCuratedRailV2]
    ) -> OnDemandTmdbRailsV2 {
        let rails = OnDemandTmdbRailsV2(
            mode: mode, status: .loaded,
            trending: trending, curated: curated)
        guard rails.hasRails else {
            return OnDemandTmdbRailsV2(mode: mode, status: .unavailable)
        }
        return rails
    }

    /// What the top of On Demand says when there are no
    /// rails to show. Nil only when rails are on screen
    /// (or the task has not had its first run, one
    /// frame at most — the loading line follows it).
    var statusMessage: String? {
        switch status {
        case .notStarted, .loaded:
            return nil
        case .noKey:
            return "TMDB rails (Featured, Trending, Popular and the rest) need a TMDB API key — add one in Settings → Data → TMDB."
        case .loading:
            return "Loading TMDB rails…"
        case .unavailable:
            return "TMDB didn't answer and nothing is cached yet, so there are no TMDB rails right now. Your library below is unaffected; the rails retry next time this tab loads."
        }
    }
}

// MARK: - Background ticks must not move the screen

/// One catalog rebuild at a time, ticks coalesced
/// (Dec 10, 2026, Eric: "the on-[demand] keeps jumping
/// to the all movies"). The rebuild keyed on the full
/// catalog key — filter plus load tick, refresh epoch,
/// dedupe passes and source stamps — through
/// .task(id:), so every background tick CANCELLED the
/// paging in flight, invalidated the frozen rails, and
/// restarted from offset zero; the first 1,200-row
/// slice then replaced a held catalog of hundreds of
/// thousands. The content collapsed to a fraction of
/// its height several times a load and the scroll
/// clamped into All titles — and at Riverman scale the
/// paging also never finished, which is half of why
/// the TMDB rails never appeared.
///
/// The contract now: a tick under the same filter never
/// cancels, invalidates or truncates anything. It is
/// remembered, and ONE follow-up rebuild runs when the
/// current one finishes, under the freshest key. Only
/// a filter change (the Movies/TV swap, a toggle, a
/// profile, a source set) cancels the work in flight —
/// that is Eric asking for a different catalog, and
/// the deliberate reset that goes with it.
nonisolated struct OnDemandRebuildCoordinatorV2: Equatable, Sendable {
    nonisolated enum Action: Equatable, Sendable {
        /// Run a rebuild now. `cancelCurrent` when a
        /// different filter's work is in flight.
        case start(generation: Int, cancelCurrent: Bool)
        /// A same-filter rebuild is already running;
        /// this key is remembered, not acted on.
        case coalesced
    }

    private(set) var inFlightKey: String?
    private(set) var inFlightFilter: String?
    private(set) var pendingKey: String?
    private(set) var generation = 0

    var isInFlight: Bool { inFlightKey != nil }

    mutating func request(key: String, filter: String) -> Action {
        if let inFlightFilter {
            if inFlightFilter == filter {
                if key != inFlightKey { pendingKey = key }
                return .coalesced
            }
            return begin(key: key, filter: filter, cancelCurrent: true)
        }
        return begin(key: key, filter: filter, cancelCurrent: false)
    }

    private mutating func begin(
        key: String, filter: String, cancelCurrent: Bool
    ) -> Action {
        generation += 1
        inFlightKey = key
        inFlightFilter = filter
        pendingKey = nil
        return .start(generation: generation, cancelCurrent: cancelCurrent)
    }

    /// A rebuild ended. Returns the coalesced key a
    /// follow-up should run for, when ticks landed
    /// while it ran. A superseded generation (cancelled
    /// by a filter change) finishing late clears
    /// nothing and schedules nothing.
    mutating func finished(generation finished: Int) -> String? {
        guard finished == generation, inFlightKey != nil else { return nil }
        let pending = pendingKey
        inFlightKey = nil
        inFlightFilter = nil
        pendingKey = nil
        return pending
    }
}

/// When a paging rebuild may replace what is on
/// screen. Same filter, not yet complete: only once
/// the re-read has caught up with what Eric is looking
/// at — the grid keeps its rows and its height while
/// new titles page in behind it, then grows. A
/// complete read always publishes (a source really
/// can shrink), and a different filter always does
/// (the old mode's rows were cleared at the swap).
nonisolated enum OnDemandCatalogPublishV2 {
    static func shouldPublish(
        heldCount: Int, incomingCount: Int,
        sameFilter: Bool, isComplete: Bool
    ) -> Bool {
        if !sameFilter || isComplete { return true }
        return incomingCount >= heldCount
    }

    /// Rails are dropped only for a different catalog.
    /// A load tick refreezing them from nothing was the
    /// collapse Eric saw; the follow-up rebuild
    /// refreezes them in place at its end instead.
    static func shouldInvalidateRails(sameFilter: Bool) -> Bool {
        !sameFilter
    }
}

// MARK: - What an empty grid means

/// What On Demand's grid is showing, decided from
/// values alone (Dec 10, Eric: "Empty on cold launch,
/// appears later"). The tab used to render one bare
/// "No titles match your filters" for every empty
/// grid — including a cold launch with 1.17M stored
/// films whose first slice simply had not returned
/// yet, because nothing in the empty state ever asked
/// whether the catalog had finished loading. A stored
/// catalog must never read as an empty one: rows, or
/// an honest loading state, or a named reason there
/// are no rows.
nonisolated enum OnDemandCatalogStateV2: Equatable, Sendable {
    /// Rows are held; render them (more may still be
    /// paging in behind them).
    case rows
    /// No rows yet and the current catalog key has not
    /// finished its rebuild — the stored catalog is
    /// still being read. Never a bare empty state.
    case loading
    /// No playlist or Archive source exists at all.
    case noSources
    /// Sources exist, but none feeding films is
    /// switched on for the active profile.
    case sourcesOff
    /// Enabled film sources exist but at least one has
    /// never been loaded, and the finished rebuild
    /// found nothing stored.
    case notLoadedYet
    /// The rebuild finished, sources are on and loaded,
    /// and the filters genuinely match nothing.
    case noMatches
    /// A search finished with no matches.
    case searchNoMatches

    /// The decision. `finishedCurrentKey` is the load-
    /// bearing input: it is true only when the rebuild
    /// for the key on screen reached the end of the
    /// store, so every not-yet-finished empty grid with
    /// somewhere to read from is `loading`, whatever
    /// else is true. Sources-off and no-sources do not
    /// wait for a rebuild — there is nothing a read
    /// could return, and saying so at once is the
    /// honest state. Search keeps its own answer: the
    /// catalog behind it may still be paging, but the
    /// service searched the store, not the held rows.
    static func decide(
        rowCount: Int,
        isSearching: Bool,
        searchFinished: Bool,
        sourcesExist: Bool,
        enabledFilmSourceCount: Int,
        missingSourceCount: Int,
        finishedCurrentKey: Bool
    ) -> OnDemandCatalogStateV2 {
        if rowCount > 0 { return .rows }
        if isSearching { return searchFinished ? .searchNoMatches : .loading }
        if !sourcesExist { return .noSources }
        if enabledFilmSourceCount == 0 { return .sourcesOff }
        if !finishedCurrentKey { return .loading }
        if missingSourceCount > 0 { return .notLoadedYet }
        return .noMatches
    }
}

// MARK: - Stored but excluded

/// A playlist holding stored film titles that On
/// Demand's filter does not include, and why (Dec 10,
/// Eric: "it looks like the list excludes all of the
/// xtream data"). The filter audit: a `both` playlist
/// feeds On Demand, its slug sits in the enabled set
/// beside Archive ids, kind is stamped from the panel
/// path, mkv/ts/extensionless Xtream all route
/// playable, and no poster, genre, enrichment or
/// dedupe gate exists on the grid, rails, search or
/// counts. Exactly two states can exclude a whole
/// playlist while Archive shows — the playlist is
/// switched off for the profile, or its kind says
/// live-only (a kind another device's sync can
/// rewrite: SetupSync apply takes kindRaw from the
/// merged document, and an unknown kindRaw reads as
/// .live). Both used to exclude SILENTLY. Now the tab
/// asks the store what the excluded playlists hold
/// and names any with titles stored, with the fix
/// beside it.
nonisolated struct OnDemandHiddenSourceV2: Equatable, Sendable, Identifiable {
    nonisolated enum Reason: Equatable, Sendable {
        case switchedOff
        case liveOnly
        case switchedOffAndLiveOnly
    }
    var slug: String
    var name: String
    var storedCount: Int
    var reason: Reason
    var id: String { slug }

    /// The decision for one playlist: nil when it is in
    /// the filter, or when it holds nothing stored (a
    /// live playlist with no films is not a problem to
    /// banner). Pure, so the tests pin every shape.
    static func decide(
        slug: String, name: String,
        isVodKind: Bool, isEnabled: Bool, storedCount: Int
    ) -> OnDemandHiddenSourceV2? {
        guard storedCount > 0, !(isVodKind && isEnabled) else { return nil }
        let reason: Reason = switch (isVodKind, isEnabled) {
        case (false, false): .switchedOffAndLiveOnly
        case (false, true): .liveOnly
        default: .switchedOff
        }
        return OnDemandHiddenSourceV2(
            slug: slug, name: name,
            storedCount: storedCount, reason: reason)
    }

    /// The banner's one line: the count, the name, and
    /// the reason in plain words.
    var message: String {
        let why = switch reason {
        case .switchedOff: "is switched off for this profile"
        case .liveOnly: "is set to Live TV only"
        case .switchedOffAndLiveOnly: "is switched off and set to Live TV only"
        }
        return "\(name) has \(storedCount.formatted()) titles stored, but \(why) — so none of them are in this list."
    }
}

// MARK: - Bounded browse window (Dec 10, 2026, late)

/// On Demand browse is a window, never the mode. The
/// iPhone used to page automatically until the store was
/// exhausted and then build a whole-catalog library
/// index: at Riverman scale that is the last named
/// whole-catalog hold, however browsable the first slice
/// was. Now the first slice paints, scrolling asks for
/// more pages, and the held window has a hard ceiling.
/// At the ceiling an explicit Continue replaces the
/// window with the next stretch (and Back returns), so
/// every title is reachable without ever holding the
/// catalog. The TV already paged on focus; it gets the
/// same ceiling, sized for the A8 / 2 GB floor device.
nonisolated enum OnDemandWindowV2 {
    nonisolated static let pageSize = 600
    nonisolated static let maxHeld = 6000
    nonisolated static let tvMaxHeld = 3000

    static func canAppend(heldCount: Int, hasMore: Bool, maxHeld: Int = maxHeld) -> Bool {
        hasMore && heldCount < maxHeld
    }
    static func atCap(heldCount: Int, hasMore: Bool, maxHeld: Int = maxHeld) -> Bool {
        hasMore && heldCount >= maxHeld
    }
    /// The next append never crosses the ceiling.
    static func appendLimit(heldCount: Int, pageSize: Int = pageSize, maxHeld: Int = maxHeld) -> Int {
        max(0, min(pageSize, maxHeld - heldCount))
    }
}

// MARK: - First paint, cached per catalog key

/// One catalog key's first paint: the bounded first
/// slice, where paging resumes, and the rails frozen
/// from it (Dec 10, Eric: "very slow to swap between
/// tv and [movies]"). A swap used to re-read the mode
/// from an empty local every time — first page, then
/// the whole mode paging in, then a million-row
/// library index on main — and swapping BACK paid it
/// all again. The cache holds only the first slice per
/// key, never the mode: both modes held whole is the
/// memory problem this tab already has once, doubled.
/// The key is the full catalog key (filter, load
/// epochs, dedupe passes, source stamps), so a
/// refresh, a toggle, a profile or an enablement
/// change is a different key and can never paint stale
/// rows; an unchanged swap back paints at once and
/// pages the rest in behind it, exactly as a cold
/// launch adopting the preload does.
nonisolated struct OnDemandFirstPaintV2: Equatable, Sendable {
    var rows: [FilmRow]
    var nextOffset: Int
    var toggleHiddenCount: Int
    var isComplete: Bool
    var rails: OnDemandRailsV2?
}

/// The first-paint cache, bounded: a handful of keys
/// (the two modes, a toggle or two), oldest out first.
/// A value the view holds in @State; the bound is what
/// keeps "cache per mode" from becoming "hold every
/// catalog Eric ever filtered to".
nonisolated struct OnDemandFirstPaintCacheV2: Equatable, Sendable {
    nonisolated static let capacity = 4
    private(set) var entries: [String: OnDemandFirstPaintV2] = [:]
    private var order: [String] = []

    func paint(forKey key: String) -> OnDemandFirstPaintV2? {
        entries[key]
    }

    mutating func store(_ paint: OnDemandFirstPaintV2, forKey key: String) {
        guard !paint.rows.isEmpty else { return }
        if entries[key] == nil {
            order.append(key)
            while order.count > Self.capacity {
                entries[order.removeFirst()] = nil
            }
        }
        entries[key] = paint
    }
}

// MARK: - The two-key signature split

/// On Demand's rebuild keys (v1's split, B.4): the
/// catalog key covers everything the held catalog
/// depends on EXCEPT the search text; the full key adds
/// the search text. A catalog-key change rebuilds the
/// catalog (and refreezes the rails); a full-key-only
/// change re-runs the search filter over what is held.
struct OnDemandKeysV2: Equatable, Sendable {
    var catalog: String
    var full: String

    init(filter: FilmLoadFilterV2, searchText: String) {
        catalog = filter.signature
        full = filter.signature + "|q:" + searchText
    }
}

// MARK: - Continue Watching (the live exception)

/// One resume row as plain values (copied off the
/// ResumePositionV2 record by the view's user-scale
/// query — the record's scalar display fields exist so
/// this copy needs no film row).
struct ResumeSnapshotV2: Equatable, Sendable, Identifiable {
    var key: String
    var title: String
    var year: Int
    var posterURL: String
    var group: String
    var positionSeconds: Double
    var durationSeconds: Double
    var updatedAt: Date

    var id: String { key }

    /// Watched fraction, clamped to 0...1 (a resume row
    /// can outlive a duration correction).
    var progress: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1, max(0, positionSeconds / durationSeconds))
    }

    /// "1h 12m left" / "24m left" / nil when the duration
    /// is unknown.
    var timeLeftLabel: String? {
        guard durationSeconds > positionSeconds else { return nil }
        return OnDemandFormatV2.durationLabel(
            seconds: durationSeconds - positionSeconds).map { "\($0) left" }
    }
}

enum ContinueWatchingBuilderV2 {
    /// Newest first — the order the rail has always used -
    /// and one entry per show (Dec 10, 2026): the newest
    /// episode place wins, named show + SxxExx, position
    /// zero after a finish reading as up next. Movies and
    /// markerless titles are themselves.
    static func entries(_ snapshots: [ResumeSnapshotV2]) -> [ResumeSnapshotV2] {
        let ordered = snapshots.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.key < $1.key
        }
        guard SeriesGroupingStateV2.isReady() else { return ordered }
        var seenShows: Set<String> = []
        return ordered.compactMap { entry in
            guard let identity = ShowIdentityV2.episode(
                title: entry.title, storedYear: entry.year)
            else { return entry }
            guard seenShows.insert(identity.showKey).inserted else { return nil }
            var entry = entry
            entry.title = entry.positionSeconds > 5
                ? "\(identity.showTitle) · \(identity.label)"
                : "\(identity.showTitle) · Up next \(identity.label)"
            return entry
        }
    }
}

// MARK: - Formatting and detail logic

enum OnDemandFormatV2 {
    /// "2h 5m" / "47m" / "1h" / nil for a non-positive
    /// duration (unknown durations show nothing, v1's
    /// rule).
    static func durationLabel(seconds: Int) -> String? {
        durationLabel(seconds: Double(seconds))
    }

    static func durationLabel(seconds: Double) -> String? {
        guard seconds > 0 else { return nil }
        let totalMinutes = Int(seconds) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 { return "\(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h" }
        if minutes > 0 { return "\(minutes)m" }
        return "1m"
    }
}

/// The film detail sheet's pure decisions (the view
/// renders values; M7 adds the Play button, M9 the TMDB
/// sections).
enum FilmDetailLogicV2 {

    /// The badges under the detail title, in order: year
    /// (when known), duration (when known), then the
    /// honesty badges — WEBM-only and no-playable-source
    /// are stated, never hidden (v1's rule: an unplayable
    /// film is badged instead of offered a Play button).
    static func badges(for film: FilmRow) -> [String] {
        var badges: [String] = []
        if film.year > 0 { badges.append(String(film.year)) }
        if let duration = OnDemandFormatV2.durationLabel(seconds: film.durationSec) {
            badges.append(duration)
        }
        if film.isWebmOnly {
            badges.append("WEBM only")
        } else if !film.isPlayable {
            badges.append("No playable source")
        }
        return badges
    }

    /// One source row's badge: its format, uppercased.
    /// The engine is M7's concern (playback); M5's sheet
    /// lists sources as stored.
    static func sourceBadge(for source: FilmSourceRow) -> String {
        source.format.uppercased()
    }

    /// The RelatedFilmsService target for a film.
    static func relatedTarget(for film: FilmRow) -> RelatedTargetV2 {
        RelatedTargetV2(key: film.key, kind: film.kind, group: film.group, year: film.year, showKey: film.showKey)
    }
}
