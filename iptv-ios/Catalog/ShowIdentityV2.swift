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
// Version 2 (Dec 11, 2026, Eric: "I can run the regroup
// manually" - the versioned re-stamp the first cut said
// these rules had to wait for, SeriesRegroupV2.swift):
// the word forms (Season 1 Episode 4, Season 01, Ep. 4,
// S1 Ep 4, S01EP04, Season 1 E04), 1x04 read carefully,
// S01.E04 / S01_E04, and bare Episode N only behind a
// separator. 1x04's care is arithmetic, not a denylist:
// one or two season digits (1920x1080 and 1280x720 have
// four), two or three episode digits (16x9, 4x4 and 24x7
// have one), season at most 60, no letter or digit glued
// to either side. Bare Episode N needs the separator
// ("Great Show - Episode 5") because the space-only shape
// is also a movie title ("Star Wars Episode 4") and half
// the specials ever listed; it lands in Season 1, the one
// season this rule ever assumes, said here plainly: a
// panel numbering a second season bare will see those
// rows as Season 1 variants - playable, in the show, not
// lost - which beats a card per episode. Strongest shape
// wins regardless of position, so a resolution later in
// a title can never outrank its S01E04.
//
// Still deliberately not read: the group label (panels
// put genre and country there as often as the show, so
// "E04 with the season in the group" is a guess wearing
// a uniform), bare E04, absolute anime numbers ("Great
// Show - 105"), dates ("2024.01.15", daily shows),
// Part/Vol, Season N with no episode, and space-only
// Episode N. Each can join a version 3 when a real
// catalog shows it is needed, with its fixture.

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

    /// Which rule set stamped a catalog. The manual
    /// regroup (SeriesRegroupV2.swift) records the
    /// version it completed, so a future rule change is
    /// a new version and a new button press, never a
    /// silent re-walk. 1 = SxxExx only; 2 = the word
    /// forms, 1x04, and separator bare Episode N.
    nonisolated static let version = 2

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

    /// One marker as character offsets into the
    /// lowercased title.
    private nonisolated struct Marker {
        var start: Int
        var end: Int
        var season: Int
        var episode: Int
    }

    private static func marker(
        in title: String
    ) -> (range: Range<String.Index>, season: Int, episode: Int)? {
        let chars = Array(title.lowercased())
        // Strongest shape first, not earliest: a title
        // carrying both its S01E04 and a 1x04-shaped
        // decoration groups by the shape that cannot be
        // a resolution.
        guard let found = sMarker(chars) ?? wordMarker(chars)
                ?? xMarker(chars) ?? bareEpisodeMarker(chars)
        else { return nil }
        // The prefix/suffix are cut from the original by
        // character offset into the lowercased copy.
        // Lowercasing almost always preserves the
        // character count - almost is not a bounds check,
        // and one exotic panel title must not be able to
        // crash a million-row pass at the same page every
        // launch (Dec 10, 2026 crash audit). Out of
        // range = no marker, the row stays its own card.
        guard let start = title.index(
                title.startIndex, offsetBy: found.start,
                limitedBy: title.endIndex),
              let end = title.index(
                title.startIndex, offsetBy: found.end,
                limitedBy: title.endIndex),
              start <= end
        else { return nil }
        return (start..<end, found.season, found.episode)
    }

    /// S01E04, S01 E04, s1 e4, S00, and (v2) one dot,
    /// dash or underscore between the halves. The
    /// original rule, digit caps included: rows grouped
    /// under it stay grouped exactly as they were.
    private static func sMarker(_ chars: [Character]) -> Marker? {
        for i in chars.indices where chars[i] == "s" {
            // A word-ish boundary: "S01E04" inside a
            // longer word is that word, not a marker.
            guard i == 0 || !chars[i - 1].isLetter,
                  let season = cappedDigits(chars, from: i + 1, max: 2)
            else { continue }
            var k = season.end
            if k < chars.count, " .-_".contains(chars[k]) { k += 1 }
            guard k < chars.count, chars[k] == "e",
                  let episode = cappedDigits(chars, from: k + 1, max: 3)
            else { continue }
            return Marker(start: i, end: episode.end,
                          season: season.value, episode: episode.value)
        }
        return nil
    }

    /// The word forms (v2): "Season 1 Episode 4",
    /// "Season 01, Ep. 4", "Season 1 E04", "S1 Ep 4",
    /// "S01EP04". A "Season" with no episode after it is
    /// a box set, not an episode, and never matches.
    private static func wordMarker(_ chars: [Character]) -> Marker? {
        for i in chars.indices {
            if let after = word("season", in: chars, at: i) {
                let digitsAt = skip(chars, from: after, " :")
                guard let season = boundedDigits(chars, from: digitsAt, max: 2),
                      season.value <= 99
                else { continue }
                let next = skip(chars, from: season.end, " ,-–—|:/._")
                if let episode = episodePart(chars, at: next, bareE: true) {
                    return Marker(start: i, end: episode.end,
                                  season: season.value,
                                  episode: episode.value)
                }
            } else if chars[i] == "s", i == 0 || !chars[i - 1].isLetter,
                      let season = boundedDigits(chars, from: i + 1, max: 2) {
                let next = skip(chars, from: season.end, " .-_,")
                if let episode = episodePart(chars, at: next, bareE: false) {
                    return Marker(start: i, end: episode.end,
                                  season: season.value,
                                  episode: episode.value)
                }
            }
        }
        return nil
    }

    /// "Episode 4", "Ep. 4", "EP04" - and, after a spelled
    /// season only, "E04". The number is bounded: a
    /// fourth digit means this was never an episode
    /// number this app can store (the episode code is
    /// season * 1000 + episode).
    private static func episodePart(
        _ chars: [Character], at i: Int, bareE: Bool
    ) -> (value: Int, end: Int)? {
        if let after = word("episode", in: chars, at: i)
            ?? word("ep", in: chars, at: i) {
            return boundedDigits(
                chars, from: skip(chars, from: after, " :."), max: 3)
        }
        if bareE, i < chars.count, chars[i] == "e" {
            return boundedDigits(chars, from: i + 1, max: 3)
        }
        return nil
    }

    /// 1x04 (v2), with the arithmetic that keeps
    /// resolutions and ratios out (see the header): one
    /// or two season digits, season at most 60, two or
    /// three episode digits, nothing glued to either
    /// side. "The 100 1x04" and "9-1-1 2x03" group;
    /// "1920x1080", "16x9" and "Flex1x01" cannot.
    private static func xMarker(_ chars: [Character]) -> Marker? {
        for i in chars.indices where isDigit(chars[i]) {
            guard i == 0 || (!chars[i - 1].isLetter && !isDigit(chars[i - 1])),
                  let season = boundedDigits(chars, from: i, max: 2),
                  season.value <= 60,
                  season.end < chars.count, chars[season.end] == "x",
                  let episode = boundedDigits(
                    chars, from: season.end + 1, max: 3),
                  episode.end - (season.end + 1) >= 2,
                  episode.end == chars.count
                    || (!chars[episode.end].isLetter
                        && !isDigit(chars[episode.end]))
            else { continue }
            return Marker(start: i, end: episode.end,
                          season: season.value, episode: episode.value)
        }
        return nil
    }

    /// Bare Episode N (v2), only behind a separator and
    /// only into Season 1 (see the header for why both).
    /// The full word, never "Ep": behind a separator with
    /// no season anywhere, two letters are not enough
    /// evidence to move a row into a show.
    private static func bareEpisodeMarker(_ chars: [Character]) -> Marker? {
        for i in chars.indices {
            guard let after = word("episode", in: chars, at: i) else { continue }
            var before = i - 1
            while before >= 0, chars[before] == " " { before -= 1 }
            guard before >= 0, "-–—|:(•".contains(chars[before]),
                  let episode = boundedDigits(
                    chars, from: skip(chars, from: after, " :"), max: 3),
                  episode.value >= 1,
                  episode.end == chars.count
                    || !chars[episode.end].isLetter
            else { continue }
            return Marker(start: i, end: episode.end,
                          season: 1, episode: episode.value)
        }
        return nil
    }

    /// A whole word at one offset: letters on neither
    /// side, so "seasons" and "episode" inside a longer
    /// word are that word. Returns the offset after it.
    private static func word(
        _ wanted: String, in chars: [Character], at i: Int
    ) -> Int? {
        let letters = Array(wanted)
        guard i == 0 || !chars[i - 1].isLetter,
              i + letters.count <= chars.count,
              Array(chars[i..<(i + letters.count)]) == letters
        else { return nil }
        let end = i + letters.count
        guard end == chars.count || !chars[end].isLetter else { return nil }
        return end
    }

    private static func skip(
        _ chars: [Character], from i: Int, _ set: String
    ) -> Int {
        var k = i
        while k < chars.count, set.contains(chars[k]) { k += 1 }
        return k
    }

    /// Up to `max` digits, stopping there - the original
    /// SxxExx caps, kept so grouped rows never move.
    private static func cappedDigits(
        _ chars: [Character], from i: Int, max: Int
    ) -> (value: Int, end: Int)? {
        var end = i
        while end < chars.count, end - i < max, isDigit(chars[end]) {
            end += 1
        }
        guard end > i, let value = Int(String(chars[i..<end])) else { return nil }
        return (value, end)
    }

    /// One to `max` digits and NOT one more: the v2
    /// shapes refuse a longer run instead of truncating
    /// it into a wrong number.
    private static func boundedDigits(
        _ chars: [Character], from i: Int, max: Int
    ) -> (value: Int, end: Int)? {
        var end = i
        while end < chars.count, isDigit(chars[end]) { end += 1 }
        guard end > i, end - i <= max,
              let value = Int(String(chars[i..<end])) else { return nil }
        return (value, end)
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
