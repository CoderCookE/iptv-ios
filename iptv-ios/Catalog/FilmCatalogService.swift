// FilmCatalogService.swift
//
// On Demand's catalog service — Milestone 3 of the rebuild
// (docs/REBUILD.md B.2 / B.3 / B.7): v1's FilmCatalogStore,
// rebuilt as an actor over the v2 store.
//
// The shape is v1's, because it was right: the filtered
// scan walks the store in raw title-ordered pages, applies
// the Settings filter as each page arrives (Eric's rule:
// filters before loading, not after), and returns only the
// passing films' KEYS; the view materialises just those
// keys (byKeys — an indexed IN fetch, no sort). Every count
// Settings shows comes from this service (B.2): per-source
// title counts as an indexed group-by over FilmSourceV2,
// decade counts from a paged year pass — never a view-side
// pass of its own (the A.3.3 freeze).
//
// What changes from v1, per Part B:
//   - Source membership is a QUERY, not a string test. v1
//     answered "does this film belong to an enabled source"
//     by substring-matching the serialised sourcesJSON (or
//     decoding it); here each raw page's film keys drive ONE
//     indexed fetch over FilmSourceV2 and the membership set
//     is built from the records. The slugless-source rule
//     carries over verbatim: a source with no slug has no
//     source to check against, so it stays visible under
//     every source filter (v1's hasSourceFromAnySlug).
//   - Kind is the STORED kind, stamped at ingest (B.8.11) —
//     no mediaKind string-matching per film, ever.
//   - The toggle checks read the stored roll-ups
//     (FilmV2.isPlayable / isWebmOnly — the routing
//     definition, computed at ingest from the sources'
//     stored engineRaw verdicts). "Local only" and "Hide
//     unplayable" both read isPlayable: in v1 they read two
//     spellings of the same routing definition (the live
//     isPlayableInApp decode and the stored projection),
//     kept in step by construction; v2 stores the one value.
//   - Offset bookkeeping is per ROW (see page(...) — v1
//     advanced past whole raw pages and lost the tail of a
//     page a slice filled mid-way; B.7 requires paging
//     completeness / non-overlap, and the tests pin it).
//   - Materialisation returns FilmRow / FilmSourceRow
//     VALUES (B.0.2); @Model objects never cross to a view.

import Foundation
import SwiftData

/// The Settings state an On Demand catalog load applies up
/// front — v1's FilmLoadFilter, field for field: the
/// enabled sources for the active profile, the Movies/TV
/// mode, and the Settings toggles (Local only, Hide
/// WEBM-only, Hide-no-playable-source, Adult visibility).
/// Search text is deliberately NOT part of it — search is
/// its own entry point (see search(...) below), as in v1
/// search stayed a view over the loaded catalog.
struct FilmLoadFilterV2: Equatable, Sendable {
    var sourceIds: Set<String>
    /// "movies" or "tv" (the stored kind values).
    var mode: String
    var localOnly: Bool
    var hideWebmOnly: Bool
    var hideUnplayable: Bool
    var adultVisible: Bool
    /// Hidden VOD categories by slug (Dec 10, 2026,
    /// per profile). A film shows while any enabled
    /// source does not hide its group.
    var hiddenCategories: [String: Set<String>] = [:]
    /// Captured at construction; see KidsRestrictionV2.
    var kidsRestriction: KidsRestrictionV2 = KidsRestrictionV2.current()
    /// Series grouping finished its first pass on this
    /// device (Dec 10, 2026), captured like the kids
    /// restriction. False = TV stays episode cards whole;
    /// true = browse pages one card per show. In the
    /// signature, so the flip rebuilds every cache.
    var seriesGrouped: Bool = SeriesGroupingStateV2.isReady()

    /// Stable identity of this filter state. A loaded
    /// catalog (or a warmed preload page) is valid only for
    /// the signature it was built under; any Settings change
    /// moves the signature and the catalog reloads under the
    /// new one.
    var signature: String {
        [
            sourceIds.sorted().joined(separator: ","),
            mode,
            localOnly ? "L1" : "L0",
            hideWebmOnly ? "W1" : "W0",
            hideUnplayable ? "U1" : "U0",
            adultVisible ? "A1" : "A0",
            HiddenCategoriesV2.signature(hiddenCategories),
            kidsRestriction.signature,
            seriesGrouped ? "shows1" : "shows0",
        ].joined(separator: "|")
    }
}

/// The stored fields the filter reads off one film, as a
/// value — the filter itself is pure over these plus the
/// page's source-membership set, exactly as v1's checks were
/// pure over the film's stored projections.
private struct FilmLightRow {
    var key: String
    var title: String
    var year: Int
    var kind: String
    var group: String
    var genreKeys: String
    var nameSearch: String
    var isPlayable: Bool
    var isWebmOnly: Bool
    var showKey: String
    var isCatalogCard: Bool
    var usCertification: String

    init(_ film: FilmV2) {
        key = film.key
        title = film.title
        year = film.year
        kind = film.kind
        group = film.group
        genreKeys = film.genreKeys
        nameSearch = film.nameSearch
        isPlayable = film.isPlayable
        isWebmOnly = film.isWebmOnly
        showKey = film.showKey
        isCatalogCard = film.isCatalogCard
        usCertification = film.usCertification
    }

    /// Whether the stored padded genreKeys
    /// (";Action;Drama;") carry one canonical genre —
    /// the padded form exists so this is a substring
    /// test that can never match a longer name.
    func hasGenre(_ genre: String) -> Bool {
        genreKeys.contains(";\(genre);")
    }
}

extension FilmLoadFilterV2 {

    /// An enabled source exists that does not hide the
    /// film's group. Slugless sources hide nothing.
    fileprivate func categoryVisible(_ row: FilmLightRow, enabledSlugs: Set<String>) -> Bool {
        enabledSlugs.contains { !(hiddenCategories[$0]?.contains(row.group) ?? false) }
    }

    /// Whether a film is in the loaded (visible) set: it
    /// belongs to an enabled source, matches the mode, is
    /// not Adult-hidden, and passes every playback toggle.
    /// Clause for clause v1's FilmLoadFilter.passes.
    fileprivate func passes(_ row: FilmLightRow, enabledSlugs: Set<String>,
                            browse: Bool = true) -> Bool {
        // Kids first: approved titles only, in grid,
        // search, rails' match and related alike.
        if kidsRestriction.isKids, AdultCategoryV2.isAdult(row.group) { return false }
        guard kidsRestriction.allowsFilm(
            row.key, showKey: row.showKey, kind: row.kind,
            certification: row.usCertification) else { return false }
        // Browse is one card per show once grouping is
        // ready. Kids is per-title (no show approval -
        // Eric, Dec 10, 2026): approved episodes pass
        // here and the paging/rail walks keep one card
        // per show among them. Search passes browse:
        // false and groups its hits itself.
        if browse, seriesGrouped, mode == "tv", !row.isCatalogCard {
            guard kidsRestriction.isKids else { return false }
        }
        guard categoryVisible(row, enabledSlugs: enabledSlugs) else { return false }
        guard row.kind == mode else { return false }
        if !adultVisible, AdultCategoryV2.isAdult(row.group) { return false }
        return !isToggleHidden(row, enabledSlugs: enabledSlugs)
    }

    /// Whether a film passes the source / mode / Adult
    /// checks but is held back by a playback toggle — v1's
    /// "hidden" definition, counted during the load so the
    /// catalog's "N titles hidden by filters" note survives
    /// filtering up front (the hidden films are never held,
    /// so a later rebuild could not count them itself).
    fileprivate func isToggleHidden(_ row: FilmLightRow, enabledSlugs: Set<String>) -> Bool {
        guard categoryVisible(row, enabledSlugs: enabledSlugs) else { return false }
        guard row.kind == mode else { return false }
        if !adultVisible, AdultCategoryV2.isAdult(row.group) { return false }
        if hideUnplayable, !row.isPlayable { return true }
        if hideWebmOnly, row.isWebmOnly { return true }
        if localOnly, !row.isPlayable { return true }
        return false
    }
}

/// One filtered slice of the catalog, as VALUES: the
/// passing films' keys (title order), how many
/// toggle-hidden films the slice passed over, and where
/// the scan resumes.
struct FilmCategorySnapshotV2: Equatable, Sendable {
    var counts: [String: Int] = [:]
    var keys: [String] = []
    var total: Int = 0
}

struct FilmSliceValuesV2: Equatable, Sendable {
    var keys: [String] = []
    var toggleHiddenCount: Int = 0
    /// Raw store rows consumed, as an offset into the
    /// title-sorted store — the next slice starts here.
    /// Counted per ROW actually processed (see the service's
    /// page): a slice that fills mid-page resumes mid-page,
    /// so no row is ever skipped or processed twice.
    var nextOffset: Int = 0
    /// True when the scan reached the end of the store.
    var isExhausted: Bool = false
    /// Executor probe (B.3.2): whether the scan that
    /// produced this slice ran on the main thread. It must
    /// not; FilmProbeTests pin it.
    var ranOnMainThread: Bool = false
}

/// One film as On Demand renders it: plain values, copied
/// out of the materialisation fetch (B.2's currency). The
/// primary source is denormalised on the row, so cards
/// never join; the full source list is sources(forFilmKey:).
/// Hashable since M11c: the TV detail pushes through
/// navigationDestination(item:), which requires it —
/// every field is a scalar or a Date, so the synthesis
/// is the value itself.
struct FilmRow: Equatable, Hashable, Sendable, Identifiable {
    var key: String
    var title: String
    var year: Int
    var group: String
    var durationSec: Int
    var posterURL: String
    var kind: String
    var genreKeys: String
    var nameSearch: String
    var isPlayable: Bool
    var isWebmOnly: Bool
    var primaryURL: String
    var primaryFormat: String
    var fetchedAt: Date
    var showKey: String = ""
    var showTitle: String = ""
    var season: Int = 0
    var episode: Int = 0
    var episodeTitle: String = ""
    var isCatalogCard: Bool = true
    var showEpisodeCount: Int = 0
    var showSeasonCount: Int = 0

    var id: String { key }

    /// A grouped episode (grouping ready is the caller's
    /// check where it matters; a stamped row during the
    /// backfill still browses as itself).
    var isEpisode: Bool { !showKey.isEmpty }
    /// What a browse/search card is called: the show,
    /// once grouped; the row itself before that.
    var cardTitle: String {
        isEpisode && SeriesGroupingStateV2.isReady() ? showTitle : title
    }
    var cardDetail: String? {
        guard isEpisode, SeriesGroupingStateV2.isReady(),
              showEpisodeCount > 0 else { return nil }
        let seasons = showSeasonCount == 1 ? "1 season" : "\(showSeasonCount) seasons"
        let episodes = showEpisodeCount == 1 ? "1 episode" : "\(showEpisodeCount) episodes"
        return showSeasonCount > 0 ? "\(seasons) · \(episodes)" : episodes
    }
    /// TMDB matching is at show level for an episode,
    /// grouped or not: TMDB has never heard of "S01 E04"
    /// as a title.
    var matchTitle: String { isEpisode ? showTitle : title }
    var episodeLabel: String {
        String(format: "S%02d E%02d", season, episode)
    }

    init(_ film: FilmV2) {
        key = film.key
        title = film.title
        year = film.year
        group = film.group
        durationSec = film.durationSec
        posterURL = film.posterURL
        kind = film.kind
        genreKeys = film.genreKeys
        nameSearch = film.nameSearch
        isPlayable = film.isPlayable
        isWebmOnly = film.isWebmOnly
        primaryURL = film.primaryURL
        primaryFormat = film.primaryFormat
        fetchedAt = film.fetchedAt
        showKey = film.showKey
        showTitle = film.showTitle
        season = film.season
        episode = film.episode
        episodeTitle = film.episodeTitle
        isCatalogCard = film.isCatalogCard
        showEpisodeCount = film.showEpisodeCount
        showSeasonCount = film.showSeasonCount
    }
}

/// One playable source for a film, as a value — the record
/// the play and detail paths read (B.5: a film's sources are
/// one indexed fetch by filmKey; no decode on any play
/// path).
struct FilmSourceRow: Equatable, Sendable, Identifiable {
    var id: String
    var filmKey: String
    var url: String
    var format: String
    var sourceSlug: String
    var posterURL: String
    var durationSec: Int
    var userAgent: String
    var referer: String
    var rank: Int
    var engineRaw: String

    init(_ source: FilmSourceV2) {
        id = source.id
        filmKey = source.filmKey
        url = source.url
        format = source.format
        sourceSlug = source.sourceSlug
        posterURL = source.posterURL
        durationSec = source.durationSec
        userAgent = source.userAgent
        referer = source.referer
        rank = source.rank
        engineRaw = source.engineRaw
    }
}

/// Films materialised by key, in the keys' order.
struct FilmRowsResult: Equatable, Sendable {
    var rows: [FilmRow] = []
    var ranOnMainThread: Bool = false
}

/// One film's sources, in rank order (best first).
struct FilmSourcesResult: Equatable, Sendable {
    var sources: [FilmSourceRow] = []
    var ranOnMainThread: Bool = false
}

/// Title-search matches, as keys in title order.
struct FilmSearchResult: Equatable, Sendable {
    var keys: [String] = []
    var ranOnMainThread: Bool = false
}

/// The numbers Settings shows about the film catalog,
/// computed by this service (B.2) — v1's
/// SettingsCatalogCounts, sourced from records instead of
/// the padded slug string.
struct FilmCatalogCounts: Equatable, Sendable {
    /// Titles stored per source: key is a playlist slug or
    /// an Archive / API source id. A film merged from
    /// several sources counts once for EACH of them (the
    /// rule the Settings rows have always shown); a film
    /// with two sources from the SAME source counts once
    /// for it. Slugless sources contribute nothing, exactly
    /// as v1's counts ignored them (no Settings row has an
    /// empty slug or id).
    var titleCounts: [String: Int] = [:]
    /// "1990s"-style labels, newest first — see
    /// `decadesPresent(yearCounts:)`.
    var decadesPresent: [String] = []
    var ranOnMainThread: Bool = false

    /// The decades rule, pure (the On Demand rail
    /// threshold): a decade with at least 4 stored titles,
    /// newest first. `yearCounts` is keyed by decade start
    /// year (1990 for the 1990s). Ported verbatim from v1.
    static func decadesPresent(yearCounts: [Int: Int]) -> [String] {
        yearCounts.keys.sorted(by: >)
            .filter { yearCounts[$0, default: 0] >= 4 }
            .map { "\($0)s" }
    }
}

/// Batching constants for the film service (the
/// IngestConstants pattern). `nonisolated static let`: the
/// companion-trap rule (A.2).
enum FilmCatalogConstants {
    /// Rows per returned page by default (v1's
    /// FilmCatalog.pageSize — On Demand's rails are built
    /// from the whole loaded catalog, so pages are sized to
    /// fill it in a handful of fetches).
    nonisolated static let pageSize = 10000
    /// Rows in the FIRST slice — the preload's warmed
    /// slice and a cold tab's first page (Dec 10, Eric:
    /// "Empty on cold launch, appears later"). The first
    /// slice used to be a full pageSize slice: a 20,000-row
    /// raw scan, source-membership fetches over all 20,000
    /// keys, then 10,000 rows materialised — behind a
    /// six-second entry cap, against a 1.17M-row store.
    /// When it missed the cap the tab re-ran the same huge
    /// read beside the still-running preload and the
    /// post-entry dedupe walk. First paint needs a screen
    /// and a scroll, not ten thousand posters; the rest
    /// pages in at pageSize behind it.
    nonisolated static let firstSliceSize = 1200
    /// Raw rows per internal scan page.
    nonisolated static let scanPageSize = 20000
    /// Counts pages: unsorted, so they can be large —
    /// 2,000-row sorted offset pages over a 1.2-million
    /// catalog was hundreds of whole-store re-sorts
    /// (the Dec 10 trace's dedupe shape), and Settings'
    /// counts simply never arrived.
    nonisolated static let countsPageSize = 50000
    /// Keys per IN fetch (materialisation, source
    /// membership).
    nonisolated static let keyChunkSize = 5000
    /// Default cap on one search's returned keys.
    nonisolated static let searchLimit = 500
}

/// On Demand's catalog service. An actor (B.3.1): every
/// entry point runs on the actor's executor, over contexts
/// created from the container inside the calls, and returns
/// values.
actor FilmCatalogService {

    private let container: ModelContainer
    let probe = ExecutorProbe()

    init(container: ModelContainer) {
        self.container = container
    }

    // MARK: - Filtered paging (keys only)

    /// One filtered slice, scanned on this actor's executor.
    /// Mirrors v1's FilmCatalogStore.filteredPage clause for
    /// clause — same raw paging, same filter, same counts —
    /// with two Part B changes: source membership comes from
    /// FilmSourceV2 records (one indexed fetch per raw
    /// page), and the offset advances per row PROCESSED.
    ///
    /// The offset change, spelled out: v1 advanced its
    /// offset by the whole raw page BEFORE walking it, so
    /// when a slice filled mid-page the page's unprocessed
    /// tail was skipped by every later slice — those films
    /// never appeared (v1's own paging test expected them;
    /// the bookkeeping could not deliver them). Here
    /// `nextOffset` counts the rows this slice actually
    /// processed: a slice that fills mid-page resumes
    /// exactly there, and concatenated slices are the
    /// passing set exactly once, in title order (B.7's
    /// completeness / non-overlap requirement; pinned by
    /// FilmCatalogServiceTests, including with a scan page
    /// smaller than the slice limit — the case v1 lost).
    ///
    /// `scanPageSize` exists for the tests (v1's seam);
    /// production uses FilmCatalogConstants.scanPageSize.
    /// The kids candidate set (Dec 13, 2026): every row
    /// a kids fence could POSSIBLY admit, fetched
    /// directly instead of by walking the store. A kid's
    /// fence admits a row only two ways - a parent
    /// approved its key, or its US certification stamp
    /// is at or under the kid's ceiling (unrated is out
    /// unless approved) - so the candidates are the
    /// approved keys (unique-key fetch, chunked) plus
    /// every row carrying a certification stamp (a
    /// small set: stamps come only from the bounded
    /// parent ratings pass and opened details). Both
    /// fetches are indexed and bounded by the fence, not
    /// by the catalog: Paige's 2 approved titles over a
    /// 1.17M-row store settle from these, while the
    /// general walk below would cross every row in
    /// title order before it could ever say "exhausted"
    /// - her library said Loading effectively forever.
    /// The full filter still judges every candidate
    /// (passes(), below), so this narrows the FETCH,
    /// never the rule. Sorted (title, key), the walk's
    /// own order.
    private func kidsCandidates(
        context: ModelContext, filter: FilmLoadFilterV2
    ) -> [FilmLightRow] {
        var byKey: [String: FilmLightRow] = [:]
        let approved = Array(filter.kidsRestriction.approvedFilmKeys)
        var index = 0
        while index < approved.count {
            let chunk = Set(approved[index..<min(
                index + FilmCatalogConstants.keyChunkSize, approved.count)])
            var descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate { chunk.contains($0.key) })
            descriptor.propertiesToFetch = [
                \.key, \.title, \.year, \.kind, \.group, \.genreKeys,
                \.nameSearch, \.isPlayable, \.isWebmOnly, \.showKey,
                \.isCatalogCard, \.usCertification]
            for film in (try? context.fetch(descriptor)) ?? [] {
                byKey[film.key] = FilmLightRow(film)
            }
            index += chunk.count
        }
        let mode = filter.mode
        var stamped = FetchDescriptor<FilmV2>(
            predicate: #Predicate {
                $0.kind == mode && $0.usCertification != ""
            },
            sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        stamped.propertiesToFetch = [
            \.key, \.title, \.year, \.kind, \.group, \.genreKeys,
            \.nameSearch, \.isPlayable, \.isWebmOnly, \.showKey,
            \.isCatalogCard, \.usCertification]
        for film in (try? context.fetch(stamped)) ?? [] {
            if byKey[film.key] == nil { byKey[film.key] = FilmLightRow(film) }
        }
        return byKey.values.sorted {
            ($0.title, $0.key) < ($1.title, $1.key)
        }
    }

    func page(
        filter: FilmLoadFilterV2,
        offset: Int,
        limit: Int = FilmCatalogConstants.pageSize,
        scanPageSize: Int = FilmCatalogConstants.scanPageSize,
        genre: String? = nil
    ) async -> FilmSliceValuesV2 {
        probe.record()
        if filter.kidsRestriction.isKids {
            return kidsPage(
                filter: filter, offset: offset, limit: limit, genre: genre)
        }
        var slice = FilmSliceValuesV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        var scanned = offset
        // The raw page is SIZED TO THE SLICE, growing only
        // when the filter keeps rejecting rows (Dec 10
        // cold launch): a 1,200-row first slice used to
        // fetch 20,000 light rows and run membership over
        // every one of their keys before returning
        // anything. Dense catalogs now read about what
        // they return; a sparse genre or a heavily hidden
        // stretch doubles the raw page per pass up to
        // scanPageSize, so it still converges in a handful
        // of fetches instead of hundreds of small ones.
        // An explicit scanPageSize below the start (the
        // tests' seam) is honoured exactly, as before.
        var rawLimit = min(scanPageSize, max(limit * 2, 500))
        var seenKidsShows: Set<String> = []
        guard limit > 0 else {
            slice.nextOffset = scanned
            return slice
        }
        // One row's verdict under this grid, shared by
        // the slice and the peek below so the two can
        // never disagree about what a later slice holds.
        // The genre walk (M11c's TV genre grid) is a
        // narrowing of the same visible set, not a second
        // filter definition: a row outside the genre is
        // simply not this grid's row, and the hidden
        // count stays the whole catalog's toggle count,
        // as page(...) has always reported it.
        enum Verdict { case grid, hidden, neither }
        func verdict(_ row: FilmLightRow, _ hasSource: Set<String>) -> Verdict {
            if filter.passes(row, enabledSlugs: hasSource) {
                // Kids: one card per show among the
                // approved episodes (per-title approval).
                let duplicateShow = filter.kidsRestriction.isKids
                    && filter.seriesGrouped && !row.showKey.isEmpty
                    && !seenKidsShows.insert(row.showKey).inserted
                return !duplicateShow && (genre == nil || row.hasGenre(genre ?? ""))
                    ? .grid : .neither
            }
            return filter.isToggleHidden(row, enabledSlugs: hasSource)
                ? .hidden : .neither
        }
        // A filled slice PEEKS for the next grid row
        // before answering (Dec 11, 2026, first CI run).
        // Filling exactly at the limit used to answer
        // "not exhausted" unread, so a grid whose last
        // visible row landed on a page edge - everything
        // after it adult, unplayable or switched off -
        // claimed more forever: an empty trailing page
        // on the phone, and on the TV a Continue button
        // at the window ceiling that replaced the window
        // with nothing. isExhausted now means what the
        // grids read it as: no later row belongs to this
        // grid. The peek consumes nothing - the resume
        // offset is fixed where the slice filled, and
        // the hidden rows it crosses are only counted
        // when the store really ends there (otherwise
        // the next slice crosses and counts them itself,
        // exactly once). In a dense catalog the next grid
        // row is inside the raw page already in hand; a
        // sparse stretch is read at most twice, once by
        // the peek and once by the slice it promised.
        var resumeOffset: Int?
        var tailHidden = 0
        while true {
            if Task.isCancelled {
                slice.nextOffset = resumeOffset ?? scanned
                return slice
            }
            let rows = rawPage(context: context, offset: scanned, limit: rawLimit, kind: filter.mode, filter: filter)
            guard !rows.isEmpty else {
                slice.toggleHiddenCount += tailHidden
                slice.nextOffset = scanned
                slice.isExhausted = true
                return slice
            }
            let visible = enabledSlugsByKey(
                forPageKeys: rows.map(\.key), enabled: filter.sourceIds,
                in: context)
            for (index, row) in rows.enumerated() {
                switch verdict(row, visible[row.key] ?? []) {
                case .grid:
                    if let resumeOffset {
                        // The peek found the next slice's
                        // first row: more is a fact, and
                        // the resume is where this slice
                        // filled, mid-page included.
                        slice.nextOffset = resumeOffset
                        return slice
                    }
                    slice.keys.append(row.key)
                    if slice.keys.count >= limit {
                        resumeOffset = scanned + index + 1
                        // The peek simulates the NEXT slice,
                        // which starts with no shows seen:
                        // this slice's kids shows must not
                        // hide the next slice's first card.
                        seenKidsShows = []
                    }
                case .hidden:
                    if resumeOffset == nil {
                        slice.toggleHiddenCount += 1
                    } else {
                        tailHidden += 1
                    }
                case .neither:
                    break
                }
            }
            scanned += rows.count
            if rows.count < rawLimit {
                slice.toggleHiddenCount += tailHidden
                slice.nextOffset = scanned
                slice.isExhausted = true
                return slice
            }
            rawLimit = min(scanPageSize, rawLimit * 2)
            await Task.yield()
        }
    }

    /// A kids slice over the candidate set: the same
    /// verdicts, peek and resume bookkeeping as page(),
    /// over a bounded array instead of the whole store,
    /// so the slice - and with it the loading state -
    /// settles as soon as the candidates are judged,
    /// whether they number 2 or 0. Offsets here count
    /// CANDIDATES processed; a filter's signature
    /// carries its restriction, so a kids offset is only
    /// ever read back by a kids slice.
    private func kidsPage(
        filter: FilmLoadFilterV2, offset: Int, limit: Int, genre: String?
    ) -> FilmSliceValuesV2 {
        var slice = FilmSliceValuesV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard limit > 0 else {
            slice.nextOffset = offset
            return slice
        }
        let context = ModelContext(container)
        let candidates = kidsCandidates(context: context, filter: filter)
        let visible = enabledSlugsByKey(
            forPageKeys: candidates.map(\.key),
            enabled: filter.sourceIds, in: context)
        var seenKidsShows: Set<String> = []
        func verdict(_ row: FilmLightRow) -> Int {
            if filter.passes(row, enabledSlugs: visible[row.key] ?? []) {
                let duplicateShow = filter.seriesGrouped && !row.showKey.isEmpty
                    && !seenKidsShows.insert(row.showKey).inserted
                return !duplicateShow && (genre == nil || row.hasGenre(genre ?? ""))
                    ? 0 : 2
            }
            return filter.isToggleHidden(
                row, enabledSlugs: visible[row.key] ?? []) ? 1 : 2
        }
        var filledAt: Int?
        var tailHidden = 0
        var index = offset
        while index < candidates.count {
            let row = candidates[index]
            switch verdict(row) {
            case 0:
                if let filledAt {
                    slice.nextOffset = filledAt
                    slice.isExhausted = false
                    return slice
                }
                slice.keys.append(row.key)
                if slice.keys.count >= limit {
                    filledAt = index + 1
                    seenKidsShows = []
                }
            case 1:
                if filledAt == nil { slice.toggleHiddenCount += 1 }
                else { tailHidden += 1 }
            default:
                break
            }
            index += 1
        }
        slice.toggleHiddenCount += tailHidden
        slice.nextOffset = filledAt ?? candidates.count
        slice.isExhausted = true
        return slice
    }

    /// One raw page of the store in title order — light
    /// values only, copied out inside an autoreleasepool.
    /// The sort is (title, key): v1 sorted by title alone,
    /// whose tie order was unspecified; the key tie-break
    /// only makes same-title order deterministic, which the
    /// per-row offset bookkeeping above relies on. The
    /// title index (L3) carries the sort.
    private func rawPage(
        context: ModelContext, offset: Int, limit: Int, kind: String? = nil,
        filter: FilmLoadFilterV2? = nil
    ) -> [FilmLightRow] {
        probe.record()
        // The mode is a PREDICATE, not a Swift clause over
        // the whole store (Dec 10, Riverman: 1,169,375
        // film rows, most of them series episodes — the
        // Movies tab walked every episode in title-sorted
        // 2,000-row offset pages, the store re-sorting
        // 1.17M rows per page, and published nothing until
        // the end). [kind, title] is a stored index.
        var descriptor: FetchDescriptor<FilmV2>
        // Grouped TV browse predicates on the card stamp
        // (the kind+card+title+key index), so paging and
        // the rail scan walk shows, not a million episodes
        // to skip them. Kids keeps legacy approved episodes
        // reachable beside the cards; passes() decides.
        let grouped = filter?.seriesGrouped == true && kind == "tv"
        let approved = filter?.kidsRestriction.isKids == true
            ? (filter?.kidsRestriction.approvedFilmKeys ?? []) : []
        if let kind, grouped, approved.isEmpty {
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate { $0.kind == kind && $0.isCatalogCard == true },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        } else if let kind, grouped {
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate {
                    $0.kind == kind
                        && ($0.isCatalogCard == true || approved.contains($0.key))
                },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        } else if let kind {
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate { $0.kind == kind },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        } else {
            descriptor = FetchDescriptor<FilmV2>(
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        }
        descriptor.propertiesToFetch = [
            \.key, \.title, \.year, \.kind, \.group, \.genreKeys,
            \.nameSearch, \.isPlayable, \.isWebmOnly, \.showKey, \.isCatalogCard, \.usCertification,
        ]
        descriptor.fetchLimit = limit
        descriptor.fetchOffset = offset
        return autoreleasepool {
            ((try? context.fetch(descriptor)) ?? []).map(FilmLightRow.init)
        }
    }

    /// The subset of `pageKeys` belonging to an enabled
    /// source: ONE indexed fetch over FilmSourceV2 for the
    /// page's keys, membership decided in plain Swift. The
    /// slugless rule is v1's: a source with an empty slug
    /// has no source to check against, so its film is
    /// visible under every source filter.
    private func enabledSlugsByKey(
        forPageKeys pageKeys: [String], enabled: Set<String>,
        in context: ModelContext
    ) -> [String: Set<String>] {
        guard !pageKeys.isEmpty else { return [:] }
        var visible: [String: Set<String>] = [:]
        var index = 0
        while index < pageKeys.count {
            let chunk = Set(pageKeys[index..<min(index + FilmCatalogConstants.keyChunkSize, pageKeys.count)])
            var descriptor = FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { chunk.contains($0.filmKey) })
            descriptor.propertiesToFetch = [\.filmKey, \.sourceSlug]
            let rows = (try? context.fetch(descriptor)) ?? []
            for row in rows
            where enabled.contains(row.sourceSlug) || row.sourceSlug.isEmpty {
                visible[row.filmKey, default: []].insert(row.sourceSlug)
            }
            index += chunk.count
        }
        return visible
    }

    // MARK: - Bounded rail scan (M11c)

    /// Every rail as bounded keys, in ONE walk over the
    /// raw title-ordered pages: the same filter page(...)
    /// applies, each visible row fed to
    /// FilmRailAccumulatorV2 and dropped. This is the TV
    /// tab's answer to the iPhone's held catalog (see
    /// TVOnDemandLogic's header): memory is the rails
    /// plus one raw page, however large the catalog, and
    /// the counts are true counts, not page counts.
    /// Cancellation-aware between pages, like every walk
    /// here; a cancelled scan returns what it had, and
    /// the caller discards it by task identity.
    func railScan(
        filter: FilmLoadFilterV2,
        perRailLimit: Int = TVFilmPaging.railLimit,
        scanPageSize: Int = FilmCatalogConstants.scanPageSize
    ) async -> FilmRailScanResultV2 {
        probe.record()
        let context = ModelContext(container)
        var accumulator = FilmRailAccumulatorV2(perRailLimit: perRailLimit)
        var hidden = 0
        var offset = 0
        var seenKidsShows: Set<String> = []
        if filter.kidsRestriction.isKids {
            // Kids: the candidate set, not the whole
            // store (see kidsCandidates) - the shelves
            // settle with the grid instead of a whole-
            // catalog walk behind them.
            let candidates = kidsCandidates(context: context, filter: filter)
            let visible = enabledSlugsByKey(
                forPageKeys: candidates.map(\.key),
                enabled: filter.sourceIds, in: context)
            for row in candidates {
                let hasSource = visible[row.key] ?? []
                if filter.passes(row, enabledSlugs: hasSource),
                   !(filter.seriesGrouped
                     && !row.showKey.isEmpty
                     && !seenKidsShows.insert(row.showKey).inserted) {
                    accumulator.add(FilmRailScanRowV2(
                        key: row.key, title: row.title,
                        year: row.year, genreKeys: row.genreKeys))
                } else if filter.isToggleHidden(row, enabledSlugs: hasSource) {
                    hidden += 1
                }
            }
            var kidsResult = accumulator.finish()
            kidsResult.toggleHiddenCount = hidden
            kidsResult.ranOnMainThread = probe.lastRunOnMainThread ?? true
            return kidsResult
        }
        while !Task.isCancelled {
            let rows = rawPage(context: context, offset: offset, limit: scanPageSize, kind: filter.mode, filter: filter)
            if rows.isEmpty { break }
            let visible = enabledSlugsByKey(
                forPageKeys: rows.map(\.key), enabled: filter.sourceIds,
                in: context)
            for row in rows {
                let hasSource = visible[row.key] ?? []
                if filter.passes(row, enabledSlugs: hasSource),
                   !(filter.kidsRestriction.isKids && filter.seriesGrouped
                     && !row.showKey.isEmpty
                     && !seenKidsShows.insert(row.showKey).inserted) {
                    accumulator.add(FilmRailScanRowV2(
                        key: row.key, title: row.title,
                        year: row.year, genreKeys: row.genreKeys))
                } else if filter.isToggleHidden(row, enabledSlugs: hasSource) {
                    hidden += 1
                }
            }
            offset += rows.count
            if rows.count < scanPageSize { break }
            await Task.yield()
        }
        var result = accumulator.finish()
        result.toggleHiddenCount = hidden
        result.ranOnMainThread = probe.lastRunOnMainThread ?? true
        return result
    }

    // MARK: - Category snapshot (kids approvals)

    /// One bounded walk for the kids category snapshot
    /// (Dec 11, 2026): counts by stored group when
    /// `group` is nil, else that group's keys. Memory is
    /// one raw page plus the counts (or keys capped just
    /// past the approval guard, so a giant category is
    /// counted truly but never held whole) - the rail
    /// scan's shape, never the catalog. The filter is the
    /// caller's: kid's sources, adult off, ungrouped, so
    /// episodes are individual titles.
    func categorySnapshot(
        filter: FilmLoadFilterV2, group: String? = nil,
        keyCap: Int = 2001,
        scanPageSize: Int = FilmCatalogConstants.scanPageSize
    ) async -> FilmCategorySnapshotV2 {
        probe.record()
        let context = ModelContext(container)
        var result = FilmCategorySnapshotV2()
        var offset = 0
        while !Task.isCancelled {
            let rows = rawPage(context: context, offset: offset, limit: scanPageSize, kind: filter.mode, filter: filter)
            if rows.isEmpty { break }
            let visible = enabledSlugsByKey(
                forPageKeys: rows.map(\.key), enabled: filter.sourceIds,
                in: context)
            for row in rows where filter.passes(
                row, enabledSlugs: visible[row.key] ?? [], browse: false) {
                let name = row.group.isEmpty ? "Uncategorized" : row.group
                if let group {
                    if name == group {
                        result.total += 1
                        if result.keys.count < keyCap { result.keys.append(row.key) }
                    }
                } else {
                    result.counts[name, default: 0] += 1
                }
            }
            offset += rows.count
            if rows.count < scanPageSize { break }
            await Task.yield()
        }
        return result
    }

    // MARK: - Materialisation

    /// Materialise films by key, in the KEYS' order — the
    /// receiving end of page(...)'s slices. The fetch is an
    /// IN test over the unique key (indexed: no sort, no
    /// sorter pass) and chunked like v1's fetchByKeys. Keys
    /// with no row (deleted mid-load) are skipped; the
    /// slice's order is preserved by re-walking the keys.
    func byKeys(_ keys: [String]) async -> FilmRowsResult {
        probe.record()
        var result = FilmRowsResult(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard !keys.isEmpty else { return result }
        let context = ModelContext(container)
        var byKey: [String: FilmRow] = [:]
        byKey.reserveCapacity(keys.count)
        var index = 0
        while index < keys.count {
            let chunk = Set(keys[index..<min(index + FilmCatalogConstants.keyChunkSize, keys.count)])
            let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? []
            for row in rows { byKey[row.key] = FilmRow(row) }
            index += chunk.count
        }
        result.rows = keys.compactMap { byKey[$0] }
        return result
    }

    /// One film's sources, in rank order (best first), as
    /// values — the detail / play read (B.5). One indexed
    /// fetch by filmKey; bounded by construction.
    func sources(forFilmKey filmKey: String) async -> FilmSourcesResult {
        probe.record()
        let context = ModelContext(container)
        let key = filmKey
        let descriptor = FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.filmKey == key },
            sortBy: [SortDescriptor(\.rank)])
        let rows = (try? context.fetch(descriptor)) ?? []
        return FilmSourcesResult(
            sources: rows.map(FilmSourceRow.init),
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
    }

    // MARK: - Search

    /// Title search over the catalog: the keys of films that
    /// pass `filter` (the same visible set page(...) loads —
    /// toggle-hidden films are not held, so they are not
    /// searchable, as in v1), in title order, up to `limit`.
    ///
    /// Dec 10, 2026 — Eric typed an exact movie title and
    /// got nothing. The old search WALKED the store: raw
    /// title-sorted offset pages over all 1.17M rows, no
    /// kind predicate (so the store re-sorted the million
    /// per page, the exact Dec 10 trace law page(...) had
    /// already learned), a whole-phrase substring test in
    /// Swift, restarted by every keystroke with no
    /// debounce and queued in this actor behind the
    /// catalog rebuild paging itself in. A title deep in
    /// the alphabet was minutes away; "nothing" was the
    /// only answer a person would wait for. It was not the
    /// TMDB index (search never read it), not an empty
    /// field (nameSearch is stamped at ingest), and not
    /// the slice — it was a million-row walk per keystroke.
    ///
    /// Now the store does the narrowing: kind plus the
    /// query's longest word against nameSearch or group,
    /// as a predicate, then every query word is checked in
    /// Swift against title, year and group together — so
    /// an exact title, a title with its year typed (the
    /// stored title has the year stripped into its own
    /// field), and words in any order all match, case- and
    /// diacritic-insensitive. Unenriched rows need nothing
    /// but their stored fields, which is all this reads.
    func search(
        filter: FilmLoadFilterV2,
        query: String,
        limit: Int = FilmCatalogConstants.searchLimit,
        scanPageSize: Int = FilmCatalogConstants.scanPageSize
    ) async -> FilmSearchResult {
        probe.record()
        var result = FilmSearchResult(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let tokens = GuideSearchLogicV2.tokens(query)
        guard !tokens.isEmpty, limit > 0 else { return result }
        let context = ModelContext(container)
        let mode = filter.mode
        // The predicate's anchor: the longest word that is
        // not a bare year (the year lives in its own field,
        // not in nameSearch). A year-only query predicates
        // on the year itself.
        let anchor = tokens
            .filter { Int($0) == nil || $0.count != 4 }
            .max { $0.count < $1.count }
        var offset = 0
        var seenShows: Set<String> = []
        while result.keys.count < limit {
            if Task.isCancelled { break }
            var descriptor: FetchDescriptor<FilmV2>
            if let anchor {
                descriptor = FetchDescriptor<FilmV2>(
                    predicate: #Predicate {
                        $0.kind == mode
                            && ($0.nameSearch.localizedStandardContains(anchor)
                                || $0.group.localizedStandardContains(anchor))
                    },
                    sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
            } else {
                let year = Int(tokens[0]) ?? 0
                descriptor = FetchDescriptor<FilmV2>(
                    predicate: #Predicate { $0.kind == mode && $0.year == year },
                    sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
            }
            descriptor.propertiesToFetch = [
                \.key, \.title, \.year, \.kind, \.group, \.genreKeys,
                \.nameSearch, \.isPlayable, \.isWebmOnly, \.showKey, \.isCatalogCard, \.usCertification,
            ]
            descriptor.fetchLimit = scanPageSize
            descriptor.fetchOffset = offset
            let rows: [FilmLightRow] = autoreleasepool {
                probe.record()
                return ((try? context.fetch(descriptor)) ?? [])
                    .map(FilmLightRow.init)
            }
            if rows.isEmpty { break }
            let visible = enabledSlugsByKey(
                forPageKeys: rows.map(\.key), enabled: filter.sourceIds,
                in: context)
            for row in rows {
                let haystack = GuideSearchLogicV2.fold(
                    row.nameSearch + " " + String(row.year)
                        + " " + row.group + " " + row.genreKeys)
                guard GuideSearchLogicV2.matches(
                    tokens: tokens, haystack: haystack)
                else { continue }
                let hasSource = visible[row.key] ?? []
                guard filter.passes(row, enabledSlugs: hasSource, browse: false),
                      !filter.isToggleHidden(row, enabledSlugs: hasSource)
                else { continue }
                // One hit per show, the first matching
                // episode kept: a show search returns the
                // show, an episode-title search still finds
                // it and the detail opens at that episode.
                if filter.seriesGrouped, !row.showKey.isEmpty,
                   !seenShows.insert(row.showKey).inserted { continue }
                result.keys.append(row.key)
                if result.keys.count >= limit { break }
            }
            offset += rows.count
            if rows.count < scanPageSize { break }
            await Task.yield()
        }
        result.ranOnMainThread = probe.lastRunOnMainThread ?? true
        return result
    }

    /// The library rows carrying any of `titles`,
    /// filter-checked — the TMDB rails' "In your
    /// library" lookup (Dec 10, 2026). One fetch on the
    /// indexed title for the whole rail set (a hundred
    /// titles at most), the same visible-set filter
    /// page(...) applies, values out. The old match read
    /// an index built over the whole held catalog at the
    /// END of a rebuild, so the markers — like the rails
    /// themselves — waited on 1.17M rows paging in. The
    /// exact-title fetch can miss a stored title whose
    /// case or decoration differs from TMDB's; the held
    /// index still answers for those once a rebuild
    /// completes, and a missed marker never hides a rail.
    func libraryRows(
        titled titles: [String], filter: FilmLoadFilterV2
    ) async -> FilmRowsResult {
        probe.record()
        var result = FilmRowsResult(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let wanted = Set(titles.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return result }
        let context = ModelContext(container)
        let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
            // Title as stored OR its lowercased search form
            // (Dec 10, 2026): a panel's casing is not TMDB's,
            // and an exact-case fetch missed owned titles the
            // rails then hid. Callers pass lowercased forms
            // alongside. Decoration variants still resolve
            // through the whole-catalog index.
            predicate: #Predicate {
                wanted.contains($0.title) || wanted.contains($0.nameSearch)
                    || wanted.contains($0.showTitle) || wanted.contains($0.showNameSearch)
            }))) ?? []
        let visible = enabledSlugsByKey(
            forPageKeys: rows.map(\.key), enabled: filter.sourceIds,
            in: context)
        result.rows = rows
            .filter { filter.passes(FilmLightRow($0), enabledSlugs: visible[$0.key] ?? []) }
            .map(FilmRow.init)
        result.ranOnMainThread = probe.lastRunOnMainThread ?? true
        return result
    }

    /// Stored film-source rows per slug, as indexed
    /// fetchCounts — one per slug asked about, never a
    /// catalog walk (Dec 10, Eric: "it looks like the
    /// list excludes all of the xtream data"). This is
    /// the question On Demand asks about playlists its
    /// filter does NOT include: a playlist with a
    /// million titles stored and no seat in the filter
    /// must be named on screen, not excluded silently.
    /// Counts source rows, not distinct titles (a title
    /// with two files from one panel counts twice) —
    /// the banner says "titles stored" at the scale
    /// where the difference is not the point, and the
    /// exact distinct count stays Settings' counts().
    func storedSourceCounts(slugs: [String]) async -> [String: Int] {
        probe.record()
        let context = ModelContext(container)
        var out: [String: Int] = [:]
        for slug in slugs {
            let wanted = slug
            out[slug] = (try? context.fetchCount(FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { $0.sourceSlug == wanted }))) ?? 0
        }
        return out
    }

    // MARK: - Counts (Settings' numbers)

    /// Per-source title counts + decades present, in two
    /// paged passes over stored fields — no JSON anywhere
    /// (v1's SettingsCatalogCountsStore pass, over records).
    /// Pass 1 groups FilmSourceV2 by sourceSlug (the indexed
    /// group-by, B.2), counting DISTINCT films per source;
    /// pass 2 tallies FilmV2 years into decades via the pure
    /// rule. Both passes are cancellation-aware between
    /// pages and copy values out inside an autoreleasepool
    /// per page.
    func counts() async -> FilmCatalogCounts {
        probe.record()
        let context = ModelContext(container)
        let pageSize = FilmCatalogConstants.countsPageSize

        var filmsBySlug: [String: Set<String>] = [:]
        var offset = 0
        while !Task.isCancelled {
            var descriptor = FetchDescriptor<FilmSourceV2>()
            descriptor.propertiesToFetch = [\.filmKey, \.sourceSlug]
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            let page: [(filmKey: String, slug: String)] = autoreleasepool {
                probe.record()
                return ((try? context.fetch(descriptor)) ?? []).map {
                    (filmKey: $0.filmKey, slug: $0.sourceSlug)
                }
            }
            if page.isEmpty { break }
            for entry in page where !entry.slug.isEmpty {
                filmsBySlug[entry.slug, default: []].insert(entry.filmKey)
            }
            offset += page.count
            if page.count < pageSize { break }
            await Task.yield()
        }

        var decadeCounts: [Int: Int] = [:]
        offset = 0
        while !Task.isCancelled {
            var descriptor = FetchDescriptor<FilmV2>()
            descriptor.propertiesToFetch = [\.year]
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            let years: [Int] = autoreleasepool {
                probe.record()
                return ((try? context.fetch(descriptor)) ?? []).map(\.year)
            }
            if years.isEmpty { break }
            for year in years where year > 0 {
                decadeCounts[(year / 10) * 10, default: 0] += 1
            }
            offset += years.count
            if years.count < pageSize { break }
            await Task.yield()
        }

        return FilmCatalogCounts(
            titleCounts: filmsBySlug.mapValues(\.count),
            decadesPresent: FilmCatalogCounts.decadesPresent(yearCounts: decadeCounts),
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
    }
}
