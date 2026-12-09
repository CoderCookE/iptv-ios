// GuideCatalog.swift
//
// The data layer behind GuideView, in two stages. The view
// builds a GuideFilter from its toggles, chips and search text;
// EVERYTHING fetch-shaped lives here, so the view stays thin
// and the filter semantics live in exactly one place (and one
// test file: GuideCatalogTests).
//
// Why two stages: the Guide used to load every stored channel
// through @Query and filter in memory; milestone 2 replaced
// that with ONE #Predicate carrying every filter clause — and
// that predicate never compiled. The single-expression version
// timed out Swift's type checker in the macro expansion, the
// staged version (combining Predicate values with &&) is
// invalid Swift in this toolchain ("Cannot convert value of
// type 'Predicate<GuideChannel>' to expected argument type
// 'Bool'"), and the simplified single predicate (d8d51212)
// timed out again on Eric's rebuild of 9b0be7a2 — the nested
// Conjunction expression tree itself is the problem, not any
// one construct inside it. So there is no multi-condition
// #Predicate anywhere in this file any more:
//
//   Stage 1 — scan(filter:in:): a background pass over LIGHT
//   rows (propertiesToFetch: only the projection fields the
//   filters read), fetched in chunks with a FetchDescriptor
//   whose only predicate is the enabled-slugs test. Every
//   remaining filter is applied in plain Swift over the light
//   values — no macro, no expression tree — and the pass also
//   produces the filter bar's counts, exactly as the old
//   in-memory pass computed them. Result: the matching
//   channels' KEYS, ordered by name.
//
//   Stage 2 — fetchChannels(keys:in:): the grid pages over the
//   cached key list; each page fetches its full GuideChannel
//   objects with a descriptor whose only predicate is
//   `pageKeys.contains(key)`, then orders them by the key
//   list. Only ~one page of full objects ever materialises.
//
// The scan never runs on the main actor and never during first
// render: GuideView calls it from the same .task(id:) that
// used to run the in-memory rebuild, and the grid shows its
// cached pages meanwhile.

import Foundation
import SwiftData

/// The Guide's active filters as plain values.
struct GuideFilter {
    /// Playlist slugs switched on for the active profile.
    var slugs: [String] = []
    var country: String? = nil
    var category: String? = nil
    var favoritesOnly: Bool = false
    var favoriteKeys: [String] = []
    var onlyGuideData: Bool = false
    var hideUnplayable: Bool = true
    var adultVisible: Bool = false
    /// Search text, trimmed. Case-insensitive via nameSearch.
    var searchQuery: String = ""
    /// Normalised tvg keys whose programme titles matched the
    /// search (from GuideView's bounded programme fetch).
    var programmeTvgKeys: Set<String> = []
}

/// The result of one stage-1 scan: the filtered key list plus
/// every count the filter bar and the empty states need, all
/// computed in the same pass over the same light rows.
struct GuideScanResult {
    /// Keys of the channels matching the FULL filter, ordered
    /// by name (ties by key, so paging is stable).
    var keys: [String] = []
    /// Channels held by the enabled playlists, before filters.
    var total: Int = 0
    /// Per-country counts over the base set, with the adult
    /// rule applied while counting — exactly the old counts
    /// pass: a hidden adult channel contributes to NEITHER
    /// dictionary, but still sets hasAdultChannels below.
    var countryCounts: [String: Int] = [:]
    var categoryCounts: [String: Int] = [:]
    /// The base set contains at least one exact-"Adult"
    /// channel / at least one unplayable channel (the
    /// empty-state copy names a toggle only when it actually
    /// hides something).
    var hasAdultChannels: Bool = false
    var hasUnplayableChannels: Bool = false
    /// Rows that pass EVERY filter clause except Only guide
    /// data and are excluded by that clause alone — the count
    /// that tells the empty state whether "Only guide data" is
    /// genuinely a cause of an empty Guide (loading the guide
    /// would un-hide exactly these), as opposed to an empty
    /// result the other filters would produce anyway. Zero
    /// whenever the toggle is off (the clause excludes nothing).
    var guideDataBlockedCount: Int = 0

    var matchingCount: Int { keys.count }
}

/// The Guide's country filter, sourced from Settings: the
/// stored default country (AppSettingsKey.defaultGuideCountry,
/// part of the profile's settings) is the Guide's only country
/// control — the Guide itself has no country picker any more.
/// The stored value's long-standing encoding: "" means no
/// default (all countries), "xx" means channels with no country
/// stored, anything else is a country code.
enum GuideSettingsCountry {
    static func filterValue(forDefaultCountry raw: String) -> String? {
        if raw.isEmpty { return nil }
        if raw == "xx" { return "" }
        return raw
    }
}

/// Which form the Guide's empty state takes. The plain form
/// is text-only — it names the active filters and offers no
/// action (Eric's standing rule: no reset/"Show everything"
/// in the Guide). The load form exists for ONE dead end: the
/// Guide is empty BECAUSE "Only guide data" is on and no guide
/// has ever been loaded for the enabled sources — every
/// channel is filtered out by a clause whose data simply
/// isn't there yet, and the only fix is the load itself. That
/// form says so plainly and carries the load action in the
/// empty state itself (the same entry point the offer bar's
/// Load button runs — see GuideView.startMissingLoad).
enum GuideEmptyStateKind: Equatable {
    case plain
    case loadGuideData
}

enum GuideEmptyState {
    /// Decide the form from the scan result + filter state
    /// alone — no loads, no side effects, so both the view and
    /// the tests drive it directly. The load form requires
    /// ALL of:
    ///   - the visible set is empty;
    ///   - Only guide data is on;
    ///   - no EPG load has ever completed for the enabled
    ///     sources (the offer bar's signal: every enabled
    ///     playlist with a guide URL still has
    ///     epgLastFetchedAt == nil) — once any guide load has
    ///     completed, an empty Guide is a filter result, not a
    ///     missing load, and the plain form returns;
    ///   - the guide-data clause is genuinely a cause: the
    ///     scan counted rows that pass every OTHER clause and
    ///     are excluded by it alone (guideDataBlockedCount).
    ///     If other filters (country, category, favourites…)
    ///     would empty the Guide anyway, loading the guide
    ///     changes nothing and the plain form is the honest
    ///     one;
    ///   - no load is already in flight (the progress surface
    ///     owns that state; a second Load button would be a
    ///     dead control).
    static func kind(matchingCount: Int,
                     onlyGuideData: Bool,
                     epgNeverLoaded: Bool,
                     guideDataBlockedCount: Int,
                     loadInFlight: Bool) -> GuideEmptyStateKind {
        guard matchingCount == 0 else { return .plain }
        guard onlyGuideData, epgNeverLoaded else { return .plain }
        guard guideDataBlockedCount > 0 else { return .plain }
        guard !loadInFlight else { return .plain }
        return .loadGuideData
    }
}

/// Records the executor a piece of work ran on, for the
/// tests: a ModelContext is not a thread, so the performance
/// suites assert against this probe (recorded inside the
/// work) rather than against which context object was used.
final class ExecutionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var lastRunOnMainThread: Bool?
    func record() {
        let value = Thread.isMainThread
        lock.lock()
        lastRunOnMainThread = value
        lock.unlock()
    }
}

/// What a stage-1 scan's result depends on: the filter
/// inputs the scan actually reads, plus the store signals
/// the Guide rebuilds from. Two rebuilds with equal keys
/// would run the identical scan over the identical store,
/// so the second reuses the first's result (see
/// GuideScanCache).
///
/// The favourite keys are included ONLY when the favourites
/// filter is on: with it off, the scan never reads the
/// favourite set, so starring a channel must not change
/// the key — otherwise every favourite toggle (including
/// one made in the channel detail sheet, whose dismissal
/// re-runs the rebuild) would pay a full-store rescan for
/// a result that cannot differ.
struct GuideScanCacheKey: Equatable {
    var slugs: [String]
    var country: String?
    var category: String?
    var favoritesOnly: Bool
    var favoriteKeys: [String]
    var onlyGuideData: Bool
    var hideUnplayable: Bool
    var adultVisible: Bool
    var searchQuery: String
    var programmeTvgKeys: Set<String>
    /// Bumped by GuideView when a load it ran completes —
    /// the store changed under the scan.
    var refreshEpoch: Int
    /// The in-flight refresh's completed count (-1 at
    /// rest). A progress tick changes the key because the
    /// store genuinely grows mid-load (the debounced
    /// rebuilds are how channels pop in); at rest it is
    /// stable, so an unchanged Guide keeps its scan.
    var refreshCompleted: Int

    init(filter: GuideFilter, refreshEpoch: Int, refreshCompleted: Int) {
        slugs = filter.slugs
        country = filter.country
        category = filter.category
        favoritesOnly = filter.favoritesOnly
        favoriteKeys = filter.favoritesOnly ? filter.favoriteKeys.sorted() : []
        onlyGuideData = filter.onlyGuideData
        hideUnplayable = filter.hideUnplayable
        adultVisible = filter.adultVisible
        searchQuery = filter.searchQuery
        programmeTvgKeys = filter.programmeTvgKeys
        self.refreshEpoch = refreshEpoch
        self.refreshCompleted = refreshCompleted
    }
}

/// The last stage-1 scan GuideView ran, and the key of the
/// scan whose results are currently applied to the derived
/// lists. Held by the view (the GuideProgrammeWindowStore
/// pattern): a rebuild whose key is already applied returns
/// without touching the store at all, and one whose key
/// matches the stored scan reuses it — re-fetching only
/// stage 2's first page of full objects, so in-place row
/// updates still surface — instead of re-scanning the whole
/// store. The scan was the Guide's freeze (see scan's
/// @concurrent note); re-running it for inputs that cannot
/// change its result was the other half of the cost.
@MainActor
final class GuideScanCache {
    private var storedKey: GuideScanCacheKey?
    private var storedResult: GuideScanResult?
    private(set) var appliedKey: GuideScanCacheKey?

    func result(for key: GuideScanCacheKey) -> GuideScanResult? {
        key == storedKey ? storedResult : nil
    }

    func store(_ result: GuideScanResult, for key: GuideScanCacheKey) {
        storedKey = key
        storedResult = result
    }

    func markApplied(_ key: GuideScanCacheKey) {
        appliedKey = key
    }

    func isApplied(_ key: GuideScanCacheKey) -> Bool {
        key == appliedKey
    }
}

enum GuideCatalog {

    /// Executor probe for countryCodes below — recorded at
    /// its entry, asserted off-main by GuideCatalogTests.
    nonisolated static let countryScanProbe = ExecutionProbe()

    /// Executor probe for the stage-1 scan — recorded inside
    /// every chunk's fetch/map closure (the exact work the
    /// Dec 8 trace caught running on the main thread),
    /// asserted off-main by GuideCatalogTests.
    nonisolated static let scanProbe = ExecutionProbe()

    /// Full objects per stage-2 page.
    static let pageSize = 300
    /// Light rows per stage-1 chunk.
    static let scanChunkSize = 5000

    /// The values stage 1 reads off one channel — copied out
    /// of the fault inside the chunk's autoreleasepool, so the
    /// pass works on plain values and the faults can go away.
    private struct LightChannel {
        let key: String
        let name: String
        let nameSearch: String
        let country: String
        let categoryKeys: String
        let hasGuideData: Bool
        let isPlayable: Bool
        let tvgKey: String

        init(_ channel: GuideChannel) {
            key = channel.key
            name = channel.name
            nameSearch = channel.nameSearch
            country = channel.country
            categoryKeys = channel.categoryKeys
            hasGuideData = channel.hasGuideData
            isPlayable = channel.isPlayable
            tvgKey = channel.tvgKey
        }
    }

    // MARK: - Stage 1: the background scan

    /// Scan the enabled playlists' channels on a BACKGROUND
    /// ModelContext and return the filtered, name-ordered key
    /// list plus the counts. It builds its own context from
    /// the container and touches no main-context objects.
    ///
    /// The @concurrent attribute is load-bearing, not
    /// decoration: this project builds with default MainActor
    /// isolation (SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor),
    /// under which a merely `nonisolated` async function
    /// called from a MainActor context (GuideView's
    /// rebuildDerived) INHERITS the caller's executor — so
    /// this chunk loop ran on the main thread, one 5,000-row
    /// chunk per hang, exactly as Eric's Dec 8 Instruments
    /// trace showed (rebuildDerived → scan → the
    /// autoreleasepool chunk closure, all on the main
    /// thread). @concurrent forces the global concurrent
    /// executor regardless of the caller; scanProbe records
    /// the executor inside the chunk closure and the tests
    /// assert it, so a regression fails loudly instead of
    /// silently freezing the Guide again.
    ///
    /// The fetch itself is chunked (scanChunkSize light rows
    /// at a time, an autoreleasepool per chunk, sorted by key
    /// so chunk boundaries are stable), and its descriptor's
    /// ONLY predicate is the enabled-slugs test — one
    /// condition, the shape every other fetch in this app
    /// already uses without incident.
    ///
    /// Cancellation: the chunk loop checks Task.isCancelled
    /// between chunks; a cancelled scan returns whatever it
    /// had gathered, and the caller (GuideView.rebuildDerived)
    /// checks Task.isCancelled after the await and discards a
    /// superseded result, so a partial scan is never assigned.
    @concurrent
    nonisolated static func scan(
        _ filter: GuideFilter, in container: ModelContainer
    ) async -> GuideScanResult {
        let context = ModelContext(container)
        let slugs = filter.slugs
        var descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { slugs.contains($0.playlistSlug) },
            sortBy: [SortDescriptor(\.key)]
        )
        descriptor.propertiesToFetch = [
            \.key, \.name, \.nameSearch, \.country, \.categoryKeys,
            \.hasGuideData, \.isPlayable, \.tvgKey,
        ]

        // Filter values, precomputed once — the loop below is
        // plain Swift, clause for clause the old in-memory
        // filter (see GuideCatalogTests.oldVisible).
        let favoriteKeys = Set(filter.favoriteKeys)
        let hasSearch = !filter.searchQuery.isEmpty
        let searchNeedle = filter.searchQuery.lowercased()

        var result = GuideScanResult()
        var matched: [(name: String, key: String)] = []

        var offset = 0
        while !Task.isCancelled {
            let chunk: [LightChannel] = autoreleasepool {
                scanProbe.record()
                descriptor.fetchOffset = offset
                descriptor.fetchLimit = scanChunkSize
                let rows = (try? context.fetch(descriptor)) ?? []
                return rows.map(LightChannel.init)
            }
            if chunk.isEmpty { break }
            for row in chunk {
                // Counts, over the whole base set — the old
                // lightRows pass, clause for clause.
                result.total += 1
                let cats = row.categoryKeys
                    .split(separator: ";").map { String($0) }
                let isAdult = cats.contains("Adult")
                if isAdult { result.hasAdultChannels = true }
                if !row.isPlayable { result.hasUnplayableChannels = true }
                if filter.adultVisible || !isAdult {
                    result.countryCounts[row.country, default: 0] += 1
                    for category in cats {
                        result.categoryCounts[category, default: 0] += 1
                    }
                }

                // The full filter — the old in-memory clauses.
                // The guide-data clause runs LAST so the scan
                // can count the rows it alone excludes (see
                // guideDataBlockedCount); conjunction order does
                // not change which rows match.
                if !filter.adultVisible, isAdult { continue }
                if filter.favoritesOnly, !favoriteKeys.contains(row.key) { continue }
                if filter.hideUnplayable, !row.isPlayable { continue }
                if let country = filter.country, row.country != country { continue }
                if let category = filter.category,
                   !CatalogProjection.containsKey(row.categoryKeys, category) { continue }
                if hasSearch {
                    let nameMatch = row.nameSearch.contains(searchNeedle)
                    let programmeMatch = filter.programmeTvgKeys.contains(row.tvgKey)
                    if !nameMatch && !programmeMatch { continue }
                }
                if filter.onlyGuideData, !row.hasGuideData {
                    result.guideDataBlockedCount += 1
                    continue
                }
                matched.append((name: row.name, key: row.key))
            }
            offset += chunk.count
            if chunk.count < scanChunkSize { break }
            await Task.yield()
        }

        // Name order, as the Guide has always shown; key as the
        // tie-break so the order — and therefore the paging —
        // is deterministic even when two channels share a name.
        matched.sort { a, b in
            if a.name != b.name { return a.name < b.name }
            return a.key < b.key
        }
        result.keys = matched.map(\.key)
        return result
    }

    // MARK: - Stage 2: paging over the key list

    /// Fetch the full objects for one slice of the key list
    /// and return them IN KEY-LIST ORDER. The descriptor's
    /// only predicate is the key test — one condition. Keys
    /// with no stored row (a channel deleted between the scan
    /// and the page fetch) are skipped; the next rebuild's
    /// scan rebuilds the list from the store as it then is.
    @MainActor
    static func fetchChannels(keys: [String], in context: ModelContext) -> [GuideChannel] {
        guard !keys.isEmpty else { return [] }
        let pageKeys = keys
        let descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { pageKeys.contains($0.key) }
        )
        let rows = (try? context.fetch(descriptor)) ?? []
        let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        return keys.compactMap { byKey[$0] }
    }

    /// Every object for a whole key list, fetched in chunks —
    /// for one-shot consumers (the guide.m3u export) that
    /// genuinely need the whole filtered set, without one
    /// giant fetch.
    @MainActor
    static func fetchAll(keys: [String], in context: ModelContext) -> [GuideChannel] {
        var all: [GuideChannel] = []
        var index = 0
        while index < keys.count {
            let end = min(index + 1000, keys.count)
            all.append(contentsOf: fetchChannels(keys: Array(keys[index..<end]), in: context))
            index = end
        }
        return all
    }

    // MARK: - Single-row and total lookups

    /// How many channels the enabled playlists hold in total.
    /// Its descriptor's only predicate is the same
    /// enabled-slugs test stage 1 fetches with.
    @MainActor
    static func totalCount(slugs: [String], in context: ModelContext) -> Int {
        let slugs = slugs
        let descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { slugs.contains($0.playlistSlug) }
        )
        return (try? context.fetchCount(descriptor)) ?? 0
    }

    /// The distinct country codes present in the store, for the
    /// Settings country picker. Light rows only (the country
    /// property), chunked like the scan; "" (no country stored)
    /// is included when present — the picker labels it.
    ///
    /// nonisolated + async, on its own background context: the
    /// chunked walk pages EVERY stored channel, and as a
    /// @MainActor function on the caller's context it did that
    /// on Thread 1 when Settings opened (the audit's suspect
    /// 6). Same rows, same chunking, same sorted result —
    /// only the executor and the context changed.
    @concurrent
    nonisolated static func countryCodes(in container: ModelContainer) async -> [String] {
        countryScanProbe.record()
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<GuideChannel>(
            sortBy: [SortDescriptor(\.key)]
        )
        descriptor.propertiesToFetch = [\.country]
        var codes = Set<String>()
        var offset = 0
        while true {
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = scanChunkSize
            let rows = (try? context.fetch(descriptor)) ?? []
            if rows.isEmpty { break }
            for row in rows { codes.insert(row.country) }
            offset += rows.count
            if rows.count < scanChunkSize { break }
        }
        return codes.sorted()
    }

    /// A single channel by key (the mini-player reopen lookup —
    /// it used to search the whole @Query array).
    @MainActor
    static func channel(key: String, in context: ModelContext) -> GuideChannel? {
        var descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }
}
