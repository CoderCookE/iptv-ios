// SharedTypes.swift
//
// The layer-neutral shared definitions extracted from
// v1's Models.swift at the M10 cutover (docs/REBUILD.md
// B.6/B.7): the enums and key tables BOTH layers were
// built on, which the v2 layer keeps using verbatim —
// playlist kind/auth raw values (the stored format of
// PlaylistV2 rows and of the config file), the On
// Demand source types, the playback routing table
// (the one "playable" definition, A.7), the
// UserDefaults settings keys, and the hidden-rail set
// encoding. They live here, out of the v1 model file,
// so Models.swift can be deleted with the rest of the
// v1 layer. Definitions are byte-identical to the
// originals; only the home changed.

import Foundation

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

/// The kind of an On Demand source: an M3U playlist, one
/// Internet Archive collection, or one API-backed source (NASA).
/// Matches the config file's `type` values exactly.
enum OnDemandSourceType: String, Codable, CaseIterable {
    case m3u
    case archive_collection
    case archive_api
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
        if EntryClassifierV2.isXtreamVod(urlString: url) {
            // IngestRouting's rule, same words: the panel
            // said VOD, an unknown extension is VLC's to
            // try, never no player at all.
            return format == "other" ? .avPlayer : .vlc
        }
        return nil
    }

    // M10 note: v1's sessionEngine(sources:) over
    // [VodFilmSource] does not move with the table —
    // the v2 layer ported that rule over its own
    // values in PlaybackSessionV2 (see its header),
    // and engine(format:url:) above now reads the
    // v2 classifier (EntryClassifierV2.isXtreamMovie,
    // IngestParsing.swift) for the Xtream /movie/
    // case. The routing table itself is unchanged.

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
    /// Per-profile switch (Dec 19, 2026): adult content
    /// is never recorded into Recently Watched / Continue
    /// Watching while on. A ProfileSettings field like
    /// adultVisible, mirrored here by ProfileStoreV2.apply.
    static let hideAdultInRecentlyWatched = "hideAdultInRecentlyWatched"
    /// The active profile's kind ("standard" / "kids"),
    /// written by ProfileStoreV2.apply so every surface can
    /// enforce kids rules without fetching the profile.
    static let activeProfileKind = "activeProfileKind"
    /// The active kids profile's approved keys, JSON
    /// arrays written by ProfileStoreV2.apply (the profile
    /// row is the record; these are the filters' snapshot).
    static let kidsApprovedFilms = "kidsApprovedFilms"
    static let kidsApprovedChannels = "kidsApprovedChannels"
    static let kidsHiddenFilms = "kidsHiddenFilms"
    static let kidsMovieCeiling = "kidsMovieCeiling"
    static let kidsTVCeiling = "kidsTVCeiling"
    static let kidsRequirePinToSwitch = "kidsRequirePinToSwitch"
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
    /// Adaptive buffer choice (AdaptiveBufferV2): "auto"
    /// or a fixed number of seconds. Local to the device
    /// on purpose - the A8 TV and the phone want different
    /// answers, so this never syncs.
    static let bufferMode = "bufferModeV2"
    /// Stream quality choice (HlsQualityV2), device-local.
    static let qualityMode = "qualityModeV2"
    /// VLC decoding choice (VlcDecodeV2): "auto",
    /// "hardware" or "software". Local to the device on
    /// purpose, like the buffer - the A8 TV and the phone
    /// want different answers, so this never syncs.
    static let decodeMode = "decodeModeV2"
    /// Weak-stream experiment choice (WeakStreamV2):
    /// "auto", "on" or "off". Device-local for the same
    /// reason as decodeMode - the A8 TV and the phone
    /// want different answers.
    static let weakStreamMode = "weakStreamModeV2"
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

/// The manual Referer / User-Agent overrides for one
/// playlist (Eric's decision, Dec 10, 2026), as a plain
/// value, plus THE precedence rule in one place — playback,
/// playlist fetches, and guide fetches all read it here, so
/// they can never disagree:
///
///   - a non-empty manual override WINS over the headers
///     the playlist file itself supplied for a channel or
///     film source (`#EXTVLCOPT`, EXTINF attributes, pipe
///     suffixes) — that is what "override" means;
///   - an empty override leaves the playlist-supplied
///     headers (or the fetch's own default User-Agent)
///     exactly as they were;
///   - Referer and User-Agent override INDEPENDENTLY:
///     setting one never disturbs the other;
///   - whitespace is trimmed, and whitespace-only counts
///     as empty.
///
/// Overrides are applied at play / fetch time only. The
/// stored ChannelOriginV2 / FilmSourceV2 rows keep what the
/// playlist file said, so clearing an override restores the
/// original behaviour with no re-ingest. Plain header
/// strings, never credential material: Authorization stays
/// Keychain-only and is not part of this value.
struct PlaylistHeaderOverrides: Equatable, Sendable {
    var referer: String
    var userAgent: String

    init(referer: String = "", userAgent: String = "") {
        self.referer = referer.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// No overrides at all.
    static let none = PlaylistHeaderOverrides()

    var isEmpty: Bool { referer.isEmpty && userAgent.isEmpty }

    /// The headers one origin / source actually plays with.
    struct Resolved: Equatable, Sendable {
        var referer: String
        var userAgent: String
    }

    /// Apply the precedence rule to the headers the playlist
    /// file supplied for one channel origin or film source.
    func resolved(playlistReferer: String, playlistUserAgent: String) -> Resolved {
        Resolved(
            referer: referer.isEmpty ? playlistReferer : referer,
            userAgent: userAgent.isEmpty ? playlistUserAgent : userAgent)
    }

    /// Stamp the overrides onto a fetch request whose
    /// defaults are already set (the playlist / guide fetch
    /// builders pick a default User-Agent first): a non-empty
    /// override replaces its header, an empty one touches
    /// nothing.
    func apply(to request: inout URLRequest) {
        if !referer.isEmpty {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
    }
}
