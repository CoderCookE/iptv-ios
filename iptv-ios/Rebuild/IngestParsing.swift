// IngestParsing.swift
//
// The pure parsing layer of v2 ingest — Milestone 2 of the
// rebuild (docs/REBUILD.md B.7): M3U / Xtream playlist text
// in, Sendable parsed values out. No SwiftData, no store, no
// executor concerns of its own: the IngestService (see
// IngestService.swift) owns the store side and calls these
// parsers from its own off-main task.
//
// The behaviour is v1's, ported — M3UParser, VodParser,
// PlaylistEntryClassifier, FilmProjection.kind,
// VodFilmGenres, VodFilmCoding and ChannelMerge were correct
// (Part A.6: the data semantics carry over verbatim), and the
// quirks documented in those files (the playlist's own
// country wins over the tvg-id suffix, Adult label
// normalisation, the episode marker in the merge key, the
// spaced-marker kind signal) are preserved with their
// reasoning. Two deliberate breaks from the v1 shapes, both
// from Part B:
//
//   - NO authorization anywhere. v1's parsers attached the
//     playlist's Authorization header value to every parsed
//     source/origin, and it was then persisted into the
//     catalog rows (lesson L7). v2 parsed values carry no
//     credential material at all; auth resolves at play time
//     from PlaylistV2 + Keychain (B.8.2).
//   - NO JSON. v1's parsers JSON-encoded each entry's
//     sources/origins into the parsed value (sourcesJSON /
//     originsJSON) because the store kept them as blobs.
//     v2 stores records (FilmSourceV2 / ChannelOriginV2), so
//     a parsed value simply holds its source/origin values,
//     and the diff compares values, never serialised text
//     (B.8.1, B.8.8).

import Foundation

// MARK: - Parse input

/// The playlist fields a parse needs, as a plain value —
/// v1's PlaylistParseInput minus the authorization (see the
/// header). The @Model row never crosses into the parse.
struct IngestPlaylistInput: Sendable {
    var slug: String
    var kind: PlaylistKind
    var country: String
    var category: String

    init(slug: String, kind: PlaylistKind, country: String = "", category: String = "") {
        self.slug = slug
        self.kind = kind
        self.country = country
        self.category = category
    }

    init(playlist: PlaylistV2) {
        self.slug = playlist.slug
        self.kind = playlist.kind
        self.country = playlist.country
        self.category = playlist.category
    }
}

// MARK: - Entry classification (v1: PlaylistEntryClassifier)

/// Splits one playlist's entries between the Guide and On
/// Demand when the playlist's kind is `both` (see
/// PlaylistKind). The split is by URL, not by guessing from
/// the name or group:
/// - a direct video file (mp4, m4v, mov, webm, ogv, mkv,
///   mpg, mpeg, avi) is a film;
/// - an Xtream VOD URL (a /movie/ path — see isXtreamMovie)
///   is a film WHATEVER its extension, including .m3u8, .ts
///   and no extension at all: on an Xtream panel /movie/ is
///   unambiguously video on demand, never a live channel;
/// - anything else — an HLS .m3u8 playlist, a stream URL
///   with no file extension, any other URL — is a live
///   channel.
/// That means in a `both` playlist a NON-Xtream .m3u8 entry
/// is ALWAYS a live channel, even if it points at a VOD HLS
/// file: a VOD HLS file belongs in a pure `vod` playlist,
/// where the film parser still treats .m3u8 as a film
/// source. A live entry never appears as a film and a film
/// never appears as a channel.
enum EntryClassifierV2 {
    static func isFilm(urlString: String) -> Bool {
        if isXtreamMovie(urlString: urlString) { return true }
        return FilmFormatV2.isVideoFile(urlString) && FilmFormatV2.format(of: urlString) != "m3u8"
    }

    /// True for an Xtream-panel VOD URL: its path contains a
    /// `movie` component (…/movie/<user>/<pass>/<id>[.ext],
    /// the shape Xtream's get.php emits for films). Live
    /// Xtream URLs have no /movie/ component (…/<user>/<pass>/
    /// <id> or …/live/…), so this never reclassifies a live
    /// stream.
    static func isXtreamMovie(urlString: String) -> Bool {
        guard let path = URL(string: urlString)?.path else { return false }
        return path.split(separator: "/").contains { $0.lowercased() == "movie" }
    }

    /// True for an Xtream-panel SERIES URL: its path contains
    /// a `series` component (…/series/<user>/<pass>/<id>[.ext],
    /// the shape Xtream's get.php emits for episodes). The
    /// kind classifier's strongest signal (see FilmKindV2):
    /// a panel states outright that the entry is an episode,
    /// whatever its title or group says.
    static func isXtreamSeries(urlString: String) -> Bool {
        guard let path = URL(string: urlString)?.path else { return false }
        return path.split(separator: "/").contains { $0.lowercased() == "series" }
    }
}

// MARK: - Formats, ranks, routing (v1: VodFilmCoding, VodFilmSource.rank, PlaybackRouting)

/// File-format facts for film source URLs.
enum FilmFormatV2 {
    /// Format of a file URL, from its extension (query
    /// string stripped): the lowercased extension, or
    /// "other" when there is none.
    static func format(of urlString: String) -> String {
        let path = urlString.split(separator: "?").first.map(String.init) ?? urlString
        let ext = URL(string: path)?.pathExtension.lowercased() ?? ""
        return ext.isEmpty ? "other" : ext
    }

    /// Whether a URL looks like a playable video file at all.
    static func isVideoFile(_ urlString: String) -> Bool {
        ["mp4", "m4v", "mov", "webm", "ogv", "mkv", "m3u8", "mpg", "mpeg", "avi"]
            .contains(format(of: urlString))
    }

    /// Rank for picking a film's primary source (v1's
    /// VodFilmSource.rank): MP4 first, then HLS, then other
    /// native files, then WEBM, then OGV, then MKV, then
    /// anything else. Lower plays first; the best-ranked
    /// source is the film's primary.
    static func rank(ofFormat format: String) -> Int {
        switch format {
        case "mp4": return 0
        case "m3u8": return 1
        case "mov", "m4v": return 2
        case "webm": return 3
        case "ogv": return 4
        case "mkv": return 5
        default: return 6
        }
    }
}

/// The format → engine routing verdict, stored on each
/// FilmSourceV2 at ingest as `engineRaw` (B.1) so
/// playability per source is a scalar read. The table is
/// v1's PlaybackRouting, unchanged (B.5: playback is not
/// redesigned): AVPlayer for the native formats, the VLC
/// player for the formats it can't decode, an extensionless
/// Xtream /movie/ URL to AVPlayer (the panel serves a file
/// AVPlayer resolves by content type), and anything else —
/// OGV, an unknown format, an extensionless non-Xtream URL —
/// to no player at all.
enum IngestRouting {
    static let avPlayerFormats: Set<String> = ["mp4", "m3u8", "mov", "m4v"]
    static let vlcFormats: Set<String> = ["mkv", "ts", "avi", "mpg", "mpeg", "webm"]

    /// "avPlayer", "vlc", or "" (no player in the app) —
    /// the raw values FilmSourceV2.engineRaw stores.
    static func engineRaw(format: String, url: String) -> String {
        if avPlayerFormats.contains(format) { return "avPlayer" }
        if vlcFormats.contains(format) { return "vlc" }
        if format == "other", EntryClassifierV2.isXtreamMovie(urlString: url) {
            return "avPlayer"
        }
        return ""
    }
}

// MARK: - Genres (v1: VodFilmGenres)

/// A film's genres come from TMDB when it has been enriched,
/// else from its playlist group label mapped here. Only a
/// group label that literally names a genre (or a plain
/// synonym of one, e.g. "Science Fiction" or
/// "Documentaries") maps to a genre — a generic group like
/// "Movies" or "Feature Films" maps to nothing, so no genre
/// is ever invented for a title. A film with no known genre
/// appears in All titles, just in no genre rail.
enum FilmGenresV2 {
    static let canonical: [String] = [
        "Action", "Adventure", "Animation", "Comedy", "Crime",
        "Documentary", "Drama", "Family", "Horror", "Romance",
        "Sci-Fi", "Thriller",
    ]

    /// Canonical name for a TMDB genre name, or nil when
    /// TMDB's genre is not one of the canonical twelve
    /// (e.g. Western, War, Music) — those titles simply get
    /// no rail from that genre.
    static func canonicalName(_ name: String) -> String? {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "science fiction", "sci fi", "scifi": return "Sci-Fi"
        case "documentaries": return "Documentary"
        case "cartoons", "cartoon": return "Animation"
        default:
            return canonical.first { $0.lowercased() == lower }
        }
    }

    /// Canonical names for a list of TMDB genre names, in
    /// canonical order, deduplicated.
    static func canonicalNames(_ names: [String]) -> [String] {
        let mapped = names.compactMap(canonicalName)
        return canonical.filter { mapped.contains($0) }
    }

    /// Genres for a playlist group label, in canonical
    /// order. A label naming several genres ("Action &
    /// Adventure") yields several; a generic label yields
    /// none.
    static func genres(forGroup group: String) -> [String] {
        let lower = group.lowercased()
        var found: [String] = []
        func has(_ words: String...) -> Bool {
            words.contains { lower.contains($0) }
        }
        if has("action") { found.append("Action") }
        if has("adventure") { found.append("Adventure") }
        if has("animation", "cartoon") { found.append("Animation") }
        if has("comedy") { found.append("Comedy") }
        if has("crime") { found.append("Crime") }
        if has("documentary", "documentaries") { found.append("Documentary") }
        if has("drama") { found.append("Drama") }
        if has("family", "kids", "children") { found.append("Family") }
        if has("horror") { found.append("Horror") }
        if has("romance") { found.append("Romance") }
        if has("sci-fi", "sci fi", "scifi", "science fiction") { found.append("Sci-Fi") }
        if has("thriller") { found.append("Thriller") }
        return canonical.filter { found.contains($0) }
    }
}

// MARK: - Kind classification (v1: FilmProjection.kind)

/// Movies vs TV, decided ONCE per film at ingest from the
/// strongest signal available and stored on FilmV2.kind —
/// every reader reads the stored value; there is no
/// unstamped state and no read-time fallback (B.8.11).
///
/// Precedence (A.6, verbatim):
/// 1. Source URL structure — an Xtream /series/ URL is an
///    episode, a /movie/ URL is a film; the panel states it
///    outright. (Series is checked first: a row whose
///    sources disagree is a series with a stray film URL far
///    more often than the reverse, and a series shelved
///    under Movies was the reported bug — its episodes
///    polluted the Movies tab and read as duplicate film
///    cards.)
/// 2. Playlist/category metadata — a group label naming
///    TV / series / shows / episodes / seasons.
/// 3. Title heuristics — an episode marker, contiguous
///    ("S01E04") or spaced ("S01 E04"). The old mediaKind
///    heuristic recognised only the contiguous form, which
///    is exactly how a series whose episodes use the spaced
///    form, in a genre-named group ("Adventure"), with
///    /series/ URLs nobody read, landed in Movies.
/// 4. Fallback: "movies". The named error direction: a
///    series carrying NONE of the signals above (plain
///    episode titles, a generic group, non-Xtream URLs) is
///    shelved as a film — visible and playable, just in the
///    wrong tab — rather than films leaking into TV on a
///    guessed marker.
enum FilmKindV2 {
    static func kind(title: String, group: String, sourceURLs: [String]) -> String {
        if sourceURLs.contains(where: { EntryClassifierV2.isXtreamSeries(urlString: $0) }) {
            return "tv"
        }
        if sourceURLs.contains(where: { EntryClassifierV2.isXtreamMovie(urlString: $0) }) {
            return "movies"
        }
        let loweredGroup = group.lowercased()
        if loweredGroup.contains("tv") || loweredGroup.contains("series")
            || loweredGroup.contains("show") || loweredGroup.contains("episode")
            || loweredGroup.contains("season") {
            return "tv"
        }
        // The marker scan mirrors the episode-label scan's
        // two forms (contiguous and single-spaced) as one
        // regex — classification runs at ingest, never per
        // render, so the regex cost is paid once per film.
        let loweredTitle = title.lowercased()
        if loweredTitle.range(of: "s\\d{1,2} ?e\\d{1,2}", options: .regularExpression) != nil {
            return "tv"
        }
        return "movies"
    }
}

// MARK: - Stored-field projections (v1: CatalogProjection)

/// The stored scalar fields the catalog filters, counts and
/// searches read (B.1) — computed here, once, at write time,
/// so no read path ever recomputes them (B.8.7).
enum IngestProjection {

    /// ["News", "Sports"] -> ";News;Sports;". Empty -> "".
    /// The leading/trailing delimiters are the exact-match
    /// mechanism: a value is present iff the padded string
    /// contains ";<value>;".
    static func paddedKeys(_ values: [String]) -> String {
        let cleaned = values.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        return ";" + cleaned.joined(separator: ";") + ";"
    }

    /// The needle for an exact-match test against a padded
    /// string.
    static func needle(_ value: String) -> String {
        ";" + value + ";"
    }

    /// Exact-match test against a padded key string.
    static func containsKey(_ padded: String, _ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return padded.contains(needle(value))
    }

    /// The values inside a padded key string, in stored
    /// order — the inverse of paddedKeys.
    static func keys(in padded: String) -> [String] {
        padded.split(separator: ";").map { String($0) }.filter { !$0.isEmpty }
    }

    /// A channel's tvg-id normalised as EPG channel ids are
    /// stored: any "@…" suffix stripped, so a guide's
    /// "ABC.us@SD" matches a channel whose tvg-id is
    /// "ABC.us" (v1: EpgParser.normalizeChannelId — the rule
    /// is spelled here so ingest never depends on the EPG
    /// layer; M8's ingest must use the same rule).
    static func tvgKey(tvgId: String) -> String {
        tvgId.split(separator: "@").first.map(String.init) ?? tvgId
    }

    /// Any source routes to a player in the app — the
    /// stored isPlayable roll-up over a film's sources,
    /// from their stored routing verdicts.
    static func filmIsPlayable(engineRaws: [String]) -> Bool {
        engineRaws.contains { !$0.isEmpty }
    }

    /// Every source is WEBM/OGV. A format label, not a
    /// playability verdict: WEBM routes to the VLC player,
    /// so a WEBM-only film is playable AND webm-only — this
    /// flag backs the Hide WEBM-only toggle and the card
    /// badge, nothing else.
    static func filmIsWebmOnly(formats: [String]) -> Bool {
        !formats.isEmpty && formats.allSatisfy { ["webm", "ogv"].contains($0) }
    }
}

// MARK: - Parsed values

/// One parsed film source, ready to store as a
/// FilmSourceV2 record.
struct ParsedFilmSourceV2: Sendable, Equatable {
    var url: String
    var format: String
    var sourceSlug: String
    var posterURL: String
    var durationSec: Int
    var userAgent: String
    var referer: String

    /// The v1 rank order (see FilmFormatV2.rank).
    var rank: Int { FilmFormatV2.rank(ofFormat: format) }
    /// PlaybackRouting's verdict for this source, stored
    /// on the record at ingest (see IngestRouting).
    var engineRaw: String { IngestRouting.engineRaw(format: format, url: url) }
}

/// One parsed film, ready to store as a FilmV2 plus its
/// FilmSourceV2 records. `sources` holds every file URL
/// seen for this title, best first — the first is the
/// primary, the rest are the fall-through sources the
/// player tries in order.
struct ParsedFilmV2: Sendable {
    var key: String
    var title: String
    var year: Int
    var group: String
    /// Canonical genres from the playlist group label, if
    /// the label names any (see FilmGenresV2). A generic
    /// group like "Movies" yields none — no genre is
    /// invented.
    var genres: [String]
    var durationSec: Int
    var posterURL: String
    var sources: [ParsedFilmSourceV2]
}

/// One parsed channel origin: a stream URL plus the
/// headers its host demands (from the playlist's
/// #EXTVLCOPT lines / #EXTINF attributes). No authorization
/// — see the file header.
struct ParsedOriginV2: Sendable, Equatable {
    var url: String
    var referer: String
    var userAgent: String
}

/// One parsed channel, ready to store as a ChannelV2 plus
/// its ChannelOriginV2 records. `origins` holds every
/// stream URL seen for this channel, in playlist order —
/// the first is the primary, the rest are the fall-through
/// origins the player tries in order.
struct ParsedChannelV2: Sendable {
    var key: String
    var name: String
    var rawName: String
    var tvgId: String
    var logoURL: String
    var categories: [String]
    var country: String
    var quality: String
    var origins: [ParsedOriginV2]

    /// The rank-0 origin's fields, denormalised onto the
    /// channel row at ingest (B.1).
    var primary: ParsedOriginV2? { origins.first }
}

/// Pipe-suffix headers — the third place playlists put
/// per-stream headers, after #EXTVLCOPT lines and #EXTINF
/// attributes: `https://host/stream.m3u8|Referer=https://site/&User-Agent=Agent/1.0`
/// (iptv-org and many restream lists write them this way).
/// Found unparsed Dec 10, 2026 while chasing a sample
/// channel's 403 (that channel carried no headers in any
/// form — this is the general gap the audit turned up):
/// the whole line was stored as the URL, so the proxy
/// asked the host for a path ending in `|Referer=…` and
/// sent no headers at all. Only a suffix naming a known
/// header is treated as headers; any other `|` stays part
/// of the URL. A value may itself contain `&` (a Referer
/// with a query string) — pieces that do not start a known
/// header continue the value before them.
enum PlaylistPipeHeadersV2 {
    static func split(
        _ raw: String
    ) -> (url: String, referer: String, userAgent: String) {
        guard let pipe = raw.firstIndex(of: "|") else {
            return (raw, "", "")
        }
        let suffix = String(raw[raw.index(after: pipe)...])
        var referer = ""
        var userAgent = ""
        var sawKnown = false
        // "referer" / "userAgent" — the header the last
        // known key opened, so `&` pieces that name no
        // header continue its value.
        var current = ""
        for piece in suffix.split(separator: "&", omittingEmptySubsequences: false) {
            var opened = ""
            var value = ""
            if let eq = piece.firstIndex(of: "=") {
                let key = String(piece[..<eq])
                    .trimmingCharacters(in: .whitespaces).lowercased()
                switch key {
                case "referer", "referrer", "http-referrer", "http-referer":
                    opened = "referer"
                case "user-agent", "useragent", "http-user-agent":
                    opened = "userAgent"
                default:
                    break
                }
                value = String(piece[piece.index(after: eq)...])
            }
            if !opened.isEmpty {
                sawKnown = true
                current = opened
                if opened == "referer" { referer = value } else { userAgent = value }
            } else if current == "referer" {
                referer += "&" + String(piece)
            } else if current == "userAgent" {
                userAgent += "&" + String(piece)
            }
        }
        guard sawKnown else { return (raw, "", "") }
        return (
            String(raw[..<pipe]),
            referer.removingPercentEncoding ?? referer,
            userAgent.removingPercentEncoding ?? userAgent)
    }
}

// MARK: - Channel parsing (v1: M3UParser)

/// Parses a user's M3U / #EXTM3U playlist into channels.
///
/// Mirrors the web app's server-side parseGuidePlaylist,
/// including the quirks that used to hide channels in the
/// web Guide:
///
/// - A playlist's own country wins over the tvg-id suffix:
///   TDTChannels' tvg-ids end in ".TV" (a brand suffix, not
///   Tuvalu), and trusting the suffix filed every Spanish
///   channel under a bogus "tv" country.
/// - A group label that is a country name ("United States",
///   "USA", "Spain") resolves to that country, so playlists
///   that put a country where others put a category still
///   show their channels.
/// - Bare numeric tvg-ids (e.g. m3u.cl Adult) carry no
///   country at all, so the playlist's own country fallback
///   is what keeps them visible.
/// - Adult labels (XXX / NSFW / Adult / …) are normalized
///   to "Adult".
/// - #EXTVLCOPT http-referrer / http-user-agent lines, and
///   the same attributes inline on the #EXTINF line, are
///   kept per channel so header-gated streams can be played
///   through the local proxy.
///
/// One deliberate difference from the web app: the web app
/// merges several origins (stream URLs) for the same channel
/// into one entry. Here that merge happens too: a channel
/// seen again under the same merge key (playlist + tvg-id,
/// else name) adds its URL as another origin instead of
/// being dropped.
enum ChannelParserV2 {

    /// Parse playlist text into channels. Returns an empty
    /// array (never throws) when the text has no usable
    /// entries — the throwing form is below.
    /// `liveOnly` is for a `both` playlist (see
    /// PlaylistKind): only entries that are NOT films are
    /// kept as channels — a direct video file in a `both`
    /// playlist is a film, never a channel.
    static func parse(text: String, input: IngestPlaylistInput, liveOnly: Bool = false) -> [ParsedChannelV2] {
        (try? parseThrowing(text: text, input: input, liveOnly: liveOnly)) ?? []
    }

    /// Parse playlist text into channels, from a value
    /// snapshot of the playlist, so a refresh can parse off
    /// the main thread. There is no entry cap: a playlist of
    /// any size parses in full — the refresh streams it in
    /// chunks instead (see IngestService), so a large
    /// playlist loads progressively rather than stopping
    /// with an error. Throws CancellationError when the
    /// calling task is cancelled mid-parse.
    static func parseThrowing(text: String, input: IngestPlaylistInput, liveOnly: Bool = false) throws -> [ParsedChannelV2] {
        var out: [ParsedChannelV2] = []
        var indexByKey: [String: Int] = [:]
        // Per-group results, memoized for this parse:
        // categories and the group-derived country are pure
        // functions of the group label (plus the playlist's
        // own category/country, constant for the whole
        // parse), and a playlist's entries overwhelmingly
        // repeat a small set of group labels — the old code
        // re-split, re-trimmed, re-lowercased and
        // re-deduplicated the group for every single entry.
        // The tvg-id suffix part of country resolution is
        // per-entry and stays per-entry (see countryFromTvgId).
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
        // A cancelled parse must actually stop: check every
        // 256 lines and stop promptly instead of running to
        // completion after the refresh that started it was
        // cancelled (and every re-trigger stacking another
        // parse alongside it).
        var linesSeen = 0
        var cancelled = false

        // enumerateLines, not components(separatedBy:
        // .newlines): a 30,000-entry playlist is ~60,000
        // lines, and the components array held every line at
        // once before parsing even started.
        text.enumerateLines { rawLine, stop in
            linesSeen += 1
            if linesSeen % 256 == 0, Task.isCancelled {
                cancelled = true
                stop = true
                return
            }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF:") {
                // Display name is everything after the last
                // comma; an #EXTINF line with no comma has
                // no display name.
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
                // Pipe-suffix headers ride on the URL line
                // itself; they are the most specific headers
                // a playlist can state, so they win over the
                // #EXTVLCOPT / #EXTINF ones when both appear.
                let pipe = PlaylistPipeHeadersV2.split(line)
                let streamURL = pipe.url
                // A `both` playlist splits here: direct video
                // files are films (see EntryClassifierV2),
                // never channels — they are parsed by
                // FilmParserV2 instead.
                if liveOnly, EntryClassifierV2.isFilm(urlString: streamURL) {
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
                let key = ChannelMergeKey.key(playlistSlug: input.slug, tvgId: p.tvgId, name: p.name)
                if !p.name.isEmpty {
                    let origin = ParsedOriginV2(
                        url: streamURL,
                        referer: pipe.referer.isEmpty ? p.referer : pipe.referer,
                        userAgent: pipe.userAgent.isEmpty ? p.userAgent : pipe.userAgent)
                    if let existingIndex = indexByKey[key] {
                        // Same channel again: another origin,
                        // not a new channel. Identical origins
                        // are not added twice.
                        if !out[existingIndex].origins.contains(origin) {
                            out[existingIndex].origins.append(origin)
                        }
                    } else {
                        indexByKey[key] = out.count
                        out.append(ParsedChannelV2(
                            key: key,
                            name: p.name,
                            rawName: p.rawName,
                            tvgId: p.tvgId,
                            logoURL: p.logoURL,
                            categories: categories,
                            country: country,
                            quality: p.quality,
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
        return out
    }

    // MARK: - Merge key

    /// The key that groups duplicate listings of the same
    /// channel: the playlist plus the tvg-id when there is
    /// one, else the cleaned name. The stream URL is
    /// deliberately NOT part of the key — that is what
    /// stopped duplicates merging in v1's Checkpoint 2.
    enum ChannelMergeKey {
        static func key(playlistSlug: String, tvgId: String, name: String) -> String {
            if !tvgId.isEmpty { return "\(playlistSlug)|\(tvgId)" }
            return "\(playlistSlug)|\(name.lowercased())"
        }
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
    /// Plain scan, not a regex: this runs once per entry, and
    /// a regex compile + match per entry was a visible share
    /// of a large playlist's parse time.
    private static func qualitySuffix(_ rawName: String) -> String {
        guard let range = qualitySuffixRange(in: rawName) else { return "" }
        // "(1080p)" without the parentheses.
        return String(rawName[rawName.index(after: range.lowerBound)..<rawName.index(before: range.upperBound)])
    }

    /// An ASCII digit ("0"–"9"). Character has no
    /// isASCIIDigit, and `isNumber` is wider than the regex
    /// \d this replaces.
    private static func isASCIIDigit(_ ch: Character) -> Bool {
        ("0"..."9").contains(ch)
    }

    /// Range of "(NNNNp)" in `name` — 3–4 ASCII digits + "p"
    /// in parentheses — or nil. Shared by qualitySuffix and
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

    /// qualitySuffixRange starting at `from` (which must be
    /// "("), or nil when the text there is not "(NNNNp)".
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

    /// Display name with the quality suffix and "[…]" tags
    /// stripped, matching the web app's cleanName. Plain
    /// scan, not regexes: same reason as qualitySuffix —
    /// once per entry, tens of thousands of entries.
    private static func cleanName(_ rawName: String) -> String {
        var out = ""
        out.reserveCapacity(rawName.count)
        var i = rawName.startIndex
        while i < rawName.endIndex {
            if rawName[i] == "(", let range = qualitySuffixRange(in: rawName, from: i) {
                // A "(1080p)" suffix becomes one space, as
                // the old regex replacement did.
                out.append(" ")
                i = range.upperBound
            } else if rawName[i] == "[" {
                // A "[…]" tag becomes one space; with no
                // closing bracket it is not a tag and stays
                // as-is.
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

    /// Country names (lowercased) → two-letter code, matching
    /// the web app's country filter. "uk" (not "gb") matches
    /// iptv-org's code.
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
    /// The resolution order is unchanged from v1 — the
    /// playlist's own country wins, then this, then the
    /// tvg-id suffix.
    private static func countryFromGroup(_ group: String) -> String? {
        for segment in group.split(whereSeparator: { ";|,".contains($0) }) {
            let name = segment.trimmingCharacters(in: .whitespaces).lowercased()
            if let code = countryNames[name] { return code }
        }
        return nil
    }

    /// Country from a tvg-id's two-letter suffix — except
    /// ".tv", which is a brand suffix (TDTChannels), not
    /// Tuvalu.
    private static func countryFromTvgId(_ tvgId: String) -> String {
        let baseId = tvgId.split(separator: "@").first.map(String.init) ?? ""
        if let dot = baseId.lastIndex(of: ".") {
            let suffix = baseId[baseId.index(after: dot)...].lowercased()
            if suffix.count == 2, suffix != "tv" { return suffix }
        }
        return ""
    }
}

// MARK: - Film parsing (v1: VodParser)

/// Parses a user's VOD playlist into films.
///
/// Mirrors the web app's server-side parseVodPlaylist:
/// entries carry the runtime as the #EXTINF duration and
/// the year either as a `year="…"` attribute or a trailing
/// "(YYYY)" in the name. The same title in several sources
/// is one card (see mergeKey): the sources are kept, best
/// first, with MP4 preferred — exactly as the web app
/// deduplicates its unified catalog.
///
/// Entries with no playable video file are excluded at
/// ingest, as in the web app's Shrek fix: a title that has
/// no video file must never be shown as playable.
enum FilmParserV2 {

    /// Parse playlist text into films. Returns an empty
    /// array (never throws) when the text has no usable
    /// entries — the throwing form is below.
    /// `excludeHls` is for a `both` playlist (see
    /// PlaylistKind): .m3u8 entries are live channels there,
    /// never films — a VOD HLS file belongs in a pure `vod`
    /// playlist, where it is still parsed as a film source.
    static func parse(text: String, input: IngestPlaylistInput, excludeHls: Bool = false) -> [ParsedFilmV2] {
        (try? parseThrowing(text: text, input: input, excludeHls: excludeHls)) ?? []
    }

    /// Parse playlist text into films, from a value snapshot
    /// of the playlist, so a refresh can parse off the main
    /// thread. There is no entry cap: a playlist of any size
    /// parses in full — the refresh streams it in chunks
    /// instead (see IngestService), so a large playlist
    /// loads progressively rather than stopping with an
    /// error. Throws CancellationError when the calling task
    /// is cancelled mid-parse.
    static func parseThrowing(text: String, input: IngestPlaylistInput, excludeHls: Bool = false) throws -> [ParsedFilmV2] {
        var out: [ParsedFilmV2] = []
        var indexByKey: [String: Int] = [:]
        // Genres per group label, memoized for this parse:
        // the mapping is a pure function of the label, labels
        // repeat across a playlist's entries, and
        // genres(forGroup:) runs a dozen-plus substring scans
        // per call — v1 paid that once per distinct label,
        // not per entry.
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
        // A cancelled parse must actually stop (see
        // ChannelParserV2): check every 256 lines.
        var linesSeen = 0
        var cancelled = false

        // enumerateLines, not components(separatedBy:
        // .newlines): a large VOD playlist holds every line
        // at once before parsing even started.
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
                // One String copy of the attribute block,
                // shared by every attribute() call below:
                // each call used to copy it again (five
                // copies per entry).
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
                    let mapped = FilmGenresV2.genres(forGroup: group)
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
                // Pipe-suffix headers, as in the channel
                // parser: stripped before the format is read
                // (a `|Referer=…` tail would hide the real
                // extension), winning over #EXTVLCOPT ones.
                let pipe = PlaylistPipeHeadersV2.split(line)
                let fileURL = pipe.url
                // No playable video file: never shown as
                // playable. In a `both` playlist, .m3u8 is a
                // live channel, not a film. Xtream exception
                // (EntryClassifierV2): a /movie/ URL is VOD
                // whatever its extension — .m3u8, .ts, or
                // none — in either playlist kind. In a pure
                // `vod` playlist an extensionless /
                // unknown-format URL also counts (format
                // "other"): the playlist declares itself VOD,
                // so an entry with no recognised extension is
                // a film file the panel serves by content
                // type, not a channel.
                let entryFormat = FilmFormatV2.format(of: fileURL)
                let isAcceptedFilm = EntryClassifierV2.isXtreamMovie(urlString: fileURL)
                    || (FilmFormatV2.isVideoFile(fileURL) && !(excludeHls && entryFormat == "m3u8"))
                    || (!excludeHls && entryFormat == "other")
                if !p.title.isEmpty, isAcceptedFilm {
                    let format = entryFormat
                    let source = ParsedFilmSourceV2(
                        url: fileURL, format: format, sourceSlug: input.slug,
                        posterURL: p.posterURL, durationSec: p.durationSec,
                        userAgent: pipe.userAgent.isEmpty ? p.userAgent : pipe.userAgent,
                        referer: pipe.referer.isEmpty ? p.referer : pipe.referer)
                    let key = mergeKey(title: p.title, year: p.year)
                    if let existingIndex = indexByKey[key] {
                        // Same title again: another source, not
                        // a new film. The same URL is not added
                        // twice, even from a different playlist —
                        // duplicate URLs would break the sources
                        // list's identity.
                        if !out[existingIndex].sources.contains(where: { $0.url == source.url }) {
                            out[existingIndex].sources.append(source)
                            out[existingIndex].sources.sort { $0.rank < $1.rank }
                            // The film-level poster / duration
                            // follow the best source, as in v1:
                            // the best source's poster wins when
                            // it has one, and a film that had no
                            // duration takes the best source's.
                            let best = out[existingIndex].sources[0]
                            if !best.posterURL.isEmpty {
                                out[existingIndex].posterURL = best.posterURL
                            }
                            if out[existingIndex].durationSec == 0 {
                                out[existingIndex].durationSec = best.durationSec
                            }
                        }
                    } else {
                        indexByKey[key] = out.count
                        out.append(ParsedFilmV2(
                            key: key,
                            title: p.title,
                            year: p.year,
                            group: p.group,
                            genres: p.genres,
                            durationSec: p.durationSec,
                            posterURL: p.posterURL,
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
        return out
    }

    // MARK: - Merge key

    /// Groups duplicate listings of the same film: title +
    /// year. A season/episode marker in the title is part of
    /// the key, so two episodes of one show with the same
    /// show title and year are not merged into one card.
    static func mergeKey(title: String, year: Int) -> String {
        let lower = title.lowercased()
        // "s01e01" — plain scan, not a regex: this runs once
        // per film, and the regex match per film added up on
        // a large VOD playlist. Mirrors s\d{1,2}e\d{1,2}:
        // 1–2 ASCII digits each side, with the regex's
        // backtracking — "s123e01" matches nothing, because
        // s\d{1,2} can take "12" or "1" and neither is
        // followed by "e".
        let episode = episodeMarker(in: lower).map { "|" + $0 } ?? ""
        return "vod|\(lower)|\(year)\(episode)"
    }

    /// The first "s01e01"-style marker in `lower`, or nil.
    /// Internal, not private: the dedupe grouping key (M5)
    /// needs the same marker mergeKey uses.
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

    /// The episode label for DISPLAY: the first
    /// season/episode marker in `title`, in canonical
    /// "S01 E04" form, or nil. Unlike episodeMarker above —
    /// which feeds mergeKey, so its answers are frozen by
    /// every stored key — this also recognises the SPACED
    /// form panels actually write ("S01 E04", the form
    /// throughout Eric's catalog, where episodeMarker's
    /// contiguous scan finds nothing). Display only: a
    /// card's meta line shows it, because an episode's
    /// distinguisher sits at the END of its title — exactly
    /// what a card's two-line title truncates away for a
    /// long show name. Identity never reads this.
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

    /// An ASCII digit ("0"–"9"). Character has no
    /// isASCIIDigit, and `isNumber` is wider than the regex
    /// \d this replaces.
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

    /// Title with a trailing "(YYYY)" stripped, as in the
    /// web app. Plain scan: drop the trailing "(YYYY)" and
    /// the whitespace before it, as the old regex
    /// `\s*\(\d{4}\)\s*$` did.
    private static func stripTrailingYear(_ title: String) -> String {
        guard yearFromTrailingParentheses(title) != 0 else {
            return title.trimmingCharacters(in: .whitespaces)
        }
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        let start = trimmed.index(trimmed.endIndex, offsetBy: -6)
        return String(trimmed[..<start]).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Chunking (v1: PlaylistLoader.PlaylistChunker)

/// Splits playlist text into chunks of at most
/// `maxEntries` entries, cut only at entry boundaries (an
/// #EXTINF line starts a new entry; a pending #EXTGRP line
/// travels with the entry that follows it), so the refresh
/// can parse + ingest one chunk at a time and never holds
/// the whole parsed playlist in memory (see IngestService).
struct PlaylistChunkerV2: IteratorProtocol {
    let text: String
    let maxEntries: Int
    private var cursor: String.Index
    private var finished = false

    init(text: String, maxEntries: Int) {
        self.text = text
        self.maxEntries = maxEntries
        self.cursor = text.startIndex
    }

    mutating func next() -> String? {
        guard !finished, cursor < text.endIndex else { return nil }
        let chunkStart = cursor
        var entries = 0
        var lineStart = cursor
        var pendingGroupStart: String.Index?
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[lineStart..<lineEnd]
            let body = line.drop(while: { $0 == " " || $0 == "\t" })
            if body.hasPrefix("#EXTGRP:") {
                if pendingGroupStart == nil { pendingGroupStart = lineStart }
            } else if body.hasPrefix("#EXTINF:") {
                if entries >= maxEntries {
                    var chunkEnd = pendingGroupStart ?? lineStart
                    if chunkEnd <= chunkStart { chunkEnd = lineStart }
                    cursor = chunkEnd
                    return String(text[chunkStart..<chunkEnd])
                }
                entries += 1
                pendingGroupStart = nil
            }
            lineStart = lineEnd == text.endIndex ? text.endIndex : text.index(after: lineEnd)
        }
        finished = true
        return String(text[chunkStart..<text.endIndex])
    }
}
