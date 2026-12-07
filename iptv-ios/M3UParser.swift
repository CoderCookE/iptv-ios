// M3UParser.swift
//
// Parses a user's M3U / #EXTM3U playlist into GuideChannel records —
// Checkpoint 2.
//
// Mirrors the web app's server-side parseGuidePlaylist
// (server/src/actions.ts in CoderCookE/iptv), including the quirks that
// used to hide channels in the web Guide:
//
// - A playlist's own country wins over the tvg-id suffix: TDTChannels'
//   tvg-ids end in ".TV" (a brand suffix, not Tuvalu), and trusting the
//   suffix filed every Spanish channel under a bogus "tv" country.
// - A group label that is a country name ("United States", "USA", "Spain")
//   resolves to that country, so playlists that put a country where
//   others put a category still show their channels.
// - Bare numeric tvg-ids (e.g. m3u.cl Adult) carry no country at all,
//   so the playlist's own country fallback is what keeps them visible.
// - Adult labels (XXX / NSFW / Adult / …) are normalized to "Adult".
// - #EXTVLCOPT http-referrer / http-user-agent lines, and the same
//   attributes inline on the #EXTINF line, are kept per channel so
//   header-gated streams can be played through the local proxy in
//   Checkpoint 3.
//
// One deliberate difference from the web app: the web app merges
// several origins (stream URLs) for the same channel into one entry.
// Here that merge happens too, from Checkpoint 3: a channel seen
// again under the same merge key (playlist + tvg-id, else name)
// adds its URL as another origin instead of being dropped.

import Foundation

enum M3UParser {

    /// One parsed channel, ready to store as a GuideChannel.
    /// `origins` holds every stream URL seen for this channel, in
    /// playlist order — the first is the primary, the rest are the
    /// fall-through origins the player tries in Checkpoint 3.
    /// Sendable: a refresh parses off the main thread (see
    /// PlaylistLoader) and the parsed list crosses back.
    struct ParsedChannel: Sendable {
        var key: String
        var name: String
        var rawName: String
        var tvgId: String
        var logoURL: String
        var categories: [String]
        var country: String
        var quality: String
        var streamURL: String
        var referer: String
        var userAgent: String
        var origins: [StreamOrigin]
        /// `origins`, JSON-encoded once at the end of the parse
        /// (off the main thread, in the detached parse task).
        /// The diff compares this string against the stored
        /// row's originsJSON instead of decoding the row's JSON
        /// per stored channel — that decode, once per row per
        /// refresh on the main actor, was a second copy of the
        /// Guide's per-render decode cost (see hasPlayableOrigin).
        var originsJSON: String = ""
    }

    /// Parse playlist text into channels. Returns an empty array (never
    /// throws) when the text has no usable entries.
    /// `liveOnly` is for a `both` playlist (see PlaylistKind): only
    /// entries that are NOT films are kept as channels — a direct
    /// video file in a `both` playlist is a film, never a channel.
    static func parse(text: String, playlist: UserPlaylist, liveOnly: Bool = false) -> [ParsedChannel] {
        (try? parse(text: text, input: PlaylistParseInput(playlist: playlist), liveOnly: liveOnly)) ?? []
    }

    /// Parse playlist text into channels, from a snapshot of the
    /// playlist (see PlaylistParseInput) instead of the @Model row,
    /// so a refresh can parse off the main thread. There is no
    /// entry cap: a playlist of any size parses in full — the
    /// refresh streams it in chunks instead (see PlaylistLoader),
    /// so a large playlist loads progressively rather than
    /// stopping with an error.
    static func parse(text: String, input: PlaylistParseInput, liveOnly: Bool = false) throws -> [ParsedChannel] {
        // The playlist's Authorization header value, if it has auth
        // saved — attached to every origin, so the local proxy sends
        // it when fetching that channel's streams and segments.
        let authorization = input.authorization
        var out: [ParsedChannel] = []
        var indexByKey: [String: Int] = [:]
        // Per-group results, memoized for this parse: categories
        // and the group-derived country are pure functions of the
        // group label (plus the playlist's own category/country,
        // constant for the whole parse), and a playlist's entries
        // overwhelmingly repeat a small set of group labels — the
        // old code re-split, re-trimmed, re-lowercased and
        // re-deduplicated the group for every single entry. The
        // tvg-id suffix part of country resolution is per-entry
        // and stays per-entry (see countryFromTvgId).
        var groupCache: [String: (categories: [String], groupCountry: String?)] = [:]
        let playlistCountryCode = input.country
            .trimmingCharacters(in: .whitespaces).lowercased()

        struct Pending {
            var name: String
            var rawName: String
            var tvgId: String
            var logoURL: String
            var group: String
            var quality: String
            var referer: String
            var userAgent: String
        }
        var pending: Pending?
        var pendingGroup = ""
        // A cancelled parse must actually stop: the refresh used
        // to run this in a detached task with no cancellation
        // check, so a refresh cancelled mid-parse kept burning a
        // full core to completion for nothing — and every
        // re-trigger started another one alongside it. Check
        // every 256 lines and stop promptly instead.
        var linesSeen = 0
        var cancelled = false

        // enumerateLines, not components(separatedBy: .newlines):
        // a 30,000-entry playlist is ~60,000 lines, and the
        // components array held every line at once before parsing
        // even started.
        text.enumerateLines { rawLine, stop in
            linesSeen += 1
            if linesSeen % 256 == 0, Task.isCancelled {
                cancelled = true
                stop = true
                return
            }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF:") {
                // Display name is everything after the last comma; an
                // #EXTINF line with no comma has no display name.
                let rawName: String
                if let comma = line.lastIndex(of: ",") {
                    rawName = String(line[line.index(after: comma)...])
                        .trimmingCharacters(in: .whitespaces)
                } else {
                    rawName = ""
                }
                let tvgId = attribute(line, named: "tvg-id") ?? ""
                let logoURL = attribute(line, named: "tvg-logo") ?? ""
                let group = attribute(line, named: "group-title") ?? pendingGroup
                pending = Pending(
                    name: cleanName(rawName),
                    rawName: rawName,
                    tvgId: tvgId,
                    logoURL: logoURL,
                    group: group,
                    quality: qualitySuffix(rawName),
                    referer: attribute(line, named: "http-referrer") ?? "",
                    userAgent: attribute(line, named: "http-user-agent") ?? ""
                )
                pendingGroup = ""
            } else if line.hasPrefix("#EXTGRP:") {
                pendingGroup = String(line.dropFirst("#EXTGRP:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("#EXTVLCOPT:"), var p = pending {
                let opt = String(line.dropFirst("#EXTVLCOPT:".count))
                if opt.hasPrefix("http-user-agent=") {
                    p.userAgent = String(opt.dropFirst("http-user-agent=".count))
                } else if opt.hasPrefix("http-referrer=") {
                    p.referer = String(opt.dropFirst("http-referrer=".count))
                }
                pending = p
            } else if !line.isEmpty, !line.hasPrefix("#"), let p = pending {
                let streamURL = line
                // A `both` playlist splits here: direct video files
                // are films (see PlaylistEntryClassifier), never
                // channels — they are parsed by VodParser instead.
                if liveOnly, PlaylistEntryClassifier.isFilm(urlString: streamURL) {
                    pending = nil
                    return
                }
                let groupInfo: (categories: [String], groupCountry: String?)
                if let cached = groupCache[p.group] {
                    groupInfo = cached
                } else {
                    let computed = (
                        categories: categories(forGroup: p.group, playlistCategory: input.category),
                        groupCountry: countryFromGroup(p.group)
                    )
                    groupCache[p.group] = computed
                    groupInfo = computed
                }
                let categories = groupInfo.categories
                let country = !playlistCountryCode.isEmpty
                    ? playlistCountryCode
                    : (groupInfo.groupCountry ?? countryFromTvgId(p.tvgId))
                let key = ChannelMerge.key(playlistSlug: input.slug, tvgId: p.tvgId, name: p.name)
                if !p.name.isEmpty {
                    let origin = StreamOrigin(url: streamURL, referer: p.referer, userAgent: p.userAgent, authorization: authorization)
                    if let existingIndex = indexByKey[key] {
                        // Same channel again: another origin, not a
                        // new channel. Identical URLs are not added twice.
                        if !out[existingIndex].origins.contains(origin) {
                            out[existingIndex].origins.append(origin)
                        }
                    } else {
                        indexByKey[key] = out.count
                        out.append(ParsedChannel(
                            key: key,
                            name: p.name,
                            rawName: p.rawName,
                            tvgId: p.tvgId,
                            logoURL: p.logoURL,
                            categories: categories,
                            country: country,
                            quality: p.quality,
                            streamURL: streamURL,
                            referer: p.referer,
                            userAgent: p.userAgent,
                            origins: [origin]
                        ))
                    }
                }
                pending = nil
            }
        }
        if cancelled {
            throw CancellationError()
        }
        // Encode each entry's origins once, here in the detached
        // parse, so the diff and the store never encode or decode
        // them again on the main thread (see originsJSON).
        for i in out.indices {
            out[i].originsJSON = StreamOriginCoding.encode(out[i].origins)
        }
        return out
    }

    // MARK: - Attribute helpers

    /// Value of `name="…"` in an #EXTINF line, or nil when absent.
    private static func attribute(_ line: String, named name: String) -> String? {
        let needle = name + "=\""
        guard let start = line.range(of: needle) else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    /// "1080p" / "720p" in the display name, else "".
    /// Plain scan, not a regex: this runs once per entry, and a
    /// regex compile + match per entry was a visible share of a
    /// large playlist's parse time.
    private static func qualitySuffix(_ rawName: String) -> String {
        guard let range = qualitySuffixRange(in: rawName) else { return "" }
        // "(1080p)" without the parentheses.
        return String(rawName[rawName.index(after: range.lowerBound)..<rawName.index(before: range.upperBound)])
    }

    /// An ASCII digit ("0"–"9"). Character has no isASCIIDigit,
    /// and `isNumber` is wider than the regex \d this replaces.
    private static func isASCIIDigit(_ ch: Character) -> Bool {
        ("0"..."9").contains(ch)
    }

    /// Range of "(NNNNp)" in `name` — 3–4 ASCII digits + "p" in
    /// parentheses — or nil. Shared by qualitySuffix and
    /// cleanName so the two agree on what counts as a suffix.
    private static func qualitySuffixRange(in name: String) -> Range<String.Index>? {
        var searchFrom = name.startIndex
        while let open = name[searchFrom...].firstIndex(of: "(") {
            var end = name.index(after: open)
            var digits = 0
            while end < name.endIndex, isASCIIDigit(name[end]), digits < 4 {
                end = name.index(after: end)
                digits += 1
            }
            if (3...4).contains(digits),
               end < name.endIndex, name[end] == "p" {
                let close = name.index(after: end)
                if close < name.endIndex, name[close] == ")" {
                    return open..<name.index(after: close)
                }
            }
            searchFrom = name.index(after: open)
        }
        return nil
    }

    /// Display name with the quality suffix and "[…]" tags stripped,
    /// matching the web app's cleanName. Plain scan, not regexes:
    /// same reason as qualitySuffix — once per entry, tens of
    /// thousands of entries.
    private static func cleanName(_ rawName: String) -> String {
        var out = ""
        out.reserveCapacity(rawName.count)
        var i = rawName.startIndex
        while i < rawName.endIndex {
            if rawName[i] == "(", let range = qualitySuffixRange(in: rawName, from: i) {
                // A "(1080p)" suffix becomes one space, as the
                // old regex replacement did.
                out.append(" ")
                i = range.upperBound
            } else if rawName[i] == "[" {
                // A "[…]" tag becomes one space; with no closing
                // bracket it is not a tag and stays as-is.
                if let close = rawName[i...].firstIndex(of: "]") {
                    out.append(" ")
                    i = rawName.index(after: close)
                } else {
                    out.append(rawName[i])
                    i = rawName.index(after: i)
                }
            } else {
                out.append(rawName[i])
                i = rawName.index(after: i)
            }
        }
        return out
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// qualitySuffixRange starting at `from` (which must be "("),
    /// or nil when the text there is not "(NNNNp)".
    private static func qualitySuffixRange(in name: String, from: String.Index) -> Range<String.Index>? {
        var end = name.index(after: from)
        var digits = 0
        while end < name.endIndex, isASCIIDigit(name[end]), digits < 4 {
            end = name.index(after: end)
            digits += 1
        }
        guard (3...4).contains(digits),
              end < name.endIndex, name[end] == "p" else { return nil }
        let close = name.index(after: end)
        guard close < name.endIndex, name[close] == ")" else { return nil }
        return from..<name.index(after: close)
    }

    // MARK: - Category / country resolution

    private static let adultLabels: Set<String> = [
        "xxx", "nsfw", "adult", "porn", "porno", "erotic", "18+", "x-rated", "adults only",
    ]

    private static func categories(forGroup group: String, playlistCategory: String) -> [String] {
        var cats = group
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { adultLabels.contains($0.lowercased()) ? "Adult" : $0 }
        if !playlistCategory.isEmpty, !cats.contains(playlistCategory) {
            cats.append(playlistCategory)
        }
        // De-duplicate, preserving order.
        var seen = Set<String>()
        cats = cats.filter { seen.insert($0).inserted }
        return cats.isEmpty ? ["Uncategorised"] : cats
    }

    /// Country names (lowercased) → two-letter code, matching the web
    /// app's country filter. "uk" (not "gb") matches iptv-org's code.
    private static let countryNames: [String: String] = [
        "united states": "us", "usa": "us", "us": "us", "america": "us",
        "united kingdom": "uk", "uk": "uk", "great britain": "uk", "england": "uk",
        "spain": "es", "españa": "es", "espana": "es",
        "canada": "ca", "australia": "au", "germany": "de", "deutschland": "de",
        "france": "fr", "italy": "it", "italia": "it", "portugal": "pt",
        "netherlands": "nl", "holland": "nl", "mexico": "mx", "brazil": "br",
        "brasil": "br", "argentina": "ar", "japan": "jp", "china": "cn",
        "india": "in", "russia": "ru", "poland": "pl", "turkey": "tr",
        "greece": "gr", "sweden": "se", "norway": "no", "denmark": "dk",
        "finland": "fi", "ireland": "ie", "belgium": "be", "switzerland": "ch",
        "austria": "at", "ukraine": "ua", "romania": "ro", "chile": "cl",
        "colombia": "co", "peru": "pe", "venezuela": "ve", "ecuador": "ec",
        "uruguay": "uy", "paraguay": "py", "bolivia": "bo", "costa rica": "cr",
        "panama": "pa", "cuba": "cu", "puerto rico": "pr",
        "dominican republic": "do", "philippines": "ph", "indonesia": "id",
        "vietnam": "vn", "thailand": "th", "malaysia": "my", "singapore": "sg",
        "south korea": "kr", "korea": "kr", "taiwan": "tw", "hong kong": "hk",
        "new zealand": "nz", "south africa": "za", "egypt": "eg",
        "morocco": "ma", "israel": "il", "saudi arabia": "sa",
        "united arab emirates": "ae", "uae": "ae",
    ]

    /// Country named by the group label's segments ("United
    /// States", "Spain", …), or nil when the label names none.
    /// Split out of the old resolveCountry so the parse can
    /// memoize it per group label (see groupCache in parse): the
    /// resolution order is unchanged — the playlist's own country
    /// wins, then this, then the tvg-id suffix.
    private static func countryFromGroup(_ group: String) -> String? {
        for segment in group.split(whereSeparator: { ";|,".contains($0) }) {
            let name = segment.trimmingCharacters(in: .whitespaces).lowercased()
            if let code = countryNames[name] { return code }
        }
        return nil
    }

    /// Country from a tvg-id's two-letter suffix — except ".tv",
    /// which is a brand suffix (TDTChannels), not Tuvalu.
    private static func countryFromTvgId(_ tvgId: String) -> String {
        let baseId = tvgId.split(separator: "@").first.map(String.init) ?? ""
        if let dot = baseId.lastIndex(of: ".") {
            let suffix = baseId[baseId.index(after: dot)...].lowercased()
            if suffix.count == 2, suffix != "tv" { return suffix }
        }
        return ""
    }
}
