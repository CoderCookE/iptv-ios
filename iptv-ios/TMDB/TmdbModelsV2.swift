// TmdbModelsV2.swift
//
// TMDB response values for the v2 layer — Milestone 9 of
// the rebuild (docs/REBUILD.md B.7). These are v1's
// TmdbModels response shapes carried over with V2 names:
// v1's types remain in the module until M10 deletes the
// v1 layer, and the v2 layer must own its shapes so the
// deletion needs no rename sweep.
//
// The API key is never part of any value here. It lives
// in the Keychain only (service
// "com.codercooke.iptv-ios", account "tmdb-api-key") and
// is read by TmdbServiceV2 at request time.

import Foundation

struct TmdbGenreV2: Codable, Equatable, Hashable, Sendable {
    var id: Int
    var name: String
}

/// /genre/<kind>/list — the id → name table the
/// suggestion scoring bridges with (trending titles
/// carry genre IDS; library genres are names).
struct TmdbGenreListResponseV2: Codable, Equatable, Sendable {
    var genres: [TmdbGenreV2] = []

    enum CodingKeys: String, CodingKey { case genres }

    init(genres: [TmdbGenreV2] = []) { self.genres = genres }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        genres = try container.decodeIfPresent([TmdbGenreV2].self, forKey: .genres) ?? []
    }
}

struct TmdbTitleV2: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: Int
    var mediaType: String?
    var title: String?
    var name: String?
    var overview: String?
    var posterPath: String?
    var backdropPath: String?
    var voteAverage: Double?
    var releaseDate: String?
    var firstAirDate: String?
    var genreIds: [Int]?

    enum CodingKeys: String, CodingKey {
        case id, overview
        case mediaType = "media_type"
        case title, name
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case voteAverage = "vote_average"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case genreIds = "genre_ids"
    }

    var displayTitle: String { title ?? name ?? "" }

    var year: Int {
        let date = releaseDate ?? firstAirDate ?? ""
        return Int(date.prefix(4)) ?? 0
    }

    var posterURL: String {
        guard let posterPath, !posterPath.isEmpty else { return "" }
        return "https://image.tmdb.org/t/p/w500\(posterPath)"
    }

    /// The wide backdrop, mirroring `posterURL` (the
    /// model always carried `backdrop_path`; only the
    /// URL builder was missing — Eric's red build,
    /// Dec 10, 2026, in the featured hero). w1280, not
    /// the poster's w500: a backdrop is rendered
    /// hero-wide, and w500 stretched across a phone —
    /// let alone a TV in M11c — is visibly soft. ""
    /// when TMDB sent no backdrop, so CachedPosterImage
    /// shows its placeholder, same as a missing poster.
    var backdropURL: String {
        guard let backdropPath, !backdropPath.isEmpty else { return "" }
        return "https://image.tmdb.org/t/p/w1280\(backdropPath)"
    }

    /// The media kind a rail should use for this title:
    /// TMDB's own media_type when the endpoint carries
    /// one, else the kind the caller asked for.
    func mediaKind(fallback: String) -> String {
        if let mediaType, mediaType == "tv" || mediaType == "movie" {
            return mediaType
        }
        return fallback == "tv" ? "tv" : "movie"
    }

    /// The kind display / library-matching code should
    /// use, with no fallback to supply: titles that came
    /// through TmdbServiceV2 always carry a media_type
    /// (the service stamps the endpoint's known kind when
    /// TMDB omits one — /tv/popular and recommendations
    /// may), so the only titles reaching here unstamped
    /// are direct fixtures, and an unstamped title is a
    /// movie (the rails tests' rule).
    var resolvedMediaKind: String { mediaKind(fallback: "movie") }

    /// Every genre id across a set of titles, flat.
    /// `genreIds` is optional (TMDB omits it on some
    /// endpoints), and that optionality is a trap:
    /// `titles.flatMap(\.genreIds)` resolves to the
    /// OPTIONAL flatMap — a compactMap yielding
    /// `[[Int]]`, so `Set(...)` is a `Set<[Int]>`, not
    /// the `Set<Int>` genreNames takes (Eric's red
    /// build, Dec 10, 2026). Defaulting the missing
    /// list to [] first makes flatMap flatten for real:
    /// a title with no genres contributes nothing.
    static func genreIds(in titles: [TmdbTitleV2]) -> Set<Int> {
        Set(titles.flatMap { $0.genreIds ?? [] })
    }

    /// This title with `kind` stamped into media_type
    /// when TMDB sent none (or something that is neither
    /// "movie" nor "tv"). A valid media_type TMDB did
    /// send is never overwritten.
    func stampingMediaKindIfMissing(_ kind: String) -> TmdbTitleV2 {
        guard mediaType != "movie", mediaType != "tv" else { return self }
        var copy = self
        copy.mediaType = kind == "tv" ? "tv" : "movie"
        return copy
    }
}

struct TmdbSearchResponseV2: Codable, Equatable, Sendable {
    var results: [TmdbTitleV2]
}

struct TmdbCastMemberV2: Codable, Equatable, Hashable, Sendable {
    var id: Int
    var name: String
    var character: String?
    var order: Int?
}

struct TmdbCrewMemberV2: Codable, Equatable, Hashable, Sendable {
    var id: Int
    var name: String
    var job: String?
}

struct TmdbCreditsV2: Codable, Equatable, Hashable, Sendable {
    var cast: [TmdbCastMemberV2]
    var crew: [TmdbCrewMemberV2]
}

struct TmdbReleaseDatesV2: Codable, Equatable, Sendable {
    struct Country: Codable, Equatable, Sendable {
        struct Entry: Codable, Equatable, Sendable {
            var certification: String = ""
            enum CodingKeys: String, CodingKey { case certification }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                certification = try c.decodeIfPresent(String.self, forKey: .certification) ?? ""
            }
        }
        var iso31661: String = ""
        var releaseDates: [Entry] = []
        enum CodingKeys: String, CodingKey {
            case iso31661 = "iso_3166_1"
            case releaseDates = "release_dates"
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            iso31661 = try c.decodeIfPresent(String.self, forKey: .iso31661) ?? ""
            releaseDates = try c.decodeIfPresent([Entry].self, forKey: .releaseDates) ?? []
        }
    }
    var results: [Country] = []
    enum CodingKeys: String, CodingKey { case results }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        results = try c.decodeIfPresent([Country].self, forKey: .results) ?? []
    }
}

struct TmdbContentRatingsV2: Codable, Equatable, Sendable {
    struct Country: Codable, Equatable, Sendable {
        var iso31661: String = ""
        var rating: String = ""
        enum CodingKeys: String, CodingKey {
            case iso31661 = "iso_3166_1"
            case rating
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            iso31661 = try c.decodeIfPresent(String.self, forKey: .iso31661) ?? ""
            rating = try c.decodeIfPresent(String.self, forKey: .rating) ?? ""
        }
    }
    var results: [Country] = []
    enum CodingKeys: String, CodingKey { case results }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        results = try c.decodeIfPresent([Country].self, forKey: .results) ?? []
    }
}

struct TmdbDetailsV2: Codable, Equatable, Sendable {
    var id: Int
    var title: String?
    var name: String?
    var overview: String?
    var posterPath: String?
    var backdropPath: String?
    var voteAverage: Double?
    var releaseDate: String?
    var firstAirDate: String?
    var genres: [TmdbGenreV2]?
    var runtime: Int?
    var numberOfSeasons: Int?
    var credits: TmdbCreditsV2?
    var releaseDates: TmdbReleaseDatesV2?
    var contentRatings: TmdbContentRatingsV2?
    /// Set when this response was fetched with the
    /// certification appends (PRD #6), so a details row
    /// cached before ratings existed is refetched once
    /// instead of reading as unrated forever.
    var certificationFetched: Bool?

    enum CodingKeys: String, CodingKey {
        case id, overview, genres, runtime, credits
        case title, name
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case voteAverage = "vote_average"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case numberOfSeasons = "number_of_seasons"
        case releaseDates = "release_dates"
        case contentRatings = "content_ratings"
        case certificationFetched
    }

    /// The US certification, "" when TMDB has none.
    /// Movies: release_dates US, first non-empty. TV:
    /// content_ratings US. Never a vote, never guessed.
    var usCertification: String {
        if let us = releaseDates?.results.first(where: { $0.iso31661 == "US" }),
           let cert = us.releaseDates.map(\.certification)
               .first(where: { !$0.isEmpty }) {
            return RatingCeilingV2.normalized(cert)
        }
        if let us = contentRatings?.results.first(where: { $0.iso31661 == "US" }) {
            return RatingCeilingV2.normalized(us.rating)
        }
        return ""
    }

    var displayTitle: String { title ?? name ?? "" }

    var year: Int {
        let date = releaseDate ?? firstAirDate ?? ""
        return Int(date.prefix(4)) ?? 0
    }

    var posterURL: String {
        guard let posterPath, !posterPath.isEmpty else { return "" }
        return "https://image.tmdb.org/t/p/w500\(posterPath)"
    }

    /// The wide backdrop, mirroring `posterURL` (the
    /// model always carried `backdrop_path`; only the
    /// URL builder was missing — Eric's red build,
    /// Dec 10, 2026, in the featured hero). w1280, not
    /// the poster's w500: a backdrop is rendered
    /// hero-wide, and w500 stretched across a phone —
    /// let alone a TV in M11c — is visibly soft. ""
    /// when TMDB sent no backdrop, so CachedPosterImage
    /// shows its placeholder, same as a missing poster.
    var backdropURL: String {
        guard let backdropPath, !backdropPath.isEmpty else { return "" }
        return "https://image.tmdb.org/t/p/w1280\(backdropPath)"
    }

    var director: String? {
        credits?.crew.first { $0.job == "Director" }?.name
    }

    var topCast: [String] {
        (credits?.cast ?? []).sorted { ($0.order ?? 99) < ($1.order ?? 99) }.prefix(5).map(\.name)
    }

    var genresList: [String] {
        (genres ?? []).map(\.name)
    }

    /// TMDB answered as a TV show, not a movie. The
    /// search tries the other kind when the first finds
    /// nothing, so a show's details can be a film's - and
    /// a film's id sent to /tv/<id>/season/<n> is some
    /// other show entirely. TV responses carry `name`
    /// and no `title`; episode details require this.
    var isTVDetails: Bool { !(name ?? "").isEmpty }
}

struct TmdbProviderV2: Codable, Equatable, Hashable, Identifiable, Sendable {
    var providerId: Int
    var providerName: String
    var logoPath: String?
    var displayPriority: Int?

    enum CodingKeys: String, CodingKey {
        case providerId = "provider_id"
        case providerName = "provider_name"
        case logoPath = "logo_path"
        case displayPriority = "display_priority"
    }

    var id: Int { providerId }

    var logoURL: String {
        guard let logoPath, !logoPath.isEmpty else { return "" }
        return "https://image.tmdb.org/t/p/w92\(logoPath)"
    }
}

struct TmdbRegionProvidersV2: Codable, Equatable, Sendable {
    var link: String?
    var flatrate: [TmdbProviderV2]?
    var rent: [TmdbProviderV2]?
    var buy: [TmdbProviderV2]?
    var free: [TmdbProviderV2]?
    var ads: [TmdbProviderV2]?
}

struct TmdbWatchProvidersResponseV2: Codable, Equatable, Sendable {
    var id: Int?
    var results: [String: TmdbRegionProvidersV2]
}

struct TmdbProviderDirectoryResponseV2: Codable, Equatable, Sendable {
    var results: [TmdbProviderV2]
}

/// One provider carrying one title, in one category.
struct WatchProviderEntryV2: Equatable, Hashable, Identifiable, Sendable {
    var id: String { "\(category)-\(provider.providerId)" }
    var provider: TmdbProviderV2
    var category: String

    var categoryRank: Int {
        WatchProviderCategoryV2.canonical(category).rank
    }
}

/// How a title can be had from a provider — TMDB's own
/// provider categories (free, ads, flatrate, rent, buy)
/// as the source of truth. This is the one place that
/// names the categories and their order, so the film
/// detail's Where to watch and Settings' Watch providers
/// list always section the same way: Free, Ads,
/// Subscription, Rent, Buy, then Other. "Other" is for a
/// provider with no type at all — it is shown, never
/// dropped, and never invented as free or paid. Legacy
/// stored strings ("Free with ads", "Other providers")
/// canonicalise to Ads / Other.
enum WatchProviderCategoryV2: String, CaseIterable, Hashable, Sendable {
    case free = "Free"
    case ads = "Ads"
    case subscription = "Subscription"
    case rent = "Rent"
    case buy = "Buy"
    case other = "Other"

    /// Display order: Free, Ads, Subscription, Rent, Buy, Other.
    static let ordered: [WatchProviderCategoryV2] = [.free, .ads, .subscription, .rent, .buy, .other]

    var rank: Int {
        switch self {
        case .free: return 0
        case .ads: return 1
        case .subscription: return 2
        case .rent: return 3
        case .buy: return 4
        case .other: return 5
        }
    }

    static func canonical(_ raw: String) -> WatchProviderCategoryV2 {
        switch raw {
        case "Free": return .free
        case "Ads", "Free with ads": return .ads
        case "Subscription": return .subscription
        case "Rent": return .rent
        case "Buy": return .buy
        default: return .other
        }
    }
}

/// One film as enrichment / warm inputs see it: plain
/// values copied off the catalog row by the caller, so
/// no @Model object ever crosses into the TMDB layer.
struct TmdbFilmInputV2: Equatable, Sendable {
    var key: String
    var title: String
    var year: Int
    /// "movies" or "tv" (the stored FilmV2.kind values).
    var kind: String

    /// The TMDB search kind for this film.
    var mediaKind: String { kind == "tv" ? "tv" : "movie" }
}

/// /tv/<id>/season/<n> - one season whole (Dec 11, 2026,
/// episode details). One call carries every episode's
/// name, overview, air date, runtime, rating and still,
/// which is why there is no per-episode endpoint here and
/// never a request per row.
nonisolated struct TmdbSeasonV2: Codable, Equatable, Sendable {
    var id: Int?
    var seasonNumber: Int?
    var name: String?
    var overview: String?
    var episodes: [TmdbEpisodeV2] = []

    enum CodingKeys: String, CodingKey {
        case id, name, overview, episodes
        case seasonNumber = "season_number"
    }

    init(id: Int? = nil, seasonNumber: Int? = nil, name: String? = nil,
         overview: String? = nil, episodes: [TmdbEpisodeV2] = []) {
        self.id = id
        self.seasonNumber = seasonNumber
        self.name = name
        self.overview = overview
        self.episodes = episodes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id)
        seasonNumber = try container.decodeIfPresent(
            Int.self, forKey: .seasonNumber)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        overview = try container.decodeIfPresent(
            String.self, forKey: .overview)
        episodes = try container.decodeIfPresent(
            [TmdbEpisodeV2].self, forKey: .episodes) ?? []
    }
}

nonisolated struct TmdbEpisodeV2: Codable, Equatable, Hashable, Sendable {
    var id: Int?
    var name: String?
    var overview: String?
    var airDate: String?
    var episodeNumber: Int
    var seasonNumber: Int?
    var runtime: Int?
    var stillPath: String?
    var voteAverage: Double?

    enum CodingKeys: String, CodingKey {
        case id, name, overview, runtime
        case airDate = "air_date"
        case episodeNumber = "episode_number"
        case seasonNumber = "season_number"
        case stillPath = "still_path"
        case voteAverage = "vote_average"
    }

    /// w300, not the poster's w500: a still renders a
    /// row wide on the phone and about 260 points on a
    /// 1080p TV, the poster cache thumbnails to 500
    /// pixels on the way in either way, and the A8 does
    /// not need the bytes. "" when TMDB has no still, so
    /// the row simply has no picture - never a
    /// placeholder shell where details should be.
    var stillURL: String {
        guard let stillPath, !stillPath.isEmpty else { return "" }
        return "https://image.tmdb.org/t/p/w300\(stillPath)"
    }
}
