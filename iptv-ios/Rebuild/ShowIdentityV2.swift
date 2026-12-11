// ShowIdentityV2.swift
//
// Series grouping, slice one: identity (Eric, Dec 10,
// 2026: "Can movies group together, so that each episode
// is in the same card?"). The full design - storage,
// backfill, UI, search, resume - is in docs/REBUILD.md
// ("Series grouping"); this file is the pure rule every
// later slice reads, landed first because it is the part
// that must be right before anything is stored under it.
//
// What the code already knew, audited: film identity is
// the whole stored title + year (mergeKey), so every
// episode is its own row and card; episodeMarker feeds
// that key and only reads the contiguous S01E04 form,
// while Eric's catalog writes the spaced S01 E04
// throughout (episodeLabel, display-only, was built for
// exactly that). Titles keep their quality words, so a
// 4K and an HD listing of one film are separate cards
// today too - the same stripping below is that fix's
// identity, when its slice comes.
//
// The rule: the first season/episode marker (S01E04,
// S01 E04, s1 e4) splits the title. The show is what
// precedes it, separators trimmed, a trailing (YYYY)
// lifted into the year, trailing quality words dropped;
// the episode title is what follows. No marker, no
// episode - a TV-kind row without one (a special, a
// panel's loose listing) stays its own card rather than
// being guessed into a show. Identity is normalised
// show title + year: remakes with years stay apart,
// yearless same-title shows collide, and that is the
// documented limit until a TMDB id can unify or split
// them (enrichment slice - a matched TMDB id outranks
// the title key, never the reverse).
//
// Deliberately not read: 1x04 (resolutions and ratios
// wear that shape), bare "Episode 4" with no season (a
// season guessed is a season wrong), and the group
// label (panels put genre and country there as often as
// the show). Each can join when a real catalog shows it
// is needed, with its fixture.

import Foundation

/// One episode as identity sees it.
nonisolated struct EpisodeIdentityV2: Equatable, Sendable {
    /// Display show title: the prefix as the panel wrote
    /// it, cleaned of separators, year and quality.
    var showTitle: String
    var year: Int
    var season: Int
    var episode: Int
    /// What followed the marker, cleaned; "" when the
    /// panel wrote nothing there.
    var episodeTitle: String

    /// The show's key: normalised title + year. The
    /// stored bookkeeping and every lookup use this one
    /// spelling.
    var showKey: String {
        ShowIdentityV2.showKey(title: showTitle, year: year)
    }

    var label: String {
        String(format: "S%02d E%02d", season, episode)
    }
}

nonisolated enum ShowIdentityV2 {

    /// Trailing words that are a listing's quality, not
    /// the show's name.
    nonisolated static let qualityWords: Set<String> = [
        "4k", "uhd", "hd", "sd", "720p", "1080p", "2160p",
        "480p", "hevc", "h265", "h264", "x265", "x264",
        "bluray", "blu-ray", "web-dl", "webdl", "hdtv",
    ]

    static func showKey(title: String, year: Int) -> String {
        "show|\(FilmDedupeV2.normalizedTitle(title))|\(year)"
    }

    /// Parse one stored TV title. `storedYear` is the
    /// row's year field; a (YYYY) inside the prefix wins
    /// only when the row has none (the row's year came
    /// from the panel's own attribute or trailing year).
    static func episode(
        title: String, storedYear: Int = 0
    ) -> EpisodeIdentityV2? {
        guard let marker = marker(in: title) else { return nil }
        var prefix = trimmed(String(title[..<marker.range.lowerBound]))
        guard !prefix.isEmpty else { return nil }
        var year = storedYear
        if let lifted = trailingYear(prefix) {
            if year == 0 { year = lifted.year }
            prefix = trimmed(lifted.rest)
        }
        prefix = droppingQuality(prefix)
        guard !prefix.isEmpty else { return nil }
        return EpisodeIdentityV2(
            showTitle: prefix, year: year,
            season: marker.season, episode: marker.episode,
            episodeTitle: trimmed(String(title[marker.range.upperBound...])))
    }

    /// A film title with its trailing quality words
    /// dropped - the movies half's identity input (a 4K
    /// and an HD listing of one film), for its slice.
    /// Identity only; display titles stay as stored.
    static func droppingQuality(_ title: String) -> String {
        var words = title.split(separator: " ").map(String.init)
        while let last = words.last,
              qualityWords.contains(
                last.lowercased().trimmingCharacters(
                    in: CharacterSet(charactersIn: "[]()|-"))) {
            words.removeLast()
        }
        return trimmed(words.joined(separator: " "))
    }

    // MARK: - The marker scan

    private static func marker(
        in title: String
    ) -> (range: Range<String.Index>, season: Int, episode: Int)? {
        let lower = title.lowercased()
        var i = lower.startIndex
        while i < lower.endIndex {
            // A word-ish boundary: "S01E04" inside a longer
            // word is that word, not a marker.
            let boundary = i == lower.startIndex
                || !lower[lower.index(before: i)].isLetter
            if boundary, lower[i] == "s" {
                var j = lower.index(after: i)
                var seasonDigits = 0
                while j < lower.endIndex, isDigit(lower[j]), seasonDigits < 2 {
                    j = lower.index(after: j)
                    seasonDigits += 1
                }
                if seasonDigits >= 1 {
                    var k = j
                    if k < lower.endIndex, lower[k] == " " {
                        k = lower.index(after: k)
                    }
                    if k < lower.endIndex, lower[k] == "e" {
                        var m = lower.index(after: k)
                        var episodeDigits = 0
                        while m < lower.endIndex, isDigit(lower[m]),
                              episodeDigits < 3 {
                            m = lower.index(after: m)
                            episodeDigits += 1
                        }
                        if episodeDigits >= 1,
                           let season = Int(lower[lower.index(after: i)..<j]),
                           let episode = Int(lower[lower.index(after: k)..<m]) {
                            // The prefix/suffix are cut from the
                            // original by character offset into
                            // the lowercased copy. Lowercasing
                            // almost always preserves the
                            // character count - almost is not a
                            // bounds check, and one exotic panel
                            // title must not be able to crash a
                            // million-row pass at the same page
                            // every launch (Dec 10, 2026 crash
                            // audit). Out of range = no marker,
                            // the row stays its own card.
                            guard let start = title.index(
                                    title.startIndex,
                                    offsetBy: lower.distance(
                                        from: lower.startIndex, to: i),
                                    limitedBy: title.endIndex),
                                  let end = title.index(
                                    title.startIndex,
                                    offsetBy: lower.distance(
                                        from: lower.startIndex, to: m),
                                    limitedBy: title.endIndex),
                                  start <= end
                            else { return nil }
                            return (start..<end, season, episode)
                        }
                    }
                }
            }
            i = lower.index(after: i)
        }
        return nil
    }

    private static func trailingYear(
        _ title: String
    ) -> (year: Int, rest: String)? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespaces)
        guard trimmedTitle.count >= 6, trimmedTitle.hasSuffix(")"),
              let start = trimmedTitle.index(
                trimmedTitle.endIndex, offsetBy: -6,
                limitedBy: trimmedTitle.startIndex),
              trimmedTitle[start] == "("
        else { return nil }
        let digits = trimmedTitle[
            trimmedTitle.index(after: start)
                ..< trimmedTitle.index(before: trimmedTitle.endIndex)]
        guard digits.count == 4, digits.allSatisfy(isDigit),
              let year = Int(String(digits)) else { return nil }
        return (year, String(trimmedTitle[..<start]))
    }

    /// Separators panels put around a marker: spaces,
    /// dashes, pipes, colons, dots, underscores.
    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(
            in: CharacterSet(charactersIn: " \t-–—|:._"))
    }

    private static func isDigit(_ ch: Character) -> Bool {
        ("0"..."9").contains(ch)
    }
}
