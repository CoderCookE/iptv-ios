// VodParser.swift
//
// Parses a user's VOD playlist into VodFilm records — Checkpoint 4.
//
// Mirrors the web app's server-side parseVodPlaylist
// (server/src/actions.ts in CoderCookE/iptv): entries carry the
// runtime as the #EXTINF duration and the year either as a
// `year="…"` attribute or a trailing "(YYYY)" in the name. The same
// title in several sources is one card (see mergeKey): the sources
// are kept, best first, with MP4 preferred — exactly as the web
// app deduplicates its unified catalog.
//
// Entries with no playable video file are excluded at ingest, as in
// the web app's Shrek fix: a title that has no video file must never
// be shown as playable.

import Foundation

enum VodParser {

    /// One parsed film, ready to store as a VodFilm. `sources` holds
    /// every file URL seen for this title, best first — the first is
    /// the primary, the rest are the fall-through sources the player
    /// tries in order.
    /// Sendable: a refresh parses off the main thread (see
    /// PlaylistLoader) and the parsed list crosses back.
    struct ParsedFilm: Sendable {
        var key: String
        var title: String
        var year: Int
        var group: String
        /// Canonical genres from the playlist group label, if the
        /// label names any (see VodFilmGenres). A generic group like
        /// "Movies" yields none — no genre is invented.
        var genres: [String]
        var durationSec: Int
        var posterURL: String
        var fileURL: String
        var userAgent: String
        var referer: String
        var format: String
        var sources: [VodFilmSource]
        /// `sources`, JSON-encoded once at the end of the parse
        /// (off the main thread), so the store never encodes
        /// them again per inserted row (see ParsedChannel).
        var sourcesJSON: String = ""
    }

    /// Parse playlist text into films. Returns an empty array (never
    /// throws) when the text has no usable entries.
    /// `excludeHls` is for a `both` playlist (see PlaylistKind):
    /// .m3u8 entries are live channels there, never films — a VOD
    /// HLS file belongs in a pure `vod` playlist, where it is still
    /// parsed as a film source.
    static func parse(text: String, playlist: UserPlaylist, excludeHls: Bool = false) -> [ParsedFilm] {
        (try? parse(text: text, input: PlaylistParseInput(playlist: playlist), excludeHls: excludeHls)) ?? []
    }

    /// Parse playlist text into films, from a snapshot of the
    /// playlist (see PlaylistParseInput) instead of the @Model row,
    /// so a refresh can parse off the main thread. There is no
    /// entry cap: a playlist of any size parses in full — the
    /// refresh streams it in chunks instead (see PlaylistLoader),
    /// so a large playlist loads progressively rather than
    /// stopping with an error.
    static func parse(text: String, input: PlaylistParseInput, excludeHls: Bool = false) throws -> [ParsedFilm] {
        // The playlist's Authorization header value, if it has auth
        // saved — attached to every source, so the local proxy sends
        // it when fetching that film's file.
        let authorization = input.authorization
        var out: [ParsedFilm] = []
        var indexByKey: [String: Int] = [:]
        // Genres per group label, memoized for this parse: the
        // mapping is a pure function of the label, labels repeat
        // across a playlist's entries, and genres(forGroup:) runs
        // a dozen-plus substring scans per call — the old code paid
        // that for every entry instead of once per distinct label.
        var genresByGroup: [String: [String]] = [:]

        struct Pending {
            var title: String
            var year: Int
            var group: String
            var genres: [String]
            var durationSec: Int
            var posterURL: String
            var userAgent: String
            var referer: String
        }
        var pending: Pending?
        // A cancelled parse must actually stop (see M3UParser):
        // check every 256 lines instead of running to completion
        // after the refresh that started it was cancelled.
        var linesSeen = 0
        var cancelled = false

        // enumerateLines, not components(separatedBy: .newlines):
        // a large VOD playlist holds every line at once before
        // parsing even started (see M3UParser).
        text.enumerateLines { rawLine, stop in
            linesSeen += 1
            if linesSeen % 256 == 0, Task.isCancelled {
                cancelled = true
                stop = true
                return
            }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF:") {
                let rest = String(line.dropFirst("#EXTINF:".count))
                // Duration is the leading number; -1 means unknown.
                let duration = Int(Double(String(rest.prefix(while: { $0.isNumber || $0 == "." || $0 == "-" }))) ?? -1)
                let attrs = rest.prefix(upTo: rest.lastIndex(of: ",") ?? rest.endIndex)
                let displayName: String
                if let comma = rest.lastIndex(of: ",") {
                    displayName = String(rest[rest.index(after: comma)...])
                        .trimmingCharacters(in: .whitespaces)
                } else {
                    // No comma: the whole rest is the display name.
                    displayName = rest.trimmingCharacters(in: .whitespaces)
                }
                // One String copy of the attribute block, shared
                // by every attribute() call below: each call used
                // to copy it again (five copies per entry).
                let attrsString = String(attrs)
                let rawTitle = attribute(attrsString, named: "tvg-name") ?? displayName
                let yearAttr = Int(attribute(attrsString, named: "year") ?? "") ?? 0
                let yearInName = yearFromTrailingParentheses(rawTitle)
                let title = stripTrailingYear(rawTitle)
                let group = attribute(attrsString, named: "group-title") ?? "Movies"
                let genres: [String]
                if let cached = genresByGroup[group] {
                    genres = cached
                } else {
                    let mapped = VodFilmGenres.genres(forGroup: group)
                    genresByGroup[group] = mapped
                    genres = mapped
                }
                pending = Pending(
                    title: title,
                    year: yearAttr != 0 ? yearAttr : yearInName,
                    group: group,
                    genres: genres,
                    durationSec: duration > 0 ? duration : 0,
                    posterURL: attribute(attrsString, named: "tvg-logo") ?? "",
                    userAgent: attribute(attrsString, named: "http-user-agent") ?? "",
                    referer: attribute(attrsString, named: "http-referrer") ?? ""
                )
            } else if line.hasPrefix("#EXTVLCOPT:"), var p = pending {
                let opt = String(line.dropFirst("#EXTVLCOPT:".count))
                if opt.hasPrefix("http-user-agent=") {
                    p.userAgent = String(opt.dropFirst("http-user-agent=".count))
                } else if opt.hasPrefix("http-referrer=") {
                    p.referer = String(opt.dropFirst("http-referrer=".count))
                }
                pending = p
            } else if !line.isEmpty, !line.hasPrefix("#"), let p = pending {
                let fileURL = line
                // No playable video file: never shown as playable.
                // In a `both` playlist, .m3u8 is a live channel, not a film.
                // Xtream exception (PlaylistEntryClassifier): a
                // /movie/ URL is VOD whatever its extension —
                // .m3u8, .ts, or none — in either playlist kind.
                // In a pure `vod` playlist an extensionless /
                // unknown-format URL also counts (format "other"):
                // the playlist declares itself VOD, so an entry
                // with no recognised extension is a film file the
                // panel serves by content type, not a channel.
                let entryFormat = VodFilmCoding.format(of: fileURL)
                let isAcceptedFilm = PlaylistEntryClassifier.isXtreamMovie(urlString: fileURL)
                    || (VodFilmCoding.isVideoFile(fileURL) && !(excludeHls && entryFormat == "m3u8"))
                    || (!excludeHls && entryFormat == "other")
                if !p.title.isEmpty, isAcceptedFilm {
                    let format = VodFilmCoding.format(of: fileURL)
                    let source = VodFilmSource(
                        url: fileURL, format: format, playlistSlug: input.slug,
                        posterURL: p.posterURL, durationSec: p.durationSec,
                        userAgent: p.userAgent, referer: p.referer,
                        authorization: authorization)
                    let key = mergeKey(title: p.title, year: p.year)
                    if let existingIndex = indexByKey[key] {
                        // Same title again: another source, not a new
                        // film. The same URL is not added twice, even
                        // from a different playlist — duplicate URLs
                        // would break the sources list's identity.
                        if !out[existingIndex].sources.contains(where: { $0.url == source.url }) {
                            out[existingIndex].sources.append(source)
                            out[existingIndex].sources.sort { $0.rank < $1.rank }
                            let best = out[existingIndex].sources[0]
                            out[existingIndex].fileURL = best.url
                            out[existingIndex].format = best.format
                            out[existingIndex].posterURL = best.posterURL.isEmpty
                                ? out[existingIndex].posterURL : best.posterURL
                            out[existingIndex].userAgent = best.userAgent
                            out[existingIndex].referer = best.referer
                            if out[existingIndex].durationSec == 0 {
                                out[existingIndex].durationSec = best.durationSec
                            }
                        }
                    } else {
                        indexByKey[key] = out.count
                        out.append(ParsedFilm(
                            key: key,
                            title: p.title,
                            year: p.year,
                            group: p.group,
                            genres: p.genres,
                            durationSec: p.durationSec,
                            posterURL: p.posterURL,
                            fileURL: fileURL,
                            userAgent: p.userAgent,
                            referer: p.referer,
                            format: format,
                            sources: [source]
                        ))
                    }
                }
                pending = nil
            }
        }
        if cancelled {
            throw CancellationError()
        }
        // Encode each film's sources once, here in the detached
        // parse, so the store never encodes them again per
        // inserted row on the main thread (see sourcesJSON).
        for i in out.indices {
            out[i].sourcesJSON = VodFilmCoding.encode(out[i].sources)
        }
        return out
    }

    // MARK: - Merge key

    /// Groups duplicate listings of the same film: title + year.
    /// A season/episode marker in the title is part of the key, so
    /// two episodes of one show with the same show title and year
    /// are not merged into one card.
    static func mergeKey(title: String, year: Int) -> String {
        let lower = title.lowercased()
        // "s01e01" — plain scan, not a regex: this runs once per
        // film, and the regex match per film added up on a large
        // VOD playlist. Mirrors s\d{1,2}e\d{1,2}: 1–2 ASCII digits
        // each side, with the regex's backtracking — "s123e01"
        // matches nothing, because s\d{1,2} can take "12" or "1"
        // and neither is followed by "e".
        let episode = episodeMarker(in: lower).map { "|" + $0 } ?? ""
        return "vod|\(lower)|\(year)\(episode)"
    }

    /// The first "s01e01"-style marker in `lower`, or nil.
    /// Internal, not private: FilmDedupe's grouping key needs
    /// the same marker mergeKey uses.
    static func episodeMarker(in lower: String) -> String? {
        var i = lower.startIndex
        while i < lower.endIndex {
            if lower[i] == "s" {
                var j = lower.index(after: i)
                var seasonDigits = 0
                while j < lower.endIndex, isASCIIDigit(lower[j]), seasonDigits < 2 {
                    j = lower.index(after: j)
                    seasonDigits += 1
                }
                if seasonDigits >= 1, j < lower.endIndex, lower[j] == "e" {
                    var k = lower.index(after: j)
                    var episodeDigits = 0
                    while k < lower.endIndex, isASCIIDigit(lower[k]), episodeDigits < 2 {
                        k = lower.index(after: k)
                        episodeDigits += 1
                    }
                    if episodeDigits >= 1 {
                        return String(lower[i..<k])
                    }
                }
            }
            i = lower.index(after: i)
        }
        return nil
    }

    /// The episode label for DISPLAY: the first season/episode
    /// marker in `title`, in canonical "S01 E04" form, or nil.
    /// Unlike episodeMarker above — which feeds mergeKey, so
    /// its answers are frozen by every stored key — this also
    /// recognises the SPACED form panels actually write
    /// ("S01 E04", the form throughout Eric's catalog, where
    /// episodeMarker's contiguous scan finds nothing). Display
    /// only: FilmCard's meta line shows it, because an
    /// episode's distinguisher sits at the END of its title —
    /// exactly what the card's two-line title truncates away
    /// for a long show name ("A Pillow Case of Mystery
    /// (2006) S01 E01" and its siblings rendered as five
    /// identical cards, Dec 8). Identity never reads this.
    static func episodeLabel(in title: String) -> String? {
        let lower = title.lowercased()
        var i = lower.startIndex
        while i < lower.endIndex {
            if lower[i] == "s" {
                var j = lower.index(after: i)
                var seasonDigits = 0
                while j < lower.endIndex, isASCIIDigit(lower[j]), seasonDigits < 2 {
                    j = lower.index(after: j)
                    seasonDigits += 1
                }
                if seasonDigits >= 1 {
                    // The spaced form allows one space between
                    // the season digits and the "e".
                    var k = j
                    if k < lower.endIndex, lower[k] == " " {
                        k = lower.index(after: k)
                    }
                    if k < lower.endIndex, lower[k] == "e" {
                        var m = lower.index(after: k)
                        var episodeDigits = 0
                        while m < lower.endIndex, isASCIIDigit(lower[m]), episodeDigits < 2 {
                            m = lower.index(after: m)
                            episodeDigits += 1
                        }
                        if episodeDigits >= 1 {
                            let season = lower[lower.index(after: i)..<j]
                            let episode = lower[lower.index(after: k)..<m]
                            return "s\(season) e\(episode)".uppercased()
                        }
                    }
                }
            }
            i = lower.index(after: i)
        }
        return nil
    }

    /// An ASCII digit ("0"–"9"). Character has no isASCIIDigit,
    /// and `isNumber` is wider than the regex \\d this replaces.
    private static func isASCIIDigit(_ ch: Character) -> Bool {
        ("0"..."9").contains(ch)
    }

    // MARK: - Attribute / title helpers

    /// Value of `name="…"` in an #EXTINF attribute block, or nil.
    private static func attribute(_ line: String, named name: String) -> String? {
        let needle = name + "=\""
        guard let start = line.range(of: needle) else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    /// Year from a trailing "(YYYY)" in the title, else 0.
    /// Plain scan, not a regex (see mergeKey): the last six
    /// characters must be "(" + four ASCII digits + ")".
    private static func yearFromTrailingParentheses(_ title: String) -> Int {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 6,
              trimmed.hasSuffix(")"),
              let start = trimmed.index(trimmed.endIndex, offsetBy: -6, limitedBy: trimmed.startIndex),
              trimmed[start] == "("
        else { return 0 }
        let digits = trimmed[trimmed.index(after: start)..<trimmed.index(before: trimmed.endIndex)]
        guard digits.count == 4, digits.allSatisfy(isASCIIDigit) else { return 0 }
        return Int(String(digits)) ?? 0
    }

    /// Title with a trailing "(YYYY)" stripped, as in the web app.
    /// Plain scan: drop the trailing "(YYYY)" and the whitespace
    /// before it, as the old regex `\s*\(\d{4}\)\s*$` did.
    private static func stripTrailingYear(_ title: String) -> String {
        guard yearFromTrailingParentheses(title) != 0 else {
            return title.trimmingCharacters(in: .whitespaces)
        }
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        let start = trimmed.index(trimmed.endIndex, offsetBy: -6)
        return String(trimmed[..<start]).trimmingCharacters(in: .whitespaces)
    }
}
