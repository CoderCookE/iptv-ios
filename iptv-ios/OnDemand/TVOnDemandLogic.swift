// TVOnDemandLogic.swift
//
// The Apple TV On Demand tab's pure logic — M11c of
// the rebuild (docs/REBUILD.md B.7, the M11 slice
// plan). Shared sources, not iptv-tv/, for
// TVGuideLogic's reason: the iOS test target pins it;
// only the SwiftUI is tvOS-gated.
//
// The one real design difference from the iPhone tab
// lives here. The iPhone pages the WHOLE visible
// catalog into held FilmRow values and derives rails
// from what it holds (OnDemandRailBuilderV2) —
// acceptable there because the launch preload absorbs
// the first slice and the tab was built around the
// held set. The TV has no preload gate, and M11's
// standing constraint is that every catalog surface
// is paged/windowed values with no TV exemption: a
// 30k-title Archive catalog must not materialise to
// draw twelve rails. So the TV's rails come from a
// bounded scan (FilmCatalogService.railScan): light
// projections in title order, fed one row at a time
// into FilmRailAccumulatorV2 below, which keeps at
// most a rail's worth of KEYS per genre/decade, the
// twenty newest keys, and the counts — memory is
// O(rails), never O(catalog). The rail RULES are the
// iPhone's, unchanged: canonical genre order, title
// order inside a rail (the scan arrives in title
// order, so first-seen IS title order), decades need
// four titles, Newly added is newest year first
// capped at twenty. What differs is only the cap: a
// TV rail holds its first thirty titles and says how
// many there are; the genre menu pages the rest
// through the grid, which is the surface a remote
// can actually walk.
//
// Everything else here is the small decisions ten
// feet changes: which filters the TV applies (only
// the ones it has controls for, M11b's rule), resume
// and source labels, VLC seek clamping, which engine
// a film presentation opens, when the missing-load
// offer shows, and which Search sections exist.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Foundation

// MARK: - Paging sizes

enum TVFilmPaging {
    /// Titles one rail materialises. A remote walks a
    /// rail one focus step at a time; thirty posters
    /// is already a long walk, and the genre grid is
    /// where the rest live.
    nonisolated static let railLimit = 30
    /// Grid page: five-ish columns at TV poster size,
    /// so a page is several screens of focus travel —
    /// fetched as focus nears the end, never up front.
    nonisolated static let gridPageSize = 60
    /// Film matches one Search query materialises. The
    /// service search is bounded anyway; this keeps a
    /// two-letter query over 30k titles from building
    /// a grid nobody will walk.
    nonisolated static let searchLimit = 120
}

// MARK: - Filters the TV has controls for

/// The TV On Demand catalog filter, in one place so
/// the tab and Search cannot drift. M11b's rule: a
/// filter with no TV control is a filter the user
/// the ones it has controls for. M11c had Movies/TV
/// and a genre menu, so only those applied; M11d built
/// the Settings controls (Profile → On Demand), so
/// Hide-unplayable, Hide WEBM-only and Local only apply
/// now, field for field the iPhone's FilmLoadFilterV2.
/// Unplayable titles are no longer hidden
/// unconditionally: a poster opens a detail that says
/// no source can play, which is a real screen, unlike a
/// dead channel row — so the switch is the user's, with
/// the iPhone's default (on). WEBM stays visible unless
/// hidden: VLC plays it on TV exactly as on iPhone.
enum TVFilmFilterLogic {
    nonisolated static func filter(
        sourceIds: Set<String>,
        mode: String,
        adultVisible: Bool,
        hideUnplayable: Bool = true,
        hideWebmOnly: Bool = false,
        localOnly: Bool = false,
        hiddenCategories: [String: Set<String>] = [:],
        kidsRestriction: KidsRestrictionV2 = KidsRestrictionV2.current()
    ) -> FilmLoadFilterV2 {
        var filter = FilmLoadFilterV2(
            sourceIds: sourceIds,
            mode: mode == "tv" ? "tv" : "movies",
            localOnly: localOnly,
            hideWebmOnly: hideWebmOnly,
            hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            hiddenCategories: hiddenCategories)
        filter.kidsRestriction = kidsRestriction
        return filter
    }
}

/// Which rails the TV tab draws, from the Profile
/// switches (M11d). Applied to the model's HELD rails
/// at render: hiding a rail is a display decision, so
/// flipping a switch never rescans the catalog — the
/// scan's rails are already in hand, and the grid (which
/// no rail switch touches) keeps every title reachable.
/// The iPhone's rules: a master off hides the family,
/// a hidden id hides just that rail, and the ids are
/// the rail ids themselves (genre name, "1990s").
enum TVRailVisibilityLogic {
    nonisolated static func shown(
        _ rails: [TVFilmRail], masterOn: Bool, hiddenRaw: String
    ) -> [TVFilmRail] {
        guard masterOn else { return [] }
        // Settled-empty rails never render (RailVisibilityV2):
        // a genre whose titles the fence removed is not a
        // shelf. Empty means no rows AND no count - a rail
        // whose rows have not materialised yet (count
        // known, rows on their way) still exists.
        let nonEmpty = rails.filter { !$0.rows.isEmpty || $0.totalCount > 0 }
        let hidden = HiddenRailSet.decode(hiddenRaw)
        guard !hidden.isEmpty else { return nonEmpty }
        return nonEmpty.filter { !hidden.contains($0.id) }
    }
}

// MARK: - The bounded rail scan

/// One visible film as the rail scan sees it: the
/// four light fields rail membership reads, nothing
/// else. The service builds these from its raw pages;
/// they are dropped as the accumulator consumes them.
struct FilmRailScanRowV2: Equatable, Sendable {
    var key: String
    var title: String
    var year: Int
    var genreKeys: String
}

/// One rail as keys plus its true size: the tab
/// materialises `keys` (at most the rail limit) and
/// labels the rail with `totalCount`, so a capped
/// rail never pretends to be the whole genre.
struct FilmRailKeysV2: Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var keys: [String]
    var totalCount: Int
}

/// What one rail scan returns: every rail as bounded
/// keys, the visible total, and how many titles the
/// playback toggles held back (the "N titles hidden"
/// note, counted during the scan exactly as the
/// iPhone's paging counts it).
struct FilmRailScanResultV2: Equatable, Sendable {
    var genreRails: [FilmRailKeysV2] = []
    var decadeRails: [FilmRailKeysV2] = []
    var newlyAddedKeys: [String] = []
    var totalCount: Int = 0
    var toggleHiddenCount: Int = 0
    var ranOnMainThread: Bool = false
}

/// The accumulator the scan feeds, one visible row at
/// a time IN TITLE ORDER (the service's raw pages are
/// title-sorted, which is what makes first-seen the
/// iPhone rails' title order without a sort). Holds
/// keys and counts only; the newly-added candidates
/// are the one place titles are kept, bounded at the
/// rail's twenty plus the row being judged.
struct FilmRailAccumulatorV2 {
    private let perRailLimit: Int
    private var genreKeys: [String: [String]] = [:]
    private var genreCounts: [String: Int] = [:]
    private var decadeKeys: [Int: [String]] = [:]
    private var decadeCounts: [Int: Int] = [:]
    private var newest: [FilmRailScanRowV2] = []
    private(set) var totalCount = 0

    init(perRailLimit: Int = TVFilmPaging.railLimit) {
        self.perRailLimit = max(1, perRailLimit)
    }

    mutating func add(_ row: FilmRailScanRowV2) {
        totalCount += 1
        for genre in row.genreKeys.split(separator: ";").map(String.init)
        where FilmGenresV2.canonical.contains(genre) {
            genreCounts[genre, default: 0] += 1
            if genreKeys[genre, default: []].count < perRailLimit {
                genreKeys[genre, default: []].append(row.key)
            }
        }
        if row.year > 0 {
            let decade = (row.year / 10) * 10
            decadeCounts[decade, default: 0] += 1
            if decadeKeys[decade, default: []].count < perRailLimit {
                decadeKeys[decade, default: []].append(row.key)
            }
        }
        considerNewest(row)
    }

    /// Newly added, bounded: the iPhone rule (newest
    /// year first, title ascending inside a year,
    /// capped) kept as a running top-twenty. A row
    /// older than everything held, once the rail is
    /// full, is dropped without a sort — over a 30k
    /// scan that is almost every row.
    private mutating func considerNewest(_ row: FilmRailScanRowV2) {
        let limit = OnDemandRailBuilderV2.newlyAddedLimit
        if newest.count >= limit, let last = newest.last,
           row.year < last.year {
            return
        }
        newest.append(row)
        newest.sort(by: Self.newestOrder)
        if newest.count > limit {
            newest.removeLast(newest.count - limit)
        }
    }

    /// OnDemandRailBuilderV2.newlyAdded's order over
    /// scan rows: year descending, then the shared
    /// title order (case-insensitive, key tiebreak).
    nonisolated static func newestOrder(
        _ a: FilmRailScanRowV2, _ b: FilmRailScanRowV2
    ) -> Bool {
        if a.year != b.year { return a.year > b.year }
        let byTitle = a.title.localizedCaseInsensitiveCompare(b.title)
        if byTitle != .orderedSame { return byTitle == .orderedAscending }
        return a.key < b.key
    }

    /// The finished rails: genres in canonical order,
    /// decades newest first with the iPhone's
    /// four-title threshold, Newly added as keys.
    func finish() -> FilmRailScanResultV2 {
        var result = FilmRailScanResultV2()
        result.genreRails = FilmGenresV2.canonical.compactMap { genre in
            guard let keys = genreKeys[genre], !keys.isEmpty else { return nil }
            return FilmRailKeysV2(
                id: genre, title: genre, keys: keys,
                totalCount: genreCounts[genre] ?? keys.count)
        }
        result.decadeRails = decadeCounts.keys.sorted(by: >).compactMap { start in
            guard (decadeCounts[start] ?? 0) >= OnDemandRailBuilderV2.decadeMinimum,
                  let keys = decadeKeys[start], !keys.isEmpty
            else { return nil }
            return FilmRailKeysV2(
                id: "\(start)s", title: "\(start)s", keys: keys,
                totalCount: decadeCounts[start] ?? keys.count)
        }
        result.newlyAddedKeys = newest.map(\.key)
        result.totalCount = totalCount
        return result
    }
}

// MARK: - Continue Watching on TV

enum TVContinueWatchingLogic {
    /// The film entries, newest first (the shared
    /// builder's order). Imported-video resume rows
    /// (yt|… / vimeo|…) are left out: the imported
    /// player is an iPhone surface (WebKit embed /
    /// resolver sheets) with no TV player in M11c, and
    /// a poster that cannot play is worse than an
    /// absent one. The rows themselves are untouched —
    /// they are still there on the iPhone, and on TV
    /// if a later slice builds that player.
    nonisolated static func filmEntries(
        _ snapshots: [ResumeSnapshotV2], includeImported: Bool = false
    ) -> [ResumeSnapshotV2] {
        // Imported rows joined Dec 11, 2026, once the TV
        // imported player could resume them; kids never
        // include them (the caller says so), approvals
        // being films and channels only.
        ContinueWatchingBuilderV2.entries(snapshots.filter {
            includeImported || !isImported($0.key)
        })
    }

    nonisolated static func isImported(_ key: String) -> Bool {
        key.hasPrefix("yt|") || key.hasPrefix("vimeo|")
    }
}

// MARK: - Detail labels

enum TVFilmDetailLogic {
    /// "Resume at 1h 12m", or nil when there is nothing
    /// worth resuming. The threshold is the resume
    /// rules' own (PlaybackResumeV2: five seconds or
    /// less is not a place), so the button never offers
    /// a seek the player would refuse to make.
    nonisolated static func resumeLabel(positionSeconds: Double?) -> String? {
        guard let positionSeconds, positionSeconds > 5,
              let label = OnDemandFormatV2.durationLabel(seconds: positionSeconds)
        else { return nil }
        return "Resume at \(label)"
    }

    /// A source's display name: the playlist / Archive
    /// source's own name when the caller knows it (the
    /// iPhone detail shows the raw slug, which at ten
    /// feet is a UUID — the TV tab hands the detail
    /// the names it already holds at user scale), else
    /// the slug, else the iPhone's "Imported".
    nonisolated static func sourceName(
        slug: String, namesBySlug: [String: String]
    ) -> String {
        if let name = namesBySlug[slug], !name.isEmpty { return name }
        return slug.isEmpty ? "Imported" : slug
    }

    /// Which player a source opens, in couch language.
    /// `engineRaw` is the stored routing verdict
    /// ("" = nothing in the app plays it).
    nonisolated static func engineLabel(engineRaw: String) -> String {
        switch engineRaw {
        case "avPlayer": return "Native player"
        case "vlc": return "VLC player"
        default: return "No player for this format"
        }
    }

    /// The grid's heading: the genre being walked, or
    /// the whole mode.
    nonisolated static func gridTitle(genre: String?, mode: String) -> String {
        if let genre, !genre.isEmpty { return genre }
        return mode == "tv" ? "All shows" : "All titles"
    }
}

// MARK: - Presentation routing

enum TVFilmRoutingLogic {
    /// The engine a film presentation opens: the shared
    /// session rule (named source, else native first,
    /// else first playable in try order, Dec 11, 2026
    /// — extensionless Xtream /movie/ addresses route
    /// native, mkv/ts/webm to VLC, all decided by
    /// PlaybackRouting at play-data time, never
    /// re-decided here). Nothing routing at all still
    /// opens the native player, whose model's refusal
    /// wording — VPN-locked, switched off, or no
    /// playable file — is the honest answer. The iPhone
    /// centre's rule, stated once for the TV presenter.
    nonisolated static func presentationEngine(
        sources: [FilmPlaySourceV2], preferredSourceURL: String?
    ) -> PlaybackEngine {
        PlaybackSessionV2.engine(
            sources: sources, preferredSourceURL: preferredSourceURL) ?? .avPlayer
    }
}

// MARK: - VLC transport

/// Seek math for the VLC film player, whose model had
/// no transport at all before M11c (the iPhone sheet
/// never offered it; a remote with no way to skip
/// thirty seconds is not a film player). libvlc seeks
/// by fraction of the media length — the resume seek
/// already proves that path — so the decision here is
/// only the clamp: never before the start, never past
/// the end, and no seek at all while the duration is
/// unknown (a fraction of nothing is a jump to a
/// made-up place).
enum TVFilmTransportLogic {
    /// The remote's skip, in seconds, each way.
    nonisolated static let skipSeconds: Double = 30

    nonisolated static func seekTarget(
        position: Double, delta: Double, duration: Double
    ) -> Double? {
        guard duration.isFinite, duration > 0, position.isFinite
        else { return nil }
        return min(max(position + delta, 0), duration)
    }

    /// The fraction libvlc takes, or nil when there is
    /// no honest seek to make.
    nonisolated static func seekFraction(
        position: Double, delta: Double, duration: Double
    ) -> Float? {
        guard let target = seekTarget(
            position: position, delta: delta, duration: duration)
        else { return nil }
        return Float(target / duration)
    }

    /// "1h 12m of 2h 5m" for the VLC player's status
    /// line; nil until both numbers are real.
    nonisolated static func progressLabel(
        position: Double, duration: Double
    ) -> String? {
        guard duration > 0, position >= 0,
              let total = OnDemandFormatV2.durationLabel(seconds: duration)
        else { return nil }
        let elapsed = OnDemandFormatV2.durationLabel(seconds: position) ?? "0m"
        return "\(elapsed) of \(total)"
    }
}

// MARK: - Missing loads

/// When the tab offers to load what has never loaded,
/// and how it says it. The loading principle, TV
/// spelling: the iPhone never auto-loads missing film
/// sources (A.5 — offered, with a bar), and the TV
/// launch loads only the Guide's missing live sources,
/// because the app opens on the Guide and a 30k-title
/// Archive fetch must not stand in front of it. So the
/// offer lives on the tab that needs the titles, the
/// first time it is visited and every time until it is
/// taken or dismissed for the session; an explicit
/// sample Load or Add source still loads immediately,
/// because the user just asked for exactly that.
enum TVFilmLoadLogic {
    nonisolated static func shouldOffer(
        missingPlaylists: Int,
        missingArchiveSources: Int,
        dismissed: Bool,
        loadInFlight: Bool
    ) -> Bool {
        !dismissed && !loadInFlight
            && (missingPlaylists > 0 || missingArchiveSources > 0)
    }

    nonisolated static func offerTitle(
        missingPlaylists: Int, missingArchiveSources: Int
    ) -> String {
        let total = missingPlaylists + missingArchiveSources
        return total == 1
            ? "1 source hasn't been loaded yet"
            : "\(total) sources haven't been loaded yet"
    }
}

// MARK: - Search sections

/// Which sections a finished TV Search query shows.
/// Channels and films are independent halves (a query
/// can match either, both, or neither); a section
/// exists only when it has rows, and "no matches" is
/// the empty list, never a section of its own.
enum TVSearchSection: Equatable, Sendable {
    case channels
    case films
}

enum TVSearchSectionsLogic {
    nonisolated static func sections(
        channelCount: Int, filmCount: Int
    ) -> [TVSearchSection] {
        var sections: [TVSearchSection] = []
        if channelCount > 0 { sections.append(.channels) }
        if filmCount > 0 { sections.append(.films) }
        return sections
    }
}
