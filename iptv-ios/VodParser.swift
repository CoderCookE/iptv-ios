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
    struct ParsedFilm {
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
    }

    /// Parse playlist text into films. Returns an empty array (never
    /// throws) when the text has no usable entries.
    /// `excludeHls` is for a `both` playlist (see PlaylistKind):
    /// .m3u8 entries are live channels there, never films — a VOD
    /// HLS file belongs in a pure `vod` playlist, where it is still
    /// parsed as a film source.
    static func parse(text: String, playlist: UserPlaylist, excludeHls: Bool = false) -> [ParsedFilm] {
        // The playlist's Authorization header value, if it has auth
        // saved — attached to every source, so the local proxy sends
        // it when fetching that film's file.
        let authorization = KeychainHelper.authorizationHeader(for: playlist) ?? ""
        var out: [ParsedFilm] = []
        var indexByKey: [String: Int] = [:]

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

        for rawLine in text.components(separatedBy: .newlines) {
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
                let rawTitle = attribute(String(attrs), named: "tvg-name") ?? displayName
                let yearAttr = Int(attribute(String(attrs), named: "year") ?? "") ?? 0
                let yearInName = yearFromTrailingParentheses(rawTitle)
                let title = stripTrailingYear(rawTitle)
                let group = attribute(String(attrs), named: "group-title") ?? "Movies"
                pending = Pending(
                    title: title,
                    year: yearAttr != 0 ? yearAttr : yearInName,
                    group: group,
                    genres: VodFilmGenres.genres(forGroup: group),
                    durationSec: duration > 0 ? duration : 0,
                    posterURL: attribute(String(attrs), named: "tvg-logo") ?? "",
                    userAgent: attribute(String(attrs), named: "http-user-agent") ?? "",
                    referer: attribute(String(attrs), named: "http-referrer") ?? ""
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
                if !p.title.isEmpty, VodFilmCoding.isVideoFile(fileURL),
                   !(excludeHls && VodFilmCoding.format(of: fileURL) == "m3u8") {
                    let format = VodFilmCoding.format(of: fileURL)
                    let source = VodFilmSource(
                        url: fileURL, format: format, playlistSlug: playlist.slug,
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
        return out
    }

    // MARK: - Merge key

    /// Groups duplicate listings of the same film: title + year.
    /// A season/episode marker in the title is part of the key, so
    /// two episodes of one show with the same show title and year
    /// are not merged into one card.
    static func mergeKey(title: String, year: Int) -> String {
        let lower = title.lowercased()
        let episode: String
        if let range = lower.range(of: "s\\d{1,2}e\\d{1,2}", options: .regularExpression) {
            episode = "|" + String(lower[range])
        } else {
            episode = ""
        }
        return "vod|\(lower)|\(year)\(episode)"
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
    private static func yearFromTrailingParentheses(_ title: String) -> Int {
        guard let range = title.range(of: "\\(\\d{4}\\)\\s*$", options: .regularExpression),
              let inner = title[range].range(of: "\\d{4}", options: .regularExpression)
        else { return 0 }
        return Int(title[range][inner]) ?? 0
    }

    /// Title with a trailing "(YYYY)" stripped, as in the web app.
    private static func stripTrailingYear(_ title: String) -> String {
        guard let range = title.range(of: "\\s*\\(\\d{4}\\)\\s*$", options: .regularExpression) else {
            return title.trimmingCharacters(in: .whitespaces)
        }
        return String(title[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
    }
}
