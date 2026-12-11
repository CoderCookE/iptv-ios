// IngestParsing.swift
//
// The pure parsing layer of v2 ingest — Milestone 2 of the
// rebuild (docs/REBUILD.md B.7): M3U / Xtream playlist text
// in, Sendable parsed values out. No SwiftData, no store, no
// executor concerns of its own: the IngestService (see
// IngestService.swift) owns the store side and calls these
// parsers from its own off-main task.
//
// M11e, from Eric's Dec 10 Riverman trace — that last
// sentence was FALSE in the running build, and the trace
// is why this file changed shape. The targets build with
// SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so every
// unannotated type here was MainActor-isolated: the
// IngestService actor hopped to the MAIN thread for the
// chunker and both parsers (6.2 s chunking, then a 90.2 s
// severe hang inside ChannelParserV2.parseThrowing, 100%
// of main, first chunk never committed — the "0 of
// 1,215,434" screenshot). The executor probes missed it
// because they recorded at the actor's entry and in the
// sessions, never inside a parse; the parsers take the
// probe now. Every pure type here is `nonisolated`, the
// chunker scans bytes with Foundation's search instead of
// Debug-generic Character iteration, lines are native
// Swift strings (enumerateLines handed the parsers
// bridged NSString lines, and characterAtIndex / index
// validation were the trace's top leaves), and entry
// classification no longer parses a URL three times per
// entry (isFilm was 28.6 s of the 90).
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
/// - an Xtream VOD URL (a /movie/ or /series/ path — see
///   isXtreamVod) is a film WHATEVER its extension, including
///   .m3u8, .ts and no extension at all: on an Xtream panel
///   both are unambiguously video on demand, never a live
///   channel. (/series/ joined Dec 10, 2026, in the CRLF
///   regression sweep: episodes with a video extension were
///   always films, but an extensionless or .ts episode fell
///   through to the Guide as a channel — the panel had said
///   outright what it was and nobody read it.);
/// - anything else — an HLS .m3u8 playlist, a stream URL
///   with no file extension, any other URL — is a live
///   channel.
/// That means in a `both` playlist a NON-Xtream .m3u8 entry
/// is ALWAYS a live channel, even if it points at a VOD HLS
/// file: a VOD HLS file belongs in a pure `vod` playlist,
/// where the film parser still treats .m3u8 as a film
/// source. A live entry never appears as a film and a film
/// never appears as a channel.
nonisolated enum EntryClassifierV2 {
    static func isFilm(urlString: String) -> Bool {
        if isXtreamVod(urlString: urlString) { return true }
        let format = FilmFormatV2.format(of: urlString)
        return FilmFormatV2.isVideoFormat(format) && format != "m3u8"
    }

    /// True for an Xtream-panel VOD URL: its path contains a
    /// `movie` component (…/movie/<user>/<pass>/<id>[.ext], 
    /// the shape Xtream's get.php emits for films). Live
    /// Xtream URLs have no /movie/ component (…/<user>/<pass>/
    /// <id> or …/live/…), so this never reclassifies a live
    /// stream.
    static func isXtreamMovie(urlString: String) -> Bool {
        hasPathComponent(urlString, "movie")
    }

    /// True for an Xtream-panel SERIES URL: its path contains
    /// a `series` component (…/series/<user>/<pass>/<id>[.ext],
    /// the shape Xtream's get.php emits for episodes). The
    /// kind classifier's strongest signal (see FilmKindV2):
    /// a panel states outright that the entry is an episode,
    /// whatever its title or group says.
    static func isXtreamSeries(urlString: String) -> Bool {
        hasPathComponent(urlString, "series")
    }

    /// Either Xtream VOD shape, in ONE path scan — the
    /// question isFilm, the film parser's acceptance and
    /// extensionless routing all ask, once per entry, so
    /// it must not cost two scans.
    static func isXtreamVod(urlString: String) -> Bool {
        hasPathComponent(urlString, anyOf: ["movie", "series"])
    }

    /// Whether the address's PATH has this component,
    /// case-insensitively — plain string work, not URL
    /// parsing (M11e trace: URL(string:) + .path, three
    /// times per entry through isFilm / format / isVideoFile,
    /// was a third of a 90-second parse in a Debug build).
    /// Scheme and host are stripped first (a host literally
    /// named "movie" is not a path component), then query
    /// and fragment, exactly the parts URL.path excluded.
    static func hasPathComponent(_ urlString: String, _ name: String) -> Bool {
        hasPathComponent(urlString, anyOf: [name])
    }

    static func hasPathComponent(_ urlString: String, anyOf names: [String]) -> Bool {
        var rest = Substring(urlString)
        if let scheme = rest.range(of: "://") {
            rest = rest[scheme.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return false }
            rest = rest[slash...]
        }
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            rest = rest[..<cut]
        }
        return rest.lowercased().split(separator: "/")
            .contains { component in names.contains { component == Substring($0) } }
    }
}

// MARK: - Formats, ranks, routing (v1: VodFilmCoding, VodFilmSource.rank, PlaybackRouting)

/// File-format facts for film source URLs.
nonisolated enum FilmFormatV2 {
    /// Format of a file URL, from its extension (query
    /// string stripped): the lowercased extension, or
    /// "other" when there is none.
    static func format(of urlString: String) -> String {
        // The last dot after the last slash, query and
        // fragment stripped — URL.pathExtension's answer
        // without parsing a URL per entry (see
        // EntryClassifierV2.hasPathComponent). An
        // extension carrying anything but letters and
        // digits is no extension (URL parsing refused
        // those addresses outright).
        var path = Substring(urlString)
        if let cut = path.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            path = path[..<cut]
        }
        let name = path.split(separator: "/").last ?? path
        guard let dot = name.lastIndex(of: ".") else { return "other" }
        let ext = name[name.index(after: dot)...]
        guard !ext.isEmpty,
              ext.allSatisfy({ $0.isLetter || $0.isNumber })
        else { return "other" }
        return ext.lowercased()
    }

    /// Whether a format is a playable video file's.
    static func isVideoFormat(_ format: String) -> Bool {
        ["mp4", "m4v", "mov", "webm", "ogv", "mkv", "m3u8", "mpg", "mpeg", "avi"]
            .contains(format)
    }

    /// Whether a URL looks like a playable video file at all.
    static func isVideoFile(_ urlString: String) -> Bool {
        isVideoFormat(format(of: urlString))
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
nonisolated enum IngestRouting {
    static let avPlayerFormats: Set<String> = ["mp4", "m3u8", "mov", "m4v"]
    static let vlcFormats: Set<String> = ["mkv", "ts", "avi", "mpg", "mpeg", "webm"]

    /// "avPlayer", "vlc", or "" (no player in the app) —
    /// the raw values FilmSourceV2.engineRaw stores.
    static func engineRaw(format: String, url: String) -> String {
        if avPlayerFormats.contains(format) { return "avPlayer" }
        if vlcFormats.contains(format) { return "vlc" }
        if EntryClassifierV2.isXtreamVod(urlString: url) {
            // The panel said outright this is VOD
            // (Dec 10 Xtream audit): extensionless keeps
            // AVPlayer, and an UNKNOWN extension - a
            // disguised .txt, an .flv, whatever a panel
            // invents - goes to VLC instead of stamping
            // the title unplayable, which Hide-unplayable
            // then excluded from On Demand wholesale.
            // Stored rows heal on the next refresh, when
            // the merge sees the routing verdict change.
            return format == "other" ? "avPlayer" : "vlc"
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
nonisolated enum FilmGenresV2 {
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
nonisolated enum FilmKindV2 {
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
nonisolated enum IngestProjection {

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
nonisolated struct ParsedFilmSourceV2: Sendable, Equatable {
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
nonisolated struct ParsedFilmV2: Sendable {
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
nonisolated struct ParsedOriginV2: Sendable, Equatable {
    var url: String
    var referer: String
    var userAgent: String
}

/// One parsed channel, ready to store as a ChannelV2 plus
/// its ChannelOriginV2 records. `origins` holds every
/// stream URL seen for this channel, in playlist order —
/// the first is the primary, the rest are the fall-through
/// origins the player tries in order.
nonisolated struct ParsedChannelV2: Sendable {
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
nonisolated enum PlaylistPipeHeadersV2 {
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
nonisolated enum ChannelParserV2 {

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
    static func parseThrowing(text: String, input: IngestPlaylistInput, liveOnly: Bool = false, probe: ExecutorProbe? = nil) throws -> [ParsedChannelV2] {
        probe?.record()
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
        IngestTextV2.enumerateLines(text) { line, stop in
            linesSeen += 1
            if linesSeen % 256 == 0, Task.isCancelled {
                cancelled = true
                stop = true
                return
            }
            if line.hasPrefix("#EXTINF:") {
                let rawName = displayName(ofExtinfLine: line)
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

    /// An #EXTINF line's display name: everything after
    /// the last comma; a line with no comma has none. One
    /// spelling, for the parse and for the identity check
    /// below.
    static func displayName(ofExtinfLine line: String) -> String {
        guard let comma = line.lastIndex(of: ",") else { return "" }
        return String(line[line.index(after: comma)...])
            .trimmingCharacters(in: .whitespaces)
    }

    /// The merge key the parse would give this #EXTINF
    /// line's channel, or nil when the line names no
    /// channel the parse would keep (an empty cleaned
    /// name is dropped there, tvg-id or not). Identity
    /// from one line, by the parse's own helpers — what
    /// the favourites-first scan (FavoritesFirstV2)
    /// verifies a byte-search candidate with, so a needle
    /// can propose a line but only the parser's identity
    /// rule can accept it. The address line is not part
    /// of identity; whether the listing is a channel at
    /// all (a `both` playlist's film) is still the parse's
    /// call, over the extracted block.
    static func mergeKey(forExtinfLine line: String, slug: String) -> String? {
        let name = cleanName(displayName(ofExtinfLine: line))
        guard !name.isEmpty else { return nil }
        return ChannelMergeKey.key(
            playlistSlug: slug,
            tvgId: attribute(line, named: "tvg-id") ?? "",
            name: name)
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
        return out.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - Category / country resolution

    private static let adultLabels: Set<String> = [
        "xxx", "nsfw", "adult", "porn", "porno", "erotic", "18+", "x-rated", "adults only",
    ]

    private static func categories(forGroup group: String, playlistCategory: String) -> [String] {
        // The playlist's own adult category name wins over
        // the normalised one (Dec 10, 2026): the samples
        // carry "XXX Adult", and a channel whose group is
        // a bare "XXX" used to land in BOTH "Adult" (this
        // normalisation) and the playlist's category -
        // renaming the sample alone would have kept the
        // split it was renamed to end. A playlist with no
        // adult category of its own normalises as before.
        let adultName = AdultCategoryV2.isAdult(playlistCategory)
            ? playlistCategory : "Adult"
        var cats = group
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { adultLabels.contains($0.lowercased()) ? adultName : $0 }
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
nonisolated enum FilmParserV2 {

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
    static func parseThrowing(text: String, input: IngestPlaylistInput, excludeHls: Bool = false, probe: ExecutorProbe? = nil) throws -> [ParsedFilmV2] {
        probe?.record()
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
        IngestTextV2.enumerateLines(text) { line, stop in
            linesSeen += 1
            if linesSeen % 256 == 0, Task.isCancelled {
                cancelled = true
                stop = true
                return
            }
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
                let isAcceptedFilm = EntryClassifierV2.isXtreamVod(urlString: fileURL)
                    || (FilmFormatV2.isVideoFormat(entryFormat) && !(excludeHls && entryFormat == "m3u8"))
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

// MARK: - Native lines (M11e trace)

/// Line iteration that stays in native Swift strings.
/// StringProtocol.enumerateLines is NSString's: every
/// line it hands back is a bridged foreign string, and
/// Swift Character work over one goes through
/// characterAtIndex and index validation per access —
/// the top leaves of Eric's Dec 10 trace (8.3 s
/// _CFStringCheckAndGetCharacterAtIndex, 5.4 s
/// characterAtIndex, in one 90-second chunk parse).
/// Splitting the native string and trimming spaces and
/// tabs by hand keeps every line native. A chunk is at
/// most a few thousand entries, so its line substrings
/// at once are nothing; the whole playlist is never
/// split (the chunker cuts it first, in bytes).
///
/// THE SEPARATOR IS THE WHOLE STORY, learned the hard
/// way Dec 10, 2026 (Eric: "The playlist held
/// 1,215,512 entries but none could be read", and the
/// Guide adding no channels either). In Swift a CRLF
/// pair is ONE Character — a single extended grapheme
/// cluster — so it equals neither "\n" nor "\r". The
/// first version of this function split on the
/// Character "\n" (or "\r" for a CR-only file), which
/// means a CRLF playlist NEVER SPLIT AT ALL: each
/// 5,000-entry chunk arrived at the parsers as one
/// giant line, the #EXTINF at its head set a pending
/// entry whose address line never came, and every
/// chunk yielded zero channels and zero titles. The
/// byte counter and byte chunker were fine (bytes have
/// no graphemes), so the count was right and the parse
/// was empty; NSString's enumerateLines, which this
/// replaced, had handled CRLF all along. Xtream panels
/// commonly serve CRLF — Riverman does — while LF
/// sample playlists parsed, which is exactly the shape
/// of the report. So the separator test names all
/// three newline Characters explicitly, "\r\n"
/// included, and mixed endings split too. Never
/// "simplify" this back to one separator Character,
/// and never trim a trailing "\r" expecting split to
/// have left one: with CRLF named, there is none.
nonisolated enum IngestTextV2 {
    static func enumerateLines(
        _ text: String, _ body: (String, inout Bool) -> Void
    ) {
        var stop = false
        for raw in text.split(
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            var line = raw
            // A byte-order mark can ride on the first line
            // of a panel's file; it is not content.
            while let first = line.first,
                  first == " " || first == "\t" || first == "\u{FEFF}" {
                line = line.dropFirst()
            }
            while let last = line.last, last == " " || last == "\t" || last == "\r" {
                line = line.dropLast()
            }
            body(String(line), &stop)
            if stop { return }
        }
    }
}

// MARK: - Empty-parse diagnostics

/// Why a chunk that holds entry markers parsed to
/// nothing, in counts only — never a line of the file
/// itself, because Xtream address lines carry the
/// sign-in. Dec 10, 2026: "none could be read" saved
/// Eric's catalog but named no cause, and the cause
/// (CRLF never splitting) would have been one glance
/// at "1 line, 0 entry lines, 5,000 markers". The
/// refresh runs this over its FIRST chunk only, and
/// only when the whole parse came back empty, so a
/// healthy load never pays for it.
nonisolated enum IngestParseDiagnosticsV2 {
    struct Counts: Equatable, Sendable {
        var lines = 0
        var entryLines = 0
        var addressLines = 0
    }

    static func counts(in text: String) -> Counts {
        var counts = Counts()
        IngestTextV2.enumerateLines(text) { line, _ in
            counts.lines += 1
            if line.hasPrefix("#EXTINF:") {
                counts.entryLines += 1
            } else if !line.isEmpty, !line.hasPrefix("#") {
                counts.addressLines += 1
            }
        }
        return counts
    }

    /// One plain sentence naming the shape of the
    /// failure. `entryMarkers` is the byte counter's
    /// #EXTINF count for the same chunk — bytes and
    /// lines disagreeing IS the line-splitting verdict.
    static func summary(text: String, entryMarkers: Int) -> String {
        let counts = counts(in: text)
        let shape = "first chunk: \(counts.lines.formatted()) lines, "
            + "\(counts.entryLines.formatted()) entry lines, "
            + "\(counts.addressLines.formatted()) address lines, "
            + "\(entryMarkers.formatted()) entry markers"
        if entryMarkers > 0, counts.entryLines == 0 {
            return "Diagnostics (\(shape)): the markers are in the bytes but no line starts an entry, so line splitting or the file's line endings are the suspect."
        }
        if counts.entryLines > 0, counts.addressLines == 0 {
            return "Diagnostics (\(shape)): entries arrived with no addresses under them."
        }
        return "Diagnostics (\(shape)): entries and addresses both arrived, so names, kinds or address shapes were rejected."
    }
}

// MARK: - Chunking (v1: PlaylistLoader.PlaylistChunker)

/// Splits playlist text into chunks of at most
/// `maxEntries` entries, cut only at entry boundaries (an
/// #EXTINF line starts a new entry; a pending #EXTGRP line
/// travels with the entry that follows it), so the refresh
/// can parse + ingest one chunk at a time and never holds
/// the whole parsed playlist in memory (see IngestService).
nonisolated struct PlaylistChunkerV2: IteratorProtocol {
    /// The playlist as bytes. M11e trace: the String
    /// version walked lines with
    /// `text[lineStart...].firstIndex(of: "\n")` —
    /// Debug-generic Character iteration through protocol
    /// witnesses, 6.2 s for the first chunk of Eric's
    /// panel, on the main thread. Entry markers are found
    /// with Data's own search (optimised C, Debug build or
    /// not), the same reason entryCount scans bytes.
    let data: Data
    let maxEntries: Int
    private var cursor = 0
    private var finished = false
    private static let marker = Data("#EXTINF:".utf8)

    init(text: String, maxEntries: Int, startOffset: Int = 0) {
        self.init(data: Data(text.utf8), maxEntries: maxEntries,
                  startOffset: startOffset)
    }

    init(data: Data, maxEntries: Int, startOffset: Int = 0) {
        self.data = data
        self.maxEntries = maxEntries
        // A resumed load starts where its checkpoint left
        // off (IngestCheckpointV2): an entry boundary a
        // previous chunker produced, so the chunks from
        // here are the chunks the uninterrupted load would
        // have cut, whatever maxEntries is now.
        self.cursor = min(max(0, startOffset), self.data.count)
    }

    /// Byte offset where the next chunk starts — the
    /// checkpoint's resume point, read after each chunk
    /// commits.
    var byteOffset: Int { cursor }

    mutating func next() -> String? {
        guard !finished, cursor < data.count else { return nil }
        let chunkStart = cursor
        var entries = 0
        var searchFrom = cursor
        while searchFrom < data.count,
              let found = data.range(of: Self.marker,
                                     in: searchFrom..<data.count) {
            searchFrom = found.upperBound
            // Only a marker at a line start (spaces and
            // tabs allowed before it, as the line-walking
            // version allowed) starts an entry; one inside
            // a name or an address does not.
            var lineStart = found.lowerBound
            while lineStart > 0,
                  data[lineStart - 1] == 0x20 || data[lineStart - 1] == 0x09 {
                lineStart -= 1
            }
            guard lineStart == 0
                    || data[lineStart - 1] == 0x0A
                    || data[lineStart - 1] == 0x0D
            else { continue }
            if entries >= maxEntries {
                var chunkEnd = pendingGroupStart(before: lineStart) ?? lineStart
                if chunkEnd <= chunkStart { chunkEnd = lineStart }
                cursor = chunkEnd
                return String(decoding: data[chunkStart..<chunkEnd],
                              as: UTF8.self)
            }
            entries += 1
        }
        finished = true
        cursor = data.count
        return String(decoding: data[chunkStart..<data.count], as: UTF8.self)
    }

    /// The start of an #EXTGRP line immediately before
    /// `lineStart`, so a pending group travels with the
    /// entry that follows it, or nil. One line walked
    /// backwards in bytes — never a scan of the file.
    private func pendingGroupStart(before lineStart: Int) -> Int? {
        var end = lineStart
        while end > 0, data[end - 1] == 0x0A || data[end - 1] == 0x0D {
            end -= 1
        }
        var start = end
        while start > 0, data[start - 1] != 0x0A, data[start - 1] != 0x0D {
            start -= 1
        }
        var body = start
        while body < end, data[body] == 0x20 || data[body] == 0x09 {
            body += 1
        }
        let group = Data("#EXTGRP:".utf8)
        guard end - body >= group.count,
              data[body..<(body + group.count)] == group
        else { return nil }
        return start
    }
}

// MARK: - The payload on disk (Dec 10, 2026 jetsam)
//
// 22:48 EST, Eric's AppleTV5,3, five minutes into a
// Riverman load: "killed by the operating system because
// it is using too much memory." The inventory, from the
// code: the download was whole Data, then a whole String
// beside it; entryCount made another whole Data copy,
// the checkpoint write another, the favourites scan
// another, and PlaylistChunkerV2 held Data(text.utf8)
// for the load's whole life - so at steady state the
// payload existed at least twice (a few hundred
// megabytes each at 1.2M entries), beside the film
// session's seen keys and stored keys. The 5,000-entry
// chunks were never the problem; everything around them
// was whole-file.
//
// Now the payload is a file and only a file: downloaded
// to the checkpoint's own payload path, counted in
// windows, and cut into chunks from a bounded buffer.
// The chunk cutting itself is the existing
// PlaylistChunkerV2 over that buffer - same entry
// boundaries, same pending-group rule, same byte
// offsets a checkpoint can resume from - so parser
// semantics do not move at all. Byte-level throughout:
// CRLF is two bytes here, never one Swift Character, a
// BOM is three bytes the first chunk's parser already
// tolerates as it did in text, the last line needs no
// newline (EOF returns the rest), and invalid UTF-8 in
// a title decodes with replacement characters per chunk
// instead of refusing the whole playlist, which is what
// String(data:encoding:) did with one Latin-1 byte in
// 1.2 million entries.

/// Windowed reads over a payload file. One load, one
/// reader, used from the ingest actor only.
nonisolated final class FilePlaylistChunkerV2 {
    private let handle: FileHandle?
    private let maxEntries: Int
    private let windowBytes: Int
    private var buffer = Data()
    /// Absolute byte offset of buffer's first byte.
    private var bufferOffset: Int
    private var atEnd = false
    /// A buffer this large without a chunk boundary is
    /// not a playlist anyone wrote (no entry markers, or
    /// entries of megabytes); cut it at a line boundary
    /// rather than becoming the whole file again.
    nonisolated static let bufferCapBytes = 24 * 1024 * 1024
    private static let marker = Data("#EXTINF:".utf8)

    init(url: URL, maxEntries: Int, startOffset: Int = 0,
         windowBytes: Int = 2 * 1024 * 1024) {
        self.maxEntries = max(1, maxEntries)
        self.windowBytes = max(4096, windowBytes)
        self.bufferOffset = max(0, startOffset)
        let handle = try? FileHandle(forReadingFrom: url)
        if let handle, startOffset > 0 {
            try? handle.seek(toOffset: UInt64(startOffset))
        }
        self.handle = handle
        if handle == nil { atEnd = true }
    }

    deinit { try? handle?.close() }

    /// Absolute offset where the next chunk starts - the
    /// checkpoint's resume point, same meaning as the
    /// in-memory chunker's.
    var byteOffset: Int { bufferOffset }

    func next() -> String? {
        while true {
            let entries = Self.entryMarkers(in: buffer)
            if entries > maxEntries || (atEnd && !buffer.isEmpty) {
                var chunker = PlaylistChunkerV2(
                    data: buffer, maxEntries: maxEntries)
                guard let chunk = chunker.next(), chunker.byteOffset > 0
                else { return nil }
                consume(chunker.byteOffset)
                return chunk
            }
            if atEnd { return nil }
            if buffer.count >= Self.bufferCapBytes {
                // No boundary in 24 MB: cut at the last line
                // end in the buffer (or the cap itself) and
                // let the parsers judge it, bounded.
                let cut = buffer.lastIndex(of: 0x0A).map { $0 + 1 }
                    ?? buffer.count
                let chunk = String(decoding: buffer.prefix(cut), as: UTF8.self)
                consume(cut)
                return chunk
            }
            readWindow()
        }
    }

    private func consume(_ bytes: Int) {
        bufferOffset += bytes
        // Rebased Data: slices keep their parent's indices,
        // and every offset in this file is zero-based.
        buffer = Data(buffer.dropFirst(bytes))
    }

    private func readWindow() {
        guard let handle,
              let window = try? handle.read(upToCount: windowBytes),
              !window.isEmpty
        else {
            atEnd = true
            return
        }
        buffer.append(window)
        if window.count < windowBytes { atEnd = true }
    }

    /// Entry markers at line starts, exactly the
    /// chunker's own test - an approximate count here
    /// could cut a chunk mid-entry, so there is no
    /// approximate count.
    nonisolated static func entryMarkers(in data: Data) -> Int {
        var count = 0
        var searchFrom = 0
        while searchFrom < data.count,
              let found = data.range(of: marker,
                                     in: searchFrom..<data.count) {
            searchFrom = found.upperBound
            var lineStart = found.lowerBound
            while lineStart > 0,
                  data[lineStart - 1] == 0x20 || data[lineStart - 1] == 0x09 {
                lineStart -= 1
            }
            if lineStart == 0 || data[lineStart - 1] == 0x0A
                || data[lineStart - 1] == 0x0D {
                count += 1
            }
        }
        return count
    }
}

/// Whole-file questions, answered in windows.
nonisolated enum PlaylistFileV2 {
    nonisolated static func byteCount(of url: URL) -> Int {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return values?.fileSize ?? 0
    }

    /// `#EXTINF:` occurrences, the same count
    /// IngestProgressLogicV2.entryCount makes over text,
    /// in 2 MB windows with a marker-length carry so a
    /// marker straddling a window is counted once.
    nonisolated static func entryCount(of url: URL) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return 0 }
        defer { try? handle.close() }
        let marker = Data("#EXTINF:".utf8)
        var count = 0
        var carry = Data()
        while true {
            let window = (try? handle.read(upToCount: 2 * 1024 * 1024)) ?? nil
            guard let window, !window.isEmpty else {
                // The carry is the file's last bytes; a
                // marker wholly inside it still counts.
                var from = 0
                while from < carry.count,
                      let found = carry.range(of: marker, in: from..<carry.count) {
                    count += 1
                    from = found.upperBound
                }
                return count
            }
            var data = carry
            data.append(window)
            // Markers starting in the last marker-length-1
            // bytes may be incomplete; they ride the carry.
            let searchable = max(0, data.count - (marker.count - 1))
            var from = 0
            while from < searchable,
                  let found = data.range(of: marker, in: from..<data.count),
                  found.lowerBound < searchable {
                count += 1
                from = found.upperBound
            }
            carry = Data(data.suffix(marker.count - 1))
        }
    }

    /// Is this a playlist at all: #EXTM3U in the first
    /// megabyte (it belongs at the top; a BOM or a
    /// comment preamble does not move it further).
    nonisolated static func looksLikePlaylist(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1024 * 1024)
        else { return false }
        return head.range(of: Data("#EXTM3U".utf8)) != nil
    }
}

/// A catalog key as 64 bits (Dec 10, 2026 jetsam): the
/// film session's seen and stored sets were a million
/// Strings each - plausibly 120 MB or more apiece in
/// Swift sets - beside the payload. Hashes are about
/// 20-30 MB a set at that scale. FNV-1a, stable, the
/// dedupe group hash's sibling. Collision arithmetic:
/// 1.2M keys in 64 bits is roughly a 4-in-100-million
/// chance of any collision, and the failure shapes are
/// benign by construction - a stale row kept one more
/// refresh, or a first sighting merged as a second -
/// because finish() deletes only exact keys it re-read
/// from the store, never a hash.
nonisolated enum KeyHashV2 {
    nonisolated static func hash(_ key: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}
