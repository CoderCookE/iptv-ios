// TmdbCacheStore.swift
//
// The TMDB cache's home OFF the main actor — the fix for the
// On Demand loading spike Eric traced to TMDB.
//
// Before this file, every TmdbService function was @MainActor
// and ran against the view's main ModelContext: every cache
// read was a SwiftData fetch on the main context plus a JSON
// decode on the main thread, and every write was a fetch +
// insert + save() on the main context. The On Demand
// appearance path runs five TMDB loads back to back
// (trending, four curated lists, suggestions per seed), and
// one enrichment pass walked the whole visible catalog that
// way — one main-context fetch + full details decode per
// genre-less film, then up to 30 details fetches and 30
// provider primings whose entries() pass did two more fetches
// PER PROVIDER plus a save per film. All of it landed on the
// main thread in the seconds before the TMDB rails appeared:
// the spike Eric saw, right before the TMDB data loaded.
//
// Now the cache lives here: one background ModelContext per
// ModelContainer, owned by this actor, so every fetch, decode,
// encode and save runs on the actor's executor — never the
// main context, never the main thread. TmdbService keeps the
// cache-first policy (TTLs, stale fallback, throttling,
// dedup, 429 back-off); this file is only where the rows live
// and where the network calls are serialised.
//
// The network half lives here too (TmdbNetwork): the throttle
// clock and the in-flight dedup table were statics guarded by
// @MainActor; as an actor they stay serialised without
// pinning callers to the main actor.

import Foundation
import SwiftData

// MARK: - Network (throttled, deduped, 429-aware)

/// Serialised TMDB network access: one request per 250 ms,
/// identical in-flight requests deduped, one 429 back-off and
/// retry. Throws TmdbError — callers fall back to cached data.
actor TmdbNetwork {
    static let shared = TmdbNetwork()

    private static let baseURL = "https://api.themoviedb.org/3"
    private static let minInterval: TimeInterval = 0.25
    private var lastRequestAt: Date?
    private var inFlight: [String: Task<Data, Error>] = [:]

    /// GET one TMDB path. The API key comes from the Keychain
    /// and is sent to api.themoviedb.org only, as TMDB's
    /// documented v3 api_key query parameter. It is never
    /// written to a file, a log, or the cache.
    func get(path: String, query: [String: String]) async throws -> Data {
        guard let apiKey = KeychainHelper.tmdbAPIKey, !apiKey.isEmpty else {
            throw TmdbError.noAPIKey
        }
        var components = URLComponents(string: Self.baseURL + path)!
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
            try await self.throttledPerform(url: url)
        }
        inFlight[cacheKey] = task
        defer { inFlight[cacheKey] = nil }
        do {
            return try await task.value
        } catch TmdbError.rateLimited {
            // One back-off, then one retry; still limited means
            // the caller falls back to cached data. The retry
            // goes through the throttle too.
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return try await throttledPerform(url: url)
        }
    }

    /// One request honouring the 250 ms throttle, shared by
    /// the first attempt and the 429 retry alike.
    private func throttledPerform(url: URL) async throws -> Data {
        if let last = lastRequestAt, Date().timeIntervalSince(last) < Self.minInterval {
            try await Task.sleep(nanoseconds: UInt64((Self.minInterval - Date().timeIntervalSince(last)) * 1_000_000_000))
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

// MARK: - Cache store (background ModelContext)

/// A watch-provider preference as plain values, read from the
/// store in ONE fetch for a whole entries() pass — the old
/// code fetched the preference row again for every provider
/// in every response, on the main context.
struct ProviderPrefState {
    var isEnabled: Bool
    var lastSeenCategory: String
}

/// The TMDB cache store: TmdbCacheEntry and WatchProviderPref
/// rows, on a background ModelContext owned by this actor.
/// All decodes/encodes happen inside the actor, so a cache hit
/// costs the caller one actor hop and no main-thread work.
actor TmdbCacheStore {
    /// The store's own context — never the app's main context.
    /// Exposed so the tests can pin that identity.
    let modelContext: ModelContext

    init(container: ModelContainer) {
        self.modelContext = ModelContext(container)
    }

    func contextIdentity() -> ObjectIdentifier {
        ObjectIdentifier(modelContext)
    }

    // MARK: Reads

    /// One fresh cached value, decoded here. Nil when there
    /// is no row or the row is past its TTL.
    func read<T: Decodable>(key: String, kind: String, ttlDays: Double) -> T? {
        guard let entry = fetchEntry(key: key, kind: kind),
              entry.isFresh(ttlDays: ttlDays)
        else { return nil }
        return decode(entry)
    }

    /// One cached value regardless of TTL — the offline /
    /// rate-limited stale fallback.
    func readIgnoringTTL<T: Decodable>(key: String, kind: String) -> T? {
        guard let entry = fetchEntry(key: key, kind: kind) else { return nil }
        return decode(entry)
    }

    /// Batch read for enrichment and the preload warm-up: the
    /// cached details for many title keys in ONE fetch of the
    /// metadata kind, decoded here. Keyed by cache key. Only
    /// TTL-fresh rows are returned.
    func cachedDetails(forKeys keys: Set<String>, ttlDays: Double) -> [String: TmdbDetails] {
        guard !keys.isEmpty else { return [:] }
        let scoped = Set(keys.map { Self.storageKey(key: $0, kind: "metadata") })
        let rows = (try? modelContext.fetch(FetchDescriptor<TmdbCacheEntry>(
            predicate: #Predicate { $0.kind == "metadata" }
        ))) ?? []
        var out: [String: TmdbDetails] = [:]
        for row in rows where scoped.contains(row.key) && row.isFresh(ttlDays: ttlDays) {
            if let details: TmdbDetails = decode(row) {
                out[Self.originalKey(row.key, kind: "metadata")] = details
            }
        }
        return out
    }

    /// Batch read of cached watch-provider responses, same
    /// shape as cachedDetails — the cache-only half of
    /// provider priming (see TmdbService).
    func cachedProviderResponses(forKeys keys: Set<String>, ttlDays: Double) -> [String: TmdbWatchProvidersResponse] {
        guard !keys.isEmpty else { return [:] }
        let scoped = Set(keys.map { Self.storageKey(key: $0, kind: "providers") })
        let rows = (try? modelContext.fetch(FetchDescriptor<TmdbCacheEntry>(
            predicate: #Predicate { $0.kind == "providers" }
        ))) ?? []
        var out: [String: TmdbWatchProvidersResponse] = [:]
        for row in rows where scoped.contains(row.key) && row.isFresh(ttlDays: ttlDays) {
            if let response: TmdbWatchProvidersResponse = decode(row) {
                out[Self.originalKey(row.key, kind: "providers")] = response
            }
        }
        return out
    }

    // MARK: Writes

    /// Insert or replace one cached value, encoded here, with
    /// one save.
    func write<T: Encodable>(key: String, kind: String, value: T) {
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8)
        else { return }
        if let entry = fetchEntry(key: key, kind: kind) {
            entry.json = json
            entry.fetchedAt = Date()
        } else {
            modelContext.insert(TmdbCacheEntry(
                key: Self.storageKey(key: key, kind: kind), kind: kind, json: json))
        }
        try? modelContext.save()
    }

    /// Delete cached responses, optionally only of the given
    /// kinds. Returns how many rows were deleted. Only
    /// TmdbCacheEntry rows are touched — never the Keychain,
    /// favourites, playlists, or resume positions.
    func clear(kinds: [String]?) -> Int {
        let all = (try? modelContext.fetch(FetchDescriptor<TmdbCacheEntry>())) ?? []
        let doomed = kinds == nil ? all : all.filter { kinds!.contains($0.kind) }
        for entry in doomed { modelContext.delete(entry) }
        try? modelContext.save()
        return doomed.count
    }

    /// Cache health for Settings: how many responses are
    /// stored, and the newest / oldest fetch stamps — enough
    /// to see at a glance that the cache is alive and being
    /// written. One fetch, values only.
    func stats() -> (count: Int, newest: Date?, oldest: Date?) {
        let rows = (try? modelContext.fetch(FetchDescriptor<TmdbCacheEntry>())) ?? []
        let stamps = rows.map(\.fetchedAt)
        return (rows.count, stamps.max(), stamps.min())
    }

    // MARK: Provider preferences

    /// Every provider preference in ONE fetch, as values.
    func providerPrefs() -> [Int: ProviderPrefState] {
        let rows = (try? modelContext.fetch(FetchDescriptor<WatchProviderPref>())) ?? []
        var out: [Int: ProviderPrefState] = [:]
        for row in rows {
            out[row.providerId] = ProviderPrefState(
                isEnabled: row.isEnabled, lastSeenCategory: row.lastSeenCategory)
        }
        return out
    }

    /// Record providers seen in categories, batched: one
    /// fetch, the upserts, one save — however many providers
    /// the caller saw. Creates the preference row (on) when
    /// missing, exactly as the old per-provider path did.
    func noteProvidersSeen(_ seen: [(provider: TmdbProvider, category: String)]) {
        guard !seen.isEmpty else { return }
        let rows = (try? modelContext.fetch(FetchDescriptor<WatchProviderPref>())) ?? []
        var byId: [Int: WatchProviderPref] = [:]
        for row in rows { byId[row.providerId] = row }
        var changed = false
        for (provider, category) in seen {
            if let pref = byId[provider.providerId] {
                if pref.lastSeenCategory != category {
                    pref.lastSeenCategory = category
                    changed = true
                }
            } else {
                let pref = WatchProviderPref(
                    providerId: provider.providerId,
                    name: provider.providerName,
                    lastSeenCategory: category)
                modelContext.insert(pref)
                byId[provider.providerId] = pref
                changed = true
            }
        }
        if changed { try? modelContext.save() }
    }

    // MARK: Private

    /// The STORAGE key for one cached response: the kind,
    /// prefixed to the caller's key. This scoping is load-
    /// bearing, not cosmetic: TmdbCacheEntry.key is
    /// @Attribute(.unique) across ALL kinds, while the service
    /// deliberately keys three kinds by the same title key
    /// (details / watch providers / recommendations for one
    /// title+year). Stored unscoped, the second kind's write
    /// inserted a second row with the same unique key, the
    /// save failed (silently — write() swallows save errors),
    /// and the phantom insert then wedged every later save in
    /// this context: nothing cached ever persisted, which is
    /// exactly the "TMDB data isn't loading / caching isn't
    /// working" failure this fixes. Callers keep using their
    /// plain keys everywhere; only the stored form is scoped.
    /// (Rows written before this change carry the unscoped key
    /// and simply miss from now on — one refetch per entry,
    /// then they are rewritten scoped. Clear cache removes
    /// them.)
    private static func storageKey(key: String, kind: String) -> String {
        "\(kind)|\(key)"
    }

    /// The caller's key for a stored row (inverse of
    /// storageKey), for the batch reads that key their output
    /// by the caller's keys.
    private static func originalKey(_ stored: String, kind: String) -> String {
        let prefix = "\(kind)|"
        return stored.hasPrefix(prefix) ? String(stored.dropFirst(prefix.count)) : stored
    }

    private func fetchEntry(key: String, kind: String) -> TmdbCacheEntry? {
        let scoped = Self.storageKey(key: key, kind: kind)
        return try? modelContext.fetch(FetchDescriptor<TmdbCacheEntry>(
            predicate: #Predicate { $0.key == scoped && $0.kind == kind }
        )).first
    }

    private func decode<T: Decodable>(_ entry: TmdbCacheEntry) -> T? {
        guard let data = entry.json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// One TmdbCacheStore per ModelContainer, shared by every
/// TmdbService call for that container (the app's store, an
/// in-memory test store, …).
enum TmdbCacheStores {
    private static let lock = NSLock()
    private static var stores: [ObjectIdentifier: TmdbCacheStore] = [:]

    static func store(for container: ModelContainer) -> TmdbCacheStore {
        lock.lock()
        defer { lock.unlock() }
        let id = ObjectIdentifier(container)
        if let existing = stores[id] { return existing }
        let store = TmdbCacheStore(container: container)
        stores[id] = store
        return store
    }
}
