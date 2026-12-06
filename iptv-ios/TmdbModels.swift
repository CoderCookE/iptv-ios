// TmdbModels.swift
//
// TMDB cache and watch-provider preference models — Checkpoint 5.
//
// Every TMDB response is cached in SwiftData before it is shown,
// keyed by title+year / TMDB id + endpoint, with fetched_at. No read
// path calls TMDB without checking the cache first. TTLs: 30 days
// for title metadata, 7 days for watch providers and the provider
// directory, 7 days for recommendations. The API key itself is never
// stored here — it lives in the Keychain (see KeychainHelper) and is
// only ever sent to api.themoviedb.org as TMDB's documented v3
// api_key query parameter.

import Foundation
import SwiftData

/// One cached TMDB response. `kind` is "metadata", "providers",
/// "recommendations", "trending", or "directory"; `key` is title+year for a
/// search-resolved title, "tmdb:\(id)" for an id lookup, or "directory"
/// for the provider list. `json` is the raw TMDB JSON, decoded by the
/// service on read — storing the raw response means a cache hit never
/// needs a network call and never re-parses a different shape.
@Model
final class TmdbCacheEntry {
    @Attribute(.unique) var key: String
    var kind: String
    var json: String
    var fetchedAt: Date

    init(key: String, kind: String, json: String, fetchedAt: Date = Date()) {
        self.key = key
        self.kind = kind
        self.json = json
        self.fetchedAt = fetchedAt
    }

    /// True while this entry is still within its TTL.
    func isFresh(ttlDays: Double) -> Bool {
        fetchedAt.addingTimeInterval(ttlDays * 86_400) > Date()
    }
}

/// One watch provider's on/off preference, set by the user in
/// Settings. A provider with no row here defaults to on. A provider
/// turned off never appears in details or filters. `lastSeenCategory`
/// is the category the provider was last seen in for one of the
/// user's titles ("Free", "Subscription", "Rent", "Buy",
/// "Ads", or "" when it has not been seen in a title yet)
/// — it is what Settings groups providers by (see
/// WatchProviderCategory, which canonicalises legacy values).
@Model
final class WatchProviderPref {
    @Attribute(.unique) var providerId: Int
    var name: String
    var isEnabled: Bool
    var lastSeenCategory: String

    init(providerId: Int, name: String, isEnabled: Bool = true, lastSeenCategory: String = "") {
        self.providerId = providerId
        self.name = name
        self.isEnabled = isEnabled
        self.lastSeenCategory = lastSeenCategory
    }
}

// MARK: - TMDB response shapes (decoded from the cached JSON)

struct TmdbGenre: Codable, Equatable, Hashable {
    var id: Int
    var name: String
}

struct TmdbTitle: Codable, Equatable, Hashable, Identifiable {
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
}

struct TmdbSearchResponse: Codable {
    var results: [TmdbTitle]
}

struct TmdbCastMember: Codable, Equatable, Hashable {
    var id: Int
    var name: String
    var character: String?
    var order: Int?
}

struct TmdbCrewMember: Codable, Equatable, Hashable {
    var id: Int
    var name: String
    var job: String?
}

struct TmdbCredits: Codable, Equatable, Hashable {
    var cast: [TmdbCastMember]
    var crew: [TmdbCrewMember]
}

struct TmdbDetails: Codable, Equatable {
    var id: Int
    var title: String?
    var name: String?
    var overview: String?
    var posterPath: String?
    var backdropPath: String?
    var voteAverage: Double?
    var releaseDate: String?
    var firstAirDate: String?
    var genres: [TmdbGenre]?
    var runtime: Int?
    var numberOfSeasons: Int?
    var credits: TmdbCredits?

    enum CodingKeys: String, CodingKey {
        case id, overview, genres, runtime, credits
        case title, name
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case voteAverage = "vote_average"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case numberOfSeasons = "number_of_seasons"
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

    var director: String? {
        credits?.crew.first { $0.job == "Director" }?.name
    }

    var topCast: [String] {
        (credits?.cast ?? []).sorted { ($0.order ?? 99) < ($1.order ?? 99) }.prefix(5).map(\.name)
    }
}

struct TmdbProvider: Codable, Equatable, Hashable, Identifiable {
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

struct TmdbRegionProviders: Codable {
    var link: String?
    var flatrate: [TmdbProvider]?
    var rent: [TmdbProvider]?
    var buy: [TmdbProvider]?
    var free: [TmdbProvider]?
    var ads: [TmdbProvider]?
}

struct TmdbWatchProvidersResponse: Codable {
    var id: Int?
    var results: [String: TmdbRegionProviders]
}

struct TmdbProviderDirectoryResponse: Codable {
    var results: [TmdbProvider]
}

/// One provider carrying one title, in one category.
struct WatchProviderEntry: Equatable, Hashable, Identifiable {
    var id: String { "\(category)-\(provider.providerId)" }
    var provider: TmdbProvider
    var category: String

    /// Category display order: free first, then ads, subscription, rent, buy.
    var categoryRank: Int {
        WatchProviderCategory.canonical(category).rank
    }
}

/// How a title can be had from a provider — TMDB's own provider
/// categories (free, ads, flatrate, rent, buy) as the source of
/// truth. This is the one place that names the categories and
/// their order, so the film detail's Where to watch and Settings'
/// Watch providers list always section the same way: Free, Ads,
/// Subscription, Rent, Buy, then Other. "Other" is for a provider
/// with no type at all — it is shown, never dropped, and never
/// invented as free or paid. Legacy stored strings ("Free with
/// ads", "Other providers") canonicalise to Ads / Other.
enum WatchProviderCategory: String, CaseIterable, Hashable {
    case free = "Free"
    case ads = "Ads"
    case subscription = "Subscription"
    case rent = "Rent"
    case buy = "Buy"
    case other = "Other"

    /// Display order: Free, Ads, Subscription, Rent, Buy, Other.
    static let ordered: [WatchProviderCategory] = [.free, .ads, .subscription, .rent, .buy, .other]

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

    static func canonical(_ raw: String) -> WatchProviderCategory {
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
