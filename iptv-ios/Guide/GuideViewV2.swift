#if os(iOS)
// GuideViewV2.swift
//
// The v2 Guide — Milestone 4 of the rebuild
// (docs/REBUILD.md B.7): the Guide screen rebuilt on the
// M3 catalog service, the M4 load-status centre and load
// runner, and the appearance-gating discipline of B.4.
// It is a port of v1's GuideView — the behaviours are
// v1's, settled ones included — with the v1 data plumbing
// replaced throughout:
//
//   - No @Query over catalog tables, no @Model objects:
//     the visible list, the counts and the totals are
//     GuideCatalogService values (scan + paged rows) held
//     in @State caches, rebuilt once per data change via
//     .task(id:) — never per body evaluation (A.3).
//   - Programmes come from the same service's window
//     fetch, held by GuideWindowStoreV2 as values; rows
//     fetch nothing.
//   - Loads run through GuideLoadRunner (fetch → M2
//     ingest → row stamps), report into GuideLoadCenter,
//     and finish into a refresh-epoch bump; the load bar
//     and the empty states read those values only.
//   - Appearance gating (AppearanceGateV2): tab switches
//     and sheet dismissals re-run nothing; reloads never
//     blank content already on screen.
//
// Deliberately NOT here yet, each with its milestone:
//   - Hosting (M5): ContentView hosts this view as the
//     Guide tab against the v2 container, with the
//     gate's preload holder passed in — the first rebuild
//     adopts the warmed scan/page and the load plumbing
//     is the app's shared pair. The v1 Guide is no longer
//     the visible surface (it remains in the tree until
//     M10's deletion).
//   - Playback and the mini-player (M7, landed): the
//     detail sheet carries the Play button and this
//     view the mini-player slot, both on the host's
//     PlaybackCenterV2 when it provides one. Scroll
//     collapse for the slot is the one piece not
//     re-wired — see MiniPlayerSlotV2's header.
//   - The guide (EPG) phase of a load (M8, landed): the
//     runner ingests guides after the channel phase, so
//     a source moves guidePending → loadingGuide →
//     upToDate in the load centre, and the grid's
//     EPG-loading set derives from the centre's
//     guide-stage progress the loader reports.
//   - Guide export (.m3u): v1's exporter works on v1
//     models; the value-based port is mechanical and is
//     left for the cutover checklist (flagged in the M4
//     report), not silently dropped.
//
// The settings this view reads (@AppStorage toggles, the
// Settings-chosen default country/category, the active
// profile id) are the app's UserDefaults settings —
// store-independent by design (B.6), identical keys to
// v1's, so the v1 and v2 Guides read the same settings
// while both exist.

import Combine
import SwiftData
import SwiftUI

/// The Guide's v2 plumbing, owned by the shell view and
/// observed by the content view: the catalog service,
/// the load centre, the load runner, and the two signals
/// the runner raises into the view layer — a finished
/// load flow (rebuild) and a finished playlist inside a
/// flow (mid-load pop-in: the scan cache key's
/// refreshCompleted moves, so the next rebuild rescans a
/// store that genuinely grew).
@MainActor
final class GuideServicesV2: ObservableObject {
    let container: ModelContainer
    let catalog: GuideCatalogService
    let center: GuideLoadCenter
    let runner: GuideLoadRunner
    /// Bumped when a load flow finishes (see
    /// GuideLoadRunner.onLoadsFinished).
    @Published var refreshEpoch = 0
    /// Bumped as each playlist inside a load flow lands
    /// (see GuideLoadRunner.onPlaylistLoaded). Monotonic
    /// for the session, so at rest it is a stable scan
    /// input; mid-load it is the tick that lets channels
    /// pop in per playlist rather than per flow.
    @Published var loadProgressTick = 0
    /// The Guide's own mid-load tick
    /// (LoadVisibilityGateV2): first committed chunk past
    /// a load's baseline, then a sidebar cadence — what
    /// keeps the categories and their counts moving on a
    /// resumed load, where the shared 100,000-entry
    /// boundary froze them (Eric, Dec 10).
    @Published var guideTick = 0

    /// The preload holder the host handed over (M5's
    /// entry wiring), when it did: the centre and runner
    /// are the app's shared pair, and the epochs mirror
    /// the holder's load events instead of the runner's
    /// callbacks (the holder owns those). Without a
    /// holder this view creates its own pair, as in M4.
    let preload: AppPreloadV2?
    private var cancellables: Set<AnyCancellable> = []

    init(container: ModelContainer, preload: AppPreloadV2? = nil) {
        self.preload = preload
        self.container = container
        catalog = GuideCatalogService(container: container)
        if let preload {
            center = preload.loadCenter
            runner = preload.loadRunner
            preload.loadEvents.$finished
                .sink { [weak self] in self?.refreshEpoch = $0 }
                .store(in: &cancellables)
            preload.loadEvents.$playlistLoaded
                .sink { [weak self] in self?.loadProgressTick = $0 }
                .store(in: &cancellables)
            preload.loadEvents.$guideCatalogChanged
                .sink { [weak self] in self?.guideTick = $0 }
                .store(in: &cancellables)
        } else {
            center = GuideLoadCenter()
            runner = GuideLoadRunner(container: container, center: center)
            runner.onLoadsFinished = { [weak self] in
                self?.refreshEpoch += 1
            }
            runner.onPlaylistLoaded = { [weak self] _ in
                self?.loadProgressTick += 1
            }
            runner.onGuideCatalogChanged = { [weak self] _ in
                self?.guideTick += 1
            }
        }
    }
}

/// The shell: builds the services from the injected
/// container on first appearance, then hands over to the
/// content view. (The container arrives via the
/// environment — the host's .modelContainer for the v2
/// store — so @Query and the services share one store.)
struct GuideViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @State private var services: GuideServicesV2?

    /// The host's preload holder (M5): shared load
    /// plumbing plus the warmed first scan/page the
    /// content view's first rebuild adopts.
    var preload: AppPreloadV2? = nil

    /// The host's playback centre (M7): the detail
    /// sheet's Play button and the mini-player slot run
    /// on it. Nil in previews / standalone use — the
    /// Guide then behaves exactly as M4 left it (detail
    /// sheet without Play, no mini-player).
    var playback: PlaybackCenterV2? = nil

    var body: some View {
        Group {
            if let services {
                GuideContentViewV2(services: services, playback: playback)
            } else {
                ProgressView()
            }
        }
        .task {
            if services == nil {
                services = GuideServicesV2(
                    container: modelContext.container, preload: preload)
            }
        }
    }
}

struct GuideContentViewV2: View {
    @Environment(\.modelContext) private var modelContext
    /// Wide layouts get the categories as a real column
    /// beside the grid, not a drawer over the channel
    /// names (Eric's Dec 10 iPad screenshot: the sidebar
    /// covered the name column, only the stars peeking
    /// out, and hid half the load banner with it).
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @Query(sort: \FavoriteV2.createdAt) private var allFavorites: [FavoriteV2]
    /// This profile's stars (Dec 11, 2026): every read
    /// below - category, counts, star marks, toggles -
    /// is the current profile's list, never the table.
    private var favorites: [FavoriteV2] {
        allFavorites.filter { $0.profileId == HistoryProfileV2.currentId() }
    }
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query(sort: \RecentlyWatchedV2.watchedAt, order: .reverse) private var allRecentlyWatched: [RecentlyWatchedV2]
    @State private var recentlyViewedOnly = false
    @State private var confirmingClearRecents = false
    /// One invalidation signal (Dec 11, 2026): see
    /// CatalogInvalidationV2. Fresh user-scale inputs
    /// when it moves; a mutation never debounces.
    @ObservedObject private var invalidation = CatalogInvalidationV2.shared
    @State private var freshInputs: GuideUserInputsV2?
    @State private var rebuiltEpoch = -1

    @ObservedObject var services: GuideServicesV2
    @ObservedObject var runner: GuideLoadRunner
    /// The global search (Dec 10, 2026), on this tab's
    /// own catalog so Live filters the held light rows.
    @StateObject private var searchModel: GlobalSearchModelV2
    @ObservedObject var center: GuideLoadCenter

    /// The host's playback centre (M7), when the host
    /// provided one: the detail sheet's Play button and
    /// the mini-player slot. The slot view observes the
    /// live model itself; this view only decides the
    /// slot exists.
    let playback: PlaybackCenterV2?

    init(services: GuideServicesV2, playback: PlaybackCenterV2? = nil) {
        self.services = services
        self._runner = ObservedObject(wrappedValue: services.runner)
        self._center = ObservedObject(wrappedValue: services.center)
        self.playback = playback
        _searchModel = StateObject(wrappedValue: GlobalSearchModelV2(
            container: services.container, guide: services.catalog))
    }

    /// Session selection, the TV fix's twin (Dec 11,
    /// 2026): read from the landing default once, then
    /// @State no sync or defaults writer can answer.
    @State private var favoritesOnly =
        UserDefaults.standard.bool(forKey: AppSettingsKey.favoritesOnly)
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisibleSetting: Bool = false
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeProfileKind: String = "standard"
    /// Kids profiles never see adult categories, whatever
    /// the stored toggle says (ProfileKindV2).
    private var adultVisible: Bool {
        ProfileKindV2.effectiveAdultVisible(
            setting: adultVisibleSetting, kindRaw: activeProfileKind)
    }
    private var isKidsProfile: Bool { activeProfileKind == ProfileKindV2.kids.rawValue }
    @AppStorage(AppSettingsKey.kidsApprovedChannels) private var kidsApprovedChannelsRaw: String = "[]"
    @AppStorage(AppSettingsKey.kidsApprovedFilms) private var kidsApprovedFilmsRaw: String = "[]"
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    /// The film toggles the global search's Movies/TV
    /// sections honour, same keys On Demand reads.
    @AppStorage(AppSettingsKey.localOnly) private var localOnly: Bool = false
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    /// Defaults the Guide opens with, set in Settings.
    /// "" means no default; "xx" means channels with no
    /// country.
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry: String = ""
    @AppStorage(AppSettingsKey.defaultGuideCategory) private var defaultGuideCategory: String = ""
    @AppStorage(AppSettingsKey.activeProfileId) private var activeProfileIdRaw: String = ""

    @State private var searchText: String = ""
    /// The active category filter, picked in the
    /// categories drawer. nil means all categories.
    /// Session state, seeded once from the Settings
    /// default — the user can change it freely from the
    /// drawer. (Country is NOT session state: it is read
    /// from the stored default on every rebuild.)
    @State private var selectedCategory: String?
    @State private var showingCategoryDrawer = false
    @State private var didSeedDefaultFilters = false
    /// Whether the load bar's per-source list is expanded.
    @State private var loadPanelExpanded = false
    /// Set when the user dismisses the "sources not
    /// loaded yet" offer for this visit. The offer comes
    /// back on the next launch if the load is still
    /// missing.
    @State private var missingLoadDismissed = false
    /// The Load sample sources button's answer (the
    /// per-sample result's one line), shown in the
    /// no-playlists empty state while that state lasts.
    @State private var sampleSeedMessage: String?
    @State private var isSeedingSamples = false
    @State private var selectedChannel: ChannelRow?
    /// A film picked from global search, and the On Demand
    /// services its detail needs — built on first pick, on
    /// the shared preload/playback, never at Guide launch.
    @State private var selectedFilm: FilmRow?
    @State private var filmServices: OnDemandServicesV2?
    /// The mini-player's collapse state (M7): the slot
    /// reads it, the expand-on-new-session rule writes
    /// it; a scroll feed would write it too (see
    /// MiniPlayerSlotV2's header — the v2 grid exposes
    /// no offset feed yet).
    @State private var miniPlayerCollapsed = false
    /// Live VPN state, for the lock shown on VPN-only
    /// channels (v1's VpnMonitor — app-level network
    /// state, shared by both layers while both exist).
    @StateObject private var vpnMonitor = VpnMonitor.shared

    /// Top row of the one vertical scroll view: setting
    /// it is how a filter change restarts the Guide at
    /// its first row.
    @State private var topRowID: String?
    /// Bumped on every discrete filter change so the grid
    /// resets its time offset to one hour in. A separate
    /// counter because topRowID also changes as the user
    /// scrolls, which must NOT reset time.
    @State private var gridResetRequest = 0
    /// Bumped when the user taps Now, so the grid scrolls
    /// time to now.
    @State private var nowRequest = 0

    // MARK: Derived caches (rebuilt once per data change)

    @State private var visibleChannels: [ChannelRow] = []
    /// Bumped in the same rebuild pass that assigns a new
    /// visibleChannels. The grid's Equatable gate
    /// compares this instead of the array itself: equal
    /// version ⟺ same array, by construction —
    /// rebuildDerived is the only place either is
    /// written (loadMore appends through it too).
    @State private var channelsVersion = 0
    @State private var derivedCountries: [(code: String, count: Int)] = []
    @State private var derivedCategories: [(name: String, count: Int)] = []
    /// Slugs carrying each category (hide writes Settings'
    /// per-playlist store; see GuideCategoryActionsV2).
    @State private var derivedCategorySlugs: [String: [String]] = [:]
    @State private var pendingCategoryShare: CategorySharePendingV2?
    @State private var categoryActionNote: String?
    /// Total channels held by the enabled playlists (from
    /// the last rebuild's scan) — the "N channels loaded"
    /// figure and the nothing-stored test.
    @State private var totalLiveChannels = 0
    /// How many rows match the full filter (the last
    /// rebuild's key-list count); the paging end test
    /// compares the loaded pages against it.
    @State private var matchingCount = 0
    @State private var hasMorePages = false
    /// Facts the empty-state copy needs, from the scan.
    @State private var hasAdultChannels = false
    @State private var hasUnplayableChannels = false
    /// Rows the Only-guide-data clause alone excludes
    /// (from the last rebuild's scan): the empty state's
    /// test for whether that clause is genuinely why the
    /// Guide is empty (see GuideEmptyStateV2).
    @State private var derivedGuideDataBlockedCount = 0
    @State private var derivedGuideDataCount = 0
    @State private var derivedWithoutGuideIdCount = 0
    /// Live categories the current filters leave empty
    /// (the scan's byproduct) — the sidebar footer says
    /// it, so a shorter list than Settings' explains
    /// itself (Eric, Dec 10).
    @State private var derivedCategoriesHiddenByFilters = 0
    /// Adult categories the enabled playlists hold, by
    /// stored name (the scan's byproduct) — the panel
    /// accounts for any not in the list, by name.
    @State private var derivedAdultCategoryNames: [String] = []
    @State private var derivedAdultCategoryBlockers: [String: [String]] = [:]
    @State private var derivedCategoriesHiddenByReason: [String: Int] = [:]
    /// The Favorites category's count, from the scan.
    @State private var derivedFavoritesCount = 0
    @State private var derivedRecentlyViewedCount = 0
    @State private var derivedRecentsPresent = 0
    @State private var derivedRecentsHeldBack = 0
    /// The stage-1 scan's key list for the current
    /// filter. The grid pages over THIS — visibleChannels
    /// holds only the pages fetched so far — so a rebuild
    /// never materialises more than a page of rows.
    @State private var derivedKeys: [String] = []
    /// How many of derivedKeys' entries the loaded pages
    /// have consumed. Tracked separately from
    /// visibleChannels.count: a channel deleted between
    /// the scan and its page fetch makes the page shorter
    /// than the slice, and the next page must still start
    /// after the consumed keys.
    @State private var derivedKeysLoaded = 0
    /// A page fetch is in flight (loadMore's guard).
    @State private var isPaging = false
    /// Appearance gates: the launch task and the derived
    /// rebuild run on first appearance and when the data
    /// version changes — NOT on every tab switch back.
    @State private var launchGate = AppearanceGateV2()
    @State private var rebuildGate = AppearanceGateV2()
    /// The preload adoption is attempted once, on the
    /// first rebuild (see rebuildDerived).
    @State private var didTryPreloadAdoption = false
    /// False until a scan (adopted or run) has been
    /// applied once (Dec 10 cold-launch sweep): an empty
    /// Guide before that is loading, not "no channels" -
    /// the same bare-empty defect On Demand had, in the
    /// tab whose preload usually hides it.
    @State private var hasRebuiltOnce = false
    /// The filter signature the cache was last built for,
    /// so a rebuild triggered by a filter change can
    /// restart the grid at its first row.
    @State private var lastDerivedFilterSignature = ""

    // MARK: Inputs as values

    private var activeProfile: ViewingProfileV2? {
        GuideProfileSelection.activeProfile(
            profiles: profiles,
            activeId: activeProfileIdRaw.isEmpty ? nil : activeProfileIdRaw)
    }

    /// Playlists feeding the Guide for the active
    /// profile: profiles share the playlists — a profile
    /// only decides which of them are switched on for it.
    private var livePlaylists: [PlaylistV2] {
        let profile = activeProfile
        return playlists.filter {
            GuideProfileSelection.isPlaylistEnabled($0, profile: profile)
                && $0.kind.isLive
        }
    }

    /// Typed, out of body (type-checker timeout class,
    /// Dec 10, 2026 - TV Guide hit it first). Lives in
    /// the CONTENT view, beside livePlaylists: the first
    /// extraction (667b9188) anchored to the first
    /// `var body` in the file, which is the shell
    /// GuideViewV2's - a struct with no livePlaylists -
    /// so this, its two key paths and the .task(id:)
    /// below all failed to compile (Eric, Dec 10 21:50).
    /// The value is the pre-extraction inline expression
    /// verbatim: the task re-runs when the set of live
    /// playlists owing a guide refetch, or the active
    /// profile, changes.
    private var owedGuideKey: String {
        let owed: [String] = livePlaylists.filter(\.epgRefetchOwed).map(\.slug)
        let profile: String = ProfileStoreV2.activeProfileId ?? ""
        return owed.joined(separator: ",") + "|" + profile
    }

    private var favoriteKeys: Set<String> {
        freshInputs?.favoriteKeys ?? Set(favorites.map(\.contentKey))
    }

    /// This profile's recents, most recent first, capped.
    private var recentRows: [RecentlyWatchedV2] {
        allRecentlyWatched.filter { $0.profileId == HistoryProfileV2.currentId() }
    }
    private var recentlyViewedKeys: [String] {
        freshInputs?.recentsKeys ?? RecentlyViewedV2.orderedKeys(
            recentRows.map { (key: $0.contentKey, watchedAt: $0.watchedAt) })
    }
    private func removeRecent(_ key: String) {
        WatchHistoryV2.removeChannel(key: key, context: modelContext)
    }
    private func clearRecents() {
        WatchHistoryV2.clearChannels(context: modelContext)
    }

    /// The Guide's country filter: the Settings-chosen
    /// country, mapped by GuideSettingsCountryV2. There
    /// is no country control in the Guide; changing the
    /// country in Settings changes this value, which
    /// changes the signatures, which rescans — the same
    /// invalidation path as any other filter change.
    private var settingsCountry: String? {
        GuideSettingsCountryV2.filterValue(forDefaultCountry: defaultGuideCountry)
    }

    /// The current filters as a catalog value.
    private var guideFilter: GuideFilterV2 {
        var filter = GuideFilterV2(
            slugs: livePlaylists.map(\.slug),
            country: settingsCountry,
            // Favorites IS a category: while it is selected
            // there is no named category beside it.
            category: favoritesOnly || recentlyViewedOnly ? nil : selectedCategory,
            favoritesOnly: favoritesOnly && !recentlyViewedOnly,
            favoriteKeys: Array(favoriteKeys),
            onlyGuideData: onlyGuideData,
            hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            // Browse never carries the query (Dec 10, 2026):
            // global search is an overlay on its own model,
            // so the grid underneath — category, scroll,
            // time offset — is exactly where Cancel lands.
            searchQuery: "",
            programmeTvgKeys: [],
            hiddenCategories: freshInputs?.hiddenLive
                ?? HiddenCategoriesV2.names(
                    GuideProfileSelection.settings(of: activeProfile).hiddenCategories,
                    kind: .live),
            recentlyViewedOnly: recentlyViewedOnly,
            recentlyViewedKeys: recentlyViewedKeys
        )
        // Row-derived fence, like On Demand (Dec 11,
        // 2026 kids-fence fix): the default would read
        // the defaults mirrors captured at construction.
        filter.kidsRestriction = KidsRestrictionV2.from(
            settings: GuideProfileSelection.settings(of: activeProfile))
        return filter
    }

    private var filterSignature: String {
        GuideFilterSignatureV2.build(
            country: settingsCountry,
            category: favoritesOnly ? nil : selectedCategory,
            searchText: "", favoritesOnly: favoritesOnly,
            onlyGuideData: onlyGuideData, adultVisible: adultVisible,
            hideUnplayable: hideUnplayable)
    }

    /// The signature WITHOUT the search text — what the
    /// grid-reset onChange observes (see
    /// GuideFilterSignatureV2 for why the text is
    /// excluded there).
    private var gridResetSignature: String {
        GuideFilterSignatureV2.gridReset(
            country: settingsCountry,
            category: favoritesOnly ? nil : selectedCategory,
            favoritesOnly: favoritesOnly, onlyGuideData: onlyGuideData,
            adultVisible: adultVisible, hideUnplayable: hideUnplayable)
    }

    /// What the derived cache is built from. Cheap to
    /// compute; the expensive rebuild only runs when it
    /// changes, via .task(id:). Outputs of the rebuild
    /// (totalLiveChannels, matchingCount…) are
    /// deliberately NOT in this key — including one made
    /// every rebuild change its own key and scan twice
    /// (A.3). Every real store change moves this key
    /// through its own signal: the slug list, the
    /// favourites count, a load finishing (refreshEpoch),
    /// a playlist landing mid-load (loadProgressTick),
    /// a finished programme search.
    private var derivedKey: String {
        // Typed parts, never one concatenation chain:
        // this expression timed the type checker out
        // (Eric, Dec 11, 2026 00:02 EST, GuideViewV2:495).
        // Recurring class in this codebase - giant +
        // chains and giant builder bodies both.
        var parts: [String] = []
        parts.append(String(services.refreshEpoch))
        parts.append(String(services.loadProgressTick))
        parts.append(String(services.guideTick))
        parts.append(filterSignature)
        parts.append("favs:" + FavoriteProfileV2.signature(favoriteKeys))
        // Slug AND load stamp: a load that landed
        // without this session's signals (another
        // surface, a relaunch race) must still rescan
        // - "Loaded, but nothing shows up" must never
        // be a cache key's opinion.
        let stamps: [String] = livePlaylists.map { playlist in
            let stamp: Double = playlist.lastFetchedAt?.timeIntervalSince1970 ?? 0
            return playlist.slug + "@" + String(stamp)
        }
        parts.append(stamps.joined(separator: ","))
        parts.append("hidden:" + HiddenCategoriesV2.signature(guideFilter.hiddenCategories))
        parts.append("kids:" + kidsApprovedChannelsRaw + kidsApprovedFilmsRaw)
        parts.append("recents:" + String(recentlyViewedOnly) + ":"
            + recentlyViewedKeys.joined(separator: ","))
        parts.append("epoch:" + String(invalidation.epoch))
        return parts.joined(separator: "|")
    }

    /// A load is in flight somewhere the Guide can see:
    /// the runner's flows, or any published progress in
    /// the centre (M8's guide loads will appear here).
    private var loadInFlight: Bool {
        runner.isLoading || runner.isLoadingMissing
            || !center.progressBySlug.isEmpty
    }

    /// Slugs whose guide is downloading right now,
    /// derived from the centre's published progress —
    /// empty until a loader reports the guide stage
    /// (M8). The grid's rows and window signature read
    /// this set, so a guide load starting or finishing
    /// refetches the window once and the programmes
    /// appear.
    private var epgLoadingSlugs: Set<String> {
        GuideEpgLoadingV2.loadingSlugs(
            states: livePlaylists.map { playlist in
                GuideEpgStateV2(
                    slug: playlist.slug,
                    hasGuide: !playlist.epgURL.isEmpty
                        || XtreamURL.derivedGuideURL(
                            playlistURL: playlist.url,
                            authUsername: playlist.authUsername) != nil,
                    loaded: playlist.epgLastFetchedAt != nil,
                    failed: playlist.epgLastFetchError != nil,
                    refetchOwed: playlist.epgRefetchOwed)
            },
            downloading: Set(center.progressBySlug.compactMap { slug, progress in
                progress.stage == .loadingGuide ? slug : nil
            }),
            endedWithoutData: runner.epgEndedWithoutDataSlugs)
    }

    /// The guide verdict line (Dec 10, 2026): matched
    /// count, and every playlist still loading, failed or
    /// guide-less by name - Unknown rows with no verdict
    /// above them is how a never-fetched EPG hid.
    private var guideVerdict: String? {
        func hasGuide(_ playlist: PlaylistV2) -> Bool {
            !playlist.epgURL.isEmpty
                || XtreamURL.derivedGuideURL(
                    playlistURL: playlist.url,
                    authUsername: playlist.authUsername) != nil
        }
        let loading: [String] = livePlaylists
            .filter { epgLoadingSlugs.contains($0.slug) }.map(\.name)
        let failed: [String] = livePlaylists
            .filter { $0.epgLastFetchError != nil }.map(\.name)
        let guideLess: [String] = livePlaylists
            .filter { !hasGuide($0) }.map(\.name)
        let guideListed: Int = livePlaylists.reduce(0) { $0 + $1.epgGuideChannelCount }
        let byVariant: Int = livePlaylists.reduce(0) {
            $0 + $1.epgMatchedByVariantCount + $1.epgMatchedByNameCount
        }
        let skipped: Int = livePlaylists.reduce(0) { $0 + $1.epgSkippedChannelCount }
        return GuideEpgLoadingV2.verdict(
            matched: derivedGuideDataCount, total: totalLiveChannels,
            loading: loading, failed: failed, guideLess: guideLess,
            guideListed: guideListed,
            withoutGuideId: derivedWithoutGuideIdCount,
            matchedByNameOrVariant: byVariant,
            skippedHidden: skipped)
    }

    /// Slugs of playlists that are VPN-only with no VPN
    /// detected right now — their rows show a lock, so
    /// the row itself says why Play will be disabled
    /// (M7 attaches the Play side).
    private var vpnLockedSlugs: Set<String> {
        guard !vpnMonitor.isVpnDetected else { return [] }
        return Set(playlists.filter { $0.vpnOnly }.map(\.slug))
    }

    /// No guide load has EVER completed for the enabled
    /// sources: at least one enabled playlist carries a
    /// guide URL, and every one of them still has
    /// epgLastFetchedAt == nil. Once any guide load
    /// completes, this is false for good — the empty
    /// state then treats an empty Guide as a filter
    /// result, not a missing load.
    private var epgNeverLoaded: Bool {
        let withGuide = livePlaylists.filter { !$0.epgURL.isEmpty }
        return !withGuide.isEmpty && withGuide.allSatisfy { $0.epgLastFetchedAt == nil }
    }

    private var emptyStateKind: GuideEmptyStateKindV2 {
        GuideEmptyStateV2.kind(
            matchingCount: matchingCount,
            onlyGuideData: onlyGuideData,
            epgNeverLoaded: epgNeverLoaded,
            guideDataBlockedCount: derivedGuideDataBlockedCount,
            loadInFlight: loadInFlight)
    }

    // MARK: Rebuild + paging

    /// Rebuild the cached derived lists from the current
    /// store and filters — once per data change (via
    /// .task(id: derivedKey)), never per body evaluation.
    private func rebuildDerived() async {
        // Cached state wins on appearance: .task(id:)
        // re-runs this on every tab switch back, so skip
        // the scan when the last completed rebuild was
        // for this same data version.
        let rebuildKey = derivedKey
        guard rebuildGate.shouldLoad(forKey: rebuildKey) else { return }
        defer {
            if !Task.isCancelled { rebuildGate.markLoaded(rebuildKey) }
        }
        let filter = guideFilter
        // First rebuild only: adopt the launch preload's
        // warmed scan + first page when they were computed
        // for exactly this filter (M5 — the entry absorbed
        // this work behind the picker, A.5). A mismatch
        // takes nothing and the scan below runs as usual.
        if !didTryPreloadAdoption, let preload = services.preload {
            didTryPreloadAdoption = true
            if let taken = preload.takeGuidePreload(matching: filter) {
                applyScanResult(
                    taken.scan, firstPage: taken.page,
                    pageKeyCount: taken.pageKeyCount)
                return
            }
        }
        let result = await services.catalog.scan(
            filter,
            refreshEpoch: services.refreshEpoch,
            // Both ticks only ever rise, so their sum moves
            // exactly when either does — the scan cache must
            // miss on a sidebar tick, not serve the frozen
            // categories back.
            refreshCompleted: services.loadProgressTick + services.guideTick)
        // The .task(id:) is cancelled and restarted when
        // derivedKey changes, so a scan that finishes
        // after a newer rebuild started belongs to a
        // stale filter — discard it rather than overwrite
        // the newer state. (A cancelled scan is also never
        // cached by the service.)
        guard !Task.isCancelled else { return }
        let pageKeyCount = min(GuideCatalogConstants.pageSize, result.keys.count)
        let pageStarted = Date()
        let firstPage = await services.catalog.page(
            keys: result.keys, offset: 0, limit: pageKeyCount)
        guard !Task.isCancelled else { return }
        GuideScanTimingV2.note(GuideScanTimingV2.line(
            selection: GuideScanTimingV2.selection(filter),
            result: result,
            pageMilliseconds: Int(
                Date().timeIntervalSince(pageStarted) * 1000)))
        applyScanResult(result, firstPage: firstPage.rows, pageKeyCount: pageKeyCount)
    }

    /// Assign one scan's results (and its first page) to
    /// the derived cache.
    private func applyScanResult(
        _ result: GuideScanResultV2, firstPage: [ChannelRow], pageKeyCount: Int
    ) {
        totalLiveChannels = result.total
        hasAdultChannels = result.hasAdultChannels
        hasUnplayableChannels = result.hasUnplayableChannels
        derivedGuideDataBlockedCount = result.guideDataBlockedCount
        derivedGuideDataCount = result.guideDataCount
        derivedWithoutGuideIdCount = result.channelsWithoutGuideIdCount
        derivedCategoriesHiddenByFilters = result.categoriesHiddenByFilters
        derivedAdultCategoryNames = result.adultCategoryNames
        derivedAdultCategoryBlockers = result.adultCategoryBlockers
        derivedCategoriesHiddenByReason = result.categoriesHiddenByReason
        derivedCategorySlugs = result.categorySlugs
        derivedFavoritesCount = result.favoritesCount
        derivedRecentlyViewedCount = result.recentlyViewedCount
        derivedRecentsPresent = result.recentlyViewedPresent
        derivedRecentsHeldBack = result.recentlyViewedHeldBack
        let countryCounts = result.countryCounts
        let categoryCounts = result.categoryCounts
        derivedCountries = countryCounts.keys.sorted { a, b in
            if a.isEmpty { return false }
            if b.isEmpty { return true }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }.map { (code: $0, count: countryCounts[$0] ?? 0) }
        derivedCategories = categoryCounts.keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { (name: $0, count: categoryCounts[$0] ?? 0) }

        hasRebuiltOnce = true
        rebuiltEpoch = invalidation.epoch
        derivedKeys = result.keys
        matchingCount = result.matchingCount
        derivedKeysLoaded = pageKeyCount
        visibleChannels = firstPage
        hasMorePages = derivedKeysLoaded < matchingCount
        channelsVersion += 1
        // A rebuild triggered by a filter change restarts
        // the Guide at its first row.
        if filterSignature != lastDerivedFilterSignature {
            lastDerivedFilterSignature = filterSignature
            topRowID = visibleChannels.first?.key
        }
        // Default category seeding retries from here:
        // the counts just stored are what it reads.
        if !didSeedDefaultFilters { seedDefaultFilters() }
    }

    /// Fetch and append the next page of the visible
    /// list (the grid calls this as its last row
    /// appears). Pages are slices of the scan's key
    /// list, so appends always continue the current
    /// filter's ordering; a filter change resets to page
    /// one via rebuildDerived.
    private func loadMoreGuidePage() {
        guard hasMorePages, derivedKeysLoaded < derivedKeys.count, !isPaging else { return }
        let keys = derivedKeys
        let start = derivedKeysLoaded
        let end = min(start + GuideCatalogConstants.pageSize, keys.count)
        derivedKeysLoaded = end
        isPaging = true
        Task {
            let page = await services.catalog.page(
                keys: keys, offset: start, limit: end - start)
            isPaging = false
            hasMorePages = derivedKeysLoaded < matchingCount
            guard !page.rows.isEmpty else { return }
            visibleChannels.append(contentsOf: page.rows)
            channelsVersion += 1
        }
    }

    /// Categories present in the loaded channels, with
    /// counts — the scan's byproducts, cached.
    private var availableCategories: [(name: String, count: Int)] {
        derivedCategories
    }

    /// Adult categories Settings lists that this panel
    /// does not — the reconciliation Eric asked for
    /// (Dec 10, 2026). Empty when they are all listed.
    private var missingAdultCategories: [String] {
        derivedAdultCategoryNames.filter { name in
            !derivedCategories.contains { $0.name == name }
        }
    }

    /// Every filter currently narrowing the Guide, in
    /// plain words, for the empty state (the pure
    /// wording lives in GuideActiveFilterText).
    private var activeFilterDescriptions: [String] {
        GuideActiveFilterText.descriptions(
            searchText: "",
            country: settingsCountry,
            category: favoritesOnly ? nil : selectedCategory,
            favoritesOnly: favoritesOnly,
            onlyGuideData: onlyGuideData,
            adultVisible: adultVisible,
            hasAdultChannels: hasAdultChannels,
            hideUnplayable: hideUnplayable,
            hasUnplayableChannels: hasUnplayableChannels)
    }

    private var hasActiveFilters: Bool { !activeFilterDescriptions.isEmpty }

    /// Seed the session category from the Settings
    /// default, once. A default naming a category that
    /// hasn't loaded yet is retried when channels
    /// arrive; once applied (or when there is no
    /// default) the user's own drawer pick is never
    /// overridden. (Country needs no seeding: it is read
    /// from the stored default on every rebuild.)
    private func seedDefaultFilters() {
        if !defaultGuideCategory.isEmpty {
            if availableCategories.contains(where: { $0.name == defaultGuideCategory }) {
                if selectedCategory == nil { selectedCategory = defaultGuideCategory }
            } else {
                return // Not loaded yet — try again when channels change.
            }
        }
        didSeedDefaultFilters = true
    }

    // MARK: Global search inputs

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The film filter the search sections run under: On
    /// Demand's own construction (enabled VOD playlists
    /// plus archive sources, its toggles, hidden VOD
    /// categories); the model stamps each kind in.
    private var searchFilmFilter: FilmLoadFilterV2 {
        let profile = activeProfile
        let settings = GuideProfileSelection.settings(of: profile)
        var sourceIds = Set(playlists.filter {
            GuideProfileSelection.isPlaylistEnabled($0, profile: profile)
                && $0.kind.isVod
        }.map(\.slug))
        sourceIds.formUnion(archiveSources
            .filter { ProfileStoreV2.isSourceEnabled($0, profile: profile) }
            .map(\.id))
        return FilmLoadFilterV2(
            sourceIds: sourceIds, mode: "movies", localOnly: localOnly,
            hideWebmOnly: hideWebmOnly, hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            hiddenCategories: HiddenCategoriesV2.names(
                settings.hiddenCategories, kind: .vod))
    }

    private var searchInputs: GlobalSearchInputsV2 {
        GlobalSearchInputsV2(
            origin: GlobalSearchOriginV2(
                section: .live,
                liveCategory: favoritesOnly ? nil : selectedCategory,
                favoritesFirst: favoritesOnly),
            guideFilter: guideFilter,
            filmFilter: searchFilmFilter,
            refreshEpoch: services.refreshEpoch,
            refreshCompleted: services.loadProgressTick + services.guideTick)
    }

    /// What a search run keys on: the text, the context it
    /// was typed in, and the filters/sources/signals the
    /// sections read. User-scale strings only.
    private var searchKey: String {
        searchText + "|\(selectedCategory ?? "-")|\(favoritesOnly)"
            + "|favs:\(FavoriteProfileV2.signature(favoriteKeys))|\(services.refreshEpoch)"
            + "|\(guideFilter.slugs.joined(separator: ","))"
            + "|\(searchFilmFilter.signature)"
            + "|\(adultVisible)|\(hideUnplayable)"
            + "|hidden:" + HiddenCategoriesV2.signature(guideFilter.hiddenCategories)
    }

    private func openSearchFilm(_ film: FilmRow) {
        if filmServices == nil {
            filmServices = OnDemandServicesV2(
                container: services.container,
                preload: services.preload, playback: playback)
        }
        selectedFilm = film
    }

    // MARK: Load surfaces' reads

    /// One source's load snapshot: the playlist row's
    /// facts + the center's in-flight progress for its
    /// slug. A pure read — it never starts or changes a
    /// load.
    private func loadSnapshot(for playlist: PlaylistV2) -> SourceLoadSnapshotV2 {
        SourceLoadStateV2.snapshot(
            facts: SourceLoadFactsV2(playlist),
            progress: center.progress(for: playlist.slug),
            interrupted: center.interrupted(for: playlist.slug))
    }

    /// The aggregate over every enabled live source, for
    /// the bar above the grid.
    private var loadAggregate: SourceLoadAggregateV2 {
        SourceLoadAggregateBuilderV2.build(
            livePlaylists.map { (name: $0.name, snapshot: loadSnapshot(for: $0)) })
    }

    // MARK: Favourites

    private func toggleFavorite(_ channel: ChannelRow) {
        FavoritesProfileV2.toggle(channel, context: modelContext)
    }

    // MARK: Body

    var body: some View {
        // The 60-second clock wraps only the grid, which
        // is the only part that shows "minutes left" —
        // wrapping the whole NavigationStack re-rendered
        // everything every minute.
        NavigationStack {
          HStack(spacing: 0) {
            if showingCategoryDrawer, horizontalSizeClass == .regular {
                categoryPanel
                Divider()
            }
            VStack(spacing: 0) {
                // One status area (Dec 10, 2026): while the
                // full-screen load view below is up, the bar
                // stands down - both said the name, phase and
                // counts, which is a lot of the overlapping
                // text Eric saw on the first loading screen.
                if !(runner.isLoading && visibleChannels.isEmpty
                     && runner.loadError == nil) {
                    loadStatusBar
                }
                if livePlaylists.isEmpty, playlists.contains(where: { $0.kind.isLive }) {
                    // Stored channels, every live source
                    // switched off for this profile — never
                    // "no channels stored" (Eric, Dec 10).
                    ContentUnavailableView {
                        Label("Live sources are switched off", systemImage: "tv.slash")
                    } description: {
                        Text("Your playlists and their channels are still stored — this profile has every live source switched off. Turn one on in Settings → Sources.")
                    }
                } else if livePlaylists.isEmpty, isKidsProfile {
                    // Samples are a Settings door; Settings is
                    // behind the parent PIN here (Dec 11, 2026).
                    KidsEmptyApprovalViewV2()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if livePlaylists.isEmpty {
                    ContentUnavailableView {
                        Label("No playlists yet", systemImage: "tv")
                    } description: {
                        Text("This app ships with no channels. Add a playlist in Settings to see its channels here.")
                    } actions: {
                        VStack(spacing: 8) {
                            Button("Load sample sources") {
                                loadSampleSources()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isSeedingSamples)
                            Button("Load Pluto TV sample") {
                                loadPlutoSample()
                            }
                            .buttonStyle(.bordered)
                            .disabled(isSeedingSamples)
                            Text("Open the Settings tab to add one — the full sample list is there too.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if let sampleSeedMessage {
                                Text(sampleSeedMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if runner.isLoading, visibleChannels.isEmpty, runner.loadError == nil {
                    // A load with nothing stored yet: the
                    // load bar above already carries the
                    // aggregate progress, so this area just
                    // names the stage — never a bare
                    // spinner standing in for the state.
                    SourceLoadProgressViewV2(aggregate: loadAggregate)
                } else if visibleChannels.isEmpty && !hasRebuiltOnce {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading your guide…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visibleChannels.isEmpty && isKidsProfile {
                    KidsEmptyApprovalViewV2()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visibleChannels.isEmpty {
                    ContentUnavailableView {
                        Label(emptyTitle, systemImage: "tv.slash")
                    } description: {
                        Text(emptyReason)
                    } actions: {
                        // No reset action here by design:
                        // the empty state names the active
                        // filters in its text, and the
                        // controls behind them live where
                        // they live. The ONE action it does
                        // carry is the missing-load Load, in
                        // the one state where a load — not
                        // a filter change — is the fix.
                        if runner.loadError != nil {
                            Button("Try again") {
                                runner.refreshAll(targets: livePlaylists)
                            }
                        } else if emptyStateKind == .loadGuideData {
                            Button("Load guide data") {
                                startMissingLoad()
                            }
                        }
                    }
                } else {
                    if let verdict = guideVerdict {
                        Text(verdict)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    if let refreshMessage = runner.refreshMessage {
                        Text(refreshMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    TimelineView(.periodic(from: Date(), by: 60)) { timeline in
                        // EquatableView: the grid's body is
                        // only re-run when one of its
                        // compared inputs actually changes.
                        EquatableView(content: GuideGridViewV2(
                            channels: visibleChannels,
                            channelsVersion: channelsVersion,
                            service: services.catalog,
                            epgLoadingSlugs: epgLoadingSlugs,
                            vpnLockedSlugs: vpnLockedSlugs,
                            now: timeline.date,
                            topRowID: $topRowID,
                            resetRequest: gridResetRequest,
                            nowRequest: nowRequest,
                            favoriteKeys: favoriteKeys,
                            onToggleFavorite: { toggleFavorite($0) },
                            onSelect: { selectedChannel = $0 },
                            onRefresh: {
                                runner.refreshAll(targets: livePlaylists)
                                await runner.waitForCurrentJob()
                            },
                            onLoadMore: { loadMoreGuidePage() },
                            recentKeys: Set(recentlyViewedKeys),
                            onRemoveRecent: { removeRecent($0.key) },
                            kidsProfiles: myKids
                        ))
                    }
                }
            }
          }
            .overlay {
                // Global search covers the Guide it never
                // touches: grid, category and scroll stay
                // in the hierarchy underneath.
                if isSearching {
                    GlobalSearchViewV2(
                        model: searchModel,
                        query: searchText.trimmingCharacters(in: .whitespaces),
                        favoriteKeys: favoriteKeys,
                        onToggleFavorite: { toggleFavorite($0) },
                        onSelectChannel: { selectedChannel = $0 },
                        onSelectFilm: { openSearchFilm($0) },
                        kidsProfiles: myKids)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // The mini-player slot (M7): pinned
                // above the tab bar while a live AVPlayer
                // session is active, in a fixed-height
                // slot so its appearing never jumps the
                // grid. The slot observes the model
                // itself; without a centre there is no
                // slot at all.
                if let playback {
                    MiniPlayerSlotV2(
                        model: playback.livePlayer,
                        collapsed: $miniPlayerCollapsed,
                        onOpenPlayer: { playback.reopenLive() })
                }
            }
            .navigationTitle("Guide")
            // The top nav stays (Eric, Dec 10: "the top nav
            // disappears sometimes" — iPad, a load running,
            // filter/Now/refresh and search on screen but no
            // Guide / On Demand / Settings tabs and no
            // title). Nothing in this app ever hid a toolbar;
            // what the code did do was crowd the one row
            // iPadOS shares between the floating tab bar and
            // the navigation bar — a long leading Categories
            // label, three trailing items, and a search field
            // the system also places in that row — and leave
            // the large title to a scroll-collapse state
            // machine fed by a grid nested under a load banner
            // that comes and goes. So: search lives in the
            // drawer below the bar, always; the tab and
            // navigation bars are declared visible; and the
            // Categories button is an icon with the pick in
            // its accessibility label, not a sentence in the
            // tab bar's row.
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search Live, Movies and TV Shows")
            .toolbar(.visible, for: .tabBar)
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showingCategoryDrawer.toggle()
                    } label: {
                        Label(recentlyViewedOnly ? "Recently Viewed" : favoritesOnly ? "Favorites" : selectedCategory ?? "Categories", systemImage: "line.3.horizontal.decrease")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel(
                        favoritesOnly ? "Categories, Favorites selected"
                            : selectedCategory.map { "Categories, \($0) selected" }
                            ?? "Categories")
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    ProfileIndicatorV2()
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        // No Favorites toggle: Favorites is a
                        // category in the panel now (Dec 10).
                        Toggle("Only guide data", isOn: $onlyGuideData)
                        Toggle("Hide channels with no playable source", isOn: $hideUnplayable)
                    } label: {
                        Label("Guide options", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Now") { nowRequest += 1 }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        runner.refreshAll(targets: livePlaylists)
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(runner.isLoading)
                }
            }
            .overlay {
                categoryDrawerOverlay
            }
            .animation(.easeInOut(duration: 0.2), value: showingCategoryDrawer)
            .task {
                // Once per view lifetime, NOT on every tab
                // switch back: this .task re-runs on every
                // appearance. The gate makes first
                // appearance run it and later appearances
                // skip it (a cancelled run doesn't mark, so
                // it retries). No store work lives here in
                // v2 — projections are written at ingest,
                // there is no backfill — and missing loads
                // are NOT auto-started: the Guide opens
                // from what's stored and offers the load
                // (see the load bar).
                guard launchGate.shouldLoad(forKey: "launch") else { return }
                seedDefaultFilters()
                if !Task.isCancelled { launchGate.markLoaded("launch") }
            }
            .task(id: owedGuideKey) {
                await runner.fetchOwedGuides()
            }
            .task(id: derivedKey) {
                // Rebuild the cached derived lists only
                // when the data or the filters change.
                // Debounced while a load is running: the
                // key changes as playlists land, so an
                // undebounced rebuild would rescan once
                // per playlist over a growing dataset.
                // While a load is in flight, wait 2
                // seconds first: this task is cancelled
                // and restarted by the next key change, so
                // rebuilds happen at most about once per
                // 2 seconds during a load, channels still
                // pop in as playlists land, and the
                // refreshEpoch bump when the load ends
                // rebuilds once more with the final data.
                // ONLY a load tick debounces (Dec 10, 2026
                // — Eric: "the side panel close then the
                // menu changes"). The sleep used to run for
                // EVERY key change while a load ran, so a
                // category tap closed the panel, sat out
                // two dead seconds, and only then scanned.
                // A filter change — category, search, a
                // toggle — rebuilds at once, over the
                // catalog's held light rows.
                // A mutation never debounces (Dec 11, 2026):
                // filterSignature carries no recents,
                // favorites, hidden or approvals, so those
                // used to sleep here and every load tick
                // restarted the sleep.
                if loadInFlight, hasRebuiltOnce,
                   invalidation.epoch == rebuiltEpoch,
                   filterSignature == lastDerivedFilterSignature {
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        return
                    }
                }
                await rebuildDerived()
            }
            .task(id: searchKey) {
                guard isSearching else {
                    searchModel.clear()
                    return
                }
                do {
                    try await Task.sleep(
                        nanoseconds: GlobalSearchConstantsV2.debounceNanoseconds)
                } catch {
                    return
                }
                await searchModel.run(query: searchText, inputs: searchInputs)
            }
            .onChange(of: invalidation.epoch) { _, _ in
                freshInputs = GuideUserInputsV2.read(context: modelContext)
            }
            .onAppear {
                freshInputs = GuideUserInputsV2.read(context: modelContext)
            }
            .onChange(of: activeProfileIdRaw) { _, _ in
                freshInputs = GuideUserInputsV2.read(context: modelContext)
                // A new profile lands on its Favorites (or
                // its default); the last profile's Recently
                // Viewed is session state, not a landing.
                recentlyViewedOnly = false
                favoritesOnly = UserDefaults.standard.bool(
                    forKey: AppSettingsKey.favoritesOnly)
                if favoritesOnly { selectedCategory = nil }
            }
            .onChange(of: favoritesOnly) { _, value in
                UserDefaults.standard.set(
                    value, forKey: AppSettingsKey.favoritesOnly)
            }
            .onChange(of: gridResetSignature) { _, _ in
                gridResetRequest += 1
            }
            .sheet(item: $selectedChannel) { channel in
                ChannelDetailViewV2(
                    channel: channel,
                    isFavorite: favoriteKeys.contains(channel.key),
                    vpnOnly: playlists.first(where: { $0.slug == channel.playlistSlug })?.vpnOnly ?? false,
                    service: services.catalog,
                    playback: playback
                ) {
                    toggleFavorite(channel)
                }
            }
            .sheet(item: $selectedFilm) { film in
                if let filmServices {
                    FilmDetailViewV2(
                        film: film, services: filmServices,
                        enabledSourceIds: searchFilmFilter.sourceIds,
                        onSelectFilm: { selectedFilm = $0 })
                }
            }
        }
    }

    private var emptyTitle: String {
        if recentlyViewedOnly {
            return recentRows.isEmpty ? "Nothing watched yet" : "Recently Viewed"
        }
        if favoritesOnly, favorites.isEmpty { return "No favorites yet" }
        if runner.loadError != nil { return "Couldn't load channels" }
        if onlyGuideData, derivedGuideDataBlockedCount > 0 { return epgLoadingSlugs.isEmpty ? "No guide data to show" : "Guide data is loading" }
        if emptyStateKind == .loadGuideData { return "Guide data hasn't loaded yet" }
        if hasActiveFilters { return "No channels match" }
        return "No channels to show"
    }

    private var emptyReason: String {
        if recentlyViewedOnly {
            return RecentlyViewedV2.empty(
                stored: recentlyViewedKeys.count,
                present: derivedRecentsPresent,
                heldBack: derivedRecentsHeldBack,
                loading: !hasRebuiltOnce)
        }
        if let favorites = GuideFavoritesCategoryV2.emptyMessage(
            favoritesSelected: favoritesOnly,
            storedFavorites: favorites.count,
            starHowTo: "Tap the star on any channel row (or in its detail)") {
            return favorites
        }
        if let loadError = runner.loadError {
            return loadError
        }
        if let guideSentence = GuideOnlyEmptyV2.sentence(
            onlyGuideData: onlyGuideData,
            blockedCount: derivedGuideDataBlockedCount,
            guideDataCount: derivedGuideDataCount,
            total: totalLiveChannels,
            epgLoading: !epgLoadingSlugs.isEmpty,
            epgAbsent: livePlaylists.allSatisfy { $0.epgURL.isEmpty },
            epgNeverLoaded: epgNeverLoaded,
            epgError: livePlaylists.compactMap(\.epgLastFetchError).first) {
            return guideSentence
        }
        if emptyStateKind == .loadGuideData {
            // The actual situation, plainly: channels ARE
            // loaded — what's missing is the guide data
            // the "Only guide data" filter needs, so
            // nothing can match yet. The Load action (and
            // the offer bar's) runs the missing load.
            let loaded = totalLiveChannels
            return "“Only guide data” is on, but guide data hasn't been loaded yet — so no channel can match. \(loaded) channel\(loaded == 1 ? "" : "s") loaded."
        }
        if hasActiveFilters {
            let loaded = totalLiveChannels
            return "No channels match the current filters: \(activeFilterDescriptions.joined(separator: ", ")). \(loaded) channel\(loaded == 1 ? "" : "s") loaded."
        }
        return "This playlist loaded but has no channels stored yet. Pull to refresh to try again."
    }

    // MARK: - Categories drawer

    /// The categories drawer: slides in from the leading
    /// edge over a dimmed scrim (tapping the scrim
    /// dismisses it). The categories and their counts are
    /// the stage-1 scan's byproducts — no new computation.
    /// Tapping a category applies it and closes the
    /// drawer; "All categories" clears it.
    @ViewBuilder
    private var categoryDrawerOverlay: some View {
        // Compact only: a regular-width layout shows the
        // same panel as a column beside the grid (see the
        // body), so it never covers the channel names or
        // the load banner there.
        if showingCategoryDrawer, horizontalSizeClass != .regular {
            ZStack(alignment: .leading) {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .onTapGesture { showingCategoryDrawer = false }
                categoryPanel
            }
            .transition(.move(edge: .leading))
        }
    }

    /// The categories themselves, one panel for both
    /// shapes: the compact drawer and the wide column.
    private var categoryPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Categories")
                .font(.headline)
                .padding(16)
            List {
                Button {
                    selectCategory(nil)
                } label: {
                    HStack {
                        Text("All categories")
                        Spacer()
                        if selectedCategory == nil, !favoritesOnly {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                // Favorites, pinned (Dec 10, 2026), shown
                // even at zero so the star can be learned;
                // its count predicts the tap.
                Button {
                    selectFavorites()
                } label: {
                    HStack {
                        Label("Favorites", systemImage: "star.fill")
                        Spacer()
                        Text("\(derivedFavoritesCount)")
                            .foregroundStyle(.secondary)
                        if favoritesOnly {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Button {
                    selectRecentlyViewed()
                } label: {
                    HStack {
                        Label("Recently Viewed", systemImage: "clock.arrow.circlepath")
                        Spacer()
                        Text("\(derivedRecentlyViewedCount)")
                            .foregroundStyle(.secondary)
                        if recentlyViewedOnly {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                // A real List row, so the long press can
                // fire here (the TV's Menu could not -
                // Dec 11, 2026). The confirmation lives on
                // the panel below, not inside a List row:
                // a dialog presented from a row the list
                // may recycle is a dialog that can vanish.
                .contextMenu {
                    Button("Open Recently Viewed") {
                        selectRecentlyViewed()
                    }
                    if !recentRows.isEmpty {
                        Button("Clear all Recently Viewed", role: .destructive) {
                            confirmingClearRecents = true
                        }
                    }
                }
                ForEach(availableCategories, id: \.name) { category in
                    Button {
                        selectCategory(category.name)
                    } label: {
                        HStack {
                            Text(category.name)
                            Spacer()
                            Text("\(category.count)")
                                .foregroundStyle(.secondary)
                            if selectedCategory == category.name, !favoritesOnly {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .contextMenu {
                        CategoryContextMenuItemsV2(
                            category: category.name,
                            activeIsKids: isKidsProfile,
                            kids: myKids,
                            onOpen: { selectCategory(category.name) },
                            onHide: { hideCategory(category.name) },
                            onShare: { shareCategory(category.name, to: $0) })
                    }
                }
            }
            .listStyle(.plain)
            if derivedCategoriesHiddenByFilters > 0 {
                // By reason, with the clear in place (Eric,
                // Dec 10, 2026, finding his own missing
                // category: "o I see it was the country
                // filter" - the panel says it now, so the
                // next one explains itself).
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(derivedCategoriesHiddenByFilters) live categor\(derivedCategoriesHiddenByFilters == 1 ? "y" : "ies") not listed: " + derivedCategoriesHiddenByReason
                        .sorted { $0.value > $1.value }
                        .map { "\($0.value) by \($0.key)" }
                        .joined(separator: " · ")
                        + ". Settings lists every category, On Demand included.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if settingsCountry != nil {
                        Button("Clear the country filter") {
                            defaultGuideCountry = ""
                        }
                        .font(.footnote.weight(.semibold))
                    }
                    if onlyGuideData {
                        Button("Turn off Only guide data") { onlyGuideData = false }
                            .font(.footnote.weight(.semibold))
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 280)
        .frame(maxHeight: .infinity)
        .background(Color(.systemBackground))
        .confirmationDialog(
            "Clear Recently Viewed?",
            isPresented: $confirmingClearRecents,
            titleVisibility: .visible
        ) {
            // Selection is not yanked: if Recently Viewed
            // was standing, the Guide shows its honest
            // empty state under the panel.
            Button("Clear all", role: .destructive) { clearRecents() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This profile's recently viewed channels, on every device. Favorites and approvals are untouched.")
        }
        .modifier(CategoryShareDialogsV2(
            pending: $pendingCategoryShare,
            note: $categoryActionNote, profiles: profiles))
    }

    /// This parent's kids, day to day (KidsParentV2) -
    /// the approval buttons' rule, so the category menu
    /// can reach strictly less than Settings can.
    private var myKids: [ViewingProfileV2] {
        guard let activeProfile, !isKidsProfile else { return [] }
        return KidsParentV2.kids(of: activeProfile, in: profiles)
    }

    /// Hide in Settings' own store (GuideCategoryActionsV2):
    /// the row leaves at once, the rebuild behind the
    /// hidden signature confirms it, and Settings ->
    /// the playlist -> Categories switches it back on.
    private func hideCategory(_ name: String) {
        guard GuideCategoryActionsV2.hide(
            category: name, slugs: derivedCategorySlugs[name] ?? [],
            profile: activeProfile, context: modelContext) else {
            categoryActionNote =
                "\(name) could not be hidden from here - no switched-on playlist carries it in the current scan. Settings, the playlist, Categories still can."
            return
        }
        derivedCategories.removeAll { $0.name == name }
        selectedCategory = CategoryActionsLogicV2.selectionAfterHiding(
            hidden: name, selected: selectedCategory)
        categoryActionNote =
            "\(name) is hidden for this profile. Favorite channels in it still show. Switch it back on in Settings, the playlist, Categories."
    }

    private func shareCategory(_ name: String, to kids: [ViewingProfileV2]) {
        Task {
            switch await GuideCategoryActionsV2.prepareShare(
                category: name, kids: kids, playlists: playlists,
                container: modelContext.container) {
            case .pending(let share): pendingCategoryShare = share
            case .refused(let why): categoryActionNote = why
            }
        }
    }

    /// Apply a drawer pick (nil = All categories) and
    /// close.
    private func selectCategory(_ name: String?) {
        let state = GuideFavoritesCategoryV2.state(
            pickingFavorites: false, category: name)
        selectedCategory = state.category
        favoritesOnly = state.favoritesOnly
        recentlyViewedOnly = false
        showingCategoryDrawer = false
    }

    private func selectRecentlyViewed() {
        selectedCategory = nil
        favoritesOnly = false
        recentlyViewedOnly = true
        showingCategoryDrawer = false
    }

    private func selectFavorites() {
        let state = GuideFavoritesCategoryV2.state(
            pickingFavorites: true, category: nil)
        selectedCategory = state.category
        favoritesOnly = state.favoritesOnly
        recentlyViewedOnly = false
        showingCategoryDrawer = false
    }

    // MARK: - Load status bar

    /// The load-status surface: one aggregate line over
    /// the per-source load state (see GuideLoadCenter —
    /// the loaders own that state; this view only reads
    /// snapshots):
    ///
    ///   - A load in flight: the aggregate line plus
    ///     Cancel. Shown above the grid AND above the
    ///     empty state, so a load is never just a spinner.
    ///   - Nothing in flight but sources still needing a
    ///     load (or a failed load): the offer line with
    ///     Load / Not now. Opening the app never starts a
    ///     load by itself.
    ///   - Everything up to date: nothing. No permanent
    ///     chrome.
    ///
    /// Tapping the chevron expands the per-source list:
    /// each source's stage and counts, with its own
    /// Load / Retry when it needs one.
    private var loadStatusBar: some View {
        let aggregate = loadAggregate
        return Group {
            if aggregate.anyLoading {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(aggregate.loadingText ?? "Loading…")
                            .font(.subheadline)
                            .lineLimit(2)
                        Spacer()
                        Button("Cancel") {
                            runner.cancel()
                        }
                        expandButton
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    if loadPanelExpanded { loadSourceList }
                }
                .background(Color(.secondarySystemBackground))
            } else if (aggregate.needsLoadCount > 0 || aggregate.failedCount > 0),
                      !missingLoadDismissed, !loadInFlight {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text(aggregate.offerText)
                            .font(.subheadline)
                            .lineLimit(2)
                        Spacer()
                        Button(aggregate.interruptedCount > 0 ? "Resume"
                               : aggregate.failedCount > 0 ? "Retry" : "Load") {
                            startMissingLoad()
                        }
                        Button("Not now") { missingLoadDismissed = true }
                        expandButton
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    if loadPanelExpanded { loadSourceList }
                }
                .background(Color(.secondarySystemBackground))
            }
        }
    }

    private var expandButton: some View {
        Button {
            loadPanelExpanded.toggle()
        } label: {
            Image(systemName: loadPanelExpanded ? "chevron.up" : "chevron.down")
        }
        .buttonStyle(.borderless)
    }

    /// The expanded per-source list under the aggregate
    /// line: every enabled live source with its stage
    /// label (the shared wording) and its own Load /
    /// Retry when its snapshot says it needs one.
    private var loadSourceList: some View {
        VStack(spacing: 0) {
            Divider()
            ForEach(livePlaylists) { playlist in
                let snapshot = loadSnapshot(for: playlist)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                            .font(.subheadline)
                        Text(SourceLoadPresentationV2.label(for: snapshot, isVod: false))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if snapshot.needsLoad {
                        Button(snapshot.stage == .interrupted ? "Resume"
                               : snapshot.stage == .failed ? "Retry" : "Load") {
                            startLoad(for: [playlist])
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
    }

    /// The empty state's Load sample sources button:
    /// insert whichever samples are missing, per sample
    /// (this state can also occur with the Archive
    /// sample already present but no live playlist,
    /// where the launch seed's both-empty guard would
    /// never fire). The inserted playlist row arrives
    /// through this view's own @Query: the slug list
    /// moves the derived key, the rebuild runs, and the
    /// load bar offers the new source's first load —
    /// the same path as a playlist added in Settings.
    private func loadSampleSources() {
        isSeedingSamples = true
        Task {
            let result = await SampleSeedService(
                container: modelContext.container).loadSamples()
            sampleSeedMessage = result.message
            isSeedingSamples = false
        }
    }

    /// The empty state's Pluto row, one sample only
    /// (the full list lives in Settings): the inserted
    /// row arrives through @Query and the load bar offers
    /// its first load, as with the samples button above.
    private func loadPlutoSample() {
        isSeedingSamples = true
        Task {
            let outcome = await SampleSeedService(
                container: modelContext.container).loadSample(.pluto)
            sampleSeedMessage = SampleSourceV2.pluto.message(for: outcome)
            isSeedingSamples = false
        }
    }

    /// The missing-load entry points (see
    /// GuideLoadRunner): a fresh attempt re-arms the
    /// offer — a previous "Not now" was for the previous
    /// state of the world.
    private func startMissingLoad() {
        startLoad(for: livePlaylists)
    }

    private func startLoad(for targets: [PlaylistV2]) {
        missingLoadDismissed = false
        runner.startLoad(for: targets, guideIsEmpty: totalLiveChannels == 0)
    }
}
#endif // os(iOS)
