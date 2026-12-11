// RebuildModels.swift
//
// The v2 schema — Milestone 1 of the rebuild (see
// docs/REBUILD.md, Part B.1, for the contract this file
// implements and Part A for the evidence behind it).
//
// The design rules, applied to every entity below:
//   - Identity is a namespaced unique key (lesson L4: a
//     unique key encodes every dimension of its identity).
//   - Every field a filter, sort, count or search touches is
//     a stored scalar. Sources and origins are RECORDS
//     (FilmSourceV2 / ChannelOriginV2), not JSON — the
//     sourcesJSON lesson (A.4): if a value would be computed
//     from decoded JSON in a loop, the schema is wrong.
//   - No @Relationship anywhere: references are keys (slug /
//     filmKey / channelKey) and every join is an indexed
//     fetch by key. Relationships add faulting and
//     inverse-maintenance costs at 100k scale and complicate
//     the actor / context story (B.1).
//   - No credential material on any catalog row (B.8.2):
//     auth resolves at play time from PlaylistV2 + Keychain.
//   - Rows are pure records. Derivation (classification,
//     projections, playability roll-ups) lives in the ingest
//     layer (M2) and is written into the stored fields there;
//     these inits store what they are given.
//
// The V2 suffix is a coexistence device — these types compile
// alongside the v1 models in the same module until cutover
// (B.6) — and it is permanent: honest versioning of the store
// schema. Nothing in this file is in the app's v1
// ModelContainer; RebuildSchema (RebuildStore.swift) builds
// the separate v2 container.

import Foundation
import SwiftData

// MARK: - Playlists and sources (user-scale tables)

/// A playlist the user added. Mirrors v1's UserPlaylist —
/// that shape was right (a small, user-bounded table read
/// whole) and is kept. Only the kind and the username are
/// stored for auth; the secret itself lives in the Keychain
/// under this playlist's slug, never in SwiftData.
@Model
final class PlaylistV2 {
    @Attribute(.unique) var slug: String
    var name: String
    var url: String
    var kindRaw: String
    var isEnabled: Bool
    var country: String
    var category: String
    var epgURL: String
    var epgLabel: String
    var authKindRaw: String = "none"
    var authUsername: String = ""
    /// "Only when a managed VPN is connected" (see v1's
    /// VpnMonitor semantics: Apple Private Relay alone does
    /// not count). Default off.
    var vpnOnly: Bool = false
    /// Manual Referer / User-Agent overrides for this
    /// playlist (Dec 10, 2026): "" means none. A non-empty
    /// value wins over the headers the playlist file
    /// supplied per channel / film source, each field
    /// independently — the rule lives in
    /// PlaylistHeaderOverrides (SharedTypes.swift), applied
    /// at play / fetch time, never written onto catalog
    /// rows. Plain header strings, not credentials.
    /// Defaulted stored properties, so SwiftData's inferred
    /// lightweight migration adds them to an existing
    /// "iptv-v2" store in place (RebuildSchema has no
    /// versioned schema / migration plan to extend — see
    /// RebuildStore.swift); existing rows read "".
    var refererOverride: String = ""
    var userAgentOverride: String = ""
    var createdAt: Date
    var lastFetchedAt: Date?
    var lastFetchError: String?
    var epgLastFetchedAt: Date?
    var epgLastFetchError: String?
    /// The last guide match pass's facts (Dec 10, 2026 -
    /// "Guide matched 2,128 of 23,596" explained nothing):
    /// how many channels the guide itself lists, and how
    /// many of ours matched only by id variant or by name.
    /// Defaulted, so lightweight migration adds them in
    /// place (the header-overrides precedent above); zero
    /// until the next guide fetch stamps them.
    var epgGuideChannelCount: Int = 0
    var epgMatchedByVariantCount: Int = 0
    var epgMatchedByNameCount: Int = 0
    /// Channels the last guide load skipped because no
    /// profile can see them (Dec 10, 2026 - EpgWantedLogicV2),
    /// so the verdict can say so instead of silently
    /// changing its denominator. Defaulted, lightweight
    /// migration as above.
    var epgSkippedChannelCount: Int = 0
    /// A guide refetch is owed: a category was shown again
    /// or a channel approved for kids after the last load
    /// skipped it. Rows say Loading... while this stands,
    /// the Guide triggers the fetch, and the ingest clears
    /// it - never Unknown forever.
    var epgRefetchOwed: Bool = false
    /// The profile that added this source (Dec 11, 2026,
    /// Eric: "make sure that turning on a new profile
    /// doesn't automatically turn it on for everyone" -
    /// clarified: adding a new SOURCE). "" on rows that
    /// predate the rule (and the one-time setup copy),
    /// which keep the old absent-entry behavior so nothing
    /// a household already watches turns off. A row with
    /// an adder is on, absent an explicit per-profile
    /// switch, only for that profile - SourceEnablementV2.
    /// Defaulted, lightweight migration as above.
    var addedByProfileId: String = ""

    var kind: PlaylistKind {
        get { PlaylistKind(rawValue: kindRaw) ?? .live }
        set { kindRaw = newValue.rawValue }
    }

    var authKind: PlaylistAuthKind {
        get { PlaylistAuthKind(rawValue: authKindRaw) ?? .none }
        set { authKindRaw = newValue.rawValue }
    }

    /// The manual header overrides as the shared value
    /// (trimmed; whitespace-only reads as none).
    var headerOverrides: PlaylistHeaderOverrides {
        PlaylistHeaderOverrides(referer: refererOverride, userAgent: userAgentOverride)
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
        refererOverride: String = "",
        userAgentOverride: String = "",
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
        self.refererOverride = refererOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userAgentOverride = userAgentOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        self.createdAt = createdAt
    }
}

/// One On Demand source from the config file's
/// `onDemandSources` (Archive / API sources only — `m3u`
/// entries are PlaylistV2 rows, as in v1, and films reference
/// the one combined set of source ids). seedQueriesJSON is
/// one of the three justified blobs (B.1): a settings-scale
/// list on a user-scale table, read whole per source load,
/// never looked inside for more than one row at a time.
@Model
final class OnDemandSourceV2 {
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
    var seedQueriesJSON: String = ""
    var createdAt: Date
    var lastFetchedAt: Date?
    var lastFetchError: String?
    /// The profile that added this source; "" on legacy
    /// rows. See PlaylistV2.addedByProfileId and
    /// SourceEnablementV2. Defaulted, lightweight
    /// migration.
    var addedByProfileId: String = ""

    var type: OnDemandSourceType {
        get { OnDemandSourceType(rawValue: typeRaw) ?? .archive_collection }
        set { typeRaw = newValue.rawValue }
    }

    /// The seed queries, decoded from seedQueriesJSON.
    /// "" means none. (v1 OnDemandSource.seedQueries,
    /// verbatim.)
    var seedQueries: [String] {
        guard !seedQueriesJSON.isEmpty,
              let data = seedQueriesJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return decoded
    }

    /// Replace the stored seed queries.
    func setSeedQueries(_ queries: [String]) {
        guard let data = try? JSONEncoder().encode(queries),
              let json = String(data: data, encoding: .utf8)
        else { seedQueriesJSON = ""; return }
        seedQueriesJSON = json
    }

    /// The group label ingested films from this source
    /// get (v1: filmGroup is the source's name).
    var filmGroup: String { name }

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
        seedQueriesJSON: String = "",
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
        self.seedQueriesJSON = seedQueriesJSON
        self.createdAt = createdAt
    }
}

// MARK: - Channels and origins (catalog-scale)

/// One parsed live channel. The filter fields the Guide
/// needs (isPlayable, categoryKeys, nameSearch, tvgKey) are
/// stored scalars computed by the ingest layer — the
/// CatalogProjection values, kept; what is GONE is
/// originsJSON: origins are ChannelOriginV2 records, and the
/// primary origin is denormalised onto the row so list
/// rendering never joins.
@Model
final class ChannelV2 {
    #Index<ChannelV2>([\.playlistSlug])
    @Attribute(.unique) var key: String
    var playlistSlug: String
    var name: String
    var rawName: String
    var tvgId: String
    var logoURL: String
    var country: String
    var quality: String
    /// Denormalised from the rank-0 origin at ingest.
    var primaryStreamURL: String
    var primaryReferer: String
    var primaryUserAgent: String
    /// Coverage from the EPG channel-index pass (A.6): the
    /// playlist's guide lists this channel's tvg-id. Never
    /// faked.
    var hasGuideData: Bool
    // Stored filter fields (ingest-computed, B.1).
    var isPlayable: Bool = false
    /// Categories as a padded key string (";News;Sports;") —
    /// the padding is what makes a contains test exact.
    var categoryKeys: String = ""
    /// Lowercased name, for search.
    var nameSearch: String = ""
    /// Tvg-id normalised as EPG channel ids are stored.
    var tvgKey: String = ""
    var fetchedAt: Date

    init(
        key: String,
        playlistSlug: String,
        name: String,
        rawName: String = "",
        tvgId: String = "",
        logoURL: String = "",
        country: String = "",
        quality: String = "",
        primaryStreamURL: String,
        primaryReferer: String = "",
        primaryUserAgent: String = "",
        hasGuideData: Bool = false,
        isPlayable: Bool = false,
        categoryKeys: String = "",
        nameSearch: String = "",
        tvgKey: String = "",
        fetchedAt: Date = Date()
    ) {
        self.key = key
        self.playlistSlug = playlistSlug
        self.name = name
        self.rawName = rawName
        self.tvgId = tvgId
        self.logoURL = logoURL
        self.country = country
        self.quality = quality
        self.primaryStreamURL = primaryStreamURL
        self.primaryReferer = primaryReferer
        self.primaryUserAgent = primaryUserAgent
        self.hasGuideData = hasGuideData
        self.isPlayable = isPlayable
        self.categoryKeys = categoryKeys
        self.nameSearch = nameSearch
        self.tvgKey = tvgKey
        self.fetchedAt = fetchedAt
    }
}

/// One playable origin for a channel — a first-class record
/// where v1 stored a JSON array on the channel row. Fetched
/// for exactly one channel at detail / play time (an indexed
/// fetch by channelKey), so it is bounded by construction.
/// There is deliberately NO authorization field (B.8.2): the
/// proxy resolves the header from the origin's playlist +
/// Keychain when the play starts.
@Model
final class ChannelOriginV2 {
    #Index<ChannelOriginV2>([\.channelKey])
    /// "<channelKey>#<rank>" — the rank is part of the
    /// identity, so a re-ingest replaces origins in place.
    @Attribute(.unique) var id: String
    var channelKey: String
    var url: String
    var referer: String
    var userAgent: String
    var rank: Int

    init(channelKey: String, url: String, referer: String = "",
         userAgent: String = "", rank: Int) {
        self.id = "\(channelKey)#\(rank)"
        self.channelKey = channelKey
        self.url = url
        self.referer = referer
        self.userAgent = userAgent
        self.rank = rank
    }
}

// MARK: - Films and film sources (catalog-scale)

/// One on-demand film, merged across the user's sources.
/// `key` is the merge identity from A.6 (VodParser.mergeKey:
/// "vod|<lowercased title>|<year>" plus an episode-marker
/// suffix) — identical to v1's keys, which keeps identity
/// semantics comparable with the reference build's; no
/// catalog data migrates from v1's store (fresh start, B.6).
///
/// `kind` is ALWAYS stamped at ingest (the classifier runs
/// there); there is no unstamped state and no read-time
/// fallback (B.8.11). `genreKeys` IS the genre storage: the
/// canonical genre set is closed at twelve, so the padded
/// key string is a complete representation, not a projection
/// of a blob — genresJSON does not exist in v2. The primary
/// source is denormalised onto the row so cards never join;
/// the full source list is FilmSourceV2 records. There is
/// deliberately no `sources` accessor and no sourceSlugs
/// field: per-source questions are indexed queries over
/// FilmSourceV2 (B.1, B.2).
@Model
final class FilmV2 {
    // Title: the A–Z paging sort (lesson L3 — the unindexed
    // sort was the Dec 8 sorter B-tree hang). Kind+title+key:
    // the mode-filtered paging path, the app's primary one,
    // carrying the WHOLE sort the grid asks for (Dec 10 mode
    // swap: rawPage sorts by title then key for stable
    // offsets, and a kind+title index alone does not provide
    // that order — the store is free to sort the mode again
    // on every page, a table scan wearing a predicate's
    // costume at 1.17M rows). Inferred lightweight migration
    // builds it in place on first launch; that launch pays
    // the index build once.
    #Index<FilmV2>([\.title], [\.kind, \.title, \.key], [\.showKey],
        [\.kind, \.isCatalogCard, \.title, \.key])
    @Attribute(.unique) var key: String
    var title: String
    var year: Int
    var group: String
    var durationSec: Int
    var posterURL: String
    /// "movies" or "tv" (FilmProjection.kind's values),
    /// decided once at ingest by the A.6 precedence.
    var kind: String
    /// Canonical genres as a padded key string (";Drama;").
    var genreKeys: String = ""
    /// Lowercased title, for search.
    var nameSearch: String = ""
    /// Stored roll-ups over the film's sources (ingest-
    /// computed from PlaybackRouting's verdicts).
    var isPlayable: Bool = false
    var isWebmOnly: Bool = false
    /// Denormalised from the best-ranked source at ingest.
    var primaryURL: String = ""
    var primaryFormat: String = ""
    /// Series grouping (Dec 10, 2026). Defaulted for
    /// lightweight migration: existing rows are ungrouped
    /// cards until the resumable backfill stamps them, and
    /// the grouped view flips only when that pass finishes
    /// (SeriesGroupingV2.swift). "" showKey = a movie or a
    /// TV row with no SxxExx marker, which stays its own
    /// card, never guessed into a show.
    var showKey: String = ""
    var showTitle: String = ""
    var showNameSearch: String = ""
    var season: Int = 0
    var episode: Int = 0
    var episodeTitle: String = ""
    /// The one row that carries this title in browse:
    /// every movie/singleton, and exactly one episode per
    /// show. Ignored until grouping is ready, so a half-
    /// finished backfill can never half-group TV mode.
    var isCatalogCard: Bool = true
    /// False until grouping bookkeeping has seen this TV
    /// row. The backfill/reconcile predicates on it, so a
    /// kill, a crash or a concurrent load resumes by
    /// construction instead of trusting an offset.
    var seriesStamped: Bool = false
    /// Denormalised onto the card row at bookkeeping
    /// boundaries so cards never join. Zero on non-cards.
    var showEpisodeCount: Int = 0
    var showSeasonCount: Int = 0
    /// US certification stamped from TMDB (PRD #6):
    /// "PG", "TV-Y7", "" = unrated/unknown. Episodes
    /// carry their show's. Defaulted, lightweight
    /// migration; kid screens read this stamp only.
    var usCertification: String = ""
    /// The parent-started ratings pass has asked TMDB
    /// about this title (matched or not), so a resumed
    /// pass moves on instead of re-asking forever.
    var certificationChecked: Bool = false
    var fetchedAt: Date

    init(
        key: String,
        title: String,
        year: Int = 0,
        group: String = "Movies",
        durationSec: Int = 0,
        posterURL: String = "",
        kind: String,
        genreKeys: String = "",
        nameSearch: String = "",
        isPlayable: Bool = false,
        isWebmOnly: Bool = false,
        primaryURL: String = "",
        primaryFormat: String = "",
        fetchedAt: Date = Date()
    ) {
        self.key = key
        self.title = title
        self.year = year
        self.group = group
        self.durationSec = durationSec
        self.posterURL = posterURL
        self.kind = kind
        self.genreKeys = genreKeys
        self.nameSearch = nameSearch
        self.isPlayable = isPlayable
        self.isWebmOnly = isWebmOnly
        self.primaryURL = primaryURL
        self.primaryFormat = primaryFormat
        self.fetchedAt = fetchedAt
    }
}


/// One show's bookkeeping (Dec 10, 2026 series grouping):
/// counts and the card row, recounted for affected shows
/// at load boundaries, never by read-time grouping over
/// the episode catalog. Episodes stay FilmV2 rows (resume,
/// history, sources and tombstones keep their keys); this
/// record only says what the show adds up to. episodeCodes
/// is the distinct season/episode set ("1001,1002") so
/// quality variants of one episode count once and a
/// resumed backfill can continue without re-reading the
/// episodes it already stamped.
@Model
final class ShowV2 {
    @Attribute(.unique) var key: String
    var title: String
    var year: Int
    var posterURL: String = ""
    var group: String = ""
    var genreKeys: String = ""
    var representativeFilmKey: String
    var episodeCount: Int = 0
    var seasonCount: Int = 0
    var episodeRowCount: Int = 0
    var episodeCodes: String = ""
    /// Padded source slugs (";slug;"), as seen at the last
    /// bookkeeping pass.
    var sourceSlugs: String = ""
    /// A matched TMDB id outranks the title key when
    /// enrichment can prove one; 0 = not proven. Stored
    /// now so that slice needs no second migration.
    var tmdbId: Int = 0
    var updatedAt: Date

    init(key: String, title: String, year: Int,
         representativeFilmKey: String, updatedAt: Date = Date()) {
        self.key = key
        self.title = title
        self.year = year
        self.representativeFilmKey = representativeFilmKey
        self.updatedAt = updatedAt
    }
}

/// One playable source for a film — the centre of the
/// redesign. Where v1 encoded every source into one JSON
/// string on the film row (decoded per access, queried by
/// substring-matching the serialised text), a source here is
/// a record with indexed keys: a film's sources are one
/// fetch by filmKey; per-source counts and per-playlist
/// deletion are fetches by sourceSlug. `engineRaw` stores
/// PlaybackRouting's verdict at ingest, so playability per
/// source is a scalar read. No authorization field (B.8.2).
@Model
final class FilmSourceV2 {
    #Index<FilmSourceV2>([\.filmKey], [\.sourceSlug])
    /// "<filmKey>#<url>" — a film's source IS its URL; the
    /// same URL under the same film is the same source.
    @Attribute(.unique) var id: String
    var filmKey: String
    var url: String
    /// Lowercased file extension ("mp4", "mkv", "other", …),
    /// as v1's VodFilmSource.format.
    var format: String
    /// Playlist slug or Archive / API source id this source
    /// came from — the one combined source-id set (A.6).
    var sourceSlug: String
    var posterURL: String
    var durationSec: Int
    var userAgent: String
    var referer: String
    /// The v1 rank order (mp4 → m3u8 → mov/m4v → webm →
    /// ogv → mkv → other): lower plays first, and the
    /// best-ranked source is the film's primary.
    var rank: Int
    /// PlaybackRouting's verdict, stored at ingest:
    /// "avPlayer", "vlc", or "" (no player in the app).
    var engineRaw: String = ""

    init(
        filmKey: String,
        url: String,
        format: String,
        sourceSlug: String,
        posterURL: String = "",
        durationSec: Int = 0,
        userAgent: String = "",
        referer: String = "",
        rank: Int,
        engineRaw: String = ""
    ) {
        self.id = "\(filmKey)#\(url)"
        self.filmKey = filmKey
        self.url = url
        self.format = format
        self.sourceSlug = sourceSlug
        self.posterURL = posterURL
        self.durationSec = durationSec
        self.userAgent = userAgent
        self.referer = referer
        self.rank = rank
        self.engineRaw = engineRaw
    }
}

// MARK: - Programmes

/// One programme from an XMLTV guide. `key` is channel id +
/// start time, so a re-fetch replaces a programme instead of
/// duplicating it. The (channelId, start) index is carried
/// from v1 verbatim — the programme window fetch walks each
/// channel's programmes in start order inside the window
/// instead of scanning and sorting the table.
@Model
final class ProgrammeV2 {
    #Index<ProgrammeV2>([\.channelId, \.start])
    @Attribute(.unique) var key: String
    /// The guide's channel id, normalised (any "@…" suffix
    /// stripped — EpgParser.normalizeChannelId), matching
    /// ChannelV2.tvgKey's normalisation.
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
}

// MARK: - TMDB cache

/// One cached TMDB document. The unique key is
/// "<kind>|<key>" FROM DAY ONE (lesson L4: v1's kind-less
/// unique key let three kinds collide on one title key, the
/// second kind's insert failed silently, and trending /
/// curated data never persisted). `json` is a justified
/// blob (B.1): a keyed document cache, looked up by exact
/// key, read whole at detail scale.
@Model
final class TmdbCacheEntryV2 {
    @Attribute(.unique) var key: String
    var kind: String
    var json: String
    var fetchedAt: Date

    /// The stored key for a (kind, bare key) pair — the one
    /// place the namespacing is spelled, so writers can
    /// never forget it.
    static func storeKey(kind: String, key: String) -> String {
        "\(kind)|\(key)"
    }

    init(kind: String, key: String, json: String, fetchedAt: Date = Date()) {
        self.key = Self.storeKey(kind: kind, key: key)
        self.kind = kind
        self.json = json
        self.fetchedAt = fetchedAt
    }

    /// True while this entry is still within its TTL.
    func isFresh(ttlDays: Double) -> Bool {
        fetchedAt.addingTimeInterval(ttlDays * 86_400) > Date()
    }
}

/// One watch provider's on/off preference (user-scale).
/// A provider with no row here defaults to on.
@Model
final class WatchProviderPrefV2 {
    @Attribute(.unique) var providerId: Int
    var name: String
    var isEnabled: Bool
    /// The category the provider was last seen in ("Free",
    /// "Subscription", "Rent", "Buy", "Ads", or "" when not
    /// seen yet) — Settings groups providers by it.
    var lastSeenCategory: String = ""

    init(providerId: Int, name: String, isEnabled: Bool = true, lastSeenCategory: String = "") {
        self.providerId = providerId
        self.name = name
        self.isEnabled = isEnabled
        self.lastSeenCategory = lastSeenCategory
    }
}

// MARK: - User data (profiles carry over as setup data; favourites,
// recent and resume start fresh — B.6)

/// A channel one profile starred (Dec 11, 2026 -
/// FavoritesProfileV2). `key` is
/// "fav|<profileId>|<channelKey>", history's composite
/// shape, so two profiles can star one channel and sync
/// ids are per profile by construction; `contentKey` is
/// the merged channel key every catalog read wants.
/// Legacy shared rows carry the bare channel key and an
/// empty profile until the launch migration copies them
/// to the standard profiles. The new fields are
/// defaulted, so the store migrates lightweight - no
/// row is rewritten by the schema change itself, on a
/// store whose catalog is a million rows and whose star
/// table is dozens. Name, tvg-id and a representative
/// stream URL are kept so the favourite is identifiable
/// on its own.
@Model
final class FavoriteV2 {
    @Attribute(.unique) var key: String
    var profileId: String = ""
    var contentKey: String = ""
    var name: String
    var tvgId: String
    var streamURL: String
    var createdAt: Date

    init(key: String, name: String, tvgId: String = "", streamURL: String = "",
         createdAt: Date = Date(),
         profileId: String = HistoryProfileV2.currentId()) {
        self.profileId = profileId
        self.contentKey = key
        self.key = FavoriteProfileV2.key(profileId: profileId, channelKey: key)
        self.name = name
        self.tvgId = tvgId
        self.streamURL = streamURL
        self.createdAt = createdAt
    }
}

/// A channel the user played most recently, newest first.
/// Deleting a row never touches the channel, its playlist,
/// or a favourite.
@Model
final class RecentlyWatchedV2 {
    /// "hist|<profileId>|<contentKey>" (Dec 10, 2026
    /// per-profile history). Legacy shared rows carry the
    /// bare content key until the launch migration gives
    /// them to the oldest standard profile.
    @Attribute(.unique) var key: String
    var profileId: String = ""
    var contentKey: String = ""
    var name: String
    var watchedAt: Date

    init(key: String, name: String, watchedAt: Date = Date(),
         profileId: String = HistoryProfileV2.currentId()) {
        self.profileId = profileId
        self.contentKey = key
        self.key = HistoryProfileV2.key(profileId: profileId, contentKey: key)
        self.name = name
        self.watchedAt = watchedAt
    }
}

/// Where the user left off in a film (or an imported video —
/// those keys are "yt|…" / "vimeo|…", as in v1). The
/// Continue Watching display record is SCALAR fields here:
/// v1 stored it as an itemJSON blob so the row could render
/// before the catalog loaded; scalars do that job without a
/// decode (B.8.9).
@Model
final class ResumePositionV2 {
    /// "hist|<profileId>|<contentKey>", as above. Sync
    /// ids and tombstones are this key, so they are
    /// per-profile by construction.
    @Attribute(.unique) var key: String
    var profileId: String = ""
    var contentKey: String = ""
    var positionSeconds: Double
    var durationSeconds: Double
    var updatedAt: Date
    // Display record, as scalars.
    var title: String = ""
    var year: Int = 0
    var posterURL: String = ""
    var group: String = ""

    init(
        key: String,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        updatedAt: Date = Date(),
        title: String = "",
        year: Int = 0,
        posterURL: String = "",
        group: String = "",
        profileId: String = HistoryProfileV2.currentId()
    ) {
        self.profileId = profileId
        self.contentKey = key
        self.key = HistoryProfileV2.key(profileId: profileId, contentKey: key)
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.updatedAt = updatedAt
        self.title = title
        self.year = year
        self.posterURL = posterURL
        self.group = group
    }
}

/// A viewing profile. Profiles share the same playlists and
/// differ only in visibility settings. settingsJSON is a
/// justified blob (B.1): profiles are O(5) rows, read whole
/// on switch and written whole on change, and the settings
/// contain a per-source visibility map that does not flatten
/// into scalars honestly. "" means the app's defaults.
@Model
final class ViewingProfileV2 {
    @Attribute(.unique) var id: String
    var name: String
    var createdAt: Date
    var settingsJSON: String = ""

    init(id: String = UUID().uuidString, name: String,
         createdAt: Date = Date(), settingsJSON: String = "") {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.settingsJSON = settingsJSON
    }
}

/// A YouTube / Vimeo video the user imported. All scalars,
/// as in v1 — this model was already right.
@Model
final class ImportedVideoV2 {
    @Attribute(.unique) var key: String
    var platformRaw: String
    var videoId: String
    var title: String
    var posterURL: String
    var durationSec: Int
    var watchURL: String
    /// "" for a single video; "ytpl|<listId>" for a playlist
    /// member.
    var playlistKey: String
    /// "" for a single video; the playlist's title for a
    /// member.
    var playlistTitle: String
    var importedAt: Date
    /// Who imported it (PRD #6). "" = legacy: on for
    /// standard profiles, off for kids. Defaulted.
    var importedByProfileId: String = ""

    var platform: ImportedVideoPlatform {
        get { ImportedVideoPlatform(rawValue: platformRaw) ?? .youtube }
        set { platformRaw = newValue.rawValue }
    }

    init(
        platform: ImportedVideoPlatform,
        videoId: String,
        title: String,
        posterURL: String = "",
        durationSec: Int = 0,
        watchURL: String,
        playlistKey: String = "",
        playlistTitle: String = "",
        importedAt: Date = Date()
    ) {
        self.key = "\(platform == .youtube ? "yt" : "vimeo")|\(videoId)"
        self.platformRaw = platform.rawValue
        self.videoId = videoId
        self.title = title
        self.posterURL = posterURL
        self.durationSec = durationSec
        self.watchURL = watchURL
        self.playlistKey = playlistKey
        self.playlistTitle = playlistTitle
        self.importedAt = importedAt
    }
}
