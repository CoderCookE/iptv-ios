// TmdbServiceV2.swift
//
// The v2 TMDB layer — Milestone 9 of the rebuild
// (docs/REBUILD.md B.7 / B.3): v1's TmdbService +
// TmdbCacheStore + TmdbNetwork, rebuilt over
// TmdbCacheEntryV2 / WatchProviderPrefV2 with the same
// policy Eric set for v1, stated in B.7's M9 line:
//
//   - Cache-first, always. Every read checks the cache
//     before any network call; every response is cached
//     before it is shown. TTLs: 30 days metadata and
//     search, 7 days watch providers / directory /
//     recommendations, 24 hours trending and curated.
//   - A stale cache row is still returned when TMDB is
//     unreachable, so a film that loaded before keeps
//     showing its details offline.
//   - Requests are throttled (at least 250 ms apart),
//     identical in-flight requests are deduped, and a
//     429 backs off once, retries through the throttle,
//     and then falls back to cached data.
//   - Cache keys are namespaced "<kind>|<key>" from day
//     one — TmdbCacheEntryV2.storeKey is the one place
//     the namespacing is spelled (M1, lesson L4).
//   - The v3 API key comes from the Keychain (service
//     "com.codercooke.iptv-ios", account "tmdb-api-key")
//     and is sent to api.themoviedb.org only, as TMDB's
//     documented v3 api_key query parameter. It is never
//     written to a file, a log, the cache, or any model.
//
// Where the work runs (B.3): the cache store is an
// actor owning its own ModelContext created from the
// container inside the actor; the network is an actor;
// the service is an actor composing them. Callers pass
// plain values and the container, never a film or a
// context. The fetch seam is injectable so the tests
// can drive the cache policy with no network and no
// Keychain.

import Foundation
import SwiftData

enum TmdbErrorV2: LocalizedError, Equatable {
    case noAPIKey
    case invalidKey
    case rateLimited
    case notFound
    case requestFailed(String)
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
        case .requestFailed(let detail):
            return "Couldn't reach TMDB: \(detail)"
        case .badStatus(let code):
            return "TMDB answered \(code)."
        }
    }
}

/// One TMDB GET, as the injectable fetch seam sees it.
struct TmdbFetchRequestV2: Equatable, Sendable {
    var path: String
    var query: [String: String]
}

/// The network seam: given a path + query, return the
/// response body or throw (TmdbErrorV2 for HTTP states).
/// The production implementation is TmdbNetworkV2; the
/// tests substitute a recorder.
typealias TmdbFetcherV2 = @Sendable (TmdbFetchRequestV2) async throws -> Data

// MARK: - Network (throttled, deduped, 429-aware)

/// Serialised TMDB network access: one request per
/// 250 ms, identical in-flight requests deduped, one
/// 429 back-off and retry. The key is passed per call
/// (read from the Keychain by the service) so this
/// actor never stores it.
actor TmdbNetworkV2 {
    static let shared = TmdbNetworkV2()

    private static let baseURL = "https://api.themoviedb.org/3"
    private static let minInterval: TimeInterval = 0.25
    private var lastRequestAt: Date?
    private var inFlight: [String: Task<Data, Error>] = [:]

    func get(path: String, query: [String: String], apiKey: String) async throws -> Data {
        guard !apiKey.isEmpty else { throw TmdbErrorV2.noAPIKey }
        var components = URLComponents(string: Self.baseURL + path)!
        var items = [URLQueryItem(name: "api_key", value: apiKey)]
        for (name, value) in query.sorted(by: { $0.key < $1.key }) {
            items.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw TmdbErrorV2.requestFailed(URLError(.badURL).localizedDescription)
        }
        let dedupeKey = url.absoluteString
        if let existing = inFlight[dedupeKey] {
            return try await existing.value
        }
        let task = Task<Data, Error> {
            try await self.throttledPerform(url: url)
        }
        inFlight[dedupeKey] = task
        defer { inFlight[dedupeKey] = nil }
        do {
            return try await task.value
        } catch TmdbErrorV2.rateLimited {
            // One back-off, then one retry through the
            // throttle; still limited means the caller
            // falls back to cached data.
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return try await throttledPerform(url: url)
        }
    }

    private func throttledPerform(url: URL) async throws -> Data {
        if let last = lastRequestAt,
           Date().timeIntervalSince(last) < Self.minInterval {
            let wait = Self.minInterval - Date().timeIntervalSince(last)
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        lastRequestAt = Date()
        return try await Self.perform(url: url)
    }

    private static func perform(url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw TmdbErrorV2.requestFailed(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw TmdbErrorV2.requestFailed(URLError(.badServerResponse).localizedDescription)
        }
        if http.statusCode == 429 { throw TmdbErrorV2.rateLimited }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw TmdbErrorV2.invalidKey }
            if http.statusCode == 404 { throw TmdbErrorV2.notFound }
            throw TmdbErrorV2.badStatus(http.statusCode)
        }
        return data
    }
}

// MARK: - Cache store (actor, own context)

/// A watch-provider preference as plain values, read in
/// ONE fetch for a whole entries() pass. The name rides
/// along so Settings can list a provider that was seen
/// in a title but is not in the directory.
struct ProviderPrefStateV2: Equatable, Sendable {
    var name: String
    var isEnabled: Bool
    var lastSeenCategory: String
}

/// Cache health for Settings, as values.
struct TmdbCacheStatsV2: Equatable, Sendable {
    var count: Int = 0
    var newest: Date?
    var oldest: Date?
    var ranOnMainThread: Bool = false
}

/// The TMDB cache store over TmdbCacheEntryV2 /
/// WatchProviderPrefV2: one ModelContext owned by this
/// actor, created from the container inside the actor
/// (B.3.1 / B.3.3). Every fetch, decode, encode and
/// save runs on the actor's executor. Fetches predicate
/// on the unique namespaced key ALONE (L2: single-
/// condition predicates against hoisted constants).
actor TmdbCacheStoreV2 {
    let probe = ExecutorProbe()
    private let container: ModelContainer

    init(container: ModelContainer) {
        self.container = container
    }

    private func makeContext() -> ModelContext {
        ModelContext(container)
    }

    // MARK: Reads

    /// One fresh cached value, decoded here. Nil when
    /// there is no row or the row is past its TTL.
    func read<T: Decodable>(key: String, kind: String, ttlDays: Double) -> T? {
        probe.record()
        guard let entry = fetchEntry(key: key, kind: kind),
              entry.isFresh(ttlDays: ttlDays)
        else { return nil }
        return decode(entry)
    }

    /// One cached value regardless of TTL — the
    /// offline / rate-limited stale fallback.
    func readIgnoringTTL<T: Decodable>(key: String, kind: String) -> T? {
        probe.record()
        guard let entry = fetchEntry(key: key, kind: kind) else { return nil }
        return decode(entry)
    }

    /// Batch read for enrichment and the warm step: the
    /// cached details for many title keys in ONE fetch
    /// of the metadata kind, decoded here, keyed by the
    /// caller's bare key. Only TTL-fresh rows.
    func cachedDetails(forKeys keys: Set<String>, ttlDays: Double) -> [String: TmdbDetailsV2] {
        probe.record()
        guard !keys.isEmpty else { return [:] }
        let scoped = Set(keys.map { TmdbCacheEntryV2.storeKey(kind: "metadata", key: $0) })
        let context = makeContext()
        // The named keys only, chunked (Dec 10, 2026):
        // this fetched every row of the kind and filtered
        // in memory, which per catalog page would have
        // re-read the whole cache a hundred times a pass.
        // The kind is inside the store key, so the IN is
        // already kind-exact.
        var rows: [TmdbCacheEntryV2] = []
        let sorted = scoped.sorted()
        var index = 0
        while index < sorted.count {
            let chunk = Set(sorted[index..<min(index + 4000, sorted.count)])
            rows += (try? context.fetch(FetchDescriptor<TmdbCacheEntryV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? []
            index += 4000
        }
        var out: [String: TmdbDetailsV2] = [:]
        for row in rows where scoped.contains(row.key) && row.isFresh(ttlDays: ttlDays) {
            if let details: TmdbDetailsV2 = decode(row) {
                out[Self.originalKey(row.key, kind: "metadata")] = details
            }
        }
        return out
    }

    /// Batch read of cached watch-provider responses,
    /// same shape as cachedDetails — the cache-only
    /// half of provider priming.
    func cachedProviderResponses(forKeys keys: Set<String>, ttlDays: Double) -> [String: TmdbWatchProvidersResponseV2] {
        probe.record()
        guard !keys.isEmpty else { return [:] }
        let scoped = Set(keys.map { TmdbCacheEntryV2.storeKey(kind: "providers", key: $0) })
        let context = makeContext()
        // The named keys only, chunked (Dec 10, 2026):
        // this fetched every row of the kind and filtered
        // in memory, which per catalog page would have
        // re-read the whole cache a hundred times a pass.
        // The kind is inside the store key, so the IN is
        // already kind-exact.
        var rows: [TmdbCacheEntryV2] = []
        let sorted = scoped.sorted()
        var index = 0
        while index < sorted.count {
            let chunk = Set(sorted[index..<min(index + 4000, sorted.count)])
            rows += (try? context.fetch(FetchDescriptor<TmdbCacheEntryV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? []
            index += 4000
        }
        var out: [String: TmdbWatchProvidersResponseV2] = [:]
        for row in rows where scoped.contains(row.key) && row.isFresh(ttlDays: ttlDays) {
            if let response: TmdbWatchProvidersResponseV2 = decode(row) {
                out[Self.originalKey(row.key, kind: "providers")] = response
            }
        }
        return out
    }

    // MARK: Writes

    /// Insert or replace one cached value, encoded
    /// here, with one save.
    func write<T: Encodable>(key: String, kind: String, value: T) {
        probe.record()
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8)
        else { return }
        let context = makeContext()
        if let entry = fetchEntry(key: key, kind: kind, in: context) {
            entry.json = json
            entry.fetchedAt = Date()
        } else {
            context.insert(TmdbCacheEntryV2(kind: kind, key: key, json: json))
        }
        try? context.save()
    }

    /// Delete cached responses, optionally only of the
    /// given kinds. Returns how many rows were
    /// deleted. Only TmdbCacheEntryV2 rows are touched.
    func clear(kinds: [String]?) -> Int {
        probe.record()
        let context = makeContext()
        let all = (try? context.fetch(FetchDescriptor<TmdbCacheEntryV2>())) ?? []
        let doomed = kinds == nil ? all : all.filter { kinds!.contains($0.kind) }
        for entry in doomed { context.delete(entry) }
        try? context.save()
        return doomed.count
    }

    /// Cache health for Settings: stored-response
    /// count plus the newest / oldest fetch stamps.
    func stats() -> TmdbCacheStatsV2 {
        probe.record()
        let context = makeContext()
        let rows = (try? context.fetch(FetchDescriptor<TmdbCacheEntryV2>())) ?? []
        let stamps = rows.map(\.fetchedAt)
        return TmdbCacheStatsV2(
            count: rows.count, newest: stamps.max(), oldest: stamps.min(),
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
    }

    // MARK: Provider preferences

    /// Every provider preference in ONE fetch, as values.
    func providerPrefs() -> [Int: ProviderPrefStateV2] {
        probe.record()
        let context = makeContext()
        let rows = (try? context.fetch(FetchDescriptor<WatchProviderPrefV2>())) ?? []
        var out: [Int: ProviderPrefStateV2] = [:]
        for row in rows {
            out[row.providerId] = ProviderPrefStateV2(
                name: row.name, isEnabled: row.isEnabled,
                lastSeenCategory: row.lastSeenCategory)
        }
        return out
    }

    /// Set one provider's on/off state. Creates the row
    /// (with the directory's name) when missing. A
    /// no-row provider defaults to on, so turning one
    /// ON with no row is a no-op by design.
    func setProviderEnabled(providerId: Int, name: String, isEnabled: Bool) {
        probe.record()
        let context = makeContext()
        let id = providerId
        let existing = (try? context.fetch(FetchDescriptor<WatchProviderPrefV2>(
            predicate: #Predicate { $0.providerId == id })))?.first
        if let existing {
            guard existing.isEnabled != isEnabled else { return }
            existing.isEnabled = isEnabled
            if !name.isEmpty { existing.name = name }
        } else {
            guard !isEnabled else { return }
            context.insert(WatchProviderPrefV2(
                providerId: providerId, name: name, isEnabled: false))
        }
        try? context.save()
    }

    /// Record providers seen in categories, batched:
    /// one fetch, the upserts, one save. Creates the
    /// preference row (on) when missing, exactly as
    /// v1's per-provider path did.
    func noteProvidersSeen(_ seen: [(provider: TmdbProviderV2, category: String)]) {
        probe.record()
        guard !seen.isEmpty else { return }
        let context = makeContext()
        let rows = (try? context.fetch(FetchDescriptor<WatchProviderPrefV2>())) ?? []
        var byId: [Int: WatchProviderPrefV2] = [:]
        for row in rows { byId[row.providerId] = row }
        var changed = false
        for (provider, category) in seen {
            if let pref = byId[provider.providerId] {
                if pref.lastSeenCategory != category {
                    pref.lastSeenCategory = category
                    changed = true
                }
            } else {
                let pref = WatchProviderPrefV2(
                    providerId: provider.providerId,
                    name: provider.providerName,
                    lastSeenCategory: category)
                context.insert(pref)
                byId[provider.providerId] = pref
                changed = true
            }
        }
        if changed { try? context.save() }
    }

    // MARK: Private

    /// The caller's bare key for a stored row (inverse
    /// of TmdbCacheEntryV2.storeKey), for the batch
    /// reads that key their output by the caller's keys.
    private static func originalKey(_ stored: String, kind: String) -> String {
        let prefix = "\(kind)|"
        return stored.hasPrefix(prefix) ? String(stored.dropFirst(prefix.count)) : stored
    }

    private func fetchEntry(key: String, kind: String) -> TmdbCacheEntryV2? {
        fetchEntry(key: key, kind: kind, in: makeContext())
    }

    /// Fetch by the unique namespaced key ALONE (L2).
    private func fetchEntry(key: String, kind: String, in context: ModelContext) -> TmdbCacheEntryV2? {
        let scoped = TmdbCacheEntryV2.storeKey(kind: kind, key: key)
        return (try? context.fetch(FetchDescriptor<TmdbCacheEntryV2>(
            predicate: #Predicate { $0.key == scoped })))?.first
    }

    private func decode<T: Decodable>(_ entry: TmdbCacheEntryV2) -> T? {
        guard let data = entry.json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - The service

/// TMDB's curated lists — Popular / Top rated / Now
/// playing / Upcoming movies, Popular / Top rated /
/// Airing today / On the air TV (v1's set, verbatim).
enum TmdbCuratedListV2: String, CaseIterable, Sendable {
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

    /// The lists for the Movies/TV mode in force
    /// ("movies" / "tv" — the stored kind values).
    static func forMode(_ mode: String) -> [TmdbCuratedListV2] {
        mode == "tv"
            ? [.popularTV, .topTV, .airingToday, .onTheAir]
            : [.popularMovie, .topMovie, .nowPlaying, .upcoming]
    }
}

/// The cache-first TMDB service. An actor: every read
/// and write below runs off the caller's executor, and
/// the store / network hops stay inside this layer.
actor TmdbServiceV2 {
    nonisolated static let metadataTTL: Double = 30
    nonisolated static let providersTTL: Double = 7
    nonisolated static let recommendationsTTL: Double = 7
    nonisolated static let directoryTTL: Double = 7
    nonisolated static let trendingTTL: Double = 1

    let store: TmdbCacheStoreV2
    private let fetcher: TmdbFetcherV2
    private let keyProvider: @Sendable () -> String?

    /// Production: the shared throttled network actor,
    /// the key read from the Keychain per request.
    init(container: ModelContainer) {
        self.store = TmdbCacheStoreV2(container: container)
        self.keyProvider = { KeychainHelper.tmdbAPIKey }
        self.fetcher = { request in
            guard let key = KeychainHelper.tmdbAPIKey, !key.isEmpty else {
                throw TmdbErrorV2.noAPIKey
            }
            return try await TmdbNetworkV2.shared.get(
                path: request.path, query: request.query, apiKey: key)
        }
    }

    /// Tests: an injected fetcher and key provider, so
    /// the cache policy is exercised with no network
    /// and no Keychain.
    init(container: ModelContainer,
         fetcher: @escaping TmdbFetcherV2,
         keyProvider: @escaping @Sendable () -> String?) {
        self.store = TmdbCacheStoreV2(container: container)
        self.fetcher = fetcher
        self.keyProvider = keyProvider
    }

    var hasKey: Bool {
        guard let key = keyProvider() else { return false }
        return !key.isEmpty
    }

    private func get(path: String, query: [String: String]) async throws -> Data {
        try await fetcher(TmdbFetchRequestV2(path: path, query: query))
    }

    /// Stamps the endpoint's known kind into any result
    /// TMDB sent without a usable media_type. Trending
    /// carries media_type, but the curated lists
    /// (/tv/popular and friends) and recommendations may
    /// omit it — and an unstamped TV title reads as a
    /// movie downstream (TmdbTitleV2.resolvedMediaKind),
    /// which would break library matching and send the
    /// title sheet to /movie/<id>. Applied to fresh
    /// responses BEFORE they are cached (so the cache
    /// carries the stamp; media_type is already in the
    /// Codable shape, no format change) and again on
    /// cached / stale reads, so rows written before this
    /// stamping existed come back classified too.
    private static func stamped(
        _ response: TmdbSearchResponseV2, kind: String
    ) -> TmdbSearchResponseV2 {
        TmdbSearchResponseV2(results: response.results.map {
            $0.stampingMediaKindIfMissing(kind)
        })
    }

    // MARK: Details / providers / recommendations (cache-first)

    /// Full details for a title: synopsis, cast,
    /// director, genres, rating, poster. Nil when there
    /// is no key or no match — the caller shows the
    /// playlist data alone in that case.
    func details(title: String, year: Int, mediaKind: String) async -> TmdbDetailsV2? {
        guard hasKey else { return nil }
        let key = Self.cacheKey(title: title, year: year)
        if let cached: TmdbDetailsV2 = await store.read(
            key: key, kind: "metadata", ttlDays: Self.metadataTTL),
           cached.certificationFetched == true {
            return cached
        }
        do {
            guard let match = try await search(title: title, year: year, mediaKind: mediaKind) else {
                return nil
            }
            let details = try await fetchDetails(id: match.id, mediaKind: match.mediaKind)
            if let details {
                await store.write(key: key, kind: "metadata", value: details)
            }
            return details
        } catch {
            if let stale: TmdbDetailsV2 = await store.readIgnoringTTL(key: key, kind: "metadata") {
                return stale
            }
            return nil
        }
    }

    /// Genres for MANY films from the cache only, in
    /// one store pass, keyed by FILM KEY. No network —
    /// the cache-hit half of genre enrichment and of
    /// the TMDB warm step.
    func cachedGenres(for films: [TmdbFilmInputV2]) async -> [String: [String]] {
        guard !films.isEmpty else { return [:] }
        let keys = Set(films.map { Self.cacheKey(title: $0.title, year: $0.year) })
        let cached = await store.cachedDetails(forKeys: keys, ttlDays: Self.metadataTTL)
        var out: [String: [String]] = [:]
        for film in films {
            let cacheKey = Self.cacheKey(title: film.title, year: film.year)
            if let details = cached[cacheKey] {
                let genres = FilmGenresV2.canonicalNames(details.genresList)
                if !genres.isEmpty { out[film.key] = genres }
            }
        }
        return out
    }

    /// Where-to-watch entries for a title, grouped by
    /// category, with providers the user turned off
    /// already removed. Empty when there is no key, no
    /// match, or no provider data for the title.
    func watchProviders(title: String, year: Int, mediaKind: String) async -> [WatchProviderEntryV2] {
        guard hasKey else { return [] }
        let key = Self.cacheKey(title: title, year: year)
        if let cached: TmdbWatchProvidersResponseV2 = await store.read(
            key: key, kind: "providers", ttlDays: Self.providersTTL) {
            return await entries(from: cached)
        }
        do {
            guard let match = try await search(title: title, year: year, mediaKind: mediaKind) else {
                return []
            }
            let response = try await fetchWatchProviders(id: match.id, mediaKind: match.mediaKind)
            if let response {
                await store.write(key: key, kind: "providers", value: response)
            }
            guard let response else { return [] }
            return await entries(from: response)
        } catch {
            if let stale: TmdbWatchProvidersResponseV2 = await store.readIgnoringTTL(
                key: key, kind: "providers") {
                return await entries(from: stale)
            }
            return []
        }
    }

    /// TMDB recommendations for a title, as plain
    /// titles. Empty when there is no key, no match, or
    /// TMDB has nothing related.
    func recommendations(title: String, year: Int, mediaKind: String) async -> [TmdbTitleV2] {
        guard hasKey else { return [] }
        let key = Self.cacheKey(title: title, year: year)
        if let cached: TmdbSearchResponseV2 = await store.read(
            key: key, kind: "recommendations", ttlDays: Self.recommendationsTTL) {
            // Fresh rows are stamped with the MATCHED
            // kind before caching; a row cached before
            // stamping existed gets the requested kind,
            // the best knowledge a cache read has (the
            // search tries that kind first).
            return Self.stamped(cached, kind: mediaKind).results
        }
        do {
            guard let match = try await search(title: title, year: year, mediaKind: mediaKind) else {
                return []
            }
            let path = match.mediaKind == "tv"
                ? "/tv/\(match.id)/recommendations"
                : "/movie/\(match.id)/recommendations"
            let data = try await get(path: path, query: [:])
            let decoded = Self.stamped(
                try JSONDecoder().decode(TmdbSearchResponseV2.self, from: data),
                kind: match.mediaKind)
            await store.write(key: key, kind: "recommendations", value: decoded)
            return decoded.results
        } catch {
            if let stale: TmdbSearchResponseV2 = await store.readIgnoringTTL(
                key: key, kind: "recommendations") {
                return Self.stamped(stale, kind: mediaKind).results
            }
            return []
        }
    }

    /// One season of one show, whole (Dec 11, 2026,
    /// Eric: "we also want the episode details to show
    /// up?"). /tv/<id>/season/<n> is the one call that
    /// carries every episode in the season, so a detail
    /// opening is one request for the season on screen
    /// and one more per season Eric actually opens -
    /// never the whole show upfront, never a row. The
    /// id is the show detail's already-matched TMDB id,
    /// so no second search can match a different show
    /// than the header shows; the caller refuses a
    /// movie-fallback match (TmdbDetailsV2.isTVDetails).
    /// Metadata rules as everywhere: 30 days cached,
    /// stale on failure, the shared throttle and dedupe
    /// underneath. A season TMDB does not have (panels
    /// invent specials) is nil and is NOT negative-cached
    /// for 30 days - TMDB fills seasons in, and one
    /// throttled call per opening is the honest price.
    func tvSeason(tmdbId: Int, seasonNumber: Int) async -> TmdbSeasonV2? {
        guard hasKey, tmdbId > 0, seasonNumber >= 0 else { return nil }
        let key = "tv|\(tmdbId)|season|\(seasonNumber)"
        if let cached: TmdbSeasonV2 = await store.read(
            key: key, kind: "season", ttlDays: Self.metadataTTL) {
            return cached
        }
        do {
            let data = try await get(
                path: "/tv/\(tmdbId)/season/\(seasonNumber)", query: [:])
            let decoded = try JSONDecoder().decode(
                TmdbSeasonV2.self, from: data)
            // A response naming another season than the
            // one asked for is not cached and not shown:
            // wrong-episode details are worse than none.
            guard decoded.seasonNumber == nil
                    || decoded.seasonNumber == seasonNumber
            else { return nil }
            await store.write(key: key, kind: "season", value: decoded)
            return decoded
        } catch {
            return await store.readIgnoringTTL(key: key, kind: "season")
        }
    }

    // MARK: Trending / curated (24h TTL)

    /// TMDB trending for the week, for the Movies/TV
    /// mode in force ("movies" / "tv"). Cache-first,
    /// 24-hour TTL, stale fallback.
    func trending(mode: String) async -> [TmdbTitleV2] {
        guard hasKey else { return [] }
        let kind = mode == "tv" ? "tv" : "movie"
        let key = "trending|\(kind)"
        if let cached: TmdbSearchResponseV2 = await store.read(
            key: key, kind: "trending", ttlDays: Self.trendingTTL) {
            return Self.stamped(cached, kind: kind).results
        }
        do {
            let data = try await get(path: "/trending/\(kind)/week", query: [:])
            let decoded = Self.stamped(
                try JSONDecoder().decode(TmdbSearchResponseV2.self, from: data),
                kind: kind)
            await store.write(key: key, kind: "trending", value: decoded)
            return decoded.results
        } catch {
            if let stale: TmdbSearchResponseV2 = await store.readIgnoringTTL(
                key: key, kind: "trending") {
                return Self.stamped(stale, kind: kind).results
            }
            return []
        }
    }

    /// One curated list, cache-first with the trending
    /// TTL, stale fallback. An empty list renders no rail.
    func curatedList(_ list: TmdbCuratedListV2) async -> [TmdbTitleV2] {
        guard hasKey else { return [] }
        let key = "curated|\(list.rawValue)"
        if let cached: TmdbSearchResponseV2 = await store.read(
            key: key, kind: "curated", ttlDays: Self.trendingTTL) {
            return Self.stamped(cached, kind: list.mediaKind).results
        }
        do {
            let data = try await get(path: list.path, query: [:])
            let decoded = Self.stamped(
                try JSONDecoder().decode(TmdbSearchResponseV2.self, from: data),
                kind: list.mediaKind)
            await store.write(key: key, kind: "curated", value: decoded)
            return decoded.results
        } catch {
            if let stale: TmdbSearchResponseV2 = await store.readIgnoringTTL(
                key: key, kind: "curated") {
                return Self.stamped(stale, kind: list.mediaKind).results
            }
            return []
        }
    }

    /// The TMDB rails' lists for one mode — trending
    /// plus the mode's curated lists that came back
    /// non-empty — through the cache-first fetchers
    /// above (Dec 10, 2026, Eric: "I don't see any of
    /// the TMDB rails at the top"). This is the caller
    /// trending(...) and curatedList(...) never had: On
    /// Demand read the rails only through the
    /// enrichment warm, which is cache-only, so the
    /// cache was never populated and the rails were
    /// empty on every device. Bounded by construction:
    /// five list reads, 24h TTL, stale fallback, the
    /// shared throttle and dedupe in the network actor;
    /// a warm cache answers with no network at all. No
    /// catalog, no enrichment — the rails must not wait
    /// on either. Empty without a key (the caller says
    /// so; it checks hasKey first).
    func railLists(mode: String) async
        -> (trending: [TmdbTitleV2], curated: [TmdbCuratedRailV2]) {
        let trending = await trending(mode: mode)
        var curated: [TmdbCuratedRailV2] = []
        for list in TmdbCuratedListV2.forMode(mode) {
            let titles = await curatedList(list)
            if !titles.isEmpty {
                curated.append(TmdbCuratedRailV2(list: list, titles: titles))
            }
        }
        return (trending: trending, curated: curated)
    }

    /// Details + Where to watch for a TMDB title picked
    /// from a rail, where there is no library film to
    /// match against. Cache-first, keyed by TMDB id.
    /// The pair is LABELLED (`.details` / `.providers`,
    /// the sheet's read and the tests' pin): an unlabelled
    /// tuple here was a red build in TmdbTitleSheetV2
    /// (Dec 10, 2026), and the other multi-value service
    /// returns in this tree label theirs the same way.
    func titleDetails(id: Int, mediaKind: String) async
        -> (details: TmdbDetailsV2?, providers: [WatchProviderEntryV2]) {
        guard hasKey else { return (nil, []) }
        let kind = mediaKind == "tv" ? "tv" : "movie"
        let detailsKey = "tmdb|\(id)|\(kind)|details"
        let providersKey = "tmdb|\(id)|\(kind)|providers"
        var details: TmdbDetailsV2? = await store.read(
            key: detailsKey, kind: "metadata", ttlDays: Self.metadataTTL)
        var providers: [WatchProviderEntryV2]?
        if let cached: TmdbWatchProvidersResponseV2 = await store.read(
            key: providersKey, kind: "providers", ttlDays: Self.providersTTL) {
            providers = await entries(from: cached)
        }
        if details == nil {
            do {
                details = try await fetchDetails(id: id, mediaKind: kind)
                if let details {
                    await store.write(key: detailsKey, kind: "metadata", value: details)
                }
            } catch { /* keep nil; the caller shows the title alone */ }
        }
        if providers == nil {
            do {
                if let response = try await fetchWatchProviders(id: id, mediaKind: kind) {
                    await store.write(key: providersKey, kind: "providers", value: response)
                    providers = await entries(from: response)
                }
            } catch { providers = [] }
        }
        return (details, providers ?? [])
    }

    // MARK: Key check / provider directory

    /// Whether the saved key is accepted by TMDB, via
    /// one cheap uncached call (GET /configuration).
    /// Nil when the key works. Never returns or logs
    /// the key itself.
    func checkKey() async -> TmdbErrorV2? {
        do {
            _ = try await get(path: "/configuration", query: [:])
            return nil
        } catch let error as TmdbErrorV2 {
            return error
        } catch {
            return .requestFailed(error.localizedDescription)
        }
    }

    /// The full regional provider directory (movie + TV
    /// merged, US), for the Settings toggles. Cached 7
    /// days; a stale cache is still returned on failure.
    func providerDirectory() async -> [TmdbProviderV2] {
        guard hasKey else { return [] }
        if let cached: TmdbProviderDirectoryResponseV2 = await store.read(
            key: "directory", kind: "directory", ttlDays: Self.directoryTTL) {
            return cached.results
        }
        do {
            let movies = try await get(
                path: "/watch/providers/movie", query: ["watch_region": "US"])
            let tv = try await get(
                path: "/watch/providers/tv", query: ["watch_region": "US"])
            let movieList = try JSONDecoder().decode(
                TmdbProviderDirectoryResponseV2.self, from: movies).results
            let tvList = try JSONDecoder().decode(
                TmdbProviderDirectoryResponseV2.self, from: tv).results
            var merged: [TmdbProviderV2] = []
            for provider in movieList + tvList
            where !merged.contains(where: { $0.providerId == provider.providerId }) {
                merged.append(provider)
            }
            merged.sort { ($0.displayPriority ?? 99) < ($1.displayPriority ?? 99) }
            await store.write(
                key: "directory", kind: "directory",
                value: TmdbProviderDirectoryResponseV2(results: merged))
            return merged
        } catch {
            if let stale: TmdbProviderDirectoryResponseV2 = await store.readIgnoringTTL(
                key: "directory", kind: "directory") {
                return stale.results
            }
            return []
        }
    }

    // MARK: Genre list + cached ratings (M9d)

    /// The genre list for a kind ("movie" / "tv"),
    /// cached 30 days like other metadata, stale on
    /// failure. It is the id → name table the
    /// suggestion scoring bridges with: trending titles
    /// carry genre ids, library films carry names.
    func genreList(mediaKind: String) async -> [TmdbGenreV2] {
        let kind = mediaKind == "tv" ? "tv" : "movie"
        let cacheKey = "genres|\(kind)"
        if let cached: TmdbGenreListResponseV2 = await store.read(
            key: cacheKey, kind: "genres", ttlDays: Self.metadataTTL) {
            return cached.genres
        }
        do {
            let data = try await get(path: "/genre/\(kind)/list", query: [:])
            let response = try JSONDecoder().decode(
                TmdbGenreListResponseV2.self, from: data)
            await store.write(key: cacheKey, kind: "genres", value: response)
            return response.genres
        } catch {
            if let stale: TmdbGenreListResponseV2 = await store.readIgnoringTTL(
                key: cacheKey, kind: "genres") {
                return stale.genres
            }
            return []
        }
    }

    /// Names for a set of genre ids, via the (cached)
    /// genre list. Unknown ids drop out.
    func genreNames(forIds ids: Set<Int>, mediaKind: String) async -> [String] {
        guard !ids.isEmpty else { return [] }
        let list = await genreList(mediaKind: mediaKind)
        return list.filter { ids.contains($0.id) }.map(\.name)
    }

    /// Cache-only ratings for library films: film key →
    /// TMDB vote average, for films whose details are
    /// already cached with a vote. No fetch, ever — the
    /// Highest rated rail is built from what the
    /// enrichment pass already cached, exactly like the
    /// warm step.
    func cachedRatings(for films: [TmdbFilmInputV2]) async -> [String: Double] {
        let keys = Set(films.map { Self.cacheKey(title: $0.title, year: $0.year) })
        let byCacheKey = await store.cachedDetails(
            forKeys: keys, ttlDays: Self.metadataTTL)
        var out: [String: Double] = [:]
        for film in films {
            guard let details = byCacheKey[Self.cacheKey(title: film.title, year: film.year)],
                  let vote = details.voteAverage, vote > 0 else { continue }
            out[film.key] = vote
        }
        return out
    }

    // MARK: Cache-only reads (the warm step's whole reach)

    /// Trending from the cache only (TTL-fresh). Empty
    /// on a miss — no network, no stale fallback.
    func cachedTrending(mode: String) async -> [TmdbTitleV2] {
        let kind = mode == "tv" ? "tv" : "movie"
        guard let cached: TmdbSearchResponseV2 = await store.read(
            key: "trending|\(kind)", kind: "trending", ttlDays: Self.trendingTTL)
        else { return [] }
        return Self.stamped(cached, kind: kind).results
    }

    /// One curated list from the cache only (TTL-fresh).
    func cachedCuratedList(_ list: TmdbCuratedListV2) async -> [TmdbTitleV2] {
        guard let cached: TmdbSearchResponseV2 = await store.read(
            key: "curated|\(list.rawValue)", kind: "curated", ttlDays: Self.trendingTTL)
        else { return [] }
        return Self.stamped(cached, kind: list.mediaKind).results
    }

    /// The cache-only half of provider priming: for
    /// each film with a cached watch-providers
    /// response, record the providers' categories (the
    /// side effect Settings groups by) — batched
    /// through the store, no network. Returns how many
    /// films had a cached response.
    func primeProviderCategoriesFromCache(films: [TmdbFilmInputV2]) async -> Int {
        guard !films.isEmpty else { return 0 }
        let keys = Set(films.map { Self.cacheKey(title: $0.title, year: $0.year) })
        let responses = await store.cachedProviderResponses(
            forKeys: keys, ttlDays: Self.providersTTL)
        guard !responses.isEmpty else { return 0 }
        var seen: [(provider: TmdbProviderV2, category: String)] = []
        for response in responses.values {
            seen.append(contentsOf: Self.providerSightings(from: response))
        }
        await store.noteProvidersSeen(seen)
        return responses.count
    }

    // MARK: Cache maintenance

    func cacheStats() async -> TmdbCacheStatsV2 {
        await store.stats()
    }

    /// Delete cached TMDB responses, optionally only
    /// of the given kinds. Returns rows deleted.
    func clearCache(kinds: [String]? = nil) async -> Int {
        await store.clear(kinds: kinds)
    }

    /// Invalidate what a watch-provider change
    /// affects: the per-title provider rows. (The read
    /// path also re-filters against the live toggles on
    /// every read, so a switched-off provider never
    /// shows even before this runs.)
    func invalidateForProviderChange() async -> Int {
        await clearCache(kinds: ["providers"])
    }

    /// Invalidate what an On Demand source change
    /// affects: trending and recommendations are built
    /// from the library / visible films.
    func invalidateForSourceChange() async -> Int {
        await clearCache(kinds: ["trending", "recommendations"])
    }

    // MARK: - Search and fetch

    /// A TMDB match for a playlist title. Tries the
    /// title's kind first, then the other; for each,
    /// the film's year, then no year — verbatim playlist
    /// titles with wrong years are what produced the
    /// web app's no-match rows.
    private func search(
        title: String, year: Int, mediaKind: String
    ) async throws -> (id: Int, mediaKind: String)? {
        let cleaned = Self.cleanTitle(title)
        guard !cleaned.isEmpty else { return nil }
        let kinds = mediaKind == "tv" ? ["tv", "movie"] : ["movie", "tv"]
        for kind in kinds {
            for yearAttempt in [year, 0] {
                var query: [String: String] = ["query": cleaned]
                if yearAttempt > 0 { query["year"] = String(yearAttempt) }
                let path = kind == "tv" ? "/search/tv" : "/search/movie"
                let decoded = try await cachedSearch(path: path, query: query)
                if let best = Self.bestMatch(in: decoded.results, title: cleaned, year: year) {
                    return (best.id, kind)
                }
            }
        }
        return nil
    }

    /// One search query's response, cached 30 days
    /// like other title metadata, with a stale fallback
    /// when TMDB is unreachable.
    private func cachedSearch(path: String, query: [String: String]) async throws -> TmdbSearchResponseV2 {
        let keyParts = query.sorted(by: { $0.key < $1.key })
            .map { "\($0.key)=\($0.value.lowercased())" }
            .joined(separator: "&")
        let key = "search|\(path)|\(keyParts)"
        if let cached: TmdbSearchResponseV2 = await store.read(
            key: key, kind: "search", ttlDays: Self.metadataTTL) {
            return cached
        }
        do {
            let data = try await get(path: path, query: query)
            let decoded = try JSONDecoder().decode(TmdbSearchResponseV2.self, from: data)
            await store.write(key: key, kind: "search", value: decoded)
            return decoded
        } catch {
            if let stale: TmdbSearchResponseV2 = await store.readIgnoringTTL(
                key: key, kind: "search") {
                return stale
            }
            throw error
        }
    }

    /// Best match: exact title first, then a title that
    /// starts with the query, then containment,
    /// preferring a matching year when one is known.
    static func bestMatch(in results: [TmdbTitleV2], title: String, year: Int) -> TmdbTitleV2? {
        let wanted = title.lowercased()
        let scored = results.compactMap { result -> (TmdbTitleV2, Int)? in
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

    private func fetchDetails(id: Int, mediaKind: String) async throws -> TmdbDetailsV2? {
        let path = mediaKind == "tv" ? "/tv/\(id)" : "/movie/\(id)"
        let appends = mediaKind == "tv"
            ? "credits,content_ratings" : "credits,release_dates"
        let data = try await get(path: path, query: ["append_to_response": appends])
        var details = try JSONDecoder().decode(TmdbDetailsV2.self, from: data)
        details.certificationFetched = true
        return details
    }

    private func fetchWatchProviders(id: Int, mediaKind: String) async throws -> TmdbWatchProvidersResponseV2? {
        let path = mediaKind == "tv" ? "/tv/\(id)/watch/providers" : "/movie/\(id)/watch/providers"
        let data = try await get(path: path, query: [:])
        return try JSONDecoder().decode(TmdbWatchProvidersResponseV2.self, from: data)
    }

    /// Every (provider, category) sighting in a
    /// watch-providers response for the US region
    /// (first region as fallback), in display order,
    /// with the free rule applied: a provider carried
    /// as flatrate/rent/buy for the same title is
    /// NEVER also listed as Free/Ads — that is what
    /// put Disney+ in "Free to watch" in the web app.
    /// No preference filtering here — entries() applies
    /// the user's toggles; priming records all sightings.
    static func providerSightings(
        from response: TmdbWatchProvidersResponseV2
    ) -> [(provider: TmdbProviderV2, category: String)] {
        guard let region = response.results["US"] ?? response.results.values.first
        else { return [] }
        var paidIds: Set<Int> = []
        for list in [region.flatrate, region.rent, region.buy].compactMap({ $0 }) {
            paidIds.formUnion(list.map(\.providerId))
        }
        let groups: [(String, [TmdbProviderV2]?)] = [
            ("Free", region.free),
            ("Ads", region.ads),
            ("Subscription", region.flatrate),
            ("Rent", region.rent),
            ("Buy", region.buy),
        ]
        var out: [(provider: TmdbProviderV2, category: String)] = []
        for (category, list) in groups {
            for provider in list ?? [] {
                if (category == "Free" || category == "Ads"),
                   paidIds.contains(provider.providerId) {
                    continue
                }
                out.append((provider: provider, category: category))
            }
        }
        return out
    }

    /// Flatten a response into per-provider entries,
    /// dropping providers the user turned off and
    /// recording the category each provider was seen
    /// in. Preferences are read ONCE for the whole
    /// response; sightings recorded in ONE batched call.
    private func entries(from response: TmdbWatchProvidersResponseV2) async -> [WatchProviderEntryV2] {
        let sightings = Self.providerSightings(from: response)
        guard !sightings.isEmpty else { return [] }
        let prefs = await store.providerPrefs()
        var out: [WatchProviderEntryV2] = []
        var seen: [(provider: TmdbProviderV2, category: String)] = []
        for sighting in sightings {
            guard prefs[sighting.provider.providerId]?.isEnabled ?? true else { continue }
            seen.append(sighting)
            out.append(WatchProviderEntryV2(provider: sighting.provider, category: sighting.category))
        }
        await store.noteProvidersSeen(seen)
        return out.sorted {
            ($0.categoryRank, $0.provider.displayPriority ?? 99)
                < ($1.categoryRank, $1.provider.displayPriority ?? 99)
        }
    }

    // MARK: - Title cleaning

    /// Strip quotes, credits, and suffixes from a
    /// playlist title (v1's rules, applied until stable).
    /// One pass in v1's order was a real bug the first
    /// suite run caught (Dec 11, 2026): quotes were
    /// trimmed BEFORE the suffixes, so a closing quote a
    /// suffix was hiding survived - `"Alien" [Director's
    /// Cut]` cleaned to `Alien"`, which then searched
    /// TMDB and keyed the cache with the quote on. The
    /// same one-pass shape dropped stacked suffixes
    /// (`[Director's Cut] 1080p` kept the bracket, the
    /// quality having been in the way). Every step only
    /// shrinks the string, so repeating until nothing
    /// changes terminates; interior apostrophes are
    /// never touched (Ocean's Eleven stays Ocean's).
    static func cleanTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var previous: String
        repeat {
            previous = title
            title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            title = title.trimmingCharacters(
                in: CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{2018}\u{2019}"))
            if let paren = title.range(of: "\\s*\\(\\d{4}\\)", options: .regularExpression) {
                title = String(title[..<paren.lowerBound])
            }
            if let director = title.range(
                of: "\\s+director\\s+.*$", options: [.regularExpression, .caseInsensitive]) {
                title = String(title[..<director.lowerBound])
            }
            title = title.replacingOccurrences(
                of: "\\s*\\[[^\\]]*\\]\\s*$", with: "", options: .regularExpression)
            title = title.replacingOccurrences(
                of: "\\s+(720p|1080p|4K|HD|SD)\\s*$", with: "",
                options: [.regularExpression, .caseInsensitive])
            title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        } while title != previous
        return title
    }

    static func cacheKey(title: String, year: Int) -> String {
        "title|\(cleanTitle(title).lowercased())|\(year)"
    }
}
