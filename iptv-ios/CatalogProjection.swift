// CatalogProjection.swift
//
// Stored, predicate-expressible projections of the catalog rows.
//
// Why this file exists: the Guide and On Demand used to load EVERY
// stored GuideChannel / VodFilm through @Query (100k+ @Model
// objects materialised on the main context at first open) and then
// filter them in memory, because the values the filters need were
// only available as computed properties — categories as a split of
// a joined string, playable as a JSON decode, search as a
// case-insensitive compare. No amount of caching fixed first open:
// the fault-in itself was the cost.
//
// The fix is to store, on each row, the exact values the filters
// need, in a form a SwiftData #Predicate can test:
//   - isPlayable: a Bool, stored instead of decoded per access.
//   - categoryKeys / genreKeys: the values as a padded,
//     delimiter-joined string (";News;Sports;"), so an EXACT
//     match is one `contains(";News;")` on a stored string — a
//     plain substring test on the raw labels would false-positive
//     ("Adult" matching "Adult Swim"); the padding is what makes
//     it exact.
//   - nameSearch: the name/title lowercased once, at write time,
//     so search is a plain contains on a stored string.
//   - tvgKey (channels): the tvg-id normalised the same way
//     EpgParser normalises EPG channel ids, so programme-title
//     search can match with an IN test instead of normalising
//     every row at filter time.
//
// Everything that computes these values lives HERE, in one place.
// Every insert/update path (the model inits, the refresh diff
// sessions, genre enrichment) goes through these functions, so a
// projection can never drift from the row it describes. The
// paged fetches live in GuideCatalog.swift / FilmCatalog.swift;
// the views only call those.

import Foundation

/// Shared building blocks for the padded key strings.
enum CatalogProjection {

    /// ["News", "Sports"] -> ";News;Sports;". Empty -> "".
    /// The leading/trailing delimiters are the exact-match
    /// mechanism: a value is present iff the padded string
    /// contains ";<value>;".
    static func paddedKeys(_ values: [String]) -> String {
        let cleaned = values.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        return ";" + cleaned.joined(separator: ";") + ";"
    }

    /// The needle for an exact-match test against a padded string.
    static func needle(_ value: String) -> String {
        ";" + value + ";"
    }

    /// Exact-match test, for in-memory use (tests, counts passes).
    /// The predicate form is `padded.contains(needle(value))`.
    static func containsKey(_ padded: String, _ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return padded.contains(needle(value))
    }
}

/// Projection values for a GuideChannel row.
enum ChannelProjection {

    /// The hasPlayableOrigin test, as a stored value: a non-empty
    /// streamURL is playable, and a non-empty originsJSON that is
    /// not "[]" is too. (Same documented over-report as
    /// GuideChannel.hasPlayableOrigin: a corrupt originsJSON with
    /// no usable URL reports playable, and Play then fails with
    /// its plain error.)
    static func isPlayable(streamURL: String, originsJSON: String) -> Bool {
        !streamURL.isEmpty || (!originsJSON.isEmpty && originsJSON != "[]")
    }

    static func categoryKeys(categories: [String]) -> String {
        CatalogProjection.paddedKeys(categories)
    }

    /// From the stored joined form ("News;Sports"), so update
    /// paths that only have the row can recompute identically.
    static func categoryKeys(categoriesJoined: String) -> String {
        guard !categoriesJoined.isEmpty else { return "" }
        return categoryKeys(categories: categoriesJoined.split(separator: ";").map { String($0) })
    }

    static func nameSearch(name: String) -> String {
        name.lowercased()
    }

    /// The tvg-id as EPG channel ids are stored (see
    /// EpgParser.normalizeChannelId — this calls it, so the two
    /// can never disagree).
    static func tvgKey(tvgId: String) -> String {
        EpgParser.normalizeChannelId(tvgId)
    }
}

/// Projection values for a VodFilm row.
enum FilmProjection {

    /// Any source routes to a player in the app (the
    /// "playable in the app" definition as a stored value —
    /// see PlaybackRouting): AVPlayer for the native formats,
    /// the VLC player for MKV / TS / AVI / MPEG / WEBM. A film
    /// whose only sources are OGV or unknown formats is NOT
    /// playable, however many sources it has. Computed from
    /// the sources exactly as the live checks compute it, so
    /// the backfill's true diff keeps the stored value in
    /// step with the row.
    static func isPlayable(sources: [VodFilmSource]) -> Bool {
        sources.contains { $0.isPlayableInApp }
    }

    /// Every source is WEBM/OGV (the isWebmOnly test as a
    /// stored value). A format label, not a playability
    /// verdict: WEBM routes to the VLC player now, so a
    /// WEBM-only film is playable AND webm-only — this flag
    /// backs the Hide WEBM-only toggle and the card badge,
    /// nothing else.
    static func isWebmOnly(sources: [VodFilmSource]) -> Bool {
        !sources.isEmpty && sources.allSatisfy { ["webm", "ogv"].contains($0.format) }
    }

    static func genreKeys(genres: [String]) -> String {
        CatalogProjection.paddedKeys(genres)
    }

    static func nameSearch(title: String) -> String {
        title.lowercased()
    }
}
