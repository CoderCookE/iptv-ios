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
// What is NOT here, by milestone: the TMDB rails
// (Featured today, Trending, For you, curated lists)
// and the Highest rated rail are M9 — their only data
// source in v1 was TMDB lists/ratings, and v2 has no
// TMDB layer yet; building them from anything else
// would invent data. The imported-videos rail is M9.
// Playback is M7: the detail sheet this logic feeds has
// no Play button.

import Foundation

// MARK: - RailFreeze (A.3.3, carried over)

/// A value frozen between rebuild boundaries. The view
/// holds one per frozen surface; `current` is what
/// renders, and it changes ONLY when the view calls
/// `refresh` at a named boundary (see the file header).
/// Between boundaries the underlying data may change
/// freely — the frozen value does not.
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

/// The frozen rail set On Demand renders: genre rails,
/// decade rails, and Newly added, all derived from the
/// held rows in one pass at a boundary.
struct OnDemandRailsV2: Equatable, Sendable {
    var genreRails: [FilmRailV2] = []
    var decadeRails: [FilmRailV2] = []
    var newlyAdded: [FilmRow] = []

    static let empty = OnDemandRailsV2()
}

/// Pure rail derivations over held FilmRow values.
enum OnDemandRailBuilderV2 {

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
    static func rails(rows: [FilmRow]) -> OnDemandRailsV2 {
        OnDemandRailsV2(
            genreRails: genreRails(rows: rows),
            decadeRails: decadeRails(rows: rows),
            newlyAdded: newlyAdded(rows: rows))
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
    /// Newest first — the order the rail has always used.
    static func entries(_ snapshots: [ResumeSnapshotV2]) -> [ResumeSnapshotV2] {
        snapshots.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.key < $1.key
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
        RelatedTargetV2(key: film.key, kind: film.kind, group: film.group, year: film.year)
    }
}
