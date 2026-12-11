// GuideCatalogService.swift
//
// The Guide's catalog service — Milestone 3 of the rebuild
// (docs/REBUILD.md B.2 / B.3 / B.7): v1's two-stage
// GuideCatalog, rebuilt as an actor over the v2 store.
//
// The two stages survive, because they were right:
//   Stage 1 — scan(filter): ONE chunked pass over LIGHT
//   channel rows (propertiesToFetch: only the fields the
//   filters read), the enabled-slugs test as the fetch's
//   ONLY predicate, every remaining clause applied in plain
//   Swift over the copied-out values — and the counts the
//   drawer and empty states need computed in the same pass,
//   as byproducts (B.2): nothing recounts, ever.
//   Stage 2 — page(keys:): the grid pages over the scan's
//   key list; each page fetches its rows by key (an indexed
//   IN test) and returns them as ChannelRow VALUES in
//   key-list order. @Model objects never cross to the view
//   (B.0.2).
//
// What changes from v1, per Part B:
//   - The scan cache lives in the service (B.2: scan results
//     are cached keyed by the scan's true input set — the
//     GuideScanCache rule, A.3). A scan whose key equals the
//     cached one returns the stored result without touching
//     the store; the favourite keys enter the key ONLY when
//     the favourites filter is on, so starring a channel
//     cannot force a rescan whose result cannot differ.
//   - The programme window fetch and the programme-title
//     search (v1: GuideProgrammeWindow) are entry points of
//     this service, over ProgrammeV2 — one ranged fetch per
//     window, never per row.
//   - Every result carries ranOnMainThread, recorded by the
//     probe inside the work (B.3.2); GuideProbeTests assert
//     it from a @MainActor suite.

import Foundation
import SwiftData

/// The Guide's active filters as plain values — v1's
/// GuideFilter, field for field.
struct GuideFilterV2: Equatable, Sendable {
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
    /// search (from this service's programme search).
    var programmeTvgKeys: Set<String> = []
    /// Hidden live categories by slug (Dec 10, 2026,
    /// per profile - see PlaylistCategoriesV2).
    /// Favourites are exempt.
    var hiddenCategories: [String: Set<String>] = [:]
    /// Captured at construction; see KidsRestrictionV2.
    var kidsRestriction: KidsRestrictionV2 = KidsRestrictionV2.current()
    /// Recently Viewed (Dec 10, 2026): channel keys most
    /// recent first, and whether that pinned category is
    /// selected. Order is meaning here, never sorted.
    var recentlyViewedOnly: Bool = false
    var recentlyViewedKeys: [String] = []
}

/// The result of one stage-1 scan: the filtered key list
/// plus every count the drawer and the empty states need,
/// all computed in the same pass over the same light rows.
struct GuideScanResultV2: Equatable, Sendable {
    /// Keys of the channels matching the FULL filter,
    /// ordered by name (ties by key, so paging is stable).
    var keys: [String] = []
    /// Channels held by the enabled playlists, before
    /// filters.
    var total: Int = 0
    /// Per-country / per-category counts over the base set,
    /// with the adult rule applied while counting — exactly
    /// v1's counts pass: a hidden adult channel contributes
    /// to NEITHER dictionary, but still sets hasAdultChannels
    /// below.
    var countryCounts: [String: Int] = [:]
    var categoryCounts: [String: Int] = [:]
    /// Which playlist slugs carry each live category
    /// (Dec 11, 2026): a Guide category is merged across
    /// playlists, but the hidden-categories store Settings
    /// toggles is per slug, so hiding from the Guide needs
    /// to know every slug to write. Noticed before every
    /// filter, hidden categories included, sorted; bounded
    /// by categories x playlists, never by channels.
    var categorySlugs: [String: [String]] = [:]
    /// Every live category the enabled playlists hold,
    /// before any filter — the number Settings' live
    /// section reconciles with (same stored categoryKeys,
    /// same identity, checked Dec 10 when Eric found the
    /// Guide's list shorter than Settings').
    var liveCategoryCount: Int = 0
    /// Of those, how many the current filters leave with
    /// no visible channel: the Settings-chosen country,
    /// Only guide data, favourites only, hide-unplayable,
    /// the adult rule, per-profile hidden categories, a
    /// search. The sidebar says this out loud instead of
    /// just being shorter than Settings.
    var categoriesHiddenByFilters: Int = 0
    /// The base set contains at least one adult
    /// channel / at least one unplayable channel (the
    /// empty-state copy names a toggle only when it actually
    /// hides something).
    var hasAdultChannels: Bool = false
    /// Every adult category the enabled playlists hold,
    /// by its stored name, before ANY filter — including
    /// per-playlist hidden categories, whose `continue`
    /// used to skip even noticing the channel was adult
    /// (Dec 10, 2026, Eric: "XXX Adult shows up in our
    /// category list, but not our guide categories").
    /// Settings and the Guide read the same stored
    /// categoryKeys and the same AdultCategoryV2, so a
    /// name here that is not in categoryCounts is
    /// accounted for on the panel by name and reason,
    /// never just absent.
    var adultCategoryNames: [String] = []
    /// For each adult category NOT in categoryCounts, the
    /// exact clauses that blocked its channels, in plain
    /// words (Dec 10, 2026, Eric: "The Adult Category
    /// shows up But the XXX Adult does not, if I turn off
    /// adult category both disappare"). The toggle governs
    /// both - one classifier, one clause - so a compound
    /// name missing while "Adult" lists is another clause
    /// zeroing every one of its channels: Only guide data
    /// (adult panels rarely carry EPG), hide-unplayable
    /// (on by default), the Settings country, or a
    /// per-playlist hidden category. Guessing which from
    /// here would be fiction; the scan knows, so it says.
    var adultCategoryBlockers: [String: [String]] = [:]
    /// Every missing live category, counted by the
    /// clauses that blocked it (Eric, Dec 10, 2026,
    /// diagnosing his own missing XXX Adult: "o I see it
    /// was the country filter"). He should not have had
    /// to: the panel now reads "3 categories hidden by
    /// country: US (channels with no country included) ·
    /// 1 by Only guide data", with the clear beside it.
    /// A category blocked two ways counts under both, so
    /// the reasons can sum past the missing total - each
    /// number is what clearing that filter is about.
    /// Unknown country: a country filter means that
    /// country, so no-country channels stay excluded -
    /// but said, in the reason itself, never silently.
    /// An include-unknown toggle is a setting Eric has
    /// not asked for; the one-tap clear is the honest
    /// smaller thing.
    var categoriesHiddenByReason: [String: Int] = [:]
    var hasUnplayableChannels: Bool = false
    /// Rows that pass EVERY filter clause except Only guide
    /// data and are excluded by that clause alone — the count
    /// that tells the empty state whether "Only guide data"
    /// is genuinely a cause of an empty Guide. Zero whenever
    /// the toggle is off (the clause excludes nothing).
    var guideDataBlockedCount: Int = 0
    /// Channels whose playlist guide lists their id
    /// (Dec 10): the honest denominator sentence when
    /// Only guide data empties a panel whose EPG matched
    /// almost nothing.
    var guideDataCount: Int = 0
    /// Channels carrying no guide id at all (Dec 10, 2026):
    /// the number that explains a low guide match - a panel
    /// that gave most channels no tvg-id cannot match them
    /// by id, however good the matcher. Counted over the
    /// whole base set, like total.
    var channelsWithoutGuideIdCount: Int = 0
    /// The Favorites category's count (Dec 10, 2026 —
    /// Eric: "We should add Favorites as a category too
    /// in the guide"): favourites passing every clause
    /// EXCEPT the category/favourites dimension itself,
    /// so the pinned row's count predicts its tap exactly
    /// as a category count does. The semantics, coherent
    /// with the toggle it replaces: a favourite in a
    /// hidden category still shows (starring is more
    /// specific — the hidden clause already exempts it),
    /// but the adult rule, Only guide data, the Settings
    /// country, hide-unplayable and the source toggles
    /// all hold — a favourite from a switched-off source
    /// is not in the enabled slugs at all, so it neither
    /// shows nor plays until its source is back on, and
    /// the star itself is untouched meanwhile.
    var favoritesCount: Int = 0
    /// Recently Viewed rows that still exist and pass.
    var recentlyViewedCount: Int = 0
    /// Recents accounting (Dec 11, 2026): how many
    /// stored recents exist in the switched-on sources
    /// at all, and how many of those the profile's
    /// visibility rule holds back - so an empty pinned
    /// category can tell none-yet from sources-off from
    /// filtered, instead of one shrug.
    var recentlyViewedPresent: Int = 0
    var recentlyViewedHeldBack: Int = 0
    /// Under a search, how many of `keys` (from the
    /// front) are the searched-from context's own — the
    /// selected category's matches, or the favourites'
    /// when Favorites was selected. Zero when not
    /// searching or no context was selected.
    var searchPreferredCount: Int = 0
    /// True when this result came from the service's scan
    /// cache — the store was not touched.
    var fromCache: Bool = false
    /// Executor probe (B.3.2): whether the work that
    /// produced this result ran on the main thread. It must
    /// not; GuideProbeTests pin it.
    var ranOnMainThread: Bool = false
    /// What this scan actually cost (Dec 11, 2026): the
    /// diagnostics line's facts, so "slow to change
    /// categories" is a number on the device, not a feel.
    var scanMilliseconds: Int = 0
    var heldRowsRebuilt: Bool = false
    var baseRebuilt: Bool = false
    /// Rows the pick touched: the catalog when the base
    /// rebuilt, its own bucket when it did not.
    var rowsExamined: Int = 0

    var matchingCount: Int { keys.count }
}

/// The last category changes, as numbers (Dec 11, 2026):
/// selection, scan milliseconds, rows examined, and
/// whether the catalog or only a bucket was touched.
/// Persisted capped lines for Diagnostics - device
/// verification of category speed is reading this, not
/// timing a remote by feel.
nonisolated enum GuideScanTimingV2 {
    private nonisolated static let lock = NSLock()
    nonisolated static func line(
        selection: String, result: GuideScanResultV2, pageMilliseconds: Int
    ) -> String {
        "\(selection): scan \(result.scanMilliseconds) ms + page \(pageMilliseconds) ms, \(result.keys.count.formatted()) channels, \(result.rowsExamined.formatted()) rows examined\(result.baseRebuilt ? ", filters re-walked" : ", bucket only")\(result.heldRowsRebuilt ? ", catalog re-read" : "")\(result.fromCache ? ", exact cache" : "")"
    }
    nonisolated static func selection(_ filter: GuideFilterV2) -> String {
        if !filter.searchQuery.isEmpty { return "Search" }
        if filter.recentlyViewedOnly { return "Recently Viewed" }
        if filter.favoritesOnly { return "Favorites" }
        return filter.category ?? "All categories"
    }
    nonisolated static func note(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        var lines = UserDefaults.standard.stringArray(
            forKey: "guide.scanTiming.v1") ?? []
        let at = Date().formatted(date: .omitted, time: .standard)
        lines.append("\(at)  \(line)")
        UserDefaults.standard.set(
            Array(lines.suffix(16)), forKey: "guide.scanTiming.v1")
    }
    nonisolated static func lines() -> [String] {
        UserDefaults.standard.stringArray(forKey: "guide.scanTiming.v1") ?? []
    }
}

/// What a stage-1 scan's result depends on: the filter
/// inputs the scan actually reads, plus the store signals
/// the Guide rebuilds from (v1's GuideScanCacheKey, A.3).
/// Two scans with equal keys would run the identical scan
/// over the identical store, so the second reuses the
/// first's result.
///
/// The favourite keys used to enter the key only when the
/// favourites filter was on; since Dec 10, 2026 the scan
/// always reads them (the Favorites category's pinned
/// count is a byproduct of every scan, and a search from
/// Favorites leads with them), so they are always a true
/// input. Starring now re-filters the HELD light rows —
/// the store is not re-read, which is what makes that
/// affordable where the old full-store rescan was not.
struct GuideScanCacheKeyV2: Equatable, Sendable {
    var slugs: [String]
    var country: String?
    var category: String?
    var favoritesOnly: Bool
    var favoriteKeys: [String]
    var recentlyViewedOnly: Bool
    var recentlyViewedKeys: [String]
    var onlyGuideData: Bool
    var hideUnplayable: Bool
    var adultVisible: Bool
    var searchQuery: String
    var programmeTvgKeys: Set<String>
    var hiddenCategories: [String: Set<String>]
    var kidsRestriction: KidsRestrictionV2
    /// Bumped when a load the view ran completes — the store
    /// changed under the scan.
    var refreshEpoch: Int
    /// The in-flight refresh's completed count (-1 at rest).
    /// A progress tick changes the key because the store
    /// genuinely grows mid-load; at rest it is stable, so an
    /// unchanged Guide keeps its scan.
    var refreshCompleted: Int

    init(filter: GuideFilterV2, refreshEpoch: Int, refreshCompleted: Int) {
        slugs = filter.slugs
        country = filter.country
        category = filter.category
        favoritesOnly = filter.favoritesOnly
        favoriteKeys = filter.favoriteKeys.sorted()
        recentlyViewedOnly = filter.recentlyViewedOnly
        recentlyViewedKeys = filter.recentlyViewedKeys
        onlyGuideData = filter.onlyGuideData
        hideUnplayable = filter.hideUnplayable
        adultVisible = filter.adultVisible
        searchQuery = filter.searchQuery
        programmeTvgKeys = filter.programmeTvgKeys
        hiddenCategories = filter.hiddenCategories
        kidsRestriction = filter.kidsRestriction
        self.refreshEpoch = refreshEpoch
        self.refreshCompleted = refreshCompleted
    }
}

/// One channel as the Guide renders and plays it: plain
/// values, copied out of the stage-2 fetch (B.2's currency).
/// The primary origin is denormalised on the row, so
/// rendering and the common play path never join; the full
/// origin list is an indexed ChannelOriginV2 fetch at
/// detail / play time (M7).
struct ChannelRow: Equatable, Sendable, Identifiable {
    var key: String
    var playlistSlug: String
    var name: String
    var rawName: String
    var tvgId: String
    var logoURL: String
    var country: String
    var quality: String
    var primaryStreamURL: String
    var primaryReferer: String
    var primaryUserAgent: String
    var hasGuideData: Bool
    var isPlayable: Bool
    var categoryKeys: String
    var tvgKey: String
    var fetchedAt: Date

    var id: String { key }

    init(_ channel: ChannelV2) {
        key = channel.key
        playlistSlug = channel.playlistSlug
        name = channel.name
        rawName = channel.rawName
        tvgId = channel.tvgId
        logoURL = channel.logoURL
        country = channel.country
        quality = channel.quality
        primaryStreamURL = channel.primaryStreamURL
        primaryReferer = channel.primaryReferer
        primaryUserAgent = channel.primaryUserAgent
        hasGuideData = channel.hasGuideData
        isPlayable = channel.isPlayable
        categoryKeys = channel.categoryKeys
        tvgKey = channel.tvgKey
        fetchedAt = channel.fetchedAt
    }
}

/// One programme as the grid renders it: plain values,
/// copied out of the window fetch. The two helpers mirror
/// v1's EpgProgramme / GuideProgrammeValue helpers, so the
/// row's blocks compute identically, and the id is the
/// model's own key shape.
struct ProgrammeRow: Equatable, Sendable, Identifiable {
    var channelId: String
    var title: String
    var start: Date
    var end: Date

    var id: String { "\(channelId)|\(Int(start.timeIntervalSince1970))" }

    /// Minutes from `now` until this programme ends,
    /// rounded up.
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

/// One stage-2 page of channel rows, in key-list order.
struct GuidePageResult: Equatable, Sendable {
    var rows: [ChannelRow] = []
    var ranOnMainThread: Bool = false
}

/// One programme window fetch: every programme overlapping
/// the window for the requested channels, grouped by
/// channel id, each group sorted by start.
struct GuideWindowResult: Equatable, Sendable {
    var programmesByChannel: [String: [ProgrammeRow]] = [:]
    var ranOnMainThread: Bool = false
}

/// One programme-title search: the channel ids (as stored —
/// the caller normalises) with a programme whose title
/// matches in the window.
struct GuideSearchResult: Equatable, Sendable {
    var channelIds: Set<String> = []
    var ranOnMainThread: Bool = false
}

/// One Programming search result (Eric, Dec 10, 2026:
/// "search should look for EPG data too? Maybe have
/// 'Channels' and 'Programming' as two sections?"): a
/// stored programme joined to the visible channel it
/// airs on. The channel is the whole ChannelRow, so a
/// tap takes exactly the channel rows' path (detail on
/// iPhone, play on TV) with no second navigation shape.
nonisolated struct ProgrammingRowV2: Equatable, Sendable, Identifiable {
    var channel: ChannelRow
    var title: String
    var desc: String
    var start: Date
    var end: Date
    var id: String { "\(channel.key)|\(Int(start.timeIntervalSince1970))|\(title)" }
    func isOnNow(at now: Date) -> Bool { start <= now && now < end }
}

/// What one Programming search found, honestly: the rows
/// (on now first, then soonest), whether a cap cut the
/// work, and the guide-data facts the empty state needs -
/// "no guide data yet" is a different answer from "no
/// programs match", and how far the stored guide
/// reaches is part of either.
nonisolated struct ProgrammingSearchResultV2: Equatable, Sendable {
    var rows: [ProgrammingRowV2] = []
    /// Matches before the row cap (bounded by the fetch
    /// caps below; `capped` says when even this is a floor).
    var matchedCount: Int = 0
    var capped: Bool = false
    /// Any programme stored that has not ended yet.
    var hasGuideData: Bool = false
    /// The latest stored programme end - how far ahead
    /// the guide we hold actually reaches. Ingest keeps
    /// -1h/+12h per fetch (EpgParserV2), so this is at
    /// most ~12 hours past the last guide load, never a
    /// promise of days.
    var guideThrough: Date? = nil
    var ranOnMainThread: Bool = false
}

/// Programming matching and ordering, pure so the tests
/// pin them: every query word, folded, in the title and
/// description together (the channel search's token
/// rule); on now first by end (what you can still catch,
/// ending soonest first), then upcoming by start, title
/// and channel name breaking ties so the order is stable.
nonisolated enum ProgrammingSearchLogicV2 {
    /// Stored programmes fetched per side (title,
    /// description) per query. The predicate carries the
    /// window and the longest query word, sorted by start,
    /// so a common word over a panel guide is bounded
    /// work and what survives the cap is the soonest.
    nonisolated static let fetchLimit = 1_000
    /// Rows one query publishes. The surface says
    /// "first 100" past it, never a total nobody counted.
    nonisolated static let rowLimit = 100

    nonisolated static func matches(
        tokens: [String], title: String, desc: String
    ) -> Bool {
        GuideSearchLogicV2.matches(
            tokens: tokens,
            haystack: GuideSearchLogicV2.fold(title + " " + desc))
    }

    /// The word the store predicate anchors on: the
    /// longest, as the film search anchors (a short word
    /// like "the" must not be the one the store walks).
    nonisolated static func anchor(_ tokens: [String]) -> String? {
        tokens.max { $0.count < $1.count }
    }

    nonisolated static func ordered(
        _ rows: [ProgrammingRowV2], now: Date
    ) -> [ProgrammingRowV2] {
        rows.sorted { a, b in
            let aNow = a.isOnNow(at: now), bNow = b.isOnNow(at: now)
            if aNow != bNow { return aNow }
            if aNow, a.end != b.end { return a.end < b.end }
            if a.start != b.start { return a.start < b.start }
            if a.title != b.title { return a.title < b.title }
            return a.channel.name < b.channel.name
        }
    }
}

/// Batching constants for the Guide service. A separate
/// enum (the IngestConstants pattern): immutable constants
/// read from the service's background actor and from
/// nonisolated default arguments. `nonisolated static let`:
/// the project's companion-trap rule (A.2).
enum GuideCatalogConstants {
    // No scan chunk size any more (Dec 10): unsorted
    // offset pages could silently miss channels when an
    // ingest shifted the store's scan order between
    // pages. The scan is one light fetch; see scan().
    /// Rows per stage-2 page (v1's Guide page size).
    nonisolated static let pageSize = 300
    /// Channel ids per window-fetch IN list — the cap
    /// v1's EpgLoader / window fetch used (SQLite's variable
    /// limit on a very large loaded set).
    nonisolated static let windowChunkSize = 5000
}

/// The Guide's catalog service. An actor (B.3.1): every
/// entry point runs on the actor's executor, over contexts
/// created from the container inside the calls, and returns
/// values. The last stage-1 scan is cached in the actor,
/// keyed by the scan's true input set.
actor GuideCatalogService {

    private let container: ModelContainer
    let probe = ExecutorProbe()

    private var cachedKey: GuideScanCacheKeyV2?
    private var cachedResult: GuideScanResultV2?
    /// The held light rows (Dec 10, 2026 — Eric: "there's
    /// a weird delay when you change categories, the side
    /// panel close then the menu changes"). Every category
    /// tap used to re-fetch the WHOLE channel table from
    /// SwiftData — 26,624 rows faulted and copied in a
    /// Debug build — before filtering it. The rows are
    /// held, keyed by exactly the signals that mean the
    /// store changed (slugs, refresh epoch, load tick):
    /// a category, country, toggle or search change now
    /// filters values already in this actor, and only a
    /// load signal re-reads the store. Same invalidation
    /// contract the result cache above already had.
    private var heldRowsKey: HeldRowsKey?
    private var heldRows: [LightChannel] = []
    /// The selection-independent scan base (see scan()).
    private var cachedBaseKey: ScanBaseKey?
    private var cachedBase: ScanBase?

    private struct HeldRowsKey: Equatable {
        var slugs: [String]
        var refreshEpoch: Int
        var refreshCompleted: Int
    }

    init(container: ModelContainer) {
        self.container = container
    }

    // MARK: - Stage 1: the scan

    /// The values stage 1 reads off one channel — copied out
    /// of the fault inside the chunk's autoreleasepool, so
    /// the pass works on plain values and the faults can go
    /// away.
    private struct LightChannel {
        let key: String
        let playlistSlug: String
        let name: String
        let nameSearch: String
        let country: String
        let categoryKeys: String
        let hasGuideData: Bool
        let isPlayable: Bool
        let tvgKey: String
        /// What search matches, folded once when the row is
        /// read: the cleaned name, its categories, and its
        /// guide id (GuideSearchLogicV2).
        let haystack: String
        /// Split and classified once when the rows are held
        /// (Dec 11, 2026 category speed) - never per pick.
        let categories: [String]
        let adultCategories: [String]

        init(_ channel: ChannelV2, categories: [String],
             adultCategories: [String]) {
            self.categories = categories
            self.adultCategories = adultCategories
            key = channel.key
            playlistSlug = channel.playlistSlug
            name = channel.name
            nameSearch = channel.nameSearch
            country = channel.country
            categoryKeys = channel.categoryKeys
            hasGuideData = channel.hasGuideData
            isPlayable = channel.isPlayable
            tvgKey = channel.tvgKey
            haystack = GuideSearchLogicV2.haystack(
                nameSearch: channel.nameSearch,
                categoryKeys: channel.categoryKeys,
                tvgKey: channel.tvgKey)
        }
    }

    /// Scan the enabled playlists' channels and return the
    /// filtered, name-ordered key list plus the counts. If
    /// the scan's true inputs (filter + refresh signals)
    /// match the cached scan's key, the cached result is
    /// returned and the store is not touched.
    ///
    /// The fetch is ONE light fetch (Dec 10: unsorted
    /// offset pages missed rows under a running ingest;
    /// the channel table is tens of thousands, never the
    /// film catalog), and its descriptor's
    /// ONLY predicate is the enabled-slugs test — one
    /// condition, the shape every fetch in this app uses.
    /// Every remaining filter clause is plain Swift over the
    /// light values, clause for clause v1's scan (itself the
    /// old in-memory filter — see GuideCatalogServiceTests'
    /// reference implementation).
    ///
    /// Cancellation: the chunk loop checks Task.isCancelled
    /// between chunks; a cancelled scan returns whatever it
    /// had gathered and is NOT cached, and the caller checks
    /// Task.isCancelled after the await and discards a
    /// superseded result, so a partial scan is never used.
    func scan(
        _ filter: GuideFilterV2,
        refreshEpoch: Int = 0,
        refreshCompleted: Int = -1
    ) async -> GuideScanResultV2 {
        probe.record()
        let key = GuideScanCacheKeyV2(
            filter: filter, refreshEpoch: refreshEpoch,
            refreshCompleted: refreshCompleted)
        if key == cachedKey, var hit = cachedResult {
            hit.fromCache = true
            hit.ranOnMainThread = probe.lastRunOnMainThread ?? true
            return hit
        }

        let scanStarted = Date()
        let context = ModelContext(container)
        let slugs = filter.slugs
        // No store sort (Dec 10 trace law) and no unsorted
        // offset pages either (the Dec 10 categories
        // lesson): one light fetch, values copied out,
        // order made once below in Swift.
        var descriptor = FetchDescriptor<ChannelV2>(
            predicate: #Predicate { slugs.contains($0.playlistSlug) }
        )
        descriptor.propertiesToFetch = [
            \.key, \.playlistSlug, \.name, \.nameSearch, \.country, \.categoryKeys,
            \.hasGuideData, \.isPlayable, \.tvgKey,
        ]
        let favoriteKeys = Set(filter.favoriteKeys)
        let recentOrder = Dictionary(
            filter.recentlyViewedKeys.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        let hasSearch = !filter.searchQuery.isEmpty

        let rowsKey = HeldRowsKey(
            slugs: slugs, refreshEpoch: refreshEpoch,
            refreshCompleted: refreshCompleted)
        let lightRows: [LightChannel]
        var heldRebuilt = false
        if heldRowsKey == rowsKey {
            lightRows = heldRows
        } else {
            heldRebuilt = true
            // Prepared ONCE per store change (Dec 11, 2026,
            // Eric: TV "very slow to change categories").
            // The Dec 10-11 accounting made every category
            // pick re-walk every channel and, per row, split
            // its categories and classify adult categories
            // two or three times - AdultCategoryV2.isAdult
            // lowercases and ICU-folds (case + diacritics)
            // the name and builds a word set, for names that
            // repeat across tens of thousands of rows. That
            // is the regression: exact-"Adult" became a
            // classifier, counts learned to explain
            // themselves, and the A8 paid for all of it per
            // pick. Now: categories split once, each distinct
            // category classified once, duplicates dropped,
            // name order made once.
            let fetched = autoreleasepool { () -> [ChannelV2] in
                probe.record()
                return (try? context.fetch(descriptor)) ?? []
            }
            var adultByCategory: [String: Bool] = [:]
            var seen = Set<String>()
            var prepared: [LightChannel] = []
            prepared.reserveCapacity(fetched.count)
            for channel in fetched where seen.insert(channel.key).inserted {
                let cats = channel.categoryKeys
                    .split(separator: ";").map { String($0) }
                for category in cats where adultByCategory[category] == nil {
                    adultByCategory[category] = AdultCategoryV2.isAdult(category)
                }
                prepared.append(LightChannel(
                    channel, categories: cats,
                    adultCategories: cats.filter { adultByCategory[$0] == true }))
            }
            prepared.sort {
                $0.name != $1.name ? $0.name < $1.name : $0.key < $1.key
            }
            lightRows = prepared
            // An empty fetch over enabled slugs is never
            // held: a fetch that failed under a heavy ingest
            // must not become the Guide's settled catalog.
            if !lightRows.isEmpty || slugs.isEmpty {
                heldRowsKey = rowsKey
                heldRows = lightRows
            }
        }

        // The selection-independent base, cached (Dec 11,
        // 2026). Everything a scan computes except the key
        // list, the country counts and the guide-blocked
        // count depends on the filters but NOT on which
        // category (or Favorites) is picked - yet the pick
        // was in the only cache key, so every pick re-ran
        // the whole walk. The base walks once per true
        // filter change and buckets row indices by category
        // and favorites; a pick then touches its own bucket.
        // Indices, never row copies: a few integers per
        // channel on a 2 GB TV.
        let baseKey = ScanBaseKey(
            held: rowsKey, country: filter.country,
            favoriteKeys: filter.favoriteKeys.sorted(),
            recentlyViewedOnly: filter.recentlyViewedOnly,
            recentlyViewedKeys: filter.recentlyViewedKeys,
            onlyGuideData: filter.onlyGuideData,
            hideUnplayable: filter.hideUnplayable,
            adultVisible: filter.adultVisible,
            searchQuery: filter.searchQuery,
            programmeTvgKeys: filter.programmeTvgKeys,
            hiddenCategories: filter.hiddenCategories,
            kidsRestriction: filter.kidsRestriction)
        let base: ScanBase
        var baseRebuilt = false
        if let cached = cachedBase, cachedBaseKey == baseKey {
            base = cached
        } else {
            baseRebuilt = true
            base = buildBase(
                rows: lightRows, filter: filter,
                favoriteKeys: favoriteKeys, recentOrder: recentOrder)
            if !Task.isCancelled, base.template.total > 0 || slugs.isEmpty {
                cachedBaseKey = baseKey
                cachedBase = base
            }
        }

        func selected(_ buckets: ScanBuckets) -> (indices: [Int], examined: Int) {
            if hasSearch { return (buckets.all, buckets.all.count) }
            if let category = filter.category {
                let bucket = category.isEmpty
                    ? [] : buckets.byCategory[category] ?? []
                let indices = filter.favoritesOnly
                    ? bucket.filter { favoriteKeys.contains(lightRows[$0].key) }
                    : bucket
                return (indices, bucket.count)
            }
            if filter.favoritesOnly {
                return (buckets.favorites, buckets.favorites.count)
            }
            return (buckets.all, buckets.all.count)
        }

        var result = base.template
        let eligible = selected(base.eligible)
        for index in selected(base.base).indices {
            result.countryCounts[lightRows[index].country, default: 0] += 1
        }
        result.guideDataBlockedCount = selected(base.guideBlocked).indices.count
        var matched = eligible.indices
        if filter.recentlyViewedOnly, !hasSearch {
            // Recently Viewed is recency, not the alphabet;
            // the bucket is recents-sized, never the catalog.
            matched.sort {
                (recentOrder[lightRows[$0].key] ?? .max)
                    < (recentOrder[lightRows[$1].key] ?? .max)
            }
        } else if hasSearch {
            // Context-first (Dec 10, 2026), a stable
            // partition of rows already in name order.
            let preferred = matched.filter { index in
                filter.favoritesOnly
                    ? favoriteKeys.contains(lightRows[index].key)
                    : (filter.category.map {
                        !$0.isEmpty && lightRows[index].categories.contains($0)
                    } ?? false)
            }
            let preferredSet = Set(preferred)
            result.searchPreferredCount = preferred.count
            matched = preferred + matched.filter { !preferredSet.contains($0) }
        }
        result.keys = matched.map { lightRows[$0].key }
        result.ranOnMainThread = probe.lastRunOnMainThread ?? true
        result.heldRowsRebuilt = heldRebuilt
        result.baseRebuilt = baseRebuilt
        result.rowsExamined = baseRebuilt ? lightRows.count : eligible.examined
        result.scanMilliseconds = Int(
            Date().timeIntervalSince(scanStarted) * 1000)
        if !Task.isCancelled, result.total > 0 || slugs.isEmpty {
            cachedKey = key
            cachedResult = result
        }
        return result
    }

    /// Row indices for one clause set, whole and bucketed.
    private struct ScanBuckets {
        var all: [Int] = []
        var byCategory: [String: [Int]] = [:]
        var favorites: [Int] = []
        mutating func add(_ index: Int, row: LightChannel, favorite: Bool) {
            all.append(index)
            for category in row.categories {
                byCategory[category, default: []].append(index)
            }
            if favorite { favorites.append(index) }
        }
    }

    private struct ScanBase {
        var template = GuideScanResultV2()
        /// Adult + playable + search + guide (country counts).
        var base = ScanBuckets()
        /// Base + recents + country (the key list's rows).
        var eligible = ScanBuckets()
        /// Everything but Only guide data (its blocked count).
        var guideBlocked = ScanBuckets()
    }

    private struct ScanBaseKey: Equatable {
        var held: HeldRowsKey
        var country: String?
        var favoriteKeys: [String]
        var recentlyViewedOnly: Bool
        var recentlyViewedKeys: [String]
        var onlyGuideData: Bool
        var hideUnplayable: Bool
        var adultVisible: Bool
        var searchQuery: String
        var programmeTvgKeys: Set<String>
        var hiddenCategories: [String: Set<String>]
        var kidsRestriction: KidsRestrictionV2
    }

    /// The one whole-catalog walk, clause for clause the
    /// scan it replaces (kids first, counts predict taps,
    /// a search pauses the narrowing filters, recents
    /// bypass country/guide/playable, missing categories
    /// explained, adult categories silent) - run when a
    /// true filter input changes, never for a category
    /// pick. GuideCatalogServiceTests' reference filter
    /// and the counts suites pin the semantics.
    private func buildBase(
        rows: [LightChannel], filter: GuideFilterV2,
        favoriteKeys: Set<String>, recentOrder: [String: Int]
    ) -> ScanBase {
        let hasSearch = !filter.searchQuery.isEmpty
        let searchTokens = GuideSearchLogicV2.tokens(filter.searchQuery)
        var scan = ScanBase()
        var result = GuideScanResultV2()
        var allCategories = Set<String>()
        var adultCategories: Set<String> = []
        var blockedByCategory: [String: Set<String>] = [:]
        var categorySlugSets: [String: Set<String>] = [:]
        for (index, row) in rows.enumerated() {
            if index % 5_000 == 0, Task.isCancelled { break }
            guard filter.kidsRestriction.allowsChannel(row.key) else { continue }
            result.total += 1
            if row.hasGuideData { result.guideDataCount += 1 }
            if row.tvgKey.isEmpty { result.channelsWithoutGuideIdCount += 1 }
            let cats = row.categories
            allCategories.formUnion(cats)
            for category in cats
            where !(categorySlugSets[category]?.contains(row.playlistSlug) ?? false) {
                categorySlugSets[category, default: []].insert(row.playlistSlug)
            }
            if !row.adultCategories.isEmpty {
                adultCategories.formUnion(row.adultCategories)
                result.hasAdultChannels = true
            }
            let favorite = favoriteKeys.contains(row.key)
            if let hidden = filter.hiddenCategories[row.playlistSlug],
               !hidden.isDisjoint(with: cats),
               !favorite, recentOrder[row.key] == nil {
                for category in cats {
                    blockedByCategory[category, default: []]
                        .insert("hidden for this playlist in Settings")
                }
                continue
            }
            let isAdult = !row.adultCategories.isEmpty
            if !row.isPlayable { result.hasUnplayableChannels = true }
            let passesAdult = filter.adultVisible || !isAdult
            let passesRecent = hasSearch || !filter.recentlyViewedOnly
                || recentOrder[row.key] != nil
            let passesPlayable = filter.recentlyViewedOnly
                || !filter.hideUnplayable || row.isPlayable
            let passesCountry = hasSearch || filter.recentlyViewedOnly
                || (filter.country.map { row.country == $0 } ?? true)
            let passesSearch = !hasSearch
                || GuideSearchLogicV2.matches(
                    tokens: searchTokens, haystack: row.haystack)
                || filter.programmeTvgKeys.contains(row.tvgKey)
            let passesGuide = hasSearch || filter.recentlyViewedOnly
                || !filter.onlyGuideData || row.hasGuideData
            let base = passesAdult && passesPlayable
                && passesSearch && passesGuide
            if base { scan.base.add(index, row: row, favorite: favorite) }
            if recentOrder[row.key] != nil {
                result.recentlyViewedPresent += 1
                if passesAdult {
                    result.recentlyViewedCount += 1
                } else {
                    result.recentlyViewedHeldBack += 1
                }
            }
            if base && passesCountry {
                for category in cats {
                    result.categoryCounts[category, default: 0] += 1
                }
                if favorite { result.favoritesCount += 1 }
            }
            if !(base && passesCountry) {
                var reasons: [String] = []
                if !passesPlayable { reasons.append("unplayable channels hidden") }
                if !passesGuide { reasons.append("Only guide data (no EPG for these channels)") }
                if !passesCountry {
                    reasons.append(filter.country.map {
                        $0.isEmpty
                            ? "country: unknown only"
                            : "country: \($0.uppercased()) (channels with no country excluded)"
                    } ?? "the Settings country")
                }
                if !passesSearch { reasons.append("the search") }
                for category in cats {
                    blockedByCategory[category, default: []].formUnion(reasons)
                }
            }
            if base, passesRecent, passesCountry {
                scan.eligible.add(index, row: row, favorite: favorite)
            } else if passesAdult, passesRecent, passesPlayable,
                      passesCountry, passesSearch, !passesGuide {
                scan.guideBlocked.add(index, row: row, favorite: favorite)
            }
        }
        result.liveCategoryCount = allCategories.count
        result.categorySlugs = categorySlugSets.mapValues { $0.sorted() }
        result.adultCategoryNames = adultCategories.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let missing = blockedByCategory
            .filter { result.categoryCounts[$0.key] == nil }
        result.adultCategoryBlockers = missing
            .filter { AdultCategoryV2.isAdult($0.key) }
            .mapValues { $0.sorted() }
        for (name, reasons) in missing
        where !AdultCategoryV2.isAdult(name) {
            for reason in reasons {
                result.categoriesHiddenByReason[reason, default: 0] += 1
            }
        }
        result.categoriesHiddenByFilters = allCategories
            .subtracting(result.categoryCounts.keys)
            .filter { !AdultCategoryV2.isAdult($0) }.count
        scan.template = result
        return scan
    }

    // MARK: - Stage 2: paging over the key list

    /// Fetch the rows for one slice of the key list and
    /// return them IN KEY-LIST ORDER, as values. The
    /// descriptor's only predicate is the key test — one
    /// condition, over the unique (indexed) key. Keys with
    /// no stored row (a channel deleted between the scan and
    /// the page fetch) are skipped; the next scan rebuilds
    /// the list from the store as it then is.
    func page(
        keys: [String], offset: Int = 0, limit: Int = GuideCatalogConstants.pageSize
    ) async -> GuidePageResult {
        probe.record()
        var result = GuidePageResult(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard offset < keys.count, limit > 0 else { return result }
        let slice = Array(keys[offset..<min(offset + limit, keys.count)])
        let context = ModelContext(container)
        var byKey: [String: ChannelRow] = [:]
        byKey.reserveCapacity(slice.count)
        var index = 0
        while index < slice.count {
            let chunk = Set(slice[index..<min(index + GuideCatalogConstants.windowChunkSize, slice.count)])
            let rows = (try? context.fetch(FetchDescriptor<ChannelV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? []
            for row in rows { byKey[row.key] = ChannelRow(row) }
            index += chunk.count
        }
        result.rows = slice.compactMap { byKey[$0] }
        return result
    }

    // MARK: - Programme window and search

    /// Fetch every programme overlapping the window for the
    /// given channels, grouped by channel id, each group
    /// sorted by start — v1's GuideProgrammeWindow.fetch,
    /// over ProgrammeV2. ONE ranged fetch per id chunk,
    /// light properties only, values copied out per chunk;
    /// rows render from the values and fetch nothing.
    ///
    /// The predicate is the row @Query's own three clauses
    /// with the single id widened to a chunk IN test — the
    /// shape v1's EpgLoader already fetched with. No other
    /// filter is applied here; which channels are in the set
    /// is the caller's (the catalog's) business.
    /// nonisolated (Dec 11, 2026): this used to run ON
    /// the catalog actor, so a slow 300-channel EPG
    /// window fetch on the A8 queued the next category
    /// pick's scan behind it - the pick waited for
    /// programmes it was leaving. It reads no actor state
    /// (container and probe are Sendable lets, its context
    /// its own), so it runs on the global executor and a
    /// scan never waits for a window again. @concurrent,
    /// not bare nonisolated: under the targets' approachable
    /// concurrency a nonisolated async still runs on its
    /// caller's executor (CI round 1 proved it - the probe
    /// said main), which would have put the fetch on main.
    @concurrent nonisolated func window(
        channelIds: [String], windowStart: Date, hoursShown: Int
    ) async -> GuideWindowResult {
        probe.record()
        var result = GuideWindowResult(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard !channelIds.isEmpty else { return result }
        let context = ModelContext(container)
        let windowEnd = windowStart.addingTimeInterval(TimeInterval(hoursShown) * 3600)
        let uniqueIds = Array(Set(channelIds))
        var grouped: [String: [ProgrammeRow]] = [:]
        var index = 0
        while index < uniqueIds.count {
            if Task.isCancelled { break }
            let chunk = Set(uniqueIds[index..<min(index + GuideCatalogConstants.windowChunkSize, uniqueIds.count)])
            // No store sort (the Dec 10 trace law, and a
            // sort can cost the channelId index its plan):
            // groups are sorted in Swift below, dozens of
            // programmes a channel.
            var descriptor = FetchDescriptor<ProgrammeV2>(
                predicate: #Predicate {
                    chunk.contains($0.channelId) && $0.end > windowStart && $0.start < windowEnd
                })
            descriptor.propertiesToFetch = [\.channelId, \.title, \.start, \.end]
            let values: [ProgrammeRow] = autoreleasepool {
                probe.record()
                return ((try? context.fetch(descriptor)) ?? []).map {
                    ProgrammeRow(
                        channelId: $0.channelId, title: $0.title,
                        start: $0.start, end: $0.end)
                }
            }
            for value in values {
                grouped[value.channelId, default: []].append(value)
            }
            index += chunk.count
            if uniqueIds.count > GuideCatalogConstants.windowChunkSize { await Task.yield() }
        }
        result.programmesByChannel = grouped.mapValues {
            $0.sorted { $0.start < $1.start }
        }
        result.ranOnMainThread = probe.lastRunOnMainThread ?? true
        return result
    }

    /// The programme-title search: the channel ids (as
    /// stored — the caller normalises) with a programme
    /// whose title matches `query` in the window. v1 ran
    /// this on the view's main context once per debounced
    /// keystroke; the predicate, the window and the
    /// channelId-only property fetch are unchanged — only
    /// the executor and the context moved.
    func searchProgrammes(
        query: String, windowStart: Date, windowEnd: Date
    ) async -> GuideSearchResult {
        probe.record()
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ProgrammeV2>(
            predicate: #Predicate {
                $0.end > windowStart && $0.start < windowEnd
                    && $0.title.localizedStandardContains(query)
            })
        descriptor.propertiesToFetch = [\.channelId]
        let matches = (try? context.fetch(descriptor)) ?? []
        return GuideSearchResult(
            channelIds: Set(matches.map(\.channelId)),
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
    }
    /// The Programming section's search (Dec 10, 2026):
    /// stored programmes whose title or description match
    /// every query word, joined to channels the active
    /// profile can actually see. Visibility is not
    /// re-implemented here: the ordinary scan runs with
    /// the narrowing filters paused exactly as channel
    /// search pauses them (no category, country,
    /// favourites-only or Only-guide-data), so enabled
    /// sources, hidden categories, the adult rule,
    /// hide-unplayable and kids approved-only all hold by
    /// the one definition - a kids profile's Programming
    /// can only come from approved channels, because the
    /// scan's key list is the approved set. Categories
    /// whose EPG was skipped at ingest (hidden in every
    /// profile) are naturally absent; what is stored is
    /// still filtered here, never trusted.
    ///
    /// Bounded at panel scale: two store fetches (title,
    /// description), each windowed to what has not ended,
    /// anchored on the longest query word, sorted by
    /// start and capped - never a whole programme table,
    /// never the main thread. The token check and the
    /// join are plain Swift over those values and the
    /// held light rows.
    func searchProgramming(
        query: String, filter: GuideFilterV2,
        refreshEpoch: Int = 0, refreshCompleted: Int = -1,
        now: Date = Date()
    ) async -> ProgrammingSearchResultV2 {
        probe.record()
        var result = ProgrammingSearchResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let tokens = GuideSearchLogicV2.tokens(query)
        guard let anchor = ProgrammingSearchLogicV2.anchor(tokens),
              !filter.slugs.isEmpty else { return result }
        let context = ModelContext(container)
        // The guide-data facts first, two limit-1 reads:
        // anything stored that has not ended, and how far
        // it reaches.
        var latest = FetchDescriptor<ProgrammeV2>(
            predicate: #Predicate { $0.end > now },
            sortBy: [SortDescriptor(\.end, order: .reverse)])
        latest.fetchLimit = 1
        latest.propertiesToFetch = [\.end]
        result.guideThrough = ((try? context.fetch(latest)) ?? []).first?.end
        result.hasGuideData = result.guideThrough != nil
        guard result.hasGuideData else { return result }

        var visible = filter
        visible.searchQuery = ""
        visible.programmeTvgKeys = []
        visible.category = nil
        visible.country = nil
        visible.favoritesOnly = false
        visible.onlyGuideData = false
        let scan = await scan(
            visible, refreshEpoch: refreshEpoch,
            refreshCompleted: refreshCompleted)
        let visibleKeys = Set(scan.keys)
        var channelsByTvgKey: [String: [String]] = [:]
        for row in heldRows
        where visibleKeys.contains(row.key) && !row.tvgKey.isEmpty {
            channelsByTvgKey[row.tvgKey, default: []].append(row.key)
        }
        guard !channelsByTvgKey.isEmpty else { return result }

        // Title and description as separate anchored
        // fetches (an OR across two contains clauses is
        // exactly the multi-condition predicate shape this
        // codebase does not trust); deduped by programme
        // key, every token checked in Swift.
        struct Stored {
            var key: String; var channelId: String; var title: String
            var desc: String; var start: Date; var end: Date
        }
        var byKey: [String: Stored] = [:]
        var fetchCapped = false
        for isTitle in [true, false] {
            if Task.isCancelled { break }
            var descriptor = isTitle
                ? FetchDescriptor<ProgrammeV2>(
                    predicate: #Predicate {
                        $0.end > now
                            && $0.title.localizedStandardContains(anchor)
                    },
                    sortBy: [SortDescriptor(\.start)])
                : FetchDescriptor<ProgrammeV2>(
                    predicate: #Predicate {
                        $0.end > now
                            && $0.desc.localizedStandardContains(anchor)
                    },
                    sortBy: [SortDescriptor(\.start)])
            descriptor.fetchLimit = ProgrammingSearchLogicV2.fetchLimit
            descriptor.propertiesToFetch = [
                \.key, \.channelId, \.title, \.desc, \.start, \.end,
            ]
            let rows = (try? context.fetch(descriptor)) ?? []
            if rows.count >= ProgrammingSearchLogicV2.fetchLimit {
                fetchCapped = true
            }
            for row in rows {
                byKey[row.key] = Stored(
                    key: row.key, channelId: row.channelId,
                    title: row.title, desc: row.desc,
                    start: row.start, end: row.end)
            }
        }
        // Join before materialising channels: only matches
        // on visible channels earn a ChannelRow fetch, and
        // only the published page's channels at that.
        struct Joined {
            var channelKey: String; var programme: Stored
        }
        var joined: [Joined] = []
        for programme in byKey.values
        where ProgrammingSearchLogicV2.matches(
            tokens: tokens, title: programme.title, desc: programme.desc) {
            for channelKey in channelsByTvgKey[programme.channelId] ?? [] {
                joined.append(Joined(channelKey: channelKey, programme: programme))
            }
        }
        result.matchedCount = joined.count
        result.capped = fetchCapped
            || joined.count > ProgrammingSearchLogicV2.rowLimit
        // Order on values first (the pure rule needs the
        // channel name only as a tiebreak; the held rows
        // have it), then fetch just the page's channels.
        let names = Dictionary(
            heldRows.map { ($0.key, $0.name) },
            uniquingKeysWith: { first, _ in first })
        let ordered = joined.sorted { a, b in
            let aNow = a.programme.start <= now && now < a.programme.end
            let bNow = b.programme.start <= now && now < b.programme.end
            if aNow != bNow { return aNow }
            if aNow, a.programme.end != b.programme.end {
                return a.programme.end < b.programme.end
            }
            if a.programme.start != b.programme.start {
                return a.programme.start < b.programme.start
            }
            if a.programme.title != b.programme.title {
                return a.programme.title < b.programme.title
            }
            return (names[a.channelKey] ?? "") < (names[b.channelKey] ?? "")
        }
        let pageJoins = Array(ordered.prefix(ProgrammingSearchLogicV2.rowLimit))
        let channelKeys = Array(Set(pageJoins.map(\.channelKey)))
        let fetched = await page(
            keys: channelKeys, offset: 0, limit: channelKeys.count)
        let channelByKey = Dictionary(
            fetched.rows.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first })
        result.rows = pageJoins.compactMap { join in
            channelByKey[join.channelKey].map { channel in
                ProgrammingRowV2(
                    channel: channel, title: join.programme.title,
                    desc: join.programme.desc,
                    start: join.programme.start, end: join.programme.end)
            }
        }
        result.ranOnMainThread = probe.lastRunOnMainThread ?? true
        return result
    }

}

/// What Guide search matches (Dec 10, 2026), pure so the
/// tests pin Eric's examples: every word of the query, as
/// a substring, case- and diacritic-insensitive, against
/// the channel's cleaned name, its categories and its
/// guide id together. "abc" finds "USA | ABC East" mid-
/// name; "movies" finds the "USA | Movies" category even
/// when no channel name says it; "nbc locals" needs both
/// words, in any order, across name and category.
/// Punctuation in the query ("usa | nbc") is a separator,
/// not a requirement. Programme titles join through the
/// filter's programmeTvgKeys, as before.
nonisolated enum GuideSearchLogicV2 {
    nonisolated static func fold(_ text: String) -> String {
        text.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: nil)
    }

    nonisolated static func haystack(
        nameSearch: String, categoryKeys: String, tvgKey: String
    ) -> String {
        fold(nameSearch + " " + categoryKeys + " " + tvgKey)
    }

    nonisolated static func tokens(_ query: String) -> [String] {
        fold(query)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    nonisolated static func matches(
        tokens: [String], haystack: String
    ) -> Bool {
        !tokens.isEmpty && tokens.allSatisfy { haystack.contains($0) }
    }
}

/// Favorites as a category (Dec 10, 2026), the pure
/// rules both Guides share. There is ONE state, not two
/// switches: the stored `favoritesOnly` flag IS the
/// Favorites category being selected (so a profile that
/// left the old toggle on simply opens in Favorites, and
/// Settings' summary stays true), a named category or
/// All clears it, and Favorites clears the named
/// category. The Guide menus' old toggle is gone; the
/// pinned category row is the path. The row shows even
/// at zero — a feature you cannot see is a feature you
/// cannot learn, and its empty state teaches the star.
nonisolated enum GuideFavoritesCategoryV2 {

    /// The browse state one category pick lands in.
    nonisolated static func state(
        pickingFavorites: Bool, category: String?
    ) -> (category: String?, favoritesOnly: Bool) {
        pickingFavorites
            ? (category: nil, favoritesOnly: true)
            : (category: category, favoritesOnly: false)
    }

    /// Why Favorites is empty, or nil when Favorites is
    /// not the selection (the surface's ordinary empty
    /// wording then applies). No stars at all teaches;
    /// stars the current filters hide says that, never
    /// "you have no favorites".
    nonisolated static func emptyMessage(
        favoritesSelected: Bool, storedFavorites: Int,
        starHowTo: String
    ) -> String? {
        guard favoritesSelected else { return nil }
        if storedFavorites == 0 {
            return "No favorites yet. \(starHowTo) and it will live here, whatever category it belongs to."
        }
        return "None of your \(storedFavorites) favorite\(storedFavorites == 1 ? "" : "s") can show under the current filters — a switched-off source, the Settings country, Only guide data, or the playable switch. The stars themselves are untouched."
    }
}

/// What counts as an adult category (Dec 10, 2026 —
/// Eric: "the XXX Adult category never shows up in
/// Live"). The old rule, audited: ingest normalised a
/// group that was EXACTLY xxx/nsfw/adult/porn/erotic/18+/
/// x-rated/adults only to "Adult", and the Guide and film
/// filters hid exact-"Adult" unless the per-profile
/// `adultVisible` flag (default off) was on. The control
/// existed — the Guide options menu's "Show adult
/// channels" — but Settings called the same flag "Show
/// adult playlists", the sidebar never said an adult
/// category was among the hidden ones, and a compound
/// panel name ("XXX | Adult", "Adult XXX") was not
/// recognised as adult at all, so it answered to no
/// control and its absence had no name.
///
/// Now one definition, read by the Guide scan, the film
/// filter and therefore every search: a category is
/// adult when a strong marker is one of its words
/// (xxx, nsfw, porn, erotic, 18+, x-rated…) or "adult"
/// is, with Adult Swim the named exception it always
/// was. The stored name is kept — "XXX | Adult" shows
/// under its own name when the profile allows it. The
/// flag stays per profile and default off: a fresh or
/// kids profile hides adult categories until its owner
/// says otherwise, Eric's profile is one toggle, and
/// the surfaces say so where the category would be.
/// Hidden-categories in Settings lists adult categories
/// like any other and can hide one playlist's even while
/// the profile shows adult generally. There is no PIN
/// in the design today; that is an option, not a slice
/// to improvise.
nonisolated enum AdultCategoryV2 {
    nonisolated static func isAdult(_ category: String) -> Bool {
        if category == "Adult" { return true }
        let lower = category.lowercased()
        if lower.contains("18+") || lower.contains("x-rated")
            || lower.contains("x rated") {
            return true
        }
        let words = Set(GuideSearchLogicV2.tokens(category))
        let strong: Set<String> = [
            "xxx", "nsfw", "porn", "porno", "erotic", "erotica", "hentai",
        ]
        if !words.isDisjoint(with: strong) { return true }
        guard words.contains("adult") || words.contains("adults")
        else { return false }
        // Adult Swim is a cartoon block, not a category
        // this rule is about.
        return !words.contains("swim")
    }
}
