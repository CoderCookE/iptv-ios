// Models.swift
//
// Data layer for the IPTV iOS app — Checkpoint 1.
// Mirrors the web app's SQLite tables (server/src/schema.ts in CoderCookE/iptv),
// but stored locally on device with SwiftData. No playlist is bundled:
// the playlists table starts empty and only ever holds playlists the user
// adds themselves (see README.md).

import Foundation
import SwiftData

/// live = HLS channels for the Guide, vod = direct film files for On Demand,
/// both = a playlist that holds both: its entries are split at parse time
/// (see PlaylistEntryClassifier) — HLS streams and other non-file entries
/// become channels, direct video files become films. Matches the web
/// app's playlist `kind` values, plus 'both', which the iOS app
/// understands; the web app's config file documents it too.
/// A `both` playlist has ONE switch, shared by the Guide and On Demand:
/// the profile's per-source map is keyed by playlist slug (see
/// Profiles.swift), so turning a `both` playlist off in either place
/// hides it from both — the Settings sections say so plainly.
enum PlaylistKind: String, Codable, CaseIterable {
    case live
    case vod
    case both

    var label: String {
        switch self {
        case .live: return "Live TV"
        case .vod: return "On Demand"
        case .both: return "Live + On Demand"
        }
    }

    /// Whether this kind feeds the Guide.
    var isLive: Bool { self == .live || self == .both }
    /// Whether this kind feeds On Demand.
    var isVod: Bool { self == .vod || self == .both }
}

/// Splits one playlist's entries between the Guide and On Demand when
/// the playlist's kind is `both` (see PlaylistKind). The split is by
/// URL, not by guessing from the name or group:
/// - a direct video file (mp4, m4v, mov, webm, ogv, mkv, mpg, mpeg,
///   avi) is a film;
/// - an Xtream VOD URL (a /movie/ path — see isXtreamMovie) is a
///   film WHATEVER its extension, including .m3u8, .ts and no
///   extension at all: on an Xtream panel /movie/ is unambiguously
///   video on demand, never a live channel;
/// - anything else — an HLS .m3u8 playlist, a stream URL with no file
///   extension, any other URL — is a live channel.
/// That means in a `both` playlist a NON-Xtream .m3u8 entry is
/// ALWAYS a live channel, even if it points at a VOD HLS file: a
/// VOD HLS file belongs in a pure `vod` playlist, where VodParser
/// still treats .m3u8 as a film source. A live entry never appears
/// as a film and a film never appears as a channel.
enum PlaylistEntryClassifier {
    static func isFilm(urlString: String) -> Bool {
        if isXtreamMovie(urlString: urlString) { return true }
        return VodFilmCoding.isVideoFile(urlString) && VodFilmCoding.format(of: urlString) != "m3u8"
    }

    /// True for an Xtream-panel VOD URL: its path contains a
    /// `movie` component (…/movie/<user>/<pass>/<id>[.ext], the
    /// shape Xtream's get.php emits for films). Live Xtream URLs
    /// have no /movie/ component (…/<user>/<pass>/<id> or
    /// …/live/…), so this never reclassifies a live stream.
    static func isXtreamMovie(urlString: String) -> Bool {
        guard let path = URL(string: urlString)?.path else { return false }
        return path.split(separator: "/").contains { $0.lowercased() == "movie" }
    }

    /// True for an Xtream-panel SERIES URL: its path contains
    /// a `series` component (…/series/<user>/<pass>/<id>[.ext],
    /// the shape Xtream's get.php emits for episodes). The
    /// kind classifier's strongest signal (see
    /// FilmProjection.kind): a panel states outright that the
    /// entry is an episode, whatever its title or group says.
    static func isXtreamSeries(urlString: String) -> Bool {
        guard let path = URL(string: urlString)?.path else { return false }
        return path.split(separator: "/").contains { $0.lowercased() == "series" }
    }
}

/// How a playlist proves who it is to its host. `none` is the
/// default: most playlists are public. `basic` is HTTP Basic auth
/// (username + password); `bearer` is a bearer token or a full
/// `Authorization` header value. Only the kind and the username are
/// stored here — the password / token lives in the Keychain
/// (KeychainHelper), never in SwiftData, never in a file, never
/// logged. Added for authenticated endpoints: earlier rows have
/// "none", so no stored playlist changes behaviour.
enum PlaylistAuthKind: String, Codable, CaseIterable {
    case none
    case basic
    case bearer

    var label: String {
        switch self {
        case .none: return "No sign-in"
        case .basic: return "Username + password"
        case .bearer: return "Bearer token"
        }
    }
}

/// A playlist the user added. Mirrors the web app's `playlists` table.
/// There is no seed data: on a fresh install this table is empty.
@Model
final class UserPlaylist {
    @Attribute(.unique) var slug: String
    var name: String
    var url: String
    var kindRaw: String
    var isEnabled: Bool
    var country: String
    var category: String
    var epgURL: String
    var epgLabel: String
    var createdAt: Date
    /// Auth kind for this playlist (see PlaylistAuthKind) and the
    /// username for Basic auth. No secret is stored here: the
    /// password / token is in the Keychain under this playlist's
    /// slug. "" username with kind .basic means no credentials
    /// saved yet.
    var authKindRaw: String = "none"
    var authUsername: String = ""
    /// True when a secret is saved in the Keychain for this
    /// playlist. The UI shows only this state, never the secret.
    var hasAuthSecret: Bool {
        authKind != .none && KeychainHelper.hasPlaylistSecret(forSlug: slug)
    }
    /// "Only when VPN is connected": when true, this playlist's
    /// channels / films are shown locked and cannot play unless a
    /// managed VPN is detected (see VpnMonitor — Apple Private
    /// Relay alone does not count, and detection is a best-effort
    /// distinction, not a guarantee). Default off.
    var vpnOnly: Bool = false

    var authKind: PlaylistAuthKind {
        get { PlaylistAuthKind(rawValue: authKindRaw) ?? .none }
        set { authKindRaw = newValue.rawValue }
    }
    /// When this playlist's channels were last fetched, and the last
    /// fetch error, if any. Nil until the first fetch (Checkpoint 2).
    var lastFetchedAt: Date?
    var lastFetchError: String?
    /// When this playlist's XMLTV guide was last fetched, and the
    /// last guide error, if any. Nil until the first guide fetch
    /// (Checkpoint 6). A playlist with no EPG URL leaves both nil.
    var epgLastFetchedAt: Date?
    var epgLastFetchError: String?

    var kind: PlaylistKind {
        get { PlaylistKind(rawValue: kindRaw) ?? .live }
        set { kindRaw = newValue.rawValue }
    }

    init(
        slug: String,
        name: String,
        url: String,
        kind: PlaylistKind,
        isEnabled: Bool = true,
        country: String = "",
        category: String = "",
        epgURL: String = "",
        epgLabel: String = "",
        authKind: PlaylistAuthKind = .none,
        authUsername: String = "",
        vpnOnly: Bool = false,
        createdAt: Date = Date()
    ) {
        self.slug = slug
        self.name = name
        self.url = url
        self.kindRaw = kind.rawValue
        self.isEnabled = isEnabled
        self.country = country
        self.category = category
        self.epgURL = epgURL
        self.epgLabel = epgLabel
        self.authKindRaw = authKind.rawValue
        self.authUsername = authUsername
        self.vpnOnly = vpnOnly
        self.createdAt = createdAt
        self.lastFetchedAt = nil
        self.lastFetchError = nil
    }
}

/// The kind of an On Demand source: an M3U playlist, one
/// Internet Archive collection, or one API-backed source (NASA).
/// Matches the config file's `type` values exactly.
enum OnDemandSourceType: String, Codable, CaseIterable {
    case m3u
    case archive_collection
    case archive_api
}

/// One On Demand source from the web app's config/playlists.json
/// (`onDemandSources`, version 2) — the frozen schema: every entry
/// has id, type, name, enabled, mediaType, licenseFilter,
/// licenseFilterQuery and notes; `m3u` adds playlistId (the id of
/// the entry in `playlists` — the URL lives only there, never
/// duplicated); `archive_collection` adds collection (the exact
/// archive.org collection identifier) and kind (the app's internal
/// key); `archive_api` adds apiBaseUrl and seedQueries.
///
/// Only the Archive / API sources are stored as rows of this model.
/// The `m3u` entries stay what they already are — VOD
/// UserPlaylists — so the existing playlist toggles, loading and
/// deletion keep working untouched; an `m3u` entry's films carry
/// the playlist's slug as their source id, an Archive / API
/// entry's films carry this row's id, and the catalog, rails,
/// search, Continue Watching and the player all filter on the one
/// combined set of switched-on ids (see OnDemandView).
///
/// No source is bundled: on a fresh install this table is empty
/// and only fills when the user imports a config file.
@Model
final class OnDemandSource {
    @Attribute(.unique) var id: String
    var typeRaw: String
    var name: String
    var isEnabled: Bool
    var mediaType: String
    var licenseFilter: String
    var licenseFilterQuery: String?
    var notes: String
    var playlistId: String?
    var collection: String?
    var kind: String?
    var apiBaseUrl: String?
    /// seedQueries, JSON-encoded array. "" means none.
    var seedQueriesJSON: String = ""
    var createdAt: Date
    /// When this source's titles were last fetched, and the last
    /// fetch error, if any. Nil until the first fetch.
    var lastFetchedAt: Date?
    var lastFetchError: String?

    var type: OnDemandSourceType {
        get { OnDemandSourceType(rawValue: typeRaw) ?? .archive_collection }
        set { typeRaw = newValue.rawValue }
    }

    var seedQueries: [String] {
        guard !seedQueriesJSON.isEmpty,
              let data = seedQueriesJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return decoded
    }

    /// The group label ingested films from this source get. The
    /// catalog reads it for Movies-vs-TV ("Internet Archive · TV"
    /// and "… Classic TV" land on TV) and for genre rails
    /// ("Cartoons & Animation" → Animation, "Prelinger /
    /// Documentaries" → Documentary) — the same mapping the M3U
    /// path uses, so no genre is ever invented.
    var filmGroup: String { name }

    /// Replace the stored seed queries.
    func setSeedQueries(_ queries: [String]) {
        guard let data = try? JSONEncoder().encode(queries),
              let json = String(data: data, encoding: .utf8)
        else { seedQueriesJSON = ""; return }
        seedQueriesJSON = json
    }

    /// Short kind label for the Settings row subtitle.
    var kindLabel: String {
        switch type {
        case .m3u: return "Playlist"
        case .archive_collection: return "Internet Archive"
        case .archive_api: return "NASA API"
        }
    }

    init(
        id: String,
        type: OnDemandSourceType,
        name: String,
        isEnabled: Bool = true,
        mediaType: String = "movies",
        licenseFilter: String = "none",
        licenseFilterQuery: String? = nil,
        notes: String = "",
        playlistId: String? = nil,
        collection: String? = nil,
        kind: String? = nil,
        apiBaseUrl: String? = nil,
        seedQueries: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.typeRaw = type.rawValue
        self.name = name
        self.isEnabled = isEnabled
        self.mediaType = mediaType
        self.licenseFilter = licenseFilter
        self.licenseFilterQuery = licenseFilterQuery
        self.notes = notes
        self.playlistId = playlistId
        self.collection = collection
        self.kind = kind
        self.apiBaseUrl = apiBaseUrl
        self.seedQueriesJSON = {
            guard let data = try? JSONEncoder().encode(seedQueries),
                  let json = String(data: data, encoding: .utf8)
            else { return "" }
            return json
        }()
        self.createdAt = createdAt
        self.lastFetchedAt = nil
        self.lastFetchError = nil
    }
}

/// One parsed channel from a user's playlist. Mirrors one entry of the
/// web app's parsed guide (a row of its `parseGuidePlaylist` output).
/// Stored locally so the Guide loads without re-downloading on every
/// launch; re-fetched when the user pulls to refresh or re-enables the
/// playlist. `hasGuideData` is set by EpgLoader's channel-index
/// pass when the playlist's guide LISTS this channel's tvg-id in
/// its <channel> section (coverage — the programmes themselves
/// are ingested right after); it is never faked.
@Model
final class GuideChannel {
    @Attribute(.unique) var key: String
    var playlistSlug: String
    var name: String
    var rawName: String
    var tvgId: String
    var logoURL: String
    /// Categories joined with ";", as the web app stores them.
    var categoriesJoined: String
    var country: String
    var quality: String
    var streamURL: String
    var referer: String
    var userAgent: String
    /// Every origin for this channel, JSON-encoded (see
    /// StreamOriginCoding). Added in Checkpoint 3: earlier rows have
    /// "" here and fall back to the single streamURL below, so no
    /// stored channel is lost by the new field.
    var originsJSON: String = ""
    var hasGuideData: Bool
    /// Stored filter projection (see CatalogProjection.swift):
    /// the values the Guide's filters need, in predicate-
    /// expressible form, computed at insert/update by
    /// ChannelProjection so the Guide can fetch pages with a
    /// FetchDescriptor instead of materialising every channel.
    /// Defaults keep SwiftData lightweight migration working;
    /// rows stored before these existed are backfilled by
    /// ProjectionBackfillStore (on a background context — see
    /// ProjectionBackfill.swift; and any
    /// refresh update recomputes them — see channelChanged).
    var isPlayable: Bool = false
    /// Categories as a padded key string (";News;Sports;") for
    /// exact-match predicate tests.
    var categoryKeys: String = ""
    /// Lowercased name, for search predicates.
    var nameSearch: String = ""
    /// Tvg-id normalised as EPG channel ids are stored, for
    /// programme-title search matching.
    var tvgKey: String = ""
    var fetchedAt: Date

    /// All origins, best first. Falls back to the single stored
    /// streamURL for rows written before Checkpoint 3.
    var origins: [StreamOrigin] {
        let decoded = StreamOriginCoding.decode(originsJSON)
        if !decoded.isEmpty { return decoded }
        guard !streamURL.isEmpty else { return [] }
        return [StreamOrigin(url: streamURL, referer: referer, userAgent: userAgent)]
    }

    /// Whether this channel has anything playable, without
    /// decoding originsJSON. `origins` above runs a fresh
    /// JSONDecoder per access, and the Guide's filter calls it
    /// for every loaded channel on every body evaluation — for a
    /// 50,000-channel Xtream playlist that was tens of thousands
    /// of JSON decodes per render, on the main thread, and the
    /// app went "not responding" during every ingest batch and
    /// every progress tick. This is the same test, from the
    /// stored strings only: a non-empty streamURL is playable,
    /// and a non-empty originsJSON (written by the parser for
    /// every channel that has an origin) is too. The one case it
    /// over-reports is a corrupt originsJSON with no usable URL
    /// in it — that row is then shown, and Play fails with its
    /// plain error, instead of the whole Guide freezing.
    var hasPlayableOrigin: Bool {
        !streamURL.isEmpty || (!originsJSON.isEmpty && originsJSON != "[]")
    }

    var categories: [String] {
        categoriesJoined.split(separator: ";").map { String($0) }
    }

    init(
        key: String,
        playlistSlug: String,
        name: String,
        rawName: String = "",
        tvgId: String = "",
        logoURL: String = "",
        categories: [String] = [],
        country: String = "",
        quality: String = "",
        streamURL: String,
        referer: String = "",
        userAgent: String = "",
        origins: [StreamOrigin] = [],
        /// Pre-encoded originsJSON (see ParsedChannel.originsJSON):
        /// when the caller parsed the channel off the main thread,
        /// pass it so the init does not re-encode per row.
        originsJSON: String? = nil,
        hasGuideData: Bool = false,
        fetchedAt: Date = Date()
    ) {
        self.key = key
        self.playlistSlug = playlistSlug
        self.name = name
        self.rawName = rawName
        self.tvgId = tvgId
        self.logoURL = logoURL
        self.categoriesJoined = categories.joined(separator: ";")
        self.country = country
        self.quality = quality
        self.streamURL = streamURL
        self.referer = referer
        self.userAgent = userAgent
        self.originsJSON = originsJSON ?? StreamOriginCoding.encode(
            origins.isEmpty && !streamURL.isEmpty
                ? [StreamOrigin(url: streamURL, referer: referer, userAgent: userAgent)]
                : origins)
        self.hasGuideData = hasGuideData
        self.fetchedAt = fetchedAt
        self.isPlayable = ChannelProjection.isPlayable(
            streamURL: streamURL, originsJSON: self.originsJSON)
        self.categoryKeys = ChannelProjection.categoryKeys(categories: categories)
        self.nameSearch = ChannelProjection.nameSearch(name: name)
        self.tvgKey = ChannelProjection.tvgKey(tvgId: tvgId)
    }

    /// Recompute the stored projection from the row's current
    /// fields. Called by every update path that rewrites a
    /// channel's fields (the refresh diff, duplicate-origin
    /// merges) and by the one-time backfill for rows stored
    /// before the projection existed.
    func refreshProjection() {
        isPlayable = ChannelProjection.isPlayable(
            streamURL: streamURL, originsJSON: originsJSON)
        categoryKeys = ChannelProjection.categoryKeys(categoriesJoined: categoriesJoined)
        nameSearch = ChannelProjection.nameSearch(name: name)
        tvgKey = ChannelProjection.tvgKey(tvgId: tvgId)
    }
}

/// One programme from an XMLTV guide, stored locally — Checkpoint 6.
/// `key` is channel id + start time, so a re-fetch replaces a
/// programme instead of duplicating it. `channelId` is the guide's
/// channel id with any "@…" suffix stripped (see EpgParser), so it
/// matches a GuideChannel's tvg-id the same way. Only programmes in
/// the useful window (started within the last hour, starting within
/// the next 12 hours) are stored; stale ones are pruned on refresh.
@Model
final class EpgProgramme {
    // A composite fetch index for the Guide's programme
    // window fetch (GuideProgrammeWindow): its predicate is
    // channelId membership + a start/end window and it sorts
    // by start, over a table that holds programmes for every
    // stored channel. (channelId, start) lets SQLite walk
    // each channel's programmes in start order inside the
    // window instead of scanning and sorting the table.
    // Lightweight schema evolution, as on VodFilm above.
    #Index<EpgProgramme>([\.channelId, \.start])
    @Attribute(.unique) var key: String
    var channelId: String
    var title: String
    var desc: String
    var start: Date
    var end: Date
    var fetchedAt: Date

    init(
        channelId: String,
        title: String,
        desc: String = "",
        start: Date,
        end: Date,
        fetchedAt: Date = Date()
    ) {
        self.key = "\(channelId)|\(Int(start.timeIntervalSince1970))"
        self.channelId = channelId
        self.title = title
        self.desc = desc
        self.start = start
        self.end = end
        self.fetchedAt = fetchedAt
    }

    /// Minutes from `now` until this programme ends, rounded up.
    func minutesLeft(from now: Date = Date()) -> Int {
        max(0, Int(ceil(end.timeIntervalSince(now) / 60)))
    }

    /// Fraction of this programme already played at `now`.
    func progress(at now: Date = Date()) -> Double {
        let total = end.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(1, max(0, now.timeIntervalSince(start) / total))
    }
}

/// A channel the user starred. Mirrors the web app's `favorites` table.
/// `key` is the merged channel key; name, tvg-id and a representative
/// stream URL are kept so the favorite is identifiable on its own.
@Model
final class Favorite {
    @Attribute(.unique) var key: String
    var name: String
    var tvgId: String
    var streamURL: String
    var createdAt: Date

    init(key: String, name: String, tvgId: String = "", streamURL: String = "", createdAt: Date = Date()) {
        self.key = key
        self.name = name
        self.tvgId = tvgId
        self.streamURL = streamURL
        self.createdAt = createdAt
    }
}

/// A channel the user played most recently, newest first.
/// Mirrors the web app's `recently_watched` table. Listed in
/// Settings → Recently Watched; removal lives in
/// RecentlyWatchedStore — deleting a row never touches the
/// channel, its playlist, or a favourite.
@Model
final class RecentlyWatched {
    @Attribute(.unique) var key: String
    var name: String
    var watchedAt: Date

    init(key: String, name: String, watchedAt: Date = Date()) {
        self.key = key
        self.name = name
        self.watchedAt = watchedAt
    }
}

/// Where the user left off in an on-demand film. Mirrors the web app's
/// `vod_resume` table. `itemJSON` is the film's display record (title,
/// year, poster, …) so Continue Watching can render before any film
/// list loads.
@Model
final class VodResume {
    @Attribute(.unique) var key: String
    var positionSeconds: Double
    var durationSeconds: Double
    var itemJSON: String
    var updatedAt: Date

    init(key: String, positionSeconds: Double = 0, durationSeconds: Double = 0, itemJSON: String = "", updatedAt: Date = Date()) {
        self.key = key
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.itemJSON = itemJSON
        self.updatedAt = updatedAt
    }
}

/// The display record stored in a VodResume row's `itemJSON`, so
/// Continue Watching can render even if the film's playlist has since
/// been removed. Decoded by the On Demand view; never faked — a row
/// whose JSON won't decode is skipped.
struct VodResumeItem: Codable {
    var title: String
    var year: Int
    var posterURL: String
    var durationSec: Int
    var group: String

    init(title: String, year: Int = 0, posterURL: String = "", durationSec: Int = 0, group: String = "") {
        self.title = title
        self.year = year
        self.posterURL = posterURL
        self.durationSec = durationSec
        self.group = group
    }
}

/// Which player engine plays a stream. Decided in exactly one
/// place — PlaybackRouting below, for film sources, and
/// LivePlaybackRouting (StreamOrigin.swift) for live origins:
/// AVPlayer for the formats it decodes natively, the VLC player
/// (MobileVLCKit, see VlcPlayback.swift) for the formats it
/// can't, and neither for the rest. Every "playable in the app"
/// answer in the app reads this routing, so the load filter,
/// the film detail's Play rows and the not-playable note can
/// never disagree about whether a title can play.
enum PlaybackEngine: Equatable, Sendable {
    case avPlayer
    case vlc
}

/// The format → engine routing table for film sources.
enum PlaybackRouting {
    /// Formats AVPlayer decodes natively.
    static let avPlayerFormats: Set<String> = ["mp4", "m3u8", "mov", "m4v"]
    /// Formats only the VLC player decodes.
    static let vlcFormats: Set<String> = ["mkv", "ts", "avi", "mpg", "mpeg", "webm"]
    /// Every format some player in the app can play.
    static var playableFormats: Set<String> { avPlayerFormats.union(vlcFormats) }

    /// The engine for one film source, from its stored format:
    /// a native format routes to AVPlayer, a VLC format to the
    /// VLC player, an extensionless Xtream /movie/ URL to
    /// AVPlayer (the panel serves a file AVPlayer resolves by
    /// content type — see VodFilmSource.isNativelyPlayable),
    /// and anything else (OGV, an unknown format, an
    /// extensionless non-Xtream URL) to no player at all.
    static func engine(format: String, url: String) -> PlaybackEngine? {
        if avPlayerFormats.contains(format) { return .avPlayer }
        if vlcFormats.contains(format) { return .vlc }
        if format == "other", PlaylistEntryClassifier.isXtreamMovie(urlString: url) {
            return .avPlayer
        }
        return nil
    }

    /// The engine for a whole film session: the first source
    /// that routes to a player, in the order the player tries
    /// them — the tapped source (preferredSourceURL) first,
    /// then the film's stored (ranked) order. A film whose best
    /// playable source is native plays through AVPlayer (so it
    /// keeps AirPlay and the mini-player); a film playable only
    /// through VLC formats plays through the VLC player. Nil
    /// when no source routes anywhere.
    static func sessionEngine(sources: [VodFilmSource], preferredSourceURL: String? = nil) -> PlaybackEngine? {
        var ordered = sources
        if let preferredSourceURL,
           let index = ordered.firstIndex(where: { $0.url == preferredSourceURL }) {
            let preferred = ordered.remove(at: index)
            ordered.insert(preferred, at: 0)
        }
        for source in ordered {
            if let engine = source.playbackEngine { return engine }
        }
        return nil
    }
}

/// One playable source for a film: a direct file URL from one of the
/// user's VOD playlists. A film merged from several playlists keeps
/// every source, best first (see VodParser's ranking), so the player
/// can fall through to the next one if the first won't play.
struct VodFilmSource: Codable, Equatable, Hashable, Sendable {
    var url: String
    /// Lowercased file extension: "mp4", "webm", "ogv", "m3u8", "mov", "mkv", "other".
    var format: String
    var playlistSlug: String
    var posterURL: String
    var durationSec: Int
    /// Headers this source's host needs, from the playlist's
    /// #EXTVLCOPT lines — sent by the local proxy, as for channels.
    var userAgent: String
    var referer: String
    /// The `Authorization` header value this source's playlist
    /// authenticates with (see PlaylistAuthKind). Attached at parse
    /// time from the playlist's Keychain secret, never typed into
    /// the playlist file. "" means no auth. Stored here so a stored
    /// film keeps playing without re-reading the Keychain on every
    /// play — but it is a header value for this device's stored
    /// copy only: it is never logged, never shown, and never
    /// synced to iCloud. Rows stored before this field decode with
    /// "" and keep working unauthenticated.
    var authorization: String = ""

    init(url: String, format: String, playlistSlug: String, posterURL: String = "", durationSec: Int = 0, userAgent: String = "", referer: String = "", authorization: String = "") {
        self.url = url
        self.format = format
        self.playlistSlug = playlistSlug
        self.posterURL = posterURL
        self.durationSec = durationSec
        self.userAgent = userAgent
        self.referer = referer
        self.authorization = authorization
    }

    /// Rank for picking the primary source: MP4 first, then HLS,
    /// then other native files, then WEBM/OGV, then anything else.
    var rank: Int {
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

    /// Whether the iPhone's native player can decode this format
    /// without any transcoding. WEBM/OGV/MKV are not natively
    /// playable — there is no on-device transcode in this build.
    var isNativelyPlayable: Bool {
        if ["mp4", "m3u8", "mov", "m4v"].contains(format) { return true }
        // Extensionless Xtream VOD: the panel serves the file
        // (in practice an MP4) at a /movie/ URL with no
        // extension, and AVPlayer resolves it by content type.
        // Without this, an Xtream film whose URL carries no
        // extension counted as unplayable and its detail offered
        // no Play at all. A bare .ts is NOT counted: AVPlayer
        // cannot play a raw transport-stream file.
        return format == "other" && PlaylistEntryClassifier.isXtreamMovie(urlString: url)
    }

    /// The player engine this source routes to — the ONE
    /// routing decision (see PlaybackRouting). Nil when no
    /// player in the app can play this source.
    var playbackEngine: PlaybackEngine? {
        PlaybackRouting.engine(format: format, url: url)
    }

    /// Whether some player in the app — AVPlayer or the VLC
    /// player — can play this source. This is the app's one
    /// "playable" definition for a source; the film-level
    /// answers (VodFilm.isPlayableInApp, the stored
    /// FilmProjection.isPlayable) and the film detail's rows
    /// and note all read it, so they can never disagree.
    var isPlayableInApp: Bool { playbackEngine != nil }
}

/// One on-demand film, merged across the user's VOD playlists.
/// Mirrors the web app's parsed VOD entries (its `parseVodPlaylist`
/// output): the same title in several sources is one card, preferring
/// MP4. Stored locally so On Demand loads without re-downloading;
/// re-fetched when the user pulls to refresh or re-enables a playlist.
/// `key` is title + year (+ episode marker), not the playlist, so a
/// film survives one of its playlists being removed as long as
/// another source remains.
@Model
final class VodFilm {
    // A fetch index on title: the catalog's paging sorts by
    // title (FilmCatalog.fetchPage / FilmCatalogStore.rawPage),
    // and without an index every offset page made SQLite sort
    // the whole table through a temporary sorter B-tree — the
    // sqlite3BtreeInsert / vdbeCompareMemStr stack in Eric's
    // Dec 8 Instruments hang. With the index, the sort reads
    // in index order. Adding an index is a lightweight,
    // non-destructive schema evolution (no attribute added,
    // removed or renamed; Core Data builds the index in
    // place over the existing store) — the same lightweight
    // path this store's earlier added-with-default fields
    // already took, so the on-device catalog survives the
    // upgrade untouched.
    #Index<VodFilm>([\.title])
    @Attribute(.unique) var key: String
    var title: String
    var year: Int
    var group: String
    var durationSec: Int
    var posterURL: String
    /// The primary (best-ranked) source's file URL.
    var fileURL: String
    var userAgent: String
    var referer: String
    /// Format of the primary source.
    var format: String
    /// Every source, JSON-encoded, best first (see VodFilmSource).
    var sourcesJSON: String
    /// Genres for this film, JSON-encoded array of canonical genre
    /// names (see VodFilmGenres). TMDB genres when the film has been
    /// enriched, else the playlist group label mapped at ingest.
    /// "" means unknown — the film still appears in All titles, just
    /// in no genre rail. Added after Checkpoint 4: earlier rows have
    /// "" here and fall back to their group label at read time (see
    /// OnDemandView.filmGenres), so no stored film is lost.
    var genresJSON: String = ""
    /// Stored filter projection (see CatalogProjection.swift /
    /// FilmProjection), mirroring GuideChannel's: the values On
    /// Demand's filters need, stored in predicate-expressible
    /// form. Defaults keep lightweight migration working; rows
    /// stored before these existed are backfilled by
    /// ProjectionBackfillStore (on a background context — see
    /// ProjectionBackfill.swift).
    var isPlayableStored: Bool = false
    var isWebmOnlyStored: Bool = false
    /// Movies vs TV, stored (see FilmProjection.kind for the
    /// signal precedence). "" means not yet classified —
    /// rows stored before this field existed; mediaKind then
    /// falls back to the legacy heuristic, and the
    /// projection backfill stamps the stored value (an
    /// added-with-default field, so the schema evolution is
    /// lightweight like the other projection fields).
    var kindStored: String = ""
    /// Canonical genres as a padded key string (";Drama;").
    var genreKeys: String = ""
    /// Lowercased title, for search predicates.
    var nameSearch: String = ""
    /// Source playlist slugs / Archive source ids as a
    /// padded key string (see FilmProjection.sourceSlugs),
    /// maintained with the other projection fields. "" means
    /// not yet stamped (rows stored before this field
    /// existed) or genuinely slugless — the projection
    /// backfill stamps the former; the counts pass treats
    /// both as "no source", which is the correct count
    /// either way.
    var sourceSlugs: String = ""
    var fetchedAt: Date

    /// Genres stored on this film, canonical names only.
    var genres: [String] {
        VodFilmGenres.decode(genresJSON)
    }

    /// Replace the stored genres, canonicalised and deduplicated.
    /// Also refreshes the genreKeys projection — enrichment calls
    /// this, so enriched genres are what the projection carries.
    func setGenres(_ genres: [String]) {
        genresJSON = VodFilmGenres.encode(genres)
        genreKeys = FilmProjection.genreKeys(genres: genres)
    }

    /// Recompute the stored projection from the row's current
    /// fields. Called by every path that rewrites sources or
    /// genres (repickPrimary covers the diff sessions' merges).
    /// Decodes sources/genres once per changed film — the diff
    /// already decodes there; the hot filter paths never do.
    func refreshProjection() {
        let list = sources
        isPlayableStored = FilmProjection.isPlayable(sources: list)
        isWebmOnlyStored = FilmProjection.isWebmOnly(sources: list)
        genreKeys = FilmProjection.genreKeys(genres: genres)
        nameSearch = FilmProjection.nameSearch(title: title)
        kindStored = FilmProjection.kind(title: title, group: group, sources: list)
        sourceSlugs = FilmProjection.sourceSlugs(sources: list)
    }

    var sources: [VodFilmSource] {
        guard !sourcesJSON.isEmpty,
              let data = sourcesJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([VodFilmSource].self, from: data)
        else {
            guard !fileURL.isEmpty else { return [] }
            return [VodFilmSource(url: fileURL, format: format, playlistSlug: "", posterURL: posterURL, durationSec: durationSec)]
        }
        return decoded
    }

    /// Whether any source belongs to this playlist slug, answered
    /// from the stored sourcesJSON string only — no JSON decode.
    /// `sources` above creates a fresh JSONDecoder on EVERY
    /// access, and the hot paths that only need this one fact —
    /// the On Demand filter (per film, per body evaluation), the
    /// diff session's stored-row scan (per film, per refresh),
    /// loadMissingFilms (per film, per tab return) — were paying
    /// tens of thousands of decodes per pass for it, the same bug
    /// 32f4dc3a fixed for channels with hasPlayableOrigin. The
    /// stored JSON is written by VodFilmCoding.encode (a stock
    /// JSONEncoder, no spaces), so the slug appears verbatim as
    /// `"playlistSlug":"<slug>"`. Rows stored before sourcesJSON
    /// existed ("") fall back to a single fileURL source whose
    /// slug is "" (see `sources`), and this answers the same way.
    func hasSource(fromSlug slug: String) -> Bool {
        if sourcesJSON.isEmpty { return slug.isEmpty && !fileURL.isEmpty }
        return sourcesJSON.contains("\"playlistSlug\":\"\(slug)\"")
    }

    /// Whether any source belongs to one of these slugs, or has
    /// no slug at all (a source stored before per-source slugs
    /// existed — there is no source to check it against, so it
    /// stays visible, as in the decoded check this replaces).
    /// Stored-string only, like hasSource(fromSlug:).
    func hasSourceFromAnySlug(_ slugs: Set<String>) -> Bool {
        if sourcesJSON.isEmpty { return !fileURL.isEmpty }
        if sourcesJSON.contains("\"playlistSlug\":\"\"") { return true }
        return slugs.contains { sourcesJSON.contains("\"playlistSlug\":\"\($0)\"") }
    }

    /// `isPlayable` answered from the stored strings only, for
    /// the hot filter paths (see hasSource(fromSlug:) for why).
    /// The one case it over-reports is a corrupt sourcesJSON that
    /// will not decode, with no fileURL — that row is then shown,
    /// and Play fails with its plain error, instead of every
    /// filter pass paying for a decode (the same trade
    /// GuideChannel.hasPlayableOrigin makes).
    var hasStoredPlayableSource: Bool {
        if sourcesJSON == "[]" { return false }
        return !sourcesJSON.isEmpty || !fileURL.isEmpty
    }

    /// True when every source is WEBM/OGV — nothing the native
    /// player can decode. Honoured by the Hide WEBM-only toggle.
    var isWebmOnly: Bool {
        let list = sources
        return !list.isEmpty && list.allSatisfy { ["webm", "ogv"].contains($0.format) }
    }

    /// True when at least one source routes to a player in
    /// the app — AVPlayer natively, or the VLC player for
    /// MKV / TS / AVI / MPEG / WEBM (see PlaybackRouting).
    /// This is what "Local only" filters on, and what the
    /// film detail's Play buttons are gated on.
    var isPlayableInApp: Bool {
        sources.contains { $0.isPlayableInApp }
    }

    /// True when at least one source is a known video file at all.
    /// Honoured by the Hide-no-playable-source toggle.
    var isPlayable: Bool {
        !sources.isEmpty
    }

    /// Movies vs TV, for the segmented control and every
    /// other reader: the STORED kind (kindStored, classified
    /// once by FilmProjection.kind from the strongest signal
    /// — /series/ vs /movie/ URL structure, then group
    /// metadata, then title markers). This used to be a
    /// computed property doing string matching on every
    /// access — per film, per filter pass, per render — and
    /// it recognised only the contiguous "S01E04" marker, so
    /// a series with spaced markers ("S01 E04"), a
    /// genre-named group and /series/ URLs was classified a
    /// film and its episodes filled the Movies tab. A row
    /// not yet stamped (kindStored == "", stored before the
    /// field existed and not yet backfilled) falls back to
    /// the legacy heuristic below, so its behaviour is
    /// unchanged until the backfill reaches it.
    var mediaKind: String {
        if !kindStored.isEmpty { return kindStored }
        return Self.legacyMediaKind(title: title, group: group)
    }

    /// The pre-stored-kind heuristic, kept verbatim as the
    /// fallback for unstamped rows: a TV group label, or a
    /// contiguous season/episode marker in the title, means
    /// TV; everything else is a movie.
    static func legacyMediaKind(title: String, group: String) -> String {
        let group = group.lowercased()
        if group.contains("tv") || group.contains("series") || group.contains("show")
            || group.contains("episode") || group.contains("season") {
            return "tv"
        }
        let title = title.lowercased()
        if title.range(of: "s\\d{1,2}e\\d{1,2}", options: .regularExpression) != nil {
            return "tv"
        }
        return "movies"
    }

    init(
        key: String,
        title: String,
        year: Int = 0,
        group: String = "Movies",
        durationSec: Int = 0,
        posterURL: String = "",
        fileURL: String,
        userAgent: String = "",
        referer: String = "",
        format: String = "",
        sources: [VodFilmSource] = [],
        genres: [String] = [],
        /// Pre-encoded sourcesJSON (see ParsedFilm.sourcesJSON):
        /// when the caller parsed the film off the main thread,
        /// pass it so the init does not re-encode per row.
        sourcesJSON: String? = nil,
        fetchedAt: Date = Date()
    ) {
        self.key = key
        self.title = title
        self.year = year
        self.group = group
        self.durationSec = durationSec
        self.posterURL = posterURL
        self.fileURL = fileURL
        self.userAgent = userAgent
        self.referer = referer
        self.format = format
        let effectiveSources = sources.isEmpty && !fileURL.isEmpty
            ? [VodFilmSource(url: fileURL, format: format, playlistSlug: "", posterURL: posterURL, durationSec: durationSec)]
            : sources
        self.sourcesJSON = sourcesJSON ?? VodFilmCoding.encode(effectiveSources)
        self.genresJSON = VodFilmGenres.encode(genres)
        self.isPlayableStored = FilmProjection.isPlayable(sources: effectiveSources)
        self.isWebmOnlyStored = FilmProjection.isWebmOnly(sources: effectiveSources)
        self.genreKeys = FilmProjection.genreKeys(genres: genres)
        self.nameSearch = FilmProjection.nameSearch(title: title)
        self.kindStored = FilmProjection.kind(title: title, group: group, sources: effectiveSources)
        self.sourceSlugs = FilmProjection.sourceSlugs(sources: effectiveSources)
        self.fetchedAt = fetchedAt
    }

    /// Re-pick the primary source from `sources` (best rank first)
    /// and rewrite the denormalised fields. Call after sources change.
    func repickPrimary() {
        let sorted = sources.sorted { $0.rank < $1.rank }
        guard let best = sorted.first else { return }
        sourcesJSON = VodFilmCoding.encode(sorted)
        fileURL = best.url
        format = best.format
        posterURL = best.posterURL.isEmpty ? posterURL : best.posterURL
        userAgent = best.userAgent
        referer = best.referer
        if durationSec == 0 {
            durationSec = sorted.compactMap { $0.durationSec }.max() ?? 0
        }
        refreshProjection()
    }
}

/// The film detail's not-playable note, derived from ALL of a
/// film's sources. It used to be a hard-coded "(WEBM only)"
/// string shown for any film with no natively playable source —
/// wrong for an MKV-only film, and for a WEBM+MKV film it named
/// one format and ignored the other. Now: no note at all when
/// any source routes to a player in the app (AVPlayer, or the
/// VLC player for MKV / TS / AVI / MPEG / WEBM — see
/// PlaybackRouting); otherwise the note names every distinct
/// format present. The all-WEBM/OGV case keeps the older, more
/// specific wording (nothing the players can decode, and no
/// on-device conversion in this build) — in practice that is
/// now the OGV-only case, WEBM itself being VLC-playable.
enum FilmPlayabilityNote {
    static func text(sources: [VodFilmSource]) -> String? {
        guard !sources.isEmpty else { return nil }
        guard !sources.contains(where: { $0.isPlayableInApp }) else { return nil }
        var formats: [String] = []
        for source in sources {
            let name = displayName(for: source.format)
            if !formats.contains(name) { formats.append(name) }
        }
        if formats.allSatisfy({ $0 == "WEBM" || $0 == "OGV" }) {
            return "\(listText(formats)) only — this title can't play on iPhone, and this app doesn't convert it on-device."
        }
        switch formats.count {
        case 1:
            return "This title's only source is \(formats[0]) — the iPhone can't play it in the app."
        case 2:
            return "This title's sources are \(listText(formats)) — the iPhone can't play either in the app."
        default:
            return "This title's sources are \(listText(formats)) — the iPhone can't play any of them in the app."
        }
    }

    /// Display name for one source format: the uppercased
    /// extension, or a plain label for an unknown one.
    static func displayName(for format: String) -> String {
        if format.isEmpty || format == "other" { return "Unknown format" }
        return format.uppercased()
    }

    /// "A", "A and B", "A, B and C".
    static func listText(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and \(names[names.count - 1])"
        }
    }
}

/// One row of the film detail's library-sources section, as a
/// plain value so the section's content is testable without a
/// view: the film's sources on switched-on, non-VPN-locked
/// playlists — playable ones actionable, unplayable ones listed
/// with a can't-play label. A film with sources on an enabled
/// playlist always produces rows, playable or not, so it never
/// presents as if it had no sources.
struct LibrarySourceRow: Equatable {
    let url: String
    let format: String
    let isPlayable: Bool
}

enum LibrarySources {
    static func rows(sources: [VodFilmSource], enabledSourceIds: Set<String>, vpnLockedSlugs: Set<String>) -> [LibrarySourceRow] {
        sources.compactMap { source in
            if !source.playlistSlug.isEmpty {
                guard enabledSourceIds.contains(source.playlistSlug) else { return nil }
                guard !vpnLockedSlugs.contains(source.playlistSlug) else { return nil }
            }
            return LibrarySourceRow(url: source.url, format: source.format, isPlayable: source.isPlayableInApp)
        }
    }
}

/// Genre rails for On Demand. The canonical genre list is the web
/// app's: Action, Adventure, Animation, Comedy, Crime, Documentary,
/// Drama, Family, Horror, Romance, Sci-Fi, Thriller.
///
/// A film's genres come from TMDB when it has been enriched, else
/// from its playlist group label mapped here. Only a group label
/// that literally names a genre (or a plain synonym of one, e.g.
/// "Science Fiction" or "Documentaries") maps to a genre — a
/// generic group like "Movies" or "Feature Films" maps to nothing,
/// so no genre is ever invented for a title. A film with no known
/// genre appears in All titles, just in no genre rail.
enum VodFilmGenres {
    static let canonical: [String] = [
        "Action", "Adventure", "Animation", "Comedy", "Crime",
        "Documentary", "Drama", "Family", "Horror", "Romance",
        "Sci-Fi", "Thriller",
    ]

    /// Canonical name for a TMDB genre name, or nil when TMDB's
    /// genre is not one of the canonical twelve (e.g. Western, War,
    /// Music) — those titles simply get no rail from that genre.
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

    /// Canonical names for a list of TMDB genre names, in canonical
    /// order, deduplicated.
    static func canonicalNames(_ names: [String]) -> [String] {
        let mapped = names.compactMap(canonicalName)
        return canonical.filter { mapped.contains($0) }
    }

    /// Genres for a playlist group label, in canonical order. A
    /// label naming several genres ("Action & Adventure") yields
    /// several; a generic label yields none.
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

    static func encode(_ genres: [String]) -> String {
        let unique = canonical.filter { genres.contains($0) }
        guard let data = try? JSONEncoder().encode(unique),
              let json = String(data: data, encoding: .utf8)
        else { return "" }
        return json
    }

    static func decode(_ json: String) -> [String] {
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return canonical.filter { decoded.contains($0) }
    }
}

enum VodFilmCoding {
    static func encode(_ sources: [VodFilmSource]) -> String {
        guard let data = try? JSONEncoder().encode(sources) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func decode(_ json: String) -> [VodFilmSource] {
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let sources = try? JSONDecoder().decode([VodFilmSource].self, from: data)
        else { return [] }
        return sources.filter { !$0.url.isEmpty }
    }

    /// Format of a file URL, from its extension (query string stripped).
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
}

/// Keys for the app's persisted settings, stored in UserDefaults.
/// These mirror the web app's `settings` table keys of the same names.
enum AppSettingsKey {
    static let lastTab = "lastTab"
    static let favoritesOnly = "favOnly"
    static let onlyGuideData = "onlyGuide"
    static let localOnly = "localOnly"
    static let hideUnplayable = "hideUnplayable"
    static let hideWebmOnly = "hideWebmOnly"
    static let adultVisible = "adultVisible"
    static let moviesOrTV = "vodMode" // "movies" or "tv"
    static let showTmdbDetails = "showTmdbDetails"
    static let showWhereToWatch = "showWhereToWatch"
    static let showTrending = "showTrending"
    static let showSuggestions = "showSuggestions"
    static let showFeatured = "showFeatured"
    static let showCuratedRails = "showCuratedRails"
    static let showDecadeRails = "showDecadeRails"
    /// One toggle per On Demand section / rail (see OnDemandView):
    /// every section defaults to on, so a fresh install looks
    /// exactly as before — a toggle only ever hides.
    static let showContinueWatching = "showContinueWatching"
    static let showImportedVideos = "showImportedVideos"
    static let showNewlyAdded = "showNewlyAdded"
    static let showHighestRated = "showHighestRated"
    static let showGenreRails = "showGenreRails"
    /// Hidden rails, one JSON-encoded string set per family (see
    /// HiddenRailSet): the per-genre, per-curated-list and
    /// per-decade switches. "" means nothing hidden.
    static let hiddenGenreRails = "hiddenGenreRails"
    static let hiddenCuratedRails = "hiddenCuratedRails"
    static let hiddenDecadeRails = "hiddenDecadeRails"
    /// Featured today snapshot (see OnDemandView.FeaturedSnapshot),
    /// JSON-encoded: "<date>|<pick>" — the pick is chosen once per
    /// day and survives reloads, so the hero never churns while
    /// its pool is still loading.
    static let featuredToday = "featuredToday"
    /// Default filters the Guide opens with (Checkpoint 8). "" means
    /// no default (all countries / all categories); "xx" as a default
    /// country means channels with no country stored, the web app's
    /// convention for unknown country.
    static let defaultGuideCountry = "defaultGuideCountry"
    static let defaultGuideCategory = "defaultGuideCategory"
    /// Id of the active viewing profile (see Profiles.swift).
    /// Stored in UserDefaults so it can sync via iCloud.
    static let activeProfileId = "activeProfileId"
    /// Whether the user has picked a profile on the first-launch
    /// picker (see ProfileGateView). Local-only, deliberately NOT
    /// synced: a fresh install on another device asks again, and an
    /// upgrade — where a profile was already active — sets it
    /// silently instead of prompting.
    static let profileChosen = "profileChosen"
}

/// A hidden-rail set: the ids of the On Demand rails the user
/// switched off in one family, JSON-encoded in one UserDefaults
/// string (see AppSettingsKey.hiddenGenreRails /
/// hiddenCuratedRails / hiddenDecadeRails). One key per family
/// keeps the 12 genre rails, the 8 curated lists and the
/// open-ended decades from needing a UserDefaults key each; a
/// missing or corrupt value means "nothing hidden", so every rail
/// defaults to on. A rail id is the genre name ("Action"), a
/// curated list's rawValue ("popular-movie"), or a decade label
/// ("1990s") — in each case the same string the rail is built
/// from, so a hidden id can never name a rail that does not exist.
enum HiddenRailSet {
    static func decode(_ raw: String) -> Set<String> {
        guard !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let ids = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(ids)
    }

    static func encode(_ ids: Set<String>) -> String {
        guard let data = try? JSONEncoder().encode(Array(ids).sorted()),
              let json = String(data: data, encoding: .utf8)
        else { return "" }
        return json
    }
}
