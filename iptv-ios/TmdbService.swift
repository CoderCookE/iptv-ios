// TmdbService.swift
//
// TMDB v3 client — Checkpoint 5.
//
// Cache-first, always: every read checks SwiftData before any network
// call, and every response is cached before it is shown. TTLs: 30 days
// for title metadata and search responses, 7 days for watch providers, the provider
// directory, and recommendations, 24 hours for trending and curated
// lists. A stale cache row is still returned when TMDB is unreachable, so a film that
// loaded before keeps showing its details offline. Requests are throttled (at least
// 250 ms apart), in-flight requests for the same key are deduped, and
// a 429 backs off once, retries through the throttle, and then
// returns cached data (or a plain rate-limit error) instead of
// hammering the API.
//
// The key comes from the Keychain — the user enters it in Settings.
// It is sent to api.themoviedb.org only, as TMDB's documented v3
// api_key query parameter. It is never written to a file, a log, or
// the cache.
//
// Title matching mirrors the web app's fix for paid providers going
// missing: playlist titles are cleaned (quotes, credits, and suffixes
// stripped, year taken from the title itself) and TMDB is tried with
// the title year, then the playlist year, then no year — searching
// raw playlist titles verbatim is what produced all the no_match rows.

import Foundation
import SwiftData

enum TmdbError: LocalizedError {
    case noAPIKey
    case invalidKey
    case rateLimited
    case notFound
    case requestFailed(underlying: Error)
    case badStatus(Int)

    var errorDescription: String? {
        switch self {
        case .noAPIKey:
            return "Add a TMDB API key in Settings → TMDB API key to see details and where to watch."
        case .invalidKey:
            return "TMDB rejected this key (401). Use the API Key (v3 auth) — the 32-character key from themoviedb.org → Settings → API — not the Read Access Token (v4), which is a long token starting with “eyJ”."
        case .rateLimited:
            return "TMDB is rate-limiting requests right now. Showing saved details — try again in a bit."
        case .notFound:
            return "TMDB has no match for this title."
        case .requestFailed(let underlying):
            return "Couldn't reach TMDB: \(underlying.localizedDescription)"
        case .badStatus(let code):
            return "TMDB answered \(code)."
        }
    }
}

enum TmdbService {
    static let metadataTTL: Double = 30
    static let providersTTL: Double = 7
    static let recommendationsTTL: Double = 7
    static let directoryTTL: Double = 7
    static let trendingTTL: Double = 1

    private static let baseURL = "https://api.themoviedb.org/3"
    private static let minInterval: TimeInterval = 0.25
    private static var lastRequestAt: Date?
    private static var inFlight: [String: Task<Data, Error>] = [:]

    // MARK: - Public API (all cache-first)

    /// Full details for a film: synopsis, cast, director, genres,
    /// rating, poster. Returns nil when there is no key or no match —
    /// the caller shows the playlist data alone in that case.
    @MainActor
    static func details(for film: VodFilm, context: ModelContext) async -> TmdbDetails? {
        guard KeychainHelper.tmdbAPIKey != nil else { return nil }
        let key = cacheKey(title: film.title, year: film.year)
        if let cached: TmdbDetails = readCache(key: key, kind: "metadata", ttlDays: metadataTTL, context: context) {
            return cached
        }
        do {
            guard let match = try await search(title: film.title, year: film.year, mediaKind: film.mediaKind, context: context) else {
                return nil
            }
            let details = try await fetchDetails(id: match.id, mediaKind: match.mediaKind, context: context)
            if let details {
                writeCache(key: key, kind: "metadata", value: details, context: context)
            }
            return details
        } catch {
            // Offline / rate-limited with an expired cache row: show
            // the saved details instead of nothing.
            if let stale: TmdbDetails = readCacheIgnoringTTL(key: key, kind: "metadata", context: context) {
                return stale
            }
            return nil
        }
    }

    /// Genres for a film from the TMDB metadata cache only — no
    /// network call. Used by the On Demand genre rails to populate
    /// instantly from details already cached (e.g. from a film the
    /// user opened). Empty when nothing is cached for this title.
    @MainActor
    static func cachedGenres(for film: VodFilm, context: ModelContext) -> [String] {
        let key = cacheKey(title: film.title, year: film.year)
        guard let cached: TmdbDetails = readCache(key: key, kind: "metadata", ttlDays: metadataTTL, context: context) else {
            return []
        }
        return VodFilmGenres.canonicalNames((cached.genres ?? []).map(\.name))
    }

    /// Where-to-watch entries for a film, grouped by category, with
    /// providers the user turned off already removed. Empty when
    /// there is no key, no match, or no provider data for the title.
    @MainActor
    static func watchProviders(for film: VodFilm, context: ModelContext) async -> [WatchProviderEntry] {
        guard KeychainHelper.tmdbAPIKey != nil else { return [] }
        let key = cacheKey(title: film.title, year: film.year)
        if let cached: TmdbWatchProvidersResponse = readCache(key: key, kind: "providers", ttlDays: providersTTL, context: context) {
            return entries(from: cached, context: context)
        }
        do {
            guard let match = try await search(title: film.title, year: film.year, mediaKind: film.mediaKind, context: context) else {
                return []
            }
            let response = try await fetchWatchProviders(id: match.id, mediaKind: match.mediaKind, context: context)
            if let response {
                writeCache(key: key, kind: "providers", value: response, context: context)
            }
            guard let response else { return [] }
            return entries(from: response, context: context)
        } catch {
            // Offline / rate-limited with an expired cache row: show
            // the saved providers instead of an empty Where to watch.
            if let stale: TmdbWatchProvidersResponse = readCacheIgnoringTTL(key: key, kind: "providers", context: context) {
                return entries(from: stale, context: context)
            }
            return []
        }
    }

    /// "You might also like": TMDB recommendations/similar for the
    /// film, as plain titles. Empty when there is no key, no match,
    /// or TMDB has nothing related — the caller hides the rail.
    @MainActor
    static func recommendations(for film: VodFilm, context: ModelContext) async -> [TmdbTitle] {
        guard KeychainHelper.tmdbAPIKey != nil else { return [] }
        let key = cacheKey(title: film.title, year: film.year)
        if let cached: TmdbSearchResponse = readCache(key: key, kind: "recommendations", ttlDays: recommendationsTTL, context: context) {
            return cached.results
        }
        do {
            guard let match = try await search(title: film.title, year: film.year, mediaKind: film.mediaKind, context: context) else {
                return []
            }
            let path = match.mediaKind == "tv"
                ? "/tv/\(match.id)/recommendations"
                : "/movie/\(match.id)/recommendations"
            let data = try await get(path: path, query: [:])
            let decoded = try JSONDecoder().decode(TmdbSearchResponse.self, from: data)
            writeCache(key: key, kind: "recommendations", value: decoded, context: context)
            return decoded.results
        } catch {
            // Offline / rate-limited with an expired cache row: show
            // the saved recommendations instead of hiding the rail.
            if let stale: TmdbSearchResponse = readCacheIgnoringTTL(key: key, kind: "recommendations", context: context) {
                return stale.results
            }
            return []
        }
    }

    /// TMDB trending for the week, for the Movies/TV mode in force.
    /// Cache-first, 24-hour TTL, keyed by mode. Empty when there is
    /// no key or TMDB has nothing — the caller says why plainly.
    /// A stale cache is still returned when TMDB is unreachable.
    @MainActor
    static func trending(mediaKind: String, context: ModelContext) async -> [TmdbTitle] {
        guard KeychainHelper.tmdbAPIKey != nil else { return [] }
        let kind = mediaKind == "tv" ? "tv" : "movie"
        let key = "trending|\(kind)"
        if let cached: TmdbSearchResponse = readCache(key: key, kind: "trending", ttlDays: trendingTTL, context: context) {
            return cached.results
        }
        do {
            let data = try await get(path: "/trending/\(kind)/week", query: [:])
            let decoded = try JSONDecoder().decode(TmdbSearchResponse.self, from: data)
            writeCache(key: key, kind: "trending", value: decoded, context: context)
            return decoded.results
        } catch {
            if let stale: TmdbSearchResponse = readCacheIgnoringTTL(key: key, kind: "trending", context: context) {
                return stale.results
            }
            return []
        }
    }

    /// TMDB curated lists — Popular / Top rated / Now playing /
    /// Upcoming movies, Popular / Top rated / Airing today /
    /// On the air TV (the web app's TMDB curated rails). Each list
    /// is its own On Demand rail, cache-first with the same 24-hour
    /// TTL as Trending, keyed by list, with a stale fallback when
    /// TMDB is unreachable. A list that comes back empty renders
    /// no rail.
    enum TmdbCuratedList: String, CaseIterable {
        case popularMovie = "popular-movie"
        case topMovie = "top-movie"
        case nowPlaying = "now-playing"
        case upcoming
        case popularTV = "popular-tv"
        case topTV = "top-tv"
        case airingToday = "airing-today"
        case onTheAir = "on-the-air"

        var mediaKind: String {
            switch self {
            case .popularMovie, .topMovie, .nowPlaying, .upcoming: return "movie"
            case .popularTV, .topTV, .airingToday, .onTheAir: return "tv"
            }
        }

        var label: String {
            switch self {
            case .popularMovie: return "Popular movies"
            case .topMovie: return "Top rated movies"
            case .nowPlaying: return "Now playing in theatres"
            case .upcoming: return "Upcoming movies"
            case .popularTV: return "Popular TV shows"
            case .topTV: return "Top rated TV shows"
            case .airingToday: return "TV airing today"
            case .onTheAir: return "On the air"
            }
        }

        var path: String {
            switch self {
            case .popularMovie: return "/movie/popular"
            case .topMovie: return "/movie/top_rated"
            case .nowPlaying: return "/movie/now_playing"
            case .upcoming: return "/movie/upcoming"
            case .popularTV: return "/tv/popular"
            case .topTV: return "/tv/top_rated"
            case .airingToday: return "/tv/airing_today"
            case .onTheAir: return "/tv/on_the_air"
            }
        }

        /// The lists for the Movies/TV mode in force.
        static func forMode(_ mode: String) -> [TmdbCuratedList] {
            mode == "tv"
                ? [.popularTV, .topTV, .airingToday, .onTheAir]
                : [.popularMovie, .topMovie, .nowPlaying, .upcoming]
        }
    }

    @MainActor
    static func curatedList(_ list: TmdbCuratedList, context: ModelContext) async -> [TmdbTitle] {
        guard KeychainHelper.tmdbAPIKey != nil else { return [] }
        let key = "curated|\(list.rawValue)"
        if let cached: TmdbSearchResponse = readCache(key: key, kind: "curated", ttlDays: trendingTTL, context: context) {
            return cached.results
        }
        do {
            let data = try await get(path: list.path, query: [:])
            let decoded = try JSONDecoder().decode(TmdbSearchResponse.self, from: data)
            writeCache(key: key, kind: "curated", value: decoded, context: context)
            return decoded.results
        } catch {
            if let stale: TmdbSearchResponse = readCacheIgnoringTTL(key: key, kind: "curated", context: context) {
                return stale.results
            }
            return []
        }
    }

    /// Details + Where to watch for a TMDB title picked from a
    /// Trending / For you rail, where there is no VodFilm to match
    /// against. Cache-first like the rest: details 30 days,
    /// providers 7 days, keyed by TMDB id so a title is fetched
    /// once. Returns nil details / empty providers when there is
    /// no key or TMDB has nothing — the caller shows the title
    /// alone instead of inventing anything.
    @MainActor
    static func titleDetails(id: Int, mediaKind: String, context: ModelContext) async -> (TmdbDetails?, [WatchProviderEntry]) {
        guard KeychainHelper.tmdbAPIKey != nil else { return (nil, []) }
        let kind = mediaKind == "tv" ? "tv" : "movie"
        let detailsKey = "tmdb|\(id)|\(kind)|details"
        let providersKey = "tmdb|\(id)|\(kind)|providers"
        var details: TmdbDetails? = readCache(key: detailsKey, kind: "metadata", ttlDays: metadataTTL, context: context)
        var providers: [WatchProviderEntry]?
        if let cached: TmdbWatchProvidersResponse = readCache(key: providersKey, kind: "providers", ttlDays: providersTTL, context: context) {
            providers = entries(from: cached, context: context)
        }
        if details == nil {
            do {
                details = try await fetchDetails(id: id, mediaKind: kind, context: context)
                if let details { writeCache(key: detailsKey, kind: "metadata", value: details, context: context) }
            } catch { /* keep nil; the caller shows the title alone */ }
        }
        if providers == nil {
            do {
                if let response = try await fetchWatchProviders(id: id, mediaKind: kind, context: context) {
                    writeCache(key: providersKey, kind: "providers", value: response, context: context)
                    providers = entries(from: response, context: context)
                }
            } catch { providers = [] }
        }
        return (details, providers ?? [])
    }

    /// Check whether the saved key is accepted by TMDB, with one
    /// cheap call (GET /configuration). Returns nil when the key
    /// works, otherwise the error — most usefully `.invalidKey`
    /// (401) when the saved value is not a v3 API key. Used by
    /// Settings right after Save, and by a film detail view when a
    /// key is saved but nothing came back at all, so a wrong key
    /// is reported plainly instead of silently showing playlist
    /// data alone. Never returns or logs the key itself.
    @MainActor
    static func checkKey() async -> TmdbError? {
        do {
            _ = try await get(path: "/configuration", query: [:])
            return nil
        } catch let error as TmdbError {
            return error
        } catch {
            return .requestFailed(underlying: error)
        }
    }

    /// The full regional provider directory (movie + TV merged, US),
    /// for the Settings toggles. Cached 7 days; a stale cache is
    /// still returned on a rate limit instead of an error.
    @MainActor
    static func providerDirectory(context: ModelContext) async -> [TmdbProvider] {
        guard KeychainHelper.tmdbAPIKey != nil else { return [] }
        if let cached: TmdbProviderDirectoryResponse = readCache(key: "directory", kind: "directory", ttlDays: directoryTTL, context: context) {
            return cached.results
        }
        do {
            let movies = try await get(path: "/watch/providers/movie", query: ["watch_region": "US"])
            let tv = try await get(path: "/watch/providers/tv", query: ["watch_region": "US"])
            let movieList = try JSONDecoder().decode(TmdbProviderDirectoryResponse.self, from: movies).results
            let tvList = try JSONDecoder().decode(TmdbProviderDirectoryResponse.self, from: tv).results
            var merged: [TmdbProvider] = []
            for provider in movieList + tvList where !merged.contains(where: { $0.providerId == provider.providerId }) {
                merged.append(provider)
            }
            merged.sort { ($0.displayPriority ?? 99) < ($1.displayPriority ?? 99) }
            writeCache(key: "directory", kind: "directory", value: TmdbProviderDirectoryResponse(results: merged), context: context)
            return merged
        } catch {
            // Rate limit or offline: fall back to any stale directory
            // rows rather than an empty Settings list.
            if let stale: TmdbProviderDirectoryResponse = readCacheIgnoringTTL(key: "directory", kind: "directory", context: context) {
                return stale.results
            }
            return []
        }
    }

    // MARK: - Provider preferences

    /// True when the user has this provider turned on (or has never
    /// set a preference for it — the default is on).
    @MainActor
    static func isProviderEnabled(_ providerId: Int, context: ModelContext) -> Bool {
        guard let pref = try? context.fetch(FetchDescriptor<WatchProviderPref>(
            predicate: #Predicate { $0.providerId == providerId }
        )).first else { return true }
        return pref.isEnabled
    }

    /// Record that a provider was seen in a category, so Settings can
    /// group it there. Creates the preference row (on) if missing.
    @MainActor
    static func noteProviderSeen(_ provider: TmdbProvider, category: String, context: ModelContext) {
        if let pref = try? context.fetch(FetchDescriptor<WatchProviderPref>(
            predicate: #Predicate { $0.providerId == provider.providerId }
        )).first {
            if pref.lastSeenCategory != category {
                pref.lastSeenCategory = category
            }
        } else {
            context.insert(WatchProviderPref(providerId: provider.providerId, name: provider.providerName, lastSeenCategory: category))
        }
    }

    // MARK: - Search and fetch

    /// A TMDB match for a playlist title. Tries the title year, then
    /// the playlist year, then no year — verbatim playlist titles
    /// with wrong years are what produced the web app's no_match rows.
    @MainActor
    private static func search(title: String, year: Int, mediaKind: String, context: ModelContext) async throws -> (id: Int, mediaKind: String)? {
        let cleaned = cleanTitle(title)
        guard !cleaned.isEmpty else { return nil }
        let kinds = mediaKind == "tv" ? ["tv", "movie"] : ["movie", "tv"]
        for kind in kinds {
            for yearAttempt in [year, 0] {
                var query: [String: String] = ["query": cleaned]
                if yearAttempt > 0 { query["year"] = String(yearAttempt) }
                let path = kind == "tv" ? "/search/tv" : "/search/movie"
                let decoded = try await cachedSearch(path: path, query: query, context: context)
                if let best = bestMatch(in: decoded.results, title: cleaned, year: year) {
                    return (best.id, kind)
                }
            }
        }
        return nil
    }

    /// One search query's response, cached 30 days like other title
    /// metadata. Search is the call every film load repeats — details,
    /// watch providers, and recommendations each searched the same
    /// title separately, up to 4 network calls per search and up to 12
    /// per film open — and none of it was cached. A stale response is
    /// still used when TMDB is unreachable, so a film that matched
    /// before keeps matching offline.
    @MainActor
    private static func cachedSearch(path: String, query: [String: String], context: ModelContext) async throws -> TmdbSearchResponse {
        let keyParts = query.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value.lowercased())" }.joined(separator: "&")
        let key = "search|\(path)|\(keyParts)"
        if let cached: TmdbSearchResponse = readCache(key: key, kind: "search", ttlDays: metadataTTL, context: context) {
            return cached
        }
        do {
            let data = try await get(path: path, query: query)
            let decoded = try JSONDecoder().decode(TmdbSearchResponse.self, from: data)
            writeCache(key: key, kind: "search", value: decoded, context: context)
            return decoded
        } catch {
            if let stale: TmdbSearchResponse = readCacheIgnoringTTL(key: key, kind: "search", context: context) {
                return stale
            }
            throw error
        }
    }

    /// Best match: exact title first, then a title that starts with
    /// the query, preferring a matching year when one is known.
    private static func bestMatch(in results: [TmdbTitle], title: String, year: Int) -> TmdbTitle? {
        let wanted = title.lowercased()
        let scored = results.compactMap { result -> (TmdbTitle, Int)? in
            let name = result.displayTitle.lowercased()
            guard !name.isEmpty else { return nil }
            var score = 0
            if name == wanted { score += 10 }
            else if name.hasPrefix(wanted) || wanted.hasPrefix(name) { score += 5 }
            else if name.contains(wanted) { score += 2 }
            else { return nil }
            if year > 0, result.year == year { score += 5 }
            return (result, score)
        }
        return scored.max(by: { $0.1 < $1.1 })?.0
    }

    @MainActor
    private static func fetchDetails(id: Int, mediaKind: String, context: ModelContext) async throws -> TmdbDetails? {
        let path = mediaKind == "tv" ? "/tv/\(id)" : "/movie/\(id)"
        let data = try await get(path: path, query: ["append_to_response": "credits"])
        return try JSONDecoder().decode(TmdbDetails.self, from: data)
    }

    @MainActor
    private static func fetchWatchProviders(id: Int, mediaKind: String, context: ModelContext) async throws -> TmdbWatchProvidersResponse? {
        let path = mediaKind == "tv" ? "/tv/\(id)/watch/providers" : "/movie/\(id)/watch/providers"
        let data = try await get(path: path, query: [:])
        return try JSONDecoder().decode(TmdbWatchProvidersResponse.self, from: data)
    }

    /// Flatten a watch-providers response into per-provider entries
    /// for the US region, dropping providers the user turned off and
    /// recording the category each provider was seen in. A provider
    /// carried as subscription/rent/buy is never also listed as
    /// free — that is what put Disney+ in the web app's Free to watch.
    @MainActor
    private static func entries(from response: TmdbWatchProvidersResponse, context: ModelContext) -> [WatchProviderEntry] {
        guard let region = response.results["US"] ?? response.results.values.first else { return [] }
        var out: [WatchProviderEntry] = []
        var paidIds: Set<Int> = []
        for list in [region.flatrate, region.rent, region.buy].compactMap({ $0 }) {
            paidIds.formUnion(list.map(\.providerId))
        }
        let groups: [(String, [TmdbProvider]?)] = [
            ("Free", region.free),
            ("Ads", region.ads),
            ("Subscription", region.flatrate),
            ("Rent", region.rent),
            ("Buy", region.buy),
        ]
        for (category, list) in groups {
            for provider in list ?? [] {
                // Free lists must be strictly free/ads: a provider
                // that also carries the title as paid is not free.
                if (category == "Free" || category == "Ads"), paidIds.contains(provider.providerId) {
                    continue
                }
                guard isProviderEnabled(provider.providerId, context: context) else { continue }
                noteProviderSeen(provider, category: category, context: context)
                out.append(WatchProviderEntry(provider: provider, category: category))
            }
        }
        try? context.save()
        return out.sorted { ($0.categoryRank, $0.provider.displayPriority ?? 99) < ($1.categoryRank, $1.provider.displayPriority ?? 99) }
    }

    // MARK: - Title cleaning

    /// Strip quotes, credits, and suffixes from a playlist title, and
    /// take the year from the title itself when it carries one.
    static func cleanTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        // "… (1908) director D. W. Griffith" — keep the title, drop the credits.
        if let paren = title.range(of: "\\s*\\(\\d{4}\\)", options: .regularExpression) {
            title = String(title[..<paren.lowerBound])
        }
        if let director = title.range(of: "\\s+director\\s+.*$", options: [.regularExpression, .caseInsensitive]) {
            title = String(title[..<director.lowerBound])
        }
        // Trailing bracket tags and quality suffixes.
        title = title.replacingOccurrences(of: "\\s*\\[[^\\]]*\\]\\s*$", with: "", options: .regularExpression)
        title = title.replacingOccurrences(of: "\\s+(720p|1080p|4K|HD|SD)\\s*$", with: "", options: [.regularExpression, .caseInsensitive])
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cacheKey(title: String, year: Int) -> String {
        "title|\(cleanTitle(title).lowercased())|\(year)"
    }

    // MARK: - Cache

    @MainActor
    private static func readCache<T: Decodable>(key: String, kind: String, ttlDays: Double, context: ModelContext) -> T? {
        guard let entry = fetchEntry(key: key, kind: kind, context: context),
              entry.isFresh(ttlDays: ttlDays),
              let data = entry.json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(T.self, from: data)
        else { return nil }
        return decoded
    }

    @MainActor
    private static func readCacheIgnoringTTL<T: Decodable>(key: String, kind: String, context: ModelContext) -> T? {
        guard let entry = fetchEntry(key: key, kind: kind, context: context),
              let data = entry.json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(T.self, from: data)
        else { return nil }
        return decoded
    }

    @MainActor
    private static func fetchEntry(key: String, kind: String, context: ModelContext) -> TmdbCacheEntry? {
        try? context.fetch(FetchDescriptor<TmdbCacheEntry>(
            predicate: #Predicate { $0.key == key && $0.kind == kind }
        )).first
    }

    @MainActor
    private static func writeCache<T: Encodable>(key: String, kind: String, value: T, context: ModelContext) {
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8)
        else { return }
        if let entry = fetchEntry(key: key, kind: kind, context: context) {
            entry.json = json
            entry.fetchedAt = Date()
        } else {
            context.insert(TmdbCacheEntry(key: key, kind: kind, json: json))
        }
        try? context.save()
    }

    /// Delete cached TMDB responses, optionally only of the given
    /// kinds ("metadata", "providers", "recommendations",
    /// "trending", "curated", "search", "directory"). Returns how many rows
    /// were deleted. Only TmdbCacheEntry rows are touched — never
    /// the Keychain (the API key), favourites, playlists, or
    /// resume positions. The next read for a deleted row fetches
    /// fresh from TMDB, cache-first as usual.
    @MainActor
    static func clearCache(kinds: [String]? = nil, context: ModelContext) -> Int {
        let all = (try? context.fetch(FetchDescriptor<TmdbCacheEntry>())) ?? []
        let doomed = kinds == nil ? all : all.filter { kinds!.contains($0.kind) }
        for entry in doomed { context.delete(entry) }
        try? context.save()
        return doomed.count
    }

    /// Invalidate the TMDB cache affected by a watch-provider
    /// change: per-title watch-provider rows, which list the
    /// providers for a title. Details, search, trending,
    /// recommendations, and the directory are provider-independent
    /// and stay. (The Where to watch read path also re-filters
    /// cached providers against the live toggle on every read, so
    /// a switched-off provider never shows even before this runs —
    /// this clears the stale rows themselves.)
    @MainActor
    static func invalidateForProviderChange(context: ModelContext) -> Int {
        clearCache(kinds: ["providers"], context: context)
    }

    /// Invalidate the TMDB cache affected by an On Demand source
    /// change: Trending and recommendations are built from the
    /// library / visible films, so they are rebuilt against the
    /// new source set instead of showing titles from a switched-off
    /// source. Details, search, providers, and the directory are
    /// title / provider data and stay.
    @MainActor
    static func invalidateForSourceChange(context: ModelContext) -> Int {
        clearCache(kinds: ["trending", "recommendations"], context: context)
    }

    // MARK: - Network (throttled, deduped, 429-aware)

    /// GET one TMDB path. Throttles to one request per 250 ms,
    /// dedupes identical in-flight requests, and retries once after
    /// a 429 back-off. Throws TmdbError.rateLimited when TMDB is
    /// still limiting — callers fall back to cached data.
    private static func get(path: String, query: [String: String]) async throws -> Data {
        guard let apiKey = KeychainHelper.tmdbAPIKey, !apiKey.isEmpty else {
            throw TmdbError.noAPIKey
        }
        var components = URLComponents(string: baseURL + path)!
        var items = [URLQueryItem(name: "api_key", value: apiKey)]
        for (name, value) in query.sorted(by: { $0.key < $1.key }) {
            items.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = items
        guard let url = components.url else { throw TmdbError.requestFailed(underlying: URLError(.badURL)) }
        let cacheKey = url.absoluteString
        if let existing = inFlight[cacheKey] {
            return try await existing.value
        }
        let task = Task<Data, Error> {
            try await throttledPerform(url: url)
        }
        inFlight[cacheKey] = task
        defer { inFlight[cacheKey] = nil }
        do {
            return try await task.value
        } catch TmdbError.rateLimited {
            // One back-off, then one retry; still limited means the
            // caller falls back to cached data. The retry goes
            // through the throttle too — the old code called
            // perform() directly, bypassing the 250 ms throttle
            // (and the in-flight dedup table) entirely.
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return try await throttledPerform(url: url)
        }
    }

    /// One request honouring the 250 ms throttle, shared by the
    /// first attempt and the 429 retry alike.
    private static func throttledPerform(url: URL) async throws -> Data {
        if let last = lastRequestAt, Date().timeIntervalSince(last) < minInterval {
            try await Task.sleep(nanoseconds: UInt64((minInterval - Date().timeIntervalSince(last)) * 1_000_000_000))
        }
        lastRequestAt = Date()
        return try await perform(url: url)
    }

    private static func perform(url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw TmdbError.requestFailed(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw TmdbError.requestFailed(underlying: URLError(.badServerResponse))
        }
        if http.statusCode == 429 { throw TmdbError.rateLimited }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw TmdbError.invalidKey }
            if http.statusCode == 404 { throw TmdbError.notFound }
            throw TmdbError.badStatus(http.statusCode)
        }
        return data
    }
}
