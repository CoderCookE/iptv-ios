// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// GuideView.swift
//
// The Guide — the one place to watch, as in the web app.
// Checkpoint 3: tapping a channel opens its details, and Play opens
// the native player, which streams through the local proxy on the
// device (header-gated channels, origin fall-through, AirPlay).
// Checkpoint 6: each playlist's XMLTV guide is loaded into
// SwiftData, and a channel's programme slot shows the programme
// playing now — title, progress bar, minutes left — or the next
// programme, "Loading…" while its guide is still downloading, or
// "Unknown" when its playlist declares no guide. Nothing is faked:
// a channel with no programme data says so, and "Only guide data"
// hides exactly those channels.
// Checkpoint 8: the Guide's filtering is complete — search over
// channel names and programme titles, and the four toggles
// (Favorites only, Only guide data, Show adult channels, Hide
// channels with no playable source) all persisted and all
// applied together.
// Guide redesign: categories moved from chips across the top
// into a drawer on the left (toolbar button, counts from the
// stage-1 scan), and the country control left the Guide
// entirely — the Guide's country is the Settings-chosen one
// (see settingsCountry). There is no "Show everything" reset:
// the empty state names the active filters in plain text only.
// Guide scroll fix: the grid is one vertical scroll view — each row
// is its channel cell plus its programme row — so the column and the
// programmes scroll together by construction. Time scrolls
// horizontally through one shared offset used by the ruler and
// every row, so they can never drift apart either.
// Favouriting: each channel row has its own star button (and the
// channel detail sheet has Add/Remove from Favorites), both using
// the same Favorite store and toggle — the star is filled for a
// favourited channel, and Favorites only filters to exactly those.
// Tapping a programme opens its channel's detail sheet, so
// favouriting the channel a programme is on is the same control.
// Guide export: the toolbar menu's "Download guide as .m3u"
// writes exactly the channels on screen (visibleChannels —
// enabled sources for the active profile, with every Guide filter
// in force) as a plain #EXTM3U file (see GuideM3UExport.swift),
// shared via the iOS share sheet. No sign-in is ever written.
// Mini-player: dismissing the full player sheet minimizes to a
// slim pinned bar at the bottom of the Guide (see
// MiniPlayerView.swift) — title, play/pause, Stop, tap to reopen
// the sheet. It reads the shared PlayerViewModel, so it is the
// same session, not a second player. The bar hides on scroll
// down and returns on scroll up, inside a fixed-height slot so
// the list never jumps (the web app's collapsing-header lesson).

import SwiftUI
import SwiftData

/// The Guide's filter signatures, composed in one place so
/// the two consumers can't drift: `build` is the full
/// signature (with the search text) the derived cache keys
/// on; `gridReset` is the same signature WITHOUT the search
/// text, observed by the grid-reset onChange — see
/// GuideView.gridResetSignature for why the text is excluded
/// there (per-keystroke handler writes are what SwiftUI's
/// "onChange(of: String) … multiple times per frame" warning
/// names).
enum GuideFilterSignature {

    static func build(
        country: String?, category: String?, searchText: String,
        favoritesOnly: Bool, onlyGuideData: Bool,
        adultVisible: Bool, hideUnplayable: Bool
    ) -> String {
        "\(country ?? "-")|\(category ?? "-")|\(searchText)"
            + "|\(favoritesOnly)|\(onlyGuideData)|\(adultVisible)|\(hideUnplayable)"
    }

    static func gridReset(
        country: String?, category: String?,
        favoritesOnly: Bool, onlyGuideData: Bool,
        adultVisible: Bool, hideUnplayable: Bool
    ) -> String {
        "\(country ?? "-")|\(category ?? "-")"
            + "|\(favoritesOnly)|\(onlyGuideData)|\(adultVisible)|\(hideUnplayable)"
    }
}

struct GuideView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \ViewingProfile.createdAt) private var profiles: [ViewingProfile]
    // No all-channels @Query any more: the visible list, the
    // counts and the totals are fetched in pages from
    // GuideCatalog against the stored projection (see
    // CatalogProjection.swift). Materialising every stored
    // channel as an @Observable @Model on the main context was
    // the first-open cost this replaces.
    @Query(sort: \Favorite.createdAt) private var favorites: [Favorite]
    /// Programmes are NOT queried here at all any more. The
    /// window-bounded programmes @Query this view used to hold
    /// (-2h to +14h) still held several programmes for each of
    /// ~100k channels — hundreds of thousands of rows fetched,
    /// sorted, and grouped by rebuildDerived on the main actor
    /// at first open, with no load running: that was the
    /// cold-launch CPU spike. The grid's programmes now come
    /// from ONE ranged window fetch for the loaded channels,
    /// run on a background context and held as plain values
    /// (see GuideProgrammeWindow.swift); rows render from those
    /// values and fetch nothing themselves. (The intermediate
    /// shape — each row carrying its own @Query over the
    /// unindexed channelId field, one store scan per rendered
    /// or recycled row on the main context — was the last
    /// per-row Thread-1 cost and is gone.) The channel detail
    /// sheet fetches its one current programme directly (see
    /// fetchCurrentProgramme), and search-by-programme-title
    /// runs one bounded fetch only while a query is typed (see
    /// updateSearchProgrammeMatches).

    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    /// Defaults the Guide opens with, set in Settings (Checkpoint 8).
    /// "" means no default; "xx" means channels with no country.
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry: String = ""
    @AppStorage(AppSettingsKey.defaultGuideCategory) private var defaultGuideCategory: String = ""

    @State private var searchText: String = ""
    /// The active category filter, picked in the categories
    /// drawer. nil means all categories. Session state, seeded
    /// once from the Settings default — the user can change it
    /// freely from the drawer. (Country is NOT session state:
    /// the Guide's country is the Settings-chosen one, read from
    /// the stored default on every rebuild — see settingsCountry.)
    @State private var selectedCategory: String?
    /// Whether the categories drawer is open. View state only.
    @State private var showingCategoryDrawer = false
    @State private var didSeedDefaultFilters = false
    @State private var isLoading: Bool = false
    @State private var isEpgLoading: Bool = false
    @State private var loadError: String?
    /// Progress of a playlist refresh in flight, for the banner
    /// above the grid: phase + counts, so a large Xtream refresh
    /// shows it is working instead of a frozen list. Shared with
    /// On Demand (see PlaylistRefreshStatus): the refresh runs in
    /// its own job, not in this view, so its progress must survive
    /// a tab switch — a refresh started here keeps showing (and
    /// stays cancellable) after the user leaves the Guide, and a
    /// refresh started on the other tab shows here too. Nil when
    /// no live playlist is refreshing.
    @StateObject private var refreshStatus = PlaylistRefreshStatus.shared
    /// The app-level per-source load state (see
    /// SourceLoadStatus): the loaders publish in-flight progress
    /// here; the load bar and its per-source list read snapshots
    /// derived from it plus the playlist rows. Observed, never
    /// owned — a tab switch or sheet dismissal can't reset it.
    @StateObject private var loadCenter = SourceLoadCenter.shared
    /// Whether the load bar's per-source list is expanded.
    @State private var loadPanelExpanded = false
    private var refreshProgress: PlaylistLoader.PlaylistRefreshProgress? {
        refreshStatus.progress(for: livePlaylists.map(\.slug))
    }
    /// True when a live playlist has never finished loading — its
    /// first load was never run, or was interrupted (the app was
    /// killed or crashed mid-load, so lastFetchedAt stayed nil) —
    /// or its guide has never been fetched. Such sources are NOT
    /// auto-loaded at launch any more; the Guide shows what is
    /// already stored and offers the load (see loadStatusBar).
    private var hasUnloadedSources: Bool {
        livePlaylists.contains { $0.lastFetchedAt == nil }
            || livePlaylists.contains { !$0.epgURL.isEmpty && $0.epgLastFetchedAt == nil }
    }
    /// No guide load has EVER completed for the enabled
    /// sources: at least one enabled playlist carries a guide
    /// URL, and every one of them still has epgLastFetchedAt
    /// == nil (the same per-playlist signal hasUnloadedSources
    /// reads). Once any guide load completes, this is false
    /// for good — the empty state then treats an empty Guide
    /// as a filter result, not a missing load (see
    /// GuideEmptyState).
    private var epgNeverLoaded: Bool {
        let withGuide = livePlaylists.filter { !$0.epgURL.isEmpty }
        return !withGuide.isEmpty && withGuide.allSatisfy { $0.epgLastFetchedAt == nil }
    }
    /// Which form the empty state takes for the current scan +
    /// filters (see GuideEmptyState): the load form only when
    /// Only guide data is genuinely why the Guide is empty and
    /// no guide has ever loaded.
    private var emptyStateKind: GuideEmptyStateKind {
        GuideEmptyState.kind(
            matchingCount: matchingCount,
            onlyGuideData: onlyGuideData,
            epgNeverLoaded: epgNeverLoaded,
            guideDataBlockedCount: derivedGuideDataBlockedCount,
            loadInFlight: refreshProgress != nil || isLoading || isEpgLoading || isLoadingMissing)
    }
    /// The refresh job in flight, so the banner's Cancel button
    /// can stop it (see refreshAll / runLoad): a
    /// refresh that cannot be interrupted was what froze the app.
    /// `refreshGeneration` guards the cleanup — a newer run's
    /// handle is never cleared by an older run finishing.
    @State private var refreshTask: Task<Void, Never>?
    @State private var refreshGeneration = 0
    /// Guards runLoad against concurrent runs: two
    /// starts at once would cancel the first job mid-parse — the
    /// parse reported itself cancelled while its detached parser
    /// kept running. On Demand already had this guard; the Guide
    /// did not.
    @State private var isLoadingMissing: Bool = false
    /// Set when the user dismisses the "sources not loaded yet"
    /// offer for this visit (see loadStatusBar). The offer comes
    /// back on the next launch if the load is still missing.
    @State private var missingLoadDismissed = false
    @State private var selectedChannel: GuideChannel?
    /// The shared live player (ContentView owns it): the Guide's
    /// mini-player reads this same view model, so the bar and the
    /// full player sheet are two views of one session.
    @EnvironmentObject private var playerViewModel: PlayerViewModel
    /// The launch preload (see AppPreload.swift), warmed behind
    /// the profile picker. The first rebuild takes its scan and
    /// first page when they were computed for exactly the filter
    /// that rebuild uses; anything else scans as before.
    @EnvironmentObject private var preload: AppPreload
    /// Whether the mini-player is collapsed (hidden) after a
    /// scroll down; a scroll up brings it back. The Guide grid
    /// reports the scroll direction through its binding.
    @State private var miniPlayerCollapsed = false
    /// The channel whose full player sheet the mini-player
    /// reopens. Set from the playing session's key, so tapping
    /// the bar reopens the same channel without restarting it.
    @State private var reopenPlayerChannel: GuideChannel?
    /// The result of the last pull-to-refresh, e.g. "Riverman:
    /// 12 added, 3 updated, 1 removed" — or "12,431 loaded" on a
    /// playlist's first load. Shown under the filter bar, like the
    /// guide-export message, until the next refresh. An
    /// incremental refresh that changed nothing still says so
    /// ("0 added, 0 updated, 0 removed"), so a fast second
    /// refresh reads as a refresh that ran, not one that did
    /// nothing.
    @State private var refreshMessage: String?
    /// Guide export (see GuideM3UExport.swift): the share-sheet
    /// file URL, and the confirmation shown under the filter bar
    /// saying which channels went into it. Nil until an export
    /// has run; an empty Guide shows a plain message instead of
    /// opening the sheet with an empty file.
    @State private var guideExportURL: URL?
    @State private var showingGuideExporter = false
    @State private var guideExportMessage: String?
    /// Failure message for the export, shown as an alert — the
    /// inline confirmation under the filter bar only exists when
    /// channels are on screen, so a failed export from an empty
    /// Guide would otherwise say nothing at all.
    @State private var guideExportAlert: String?
    /// Live VPN state, for the lock shown on VPN-only channels.
    /// Observed so a VPN connecting while the Guide is open unlocks
    /// the rows without reopening anything.
    @StateObject private var vpnMonitor = VpnMonitor.shared
    /// True when this channel's playlist is VPN-only and no VPN is
    /// detected right now: the channel is shown locked and its Play
    /// button is disabled, with a plain message instead of a silent
    /// failure. Channels are never hidden for this — the lock is
    /// the explanation.
    private func isVpnLocked(_ channel: GuideChannel) -> Bool {
        guard let playlist = playlists.first(where: { $0.slug == channel.playlistSlug }) else { return false }
        return playlist.vpnOnly && !vpnMonitor.isVpnDetected
    }
    /// Slugs of playlists that are VPN-only with no VPN detected
    /// right now. Passed to GuideGridView so it can show the lock
    /// without reaching into this view's instance members — a nested
    /// type can't use an outer view's instance member.
    private var vpnLockedSlugs: Set<String> {
        guard !vpnMonitor.isVpnDetected else { return [] }
        return Set(playlists.filter { $0.vpnOnly }.map(\.slug))
    }
    /// Slugs of the playlists whose guide is still downloading, so
    /// the grid can say "Loading…" for their channels without
    /// re-checking every playlist per row. Rebuilt per render from
    /// the playlist rows, which is a handful of items.
    private var epgLoadingSlugs: Set<String> {
        guard isEpgLoading else { return [] }
        return Set(livePlaylists.filter {
            !$0.epgURL.isEmpty && $0.epgLastFetchedAt == nil && $0.epgLastFetchError == nil
        }.map(\.slug))
    }
    /// Top row of the one vertical scroll view. The only scrollPosition
    /// left: a single scroller needs no sync, and setting it is how a
    /// filter change restarts the Guide at its first row (Checkpoint 8).
    @State private var topRowID: String?
    /// Bumped on every filter change so the grid resets its time
    /// offset to one hour in. A separate counter because topRowID
    /// also changes as the user scrolls, which must NOT reset time.
    @State private var gridResetRequest = 0
    /// Bumped when the user taps Now, so the grid scrolls time to now.
    @State private var nowRequest = 0

    private var livePlaylists: [UserPlaylist] {
        // Profiles share the playlists: a profile only decides
        // which of them are switched on for it.
        let profile = ProfileStore.activeProfile(profiles: profiles)
        return playlists.filter { ProfileStore.isPlaylistEnabled($0, profile: profile) && $0.kind.isLive }
    }

    private var favoriteKeys: Set<String> {
        Set(favorites.map(\.key))
    }

    /// Derived Guide lists, cached in @State and rebuilt only when
    /// the data or the filters change (see derivedKey /
    /// rebuildDerived) — NOT on every body evaluation.
    ///
    /// Why: the Guide's body used to recompute all of these as
    /// computed properties on every evaluation — visibleChannels
    /// (a filter over every loaded channel) and the
    /// country/category counts. Every @Query save during a large ingest,
    /// and every progress tick (4×/s), re-ran all of that on the
    /// main thread, so the "Loading channels…" spinner itself
    /// could not animate and the app read as "not responding"
    /// for the whole first load — even though the parse was
    /// already off the main thread. The cache rebuilds once per
    /// data change instead.
    @State private var derivedVisibleChannels: [GuideChannel] = []
    /// Bumped in the same rebuildDerived pass that assigns a new
    /// derivedVisibleChannels. The grid's Equatable gate compares
    /// this instead of the array itself (see GuideGridView's
    /// Equatable conformance): equal version ⟺ same array, by
    /// construction — rebuildDerived is the only place either is
    /// written.
    @State private var derivedVersion = 0
    @State private var derivedCountries: [(code: String, count: Int)] = []
    @State private var derivedCategories: [(name: String, count: Int)] = []
    /// Total channels held by the enabled playlists (from the
    /// last rebuild's scan) — the "N channels loaded" figure
    /// and the nothing-stored test, without holding the rows.
    @State private var totalLiveChannels = 0
    /// How many rows match the full filter (the last rebuild's
    /// key-list count); the paging end test compares the loaded
    /// pages against it.
    @State private var matchingCount = 0
    /// Whether another page exists beyond the loaded ones.
    @State private var hasMorePages = false
    /// Facts the empty-state copy needs, computed by the counts
    /// pass (they used to scan the whole channel array per body
    /// evaluation).
    @State private var hasAdultChannels = false
    @State private var hasUnplayableChannels = false
    /// Rows the Only-guide-data clause alone excludes (from the
    /// last rebuild's scan): the empty state's test for whether
    /// that clause is genuinely why the Guide is empty (see
    /// GuideEmptyState).
    @State private var derivedGuideDataBlockedCount = 0
    /// The stage-1 scan's key list for the current filter (see
    /// GuideCatalog): every matching channel's key, in display
    /// order. The grid pages over THIS — derivedVisibleChannels
    /// holds only the pages fetched so far — so a rebuild never
    /// materialises more than a page of full channel objects.
    @State private var derivedKeys: [String] = []
    /// How many of derivedKeys' entries the loaded pages have
    /// consumed. Tracked separately from
    /// derivedVisibleChannels.count: a channel deleted between
    /// the scan and its page fetch makes the page shorter than
    /// the slice, and the next page must still start after the
    /// consumed keys, not after the returned objects.
    @State private var derivedKeysLoaded = 0
    /// True once the first rebuildDerived has run. The launch
    /// preload may only be adopted by that first rebuild (see
    /// rebuildDerived): a preload that lands later is never
    /// taken, so it can never overwrite fresher state.
    @State private var didFirstDerivedBuild = false
    /// Appearance gates (see AppearanceLoadGate.swift): the
    /// launch task and the derived rebuild run on first
    /// appearance and when the data version changes — NOT on
    /// every tab switch back, which was re-running the backfill
    /// and a full rescan over already-loaded content.
    @State private var launchGate = AppearanceLoadGate()
    @State private var rebuildGate = AppearanceLoadGate()
    /// The last stage-1 scan and what it was computed from
    /// (see GuideScanCache): a rebuild whose scan inputs and
    /// store signals are unchanged reuses it instead of
    /// re-scanning the whole store.
    @State private var scanCache = GuideScanCache()

    /// The Guide's country filter: the Settings-chosen country
    /// (the stored default, part of the active profile's
    /// settings), mapped by GuideSettingsCountry. There is no
    /// country control in the Guide any more; changing the
    /// country in Settings changes this value, which changes
    /// filterSignature / derivedKey, which rescans — the same
    /// invalidation path as any other filter change.
    private var settingsCountry: String? {
        GuideSettingsCountry.filterValue(forDefaultCountry: defaultGuideCountry)
    }

    /// The current filters as a catalog value (see GuideCatalog).
    private var guideFilter: GuideFilter {
        GuideFilter(
            slugs: livePlaylists.map(\.slug),
            country: settingsCountry,
            category: selectedCategory,
            favoritesOnly: favoritesOnly,
            favoriteKeys: Array(favoriteKeys),
            onlyGuideData: onlyGuideData,
            hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            searchQuery: searchText.trimmingCharacters(in: .whitespaces),
            programmeTvgKeys: searchProgrammeChannelIds
        )
    }
    /// Normalised channel ids whose programme titles match the
    /// current search query, from the bounded fetch in
    /// updateSearchProgrammeMatches — empty unless a search is
    /// typed. Bumped via searchProgrammesEpoch so a finished
    /// search fetch re-runs rebuildDerived.
    @State private var searchProgrammeChannelIds: Set<String> = []
    @State private var searchProgrammesEpoch = 0
    /// Bumped when a refresh / EPG load finishes, so the cache
    /// also rebuilds after in-place row updates that do not
    /// change any count (an incremental refresh that only
    /// updated rows, or hasGuideData flips from an EPG load).
    @State private var refreshEpoch = 0
    /// The filter signature the cache was last built for, so a
    /// rebuild triggered by a filter change can restart the grid
    /// at its first row (see rebuildDerived).
    @State private var lastDerivedFilterSignature = ""

    /// What the derived cache is built from. Cheap to compute
    /// (counts + the filter signature + a refresh counter) so
    /// evaluating it per body run costs nothing; the expensive
    /// rebuild only runs when it changes, via .task(id:).
    ///
    /// totalLiveChannels is deliberately NOT in this key: it
    /// is an OUTPUT of the rebuild (applyScanResult assigns
    /// it), so including it made every rebuild change its own
    /// key — the .task restarted, the gate saw a "new" key,
    /// and every rebuild ran the full stage-1 scan TWICE.
    /// Every real store change still moves this key through
    /// its own signal (refresh progress/completion,
    /// refreshEpoch, the slug list).
    private var derivedKey: String {
        "\(refreshProgress?.completed ?? -1)|\(searchProgrammesEpoch)|\(filterSignature)|\(favorites.count)|\(livePlaylists.map(\.slug).joined(separator: ","))|\(refreshEpoch)"
    }

    /// Rebuild the cached derived lists from the current store
    /// and filters. Same logic the computed properties used to
    /// run per body evaluation, now run once per data change
    /// (via .task(id: derivedKey)) instead of once per progress
    /// tick.
    private func rebuildDerived() async {
        // Cached state wins on appearance: .task(id:) re-runs
        // this on every tab switch back, so skip the scan when
        // the last completed rebuild was for this same data
        // version. A real change (refresh finished, profile
        // switch, filter change) changes derivedKey and runs.
        let rebuildKey = derivedKey
        guard rebuildGate.shouldLoad(forKey: rebuildKey) else { return }
        defer {
            if !Task.isCancelled { rebuildGate.markLoaded(rebuildKey) }
        }
        // Two stages (see GuideCatalog): the scan runs on a
        // background context over light rows — only the
        // projection fields, chunked — and applies every filter
        // in plain Swift, producing the counts AND the ordered
        // key list; then ONE page of full objects is fetched
        // for those keys. Nothing here touches more than a
        // page of full GuideChannel objects, however large the
        // store is, and the scan itself never runs on the main
        // actor or during first render — this task is also
        // where the On Demand tab's first build happens, the
        // pattern the Guide now matches. The filter semantics
        // are the old ones, clause for clause (see
        // GuideCatalog.scan and its tests).
        let filter = guideFilter
        // The scan cache (see GuideScanCache): what THIS
        // rebuild's scan would depend on. The gate above keys
        // on derivedKey, which also moves with values that
        // never reach the scan — a favourite toggle while the
        // favourites filter is off (favorites.count), a search
        // epoch that landed on the same match set — and every
        // such move used to re-run the full-store scan for a
        // result that could not differ.
        let scanKey = GuideScanCacheKey(
            filter: filter, refreshEpoch: refreshEpoch,
            refreshCompleted: refreshProgress?.completed ?? -1)
        // Exactly the inputs already applied: nothing to do.
        if scanCache.isApplied(scanKey) { return }
        // First rebuild only: adopt the launch preload (warmed
        // behind the profile picker, see AppPreload.swift) when
        // it was computed for exactly this filter. The take is
        // one-shot and a pure shortcut — a preload that is
        // missing, mismatched, or still in flight falls through
        // to the normal scan below, and no later rebuild ever
        // adopts, so a landed preload can never overwrite
        // fresher state.
        if !didFirstDerivedBuild {
            didFirstDerivedBuild = true
            if let adopted = preload.takeGuidePreload(matching: filter) {
                scanCache.store(adopted.scan, for: scanKey)
                applyScanResult(adopted.scan, firstPage: adopted.page,
                                pageKeyCount: adopted.pageKeyCount)
                scanCache.markApplied(scanKey)
                return
            }
        }
        // A stored scan for exactly these inputs: reuse it.
        // Only stage 2's first page is re-fetched, so the
        // objects are as fresh as a full rebuild's would be.
        if let cached = scanCache.result(for: scanKey) {
            let firstSlice = Array(cached.keys.prefix(GuideCatalog.pageSize))
            let firstPage = GuideCatalog.fetchChannels(keys: firstSlice, in: modelContext)
            applyScanResult(cached, firstPage: firstPage, pageKeyCount: firstSlice.count)
            scanCache.markApplied(scanKey)
            return
        }
        let result = await GuideCatalog.scan(filter, in: modelContext.container)
        // The .task(id:) is cancelled and restarted when
        // derivedKey changes, so a scan that finishes after a
        // newer rebuild started belongs to a stale filter —
        // discard it rather than overwrite the newer state.
        guard !Task.isCancelled else { return }
        scanCache.store(result, for: scanKey)
        let firstSlice = Array(result.keys.prefix(GuideCatalog.pageSize))
        let firstPage = GuideCatalog.fetchChannels(keys: firstSlice, in: modelContext)
        applyScanResult(result, firstPage: firstPage, pageKeyCount: firstSlice.count)
        scanCache.markApplied(scanKey)
    }

    /// Assign one scan's results (and its first page) to the
    /// derived cache. Shared by the normal rebuild path and the
    /// launch-preload adoption, so both produce exactly the
    /// same state for the same scan.
    private func applyScanResult(_ result: GuideScanResult, firstPage: [GuideChannel], pageKeyCount: Int) {
        totalLiveChannels = result.total
        hasAdultChannels = result.hasAdultChannels
        hasUnplayableChannels = result.hasUnplayableChannels
        derivedGuideDataBlockedCount = result.guideDataBlockedCount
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

        derivedKeys = result.keys
        matchingCount = result.matchingCount
        derivedKeysLoaded = pageKeyCount
        derivedVisibleChannels = firstPage
        hasMorePages = derivedKeysLoaded < matchingCount
        derivedVersion += 1
        // A rebuild triggered by a filter change restarts the
        // Guide at its first row, like the web app resetting its
        // page on a filter change. (The filterSignature onChange
        // only bumps the grid's time reset; the scroll restart
        // lives here so it uses the freshly built list.)
        if filterSignature != lastDerivedFilterSignature {
            lastDerivedFilterSignature = filterSignature
            topRowID = derivedVisibleChannels.first?.key
        }
        // Default country/category seeding used to retry from an
        // onChange of the channels query; with no query, the
        // rebuild itself is the retry point — the counts it just
        // stored are what seedDefaultFilters reads.
        if !didSeedDefaultFilters { seedDefaultFilters() }
    }

    /// Fetch and append the next page of the visible list (the
    /// grid calls this as its last row appears — infinite scroll
    /// at the data layer). Pages are slices of the scan's key
    /// list, so appends always continue the current filter's
    /// ordering; a filter change resets to page one via
    /// rebuildDerived.
    private func loadMoreGuidePage() {
        guard hasMorePages, derivedKeysLoaded < derivedKeys.count else { return }
        let end = min(derivedKeysLoaded + GuideCatalog.pageSize, derivedKeys.count)
        let slice = Array(derivedKeys[derivedKeysLoaded..<end])
        derivedKeysLoaded = end
        let page = GuideCatalog.fetchChannels(keys: slice, in: modelContext)
        hasMorePages = derivedKeysLoaded < matchingCount
        guard !page.isEmpty else { return }
        derivedVisibleChannels.append(contentsOf: page)
        derivedVersion += 1
    }

    /// Countries present in the loaded channels, with counts —
    /// derived, never hard-coded. "" is channels with no country.
    /// "Unknown" sorts last. Cached: see rebuildDerived.
    private var availableCountries: [(code: String, count: Int)] {
        derivedCountries
    }

    /// Categories present in the loaded channels, with counts —
    /// derived from the channel groups, never hard-coded.
    /// Cached: see rebuildDerived.
    private var availableCategories: [(name: String, count: Int)] {
        derivedCategories
    }

    private func countryLabel(for code: String) -> String {
        code.isEmpty ? "Unknown" : code.uppercased()
    }

    /// Every filter currently narrowing the Guide, in plain words,
    /// for the empty state. The adult and no-playable-source toggles
    /// are only named when they actually hide loaded channels.
    private var activeFilterDescriptions: [String] {
        var parts: [String] = []
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { parts.append("search “\(query)”") }
        if let country = settingsCountry { parts.append("country \(countryLabel(for: country))") }
        if let category = selectedCategory { parts.append("category \(category)") }
        if favoritesOnly { parts.append("Favorites only") }
        if onlyGuideData { parts.append("Only guide data") }
        if !adultVisible, hasAdultChannels {
            parts.append("adult channels hidden")
        }
        if hideUnplayable, hasUnplayableChannels {
            parts.append("channels with no playable source hidden")
        }
        return parts
    }

    private var hasActiveFilters: Bool { !activeFilterDescriptions.isEmpty }

    /// Seed the session category from the Settings default, once.
    /// (Country needs no seeding: it is read from the stored
    /// default on every rebuild — see settingsCountry.) A default
    /// naming a category that hasn't loaded yet is retried when
    /// channels arrive; once applied (or when there is no default)
    /// the user's own drawer pick is never overridden.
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

    /// A change to any filter restarts the Guide at its first row,
    /// like the web app resetting its page on a filter change.
    private var filterSignature: String {
        GuideFilterSignature.build(
            country: settingsCountry, category: selectedCategory,
            searchText: searchText, favoritesOnly: favoritesOnly,
            onlyGuideData: onlyGuideData, adultVisible: adultVisible,
            hideUnplayable: hideUnplayable)
    }

    /// The filter signature WITHOUT the search text — what
    /// the grid-reset onChange observes. The reset exists for
    /// discrete filter actions (country, category, the
    /// toggles): each is one change, so the handler's one
    /// state write lands once. With the search text included
    /// (as in filterSignature), every keystroke fired the
    /// handler and wrote gridResetRequest — and a burst of
    /// keystrokes inside one frame is exactly what SwiftUI's
    /// "onChange(of: String) action tried to update multiple
    /// times per frame" runtime warning names (Eric's
    /// console, Dec 8). Search still rebuilds the derived
    /// cache as before: derivedKey embeds filterSignature
    /// (with the text) and the programme-search epoch, so
    /// only the scroll reset no longer fires per keystroke.
    private var gridResetSignature: String {
        GuideFilterSignature.gridReset(
            country: settingsCountry, category: selectedCategory,
            favoritesOnly: favoritesOnly, onlyGuideData: onlyGuideData,
            adultVisible: adultVisible, hideUnplayable: hideUnplayable)
    }

    var body: some View {
        // The 60-second clock used to wrap the whole NavigationStack,
        // so every minute re-rendered the filter bar, the toolbar and
        // every derived list. It now wraps only the grid, which is
        // the only part that shows "minutes left".
        NavigationStack {
            VStack(spacing: 0) {
                loadStatusBar
                if livePlaylists.isEmpty {
                    ContentUnavailableView {
                        Label("No playlists yet", systemImage: "tv")
                    } description: {
                        Text("This app ships with no channels. Add a playlist in Settings to see its channels here.")
                    } actions: {
                        Text("Open the Settings tab to add one.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if isLoading, derivedVisibleChannels.isEmpty, loadError == nil {
                    // A load with nothing stored yet: the load
                    // bar above already carries the aggregate
                    // progress (source, stage, live count), so
                    // this area just names the stage — never a
                    // bare spinner standing in for the state.
                    VStack(spacing: 8) {
                        ProgressView()
                        Text(loadAggregate.loadingText ?? "Loading channels…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if derivedVisibleChannels.isEmpty {
                    ContentUnavailableView {
                        Label(emptyTitle, systemImage: "tv.slash")
                    } description: {
                        Text(emptyReason)
                    } actions: {
                        // No reset action here by design: the
                        // empty state names the active filters in
                        // its text (see emptyReason), and the
                        // controls behind them live where they
                        // live — category in the drawer, the
                        // toggles and the country in Settings.
                        // The ONE action it does carry is the
                        // missing-load Load, in the one state
                        // where a load — not a filter change — is
                        // the fix (see GuideEmptyState).
                        if loadError != nil {
                            Button("Try again") { Task { await refreshAll() } }
                        } else if emptyStateKind == .loadGuideData {
                            Button("Load guide data") { startMissingLoad() }
                        }
                    }
                } else {
                    if let guideExportMessage {
                        Text(guideExportMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    if let refreshMessage {
                        Text(refreshMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    TimelineView(.periodic(from: Date(), by: 60)) { timeline in
                        // EquatableView: the grid's body is only
                        // re-run when one of its compared inputs
                        // actually changes (see GuideGridView's
                        // Equatable conformance). Without the
                        // gate, every GuideView body pass — scroll
                        // position write-backs, singleton
                        // republications, keystrokes — re-ran the
                        // grid body and made SwiftUI diff the
                        // LazyVStack over the full channel array.
                        EquatableView(content: GuideGridView(
                            channels: derivedVisibleChannels,
                            channelsVersion: derivedVersion,
                            container: modelContext.container,
                            epgLoadingSlugs: epgLoadingSlugs,
                            vpnLockedSlugs: vpnLockedSlugs,
                            now: timeline.date,
                            topRowID: $topRowID,
                            resetRequest: gridResetRequest,
                            nowRequest: nowRequest,
                            favoriteKeys: favoriteKeys,
                            onToggleFavorite: { toggleFavorite($0) },
                            onSelect: { selectedChannel = $0 },
                            onRefresh: { await refreshAll() },
                            onLoadMore: { loadMoreGuidePage() },
                            miniPlayerCollapsed: $miniPlayerCollapsed
                        ))
                    }
                }
                miniPlayerSlot
            }
            .navigationTitle("Guide")
            .searchable(text: $searchText, prompt: "Search channels and programmes")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showingCategoryDrawer = true
                    } label: {
                        Label(selectedCategory ?? "Categories", systemImage: "line.3.horizontal.decrease")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Toggle("Favorites only", isOn: $favoritesOnly)
                        Toggle("Only guide data", isOn: $onlyGuideData)
                        Toggle("Show adult channels", isOn: $adultVisible)
                        Toggle("Hide channels with no playable source", isOn: $hideUnplayable)
                        Divider()
                        Button("Download guide as .m3u") { exportGuide() }
                    } label: {
                        Label("Guide options", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Now") { nowRequest += 1 }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                }
            }
            .overlay {
                categoryDrawerOverlay
            }
            .animation(.easeInOut(duration: 0.2), value: showingCategoryDrawer)
            .task {
                // Once per view lifetime, NOT on every tab
                // switch back: this .task re-runs on every
                // appearance, and the refreshEpoch bump below
                // forced a full rescan each time — a spinner
                // over already-loaded content on every return
                // to the Guide. The gate makes first appearance
                // run it and later appearances skip it (a
                // cancelled run doesn't mark, so it retries).
                guard launchGate.shouldLoad(forKey: "launch") else { return }
                // One-time projection backfill for rows stored
                // before the projection existed (batched, in a
                // task — never during first render), then a
                // rebuild so the paged fetches see the filled
                // values. A no-op fetch once every row is filled.
                // The SHARED entry point: the launch preload
                // runs this same backfill behind the profile
                // picker (see AppPreload), so this call joins
                // that run if it's still going, and finds the
                // rows already filled when it isn't.
                await PlaylistLoader.backfillChannelProjectionsShared(context: modelContext)
                refreshEpoch += 1
                if !Task.isCancelled { launchGate.markLoaded("launch") }
                // Launch does no heavy work: seeding the filters is
                // all that runs here. Missing channels / guides are
                // NOT auto-loaded at open any more (see
                // loadStatusBar): a playlist whose first load never
                // finished (lastFetchedAt still nil) used to restart
                // its full load — and its full XMLTV fetch — inside
                // this task on EVERY launch, so an app killed during
                // a 100k-entry load locked up again the moment it
                // reopened, and kept doing so forever. The Guide now
                // opens from the local cache and offers the load.
                seedDefaultFilters()
            }
            .task(id: derivedKey) {
                // Rebuild the cached derived lists only when the
                // data or the filters change — never per body
                // evaluation (see rebuildDerived). This is what
                // keeps the "Loading channels…" spinner animating
                // during a large first load: progress ticks and
                // ingest saves no longer re-run the whole filter
                // + grouping over every loaded channel.
                //
                // Debounced while a load is running: derivedKey
                // changes on every ingest save (channels.count)
                // and every EPG batch (refreshEpoch), so an
                // undebounced rebuild still ran the full filter +
                // grouping once per 5,000-row batch, over a
                // growing dataset — the main thread stayed at
                // 100% CPU for the whole load even with the cache.
                // While a refresh or an EPG load is in flight,
                // wait 2 seconds first: this task is cancelled and
                // restarted by the next key change, so rebuilds
                // happen at most about once per 2 seconds during
                // a load, channels still pop in as chunks land,
                // and the refreshEpoch bump when the load ends
                // (see runLoad / refreshAll) rebuilds once more
                // with the final data. A cancelled wait rebuilds
                // nothing.
                if refreshProgress != nil || isLoading || isEpgLoading {
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        return
                    }
                }
                await rebuildDerived()
            }
            .task(id: searchText) {
                // Programme-title search matches: one bounded
                // fetch per query change, only while searching
                // (see updateSearchProgrammeMatches).
                await updateSearchProgrammeMatches()
            }
            .onChange(of: gridResetSignature) { _, _ in
                gridResetRequest += 1
            }
            // No .onChange(of: livePlaylists) auto-load: a slug
            // change (a playlist added in Settings, a profile
            // switch) used to start the same full load + guide
            // fetch automatically. A never-loaded source now just
            // makes the offer appear (see loadStatusBar) — one
            // tap, and no heavy job ever starts unasked.
            .onChange(of: playerViewModel.isActive) { _, isActive in
                // A new session starts expanded: a bar that was
                // collapsed by scrolling the previous session must
                // not come back hidden.
                if isActive { miniPlayerCollapsed = false }
            }
            .sheet(item: $selectedChannel) { channel in
                ChannelDetailView(
                    channel: channel,
                    isFavorite: favoriteKeys.contains(channel.key),
                    nowPlaying: fetchCurrentProgramme(for: channel, now: Date()),
                    vpnOnly: playlists.first(where: { $0.slug == channel.playlistSlug })?.vpnOnly ?? false
                ) {
                    toggleFavorite(channel)
                }
            }
            .fullScreenCover(item: $reopenPlayerChannel) { channel in
                // Reopened from the mini-player: PlayerView's
                // .task sees the channel is already playing and
                // does not restart it.
                PlayerView(channel: channel)
            }
            .sheet(isPresented: $showingGuideExporter) {
                if let guideExportURL {
                    ActivityView(activityItems: [guideExportURL])
                }
            }
            .alert(
                "Download guide as .m3u",
                isPresented: Binding(
                    get: { guideExportAlert != nil },
                    set: { if !$0 { guideExportAlert = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(guideExportAlert ?? "")
            }
        }
    }

    /// The mini-player's fixed-height slot at the bottom of the
    /// Guide, above the tab bar. It only exists while a channel
    /// is playing; while it exists it is always 56pt tall, and
    /// the bar hides inside it on scroll down (opacity + slide,
    /// clipped) instead of by shrinking — so the list never jumps
    /// while scrolling. Appearing / disappearing when playback
    /// starts or stops is animated, so that shift is a slide,
    /// not a jump. Tapping the bar reopens the full player sheet
    /// for the channel that is playing.
    private var miniPlayerSlot: some View {
        Group {
            if playerViewModel.isActive, let title = playerViewModel.currentTitle {
                MiniPlayerView(
                    title: title,
                    isPlaying: playerViewModel.isPlaying,
                    isLoading: playerViewModel.isLoading,
                    onTogglePlayPause: { playerViewModel.togglePlayPause() },
                    onStop: { playerViewModel.stop() },
                    onOpenPlayer: {
                        reopenPlayerChannel = GuideCatalog.channel(
                            key: playerViewModel.currentKey, in: modelContext)
                    }
                )
                .frame(height: miniPlayerHeight)
                .opacity(miniPlayerCollapsed ? 0 : 1)
                .offset(y: miniPlayerCollapsed ? miniPlayerHeight : 0)
                .allowsHitTesting(!miniPlayerCollapsed)
                .clipped()
                .animation(.easeOut(duration: 0.2), value: miniPlayerCollapsed)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: playerViewModel.isActive)
    }

    private var emptyTitle: String {
        if loadError != nil { return "Couldn't load channels" }
        if emptyStateKind == .loadGuideData { return "Guide data hasn't loaded yet" }
        if hasActiveFilters { return "No channels match" }
        return "No channels to show"
    }

    private var emptyReason: String {
        if let loadError {
            return loadError
        }
        if emptyStateKind == .loadGuideData {
            // The actual situation, plainly: channels ARE
            // loaded — what's missing is the guide data the
            // "Only guide data" filter needs, so nothing can
            // pass it yet. The Load action below (and the offer
            // bar's) runs the missing load.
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

    /// The categories drawer: slides in from the leading edge
    /// over a dimmed scrim (tapping the scrim dismisses it). The
    /// categories and their counts are the stage-1 scan's counts
    /// (availableCategories — the same numbers the old chips
    /// showed; no new computation over full objects). Tapping a
    /// category applies it and closes the drawer; "All
    /// categories" clears it. Drawer state is view state only.
    @ViewBuilder
    private var categoryDrawerOverlay: some View {
        if showingCategoryDrawer {
            ZStack(alignment: .leading) {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .onTapGesture { showingCategoryDrawer = false }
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
                                if selectedCategory == nil {
                                    Image(systemName: "checkmark")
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
                                    if selectedCategory == category.name {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
                .frame(width: 280)
                .frame(maxHeight: .infinity)
                .background(Color(.systemBackground))
            }
            .transition(.move(edge: .leading))
        }
    }

    /// Apply a drawer pick (nil = All categories) and close.
    private func selectCategory(_ name: String?) {
        selectedCategory = name
        showingCategoryDrawer = false
    }

    // MARK: - Programme lookup

    /// The programme on right now for one channel, fetched
    /// directly — one tiny predicate fetch (this channel's
    /// normalised id, start <= now < end, limit 1) when the
    /// detail sheet opens, instead of a grouping of every
    /// programme in the window held by the whole Guide.
    private func fetchCurrentProgramme(for channel: GuideChannel, now: Date) -> EpgProgramme? {
        let channelId = EpgParser.normalizeChannelId(channel.tvgId)
        var descriptor = FetchDescriptor<EpgProgramme>(
            predicate: #Predicate { $0.channelId == channelId && $0.start <= now && $0.end > now },
            sortBy: [SortDescriptor(\.start)])
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first
    }

    /// Search-by-programme-title support: while a query is
    /// typed, run ONE bounded fetch — programmes in the same
    /// -2h/+14h window the old @Query used, title matching the
    /// query — and keep only the matching channels' normalised
    /// ids for rebuildDerived. Only the channelId property is
    /// fetched. Runs only from .task(id: searchText), debounced,
    /// and never at launch (the query starts empty). Title
    /// matching is localizedStandardContains (case- and
    /// diacritic-insensitive) where the old in-memory match was
    /// localizedCaseInsensitiveContains — the same results for
    /// plain title text.
    private func updateSearchProgrammeMatches() async {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            if !searchProgrammeChannelIds.isEmpty {
                searchProgrammeChannelIds = []
                searchProgrammesEpoch += 1
            }
            return
        }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
        } catch {
            return
        }
        let now = Date()
        let cutoff = now.addingTimeInterval(-2 * 3600)
        let horizon = now.addingTimeInterval(14 * 3600)
        // The fetch itself runs on a background context (see
        // GuideProgrammeWindow.searchMatchingChannelIds): it
        // used to run here, on the view's main context, once
        // per debounced keystroke. Same predicate, same
        // window, same channelId-only fetch — only the
        // executor changed; the results are values.
        let ids = await GuideProgrammeWindow.searchMatchingChannelIds(
            query: query, windowStart: cutoff, windowEnd: horizon,
            in: modelContext.container)
        if ids != searchProgrammeChannelIds {
            searchProgrammeChannelIds = ids
            searchProgrammesEpoch += 1
        }
    }

/// The Guide grid, as its own view — the performance fix that
/// matters most here.
///
/// The old layout kept the horizontal time offset and the drag
/// gesture state in GuideView itself, so every drag frame
/// re-ran GuideView's whole body: the visible-channel filter
/// over every loaded channel, the country/category counts, the
/// programme grouping, the filter bar — all of it, per frame.
/// Now the drag state lives here, inside the grid, and a drag
/// frame re-renders only this view. GuideView re-renders only
/// when its data or filters actually change, and the 60-second
/// clock ticks only this view too.
///
/// The grid is still ONE vertical scroll view — each row is its
/// channel cell plus its programme row — so the column and the
/// programmes scroll together by construction. Time scrolls
/// horizontally through one shared offset used by the ruler and
/// every row, so they can never drift apart.
/// Reference box for the grid's last scroll offset (see
/// GuideGridView.scrollOffsetBox): a class so that writing the
/// offset is not a view-state write and cannot invalidate the
/// grid's body.
/// (ScrollOffsetBox lives in MiniPlayerView.swift — it is
/// shared with OnDemandView's scroll handler, which has the
/// same per-tick write problem this box solves here.)

struct GuideGridView: View {
    let channels: [GuideChannel]
    /// Version of the channels array, bumped by GuideView in the
    /// same rebuildDerived pass that assigns a new array — the
    /// Equatable gate below compares this instead of 103k
    /// elements.
    let channelsVersion: Int
    /// The container the programme window fetch runs against
    /// (on its own background context — see
    /// GuideProgrammeWindow). Excluded from the Equatable
    /// comparison, like the closures: it is the app's one
    /// container for the grid's whole life.
    let container: ModelContainer
    /// Playlist slugs whose guide is still downloading.
    let epgLoadingSlugs: Set<String>
    /// Playlist slugs that are VPN-only with no VPN detected right
    /// now — their rows show a lock, so the row itself says why
    /// Play will be disabled.
    let vpnLockedSlugs: Set<String>
    let now: Date
    @Binding var topRowID: String?
    /// Bumped by the parent on every filter change: reset time.
    let resetRequest: Int
    /// Bumped by the parent when the user taps Now: scroll to now.
    let nowRequest: Int
    /// Keys of the favourited channels, and the toggle that adds /
    /// removes one — passed in from GuideView, which owns the
    /// Favorite query and the toggle, so the grid never reaches
    /// into the outer view's instance members.
    let favoriteKeys: Set<String>
    let onToggleFavorite: (GuideChannel) -> Void
    let onSelect: (GuideChannel) -> Void
    let onRefresh: () async -> Void
    /// Fetch the next page of channels (the parent owns the
    /// paging state; the grid only reports that its last row
    /// appeared). Excluded from the Equatable comparison, like
    /// the other closures.
    let onLoadMore: () -> Void
    /// Whether the mini-player in the parent Guide is collapsed
    /// (hidden) after a scroll down. Written from the grid's
    /// vertical scroll offset, so the bar hides while scrolling
    /// down and comes back on scroll up — without changing the
    /// slot's height (see MiniPlayerView).
    @Binding var miniPlayerCollapsed: Bool

    /// Last vertical scroll offset, for the collapse direction.
    /// Bookkeeping only — nothing renders from it — so it lives
    /// in a reference box held by @State, NOT in a @State value:
    /// as a plain @State CGFloat, every scroll offset change
    /// (every frame while scrolling, and every settling tick of
    /// scrollPosition at launch) wrote view state, re-ran this
    /// body, and re-diffed the full channel list — one feed of
    /// the perpetual update/render loop Instruments showed on
    /// the main thread (observer flushes + CA commits at frame
    /// rate, at rest, with no load running). Mutating a class
    /// property does not invalidate the view.
    @State private var scrollOffsetBox = ScrollOffsetBox()

    /// The grid's programme window: one background fetch per
    /// window signature, held as plain values the rows render
    /// from (see GuideProgrammeWindow.swift). Rows fetch
    /// nothing; scrolling cannot retrigger the fetch, because
    /// the signature is built only from inputs that already
    /// pass through this view's Equatable gate.
    @StateObject private var programmeStore = GuideProgrammeWindowStore()

    /// Horizontal offset of the programme grid in points. Starts
    /// one hour in, so now sits near the left edge.
    @State private var horizontalOffset: CGFloat = 180
    /// Live horizontal drag, added to horizontalOffset while a drag
    /// is in flight and folded in when it ends.
    @GestureState private var dragTranslation: CGFloat = 0
    /// Size of the Guide area, for the visible programme width.
    @State private var guideSize: CGSize = .zero

    private let rowHeight: CGFloat = 76
    private let rulerHeight: CGFloat = 36
    private let channelColumnWidth: CGFloat = 176
    private let dividerWidth: CGFloat = 1
    private let hourWidth: CGFloat = 180
    private let hoursShown = 12

    /// Window start: the start of the previous hour, so now sits one
    /// hour into the ruler and the Now button has somewhere to go.
    private func windowStart(now: Date) -> Date {
        let hourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        return Calendar.current.date(byAdding: .hour, value: -1, to: hourStart) ?? hourStart
    }

    private func hourLabel(for date: Date) -> String {
        SharedFormatters.hour.string(from: date)
    }

    /// Total width of the programme area (12 hours).
    private var totalGridWidth: CGFloat { CGFloat(hoursShown) * hourWidth }

    /// Width of the programme area actually visible on screen.
    private var programmeVisibleWidth: CGFloat {
        let width = guideSize.width > 0 ? guideSize.width : UIScreen.main.bounds.width
        return max(0, width - channelColumnWidth - dividerWidth)
    }

    private var maxHorizontalOffset: CGFloat {
        max(0, totalGridWidth - programmeVisibleWidth)
    }

    /// The grid's horizontal position: the settled offset plus any
    /// in-flight drag, clamped to the programme area.
    private var effectiveHorizontalOffset: CGFloat {
        min(max(horizontalOffset + dragTranslation, 0), maxHorizontalOffset)
    }

    private func clampHorizontalOffset(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), maxHorizontalOffset)
    }

    var body: some View {
        let start = windowStart(now: now)
        // The programme window fetch's identity: the loaded
        // channels' normalised ids, this window, the
        // EPG-loading set, and the catalog version. Every input
        // already passes through this view's Equatable gate, so
        // the .task(id:) below restarts exactly when the window
        // genuinely changes — a page appended, the hour rolling
        // over, an EPG load starting or finishing, a rebuild —
        // and never on scroll: rows joining or leaving the
        // viewport change none of these.
        let programmeSignature = GuideProgrammeWindowSignature(
            channelIds: channels.map { EpgParser.normalizeChannelId($0.tvgId) },
            windowStart: start,
            hoursShown: hoursShown,
            epgLoadingSlugs: epgLoadingSlugs,
            channelsVersion: channelsVersion)
        let nowX = CGFloat(now.timeIntervalSince(start)) / 3600 * hourWidth
        let offset = effectiveHorizontalOffset
        let rowWidth = channelColumnWidth + dividerWidth + programmeVisibleWidth
        let nowLineVisible = nowX - offset >= 0 && nowX - offset <= programmeVisibleWidth
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(channels) { channel in
                        HStack(spacing: 0) {
                            channelCell(channel)
                                .frame(width: channelColumnWidth)
                                .clipped()
                            // Programme viewport: the programme row is
                            // totalGridWidth wide and shifted left by the
                            // time offset, but it is drawn INSIDE this
                            // clipped viewport, whose left edge is the
                            // right edge of the channel column.
                            ZStack(alignment: .topLeading) {
                                programmeRow(channel, width: totalGridWidth, start: start)
                                    .offset(x: -offset)
                            }
                            .frame(width: programmeVisibleWidth, alignment: .topLeading)
                            .clipped()
                        }
                        .frame(width: rowWidth, alignment: .leading)
                        .clipped()
                        .onAppear {
                            // Infinite scroll at the data layer:
                            // the last loaded row appearing asks
                            // the parent for the next page.
                            if channel.key == channels.last?.key {
                                onLoadMore()
                            }
                        }
                    }
                } header: {
                    rulerHeader(start: start, offset: offset, width: rowWidth)
                }
            }
            .overlay(alignment: .topLeading) {
                // Now-line and column divider, drawn over the rows so
                // they travel with the one vertical scroll.
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: dividerWidth)
                        .frame(maxHeight: .infinity)
                        .offset(x: channelColumnWidth, y: rulerHeight)
                    Rectangle()
                        .fill(Color.red)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .offset(x: channelColumnWidth + dividerWidth + nowX - offset, y: rulerHeight)
                        .opacity(nowLineVisible ? 1 : 0)
                }
                .frame(width: rowWidth)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            }
        }
        .scrollPosition(id: $topRowID)
        .refreshable { await onRefresh() }
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, newOffset in
            var last = scrollOffsetBox.lastOffset
            MiniPlayerScrollCollapse.update(
                collapsed: $miniPlayerCollapsed,
                lastOffset: &last,
                offsetY: newOffset)
            scrollOffsetBox.lastOffset = last
        }
        .simultaneousGesture(horizontalDragGesture())
        .onGeometryChange(for: CGSize.self, of: \.size) { newSize in
            // Only a real width change is written. guideSize feeds
            // programmeVisibleWidth, which sets every row's width —
            // so writing it re-runs this body and re-lays-out the
            // grid, which is measured again, which reports again.
            // If the reported width oscillates by a fraction of a
            // point between the two layouts the state itself
            // produces (the zero-size fallback uses the screen
            // width; the measured width can sit a rounding step
            // away), write → layout → measure → write is a
            // self-sustaining cycle — the other feed of the
            // frame-rate observer-flush + CA-commit loop in the
            // Instruments profile. A sub-point width difference is
            // invisible (the fallback is the screen width, within
            // a point of the measured one), so it never needs the
            // write. Height is never read, so it never needs one
            // either.
            if abs(newSize.width - guideSize.width) > 1 {
                guideSize = newSize
            }
        }
        .onChange(of: resetRequest) { _, _ in
            withAnimation(.easeOut(duration: 0.3)) {
                horizontalOffset = hourWidth
            }
        }
        .onChange(of: nowRequest) { _, _ in
            scrollToNow()
        }
        .task(id: programmeSignature) {
            await programmeStore.loadIfNeeded(programmeSignature, in: container)
        }
    }

    /// The time ruler, pinned to the top while the grid scrolls
    /// vertically, and shifted by the same horizontal offset as the
    /// programme rows.
    private func rulerHeader(start: Date, offset: CGFloat, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: channelColumnWidth + dividerWidth)
            // Same clipped programme viewport as the rows: the hour
            // labels are shifted left by the time offset INSIDE this
            // viewport, so the first hour is hidden behind the channel
            // column instead of drawing over it.
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(0..<hoursShown, id: \.self) { hour in
                        let hourDate = Calendar.current.date(
                            byAdding: .hour, value: hour, to: start) ?? start
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hourLabel(for: hourDate))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Rectangle()
                                .fill(Color.secondary.opacity(0.4))
                                .frame(height: 1)
                        }
                        .frame(width: hourWidth, height: rulerHeight, alignment: .bottomLeading)
                    }
                }
                .frame(width: totalGridWidth, alignment: .leading)
                .offset(x: -offset)
            }
            .frame(width: programmeVisibleWidth, height: rulerHeight, alignment: .topLeading)
            .clipped()
        }
        .frame(width: width, height: rulerHeight, alignment: .leading)
        .clipped()
        .background(.background)
    }

    /// Horizontal time scroll: a drag on the grid moves the ruler and
    /// every programme row together. Only the horizontal component
    /// is taken here — the vertical component belongs to the
    /// ScrollView, which scrolls at the same time.
    private func horizontalDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragTranslation) { value, state, _ in
                // Only the horizontal component belongs to the time
                // scroll: a mostly-vertical drag is the user
                // scrolling the channel list, and it used to slide
                // the grid sideways at the same time.
                state = abs(value.translation.width) > abs(value.translation.height)
                    ? value.translation.width : 0
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                // Inertia: project from the release velocity, then settle.
                let projected = horizontalOffset + value.translation.width + value.velocity.width * 0.15
                withAnimation(.easeOut(duration: 0.3)) {
                    horizontalOffset = clampHorizontalOffset(projected)
                }
            }
    }

    /// Jump so now sits one hour in from the left edge.
    private func scrollToNow() {
        let nowX = CGFloat(Date().timeIntervalSince(windowStart(now: Date()))) / 3600 * hourWidth
        withAnimation(.easeOut(duration: 0.3)) {
            horizontalOffset = clampHorizontalOffset(nowX - hourWidth)
        }
    }

    private func channelCell(_ channel: GuideChannel) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Tapping the name/logo opens the channel details.
                Button { onSelect(channel) } label: {
                    HStack(spacing: 8) {
                        CachedPosterImage(
                            urlString: channel.logoURL,
                            width: 40, height: 40,
                            cornerRadius: 6,
                            placeholderSystemImage: "tv"
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channel.name)
                                .font(.body)
                                .fontWeight(.semibold)
                                .lineLimit(2)
                            Text(channel.categories.first ?? "Uncategorized")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        // VPN-only and no VPN detected: a lock, so the
                        // row itself says why Play will be disabled.
                        if vpnLockedSlugs.contains(channel.playlistSlug) {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 8)
                    .frame(height: rowHeight, alignment: .leading)
                }
                .buttonStyle(.plain)
                // Favourite star: its own button beside the row tap
                // area, so tapping it never opens the details.
                // Filled yellow when favourited, outline when not.
                // The row is 76pt tall, so a 36pt target fits with
                // room to spare and is easy to hit.
                Button {
                    onToggleFavorite(channel)
                } label: {
                    Image(systemName: favoriteKeys.contains(channel.key) ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(favoriteKeys.contains(channel.key) ? Color.yellow : Color.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(favoriteKeys.contains(channel.key)
                    ? "Remove \(channel.name) from Favorites"
                    : "Add \(channel.name) to Favorites")
                .padding(.trailing, 4)
            }
            Divider()
        }
    }

    private func programmeRow(_ channel: GuideChannel, width: CGFloat, start: Date) -> some View {
        VStack(spacing: 0) {
            Button { onSelect(channel) } label: {
                // The row renders the values the grid's one
                // window fetch loaded for this channel (see
                // GuideProgrammeWindow) — a dictionary lookup
                // here, no fetch in the row itself.
                ChannelProgrammeRow(
                    programmes: programmeStore.programmes(
                        for: EpgParser.normalizeChannelId(channel.tvgId)),
                    windowStart: start,
                    hoursShown: hoursShown,
                    hourWidth: hourWidth,
                    totalGridWidth: totalGridWidth,
                    rowHeight: rowHeight,
                    width: width,
                    now: now,
                    isEpgLoading: epgLoadingSlugs.contains(channel.playlistSlug)
                )
            }
            .buttonStyle(.plain)
            Divider()
        }
    }
}

/// One channel's programme row, rendered from the plain
/// values the grid's window fetch handed it (see
/// GuideProgrammeWindow.swift). It performs NO fetch of its
/// own: the per-row @Query it used to carry ran one scan of
/// the programme store (channelId is unindexed) per rendered
/// or recycled row, on the main context — the cost this
/// replaces.
///
/// The row's rendering is unchanged: real time-positioned
/// blocks — each programme sits at the horizontal position of
/// its start time and is as wide as its duration; the
/// programme on now is highlighted with its progress bar and
/// minutes left; no programmes in the window shows "Loading…"
/// while the guide is downloading, else "Unknown".
private struct ChannelProgrammeRow: View {
    let programmes: [GuideProgrammeValue]
    let windowStart: Date
    let hoursShown: Int
    let hourWidth: CGFloat
    let totalGridWidth: CGFloat
    let rowHeight: CGFloat
    let width: CGFloat
    let now: Date
    let isEpgLoading: Bool

    var body: some View {
        let display = GuideProgrammeRowDisplay.decide(
            programmesEmpty: programmes.isEmpty, isEpgLoading: isEpgLoading)
        if display != .blocks {
            HStack(spacing: 0) {
                Text(display.emptyLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
                Spacer(minLength: 0)
            }
            .frame(width: width, height: rowHeight, alignment: .leading)
            .background(Color.secondary.opacity(0.06))
        } else {
            ZStack(alignment: .topLeading) {
                ForEach(programmes) { programme in
                    let x = max(0, CGFloat(programme.start.timeIntervalSince(windowStart)) / 3600 * hourWidth)
                    let endX = min(
                        totalGridWidth,
                        CGFloat(programme.end.timeIntervalSince(windowStart)) / 3600 * hourWidth
                    )
                    programmeBlock(programme, width: max(36, endX - x))
                        .offset(x: x + 1)
                }
            }
            .frame(width: width, height: rowHeight, alignment: .topLeading)
        }
    }

    /// One programme block: title, and for the programme on now a
    /// progress bar and minutes left. Blocks are inset 1pt so
    /// neighbours read as separate programmes, not one smear.
    /// Short programmes get a compact block — title only — so a
    /// 30-minute show (90pt wide) isn't crammed with a minutes
    /// label and a start time it has no room for.
    private func programmeBlock(_ programme: GuideProgrammeValue, width: CGFloat) -> some View {
        let isCurrent = programme.start <= now && now < programme.end
        let compact = width < 144
        let showMinutes = width >= 225
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(programme.title)
                    .font(.body)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if isCurrent, showMinutes {
                    Text("\(programme.minutesLeft(from: now)) min")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.accentColor)
                }
            }
            if !compact {
                if isCurrent {
                    ProgressView(value: programme.progress(at: now))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                } else {
                    Text(SharedFormatters.hour.string(from: programme.start))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: max(36, width - 2), height: rowHeight - 4, alignment: .topLeading)
        .background(isCurrent ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

    /// The load-status surface, where the offer bar and the
    /// refresh progress bar used to sit as two separate views.
    /// One aggregate line over the per-source load state (see
    /// SourceLoadStatus — the loaders own that state; this view
    /// only reads snapshots):
    ///
    ///   - A load in flight: the aggregate line (the loading
    ///     source, its stage, the live count for that stage)
    ///     plus Cancel. Shown above the grid AND above the empty
    ///     state, so a load is never just a spinner.
    ///   - Nothing in flight but sources still needing a load
    ///     (or a failed load): the offer line with Load / Not
    ///     now, as the old offer bar behaved. Opening the app
    ///     never starts a load by itself — a 100k-entry first
    ///     load (plus its XMLTV guide) that was interrupted used
    ///     to restart inside the launch task on every open and
    ///     lock the app up before it could be used. The stored
    ///     channels — including a partial first load — are
    ///     already on screen; Load runs the tracked, cancellable
    ///     job, and the refresh diffs against the stored rows,
    ///     so a resumed load keeps what is already there.
    ///   - Everything up to date: nothing. No permanent chrome.
    ///
    /// Tapping the line expands the per-source list: each
    /// source's stage and counts, with its own Load / Retry when
    /// it needs one.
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
                            refreshTask?.cancel()
                            PlaylistLoader.cancelRefreshes(for: livePlaylists)
                        }
                        expandButton
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    if loadPanelExpanded { loadSourceList }
                }
                .background(Color(.secondarySystemBackground))
            } else if (aggregate.needsLoadCount > 0 || aggregate.failedCount > 0),
                      !missingLoadDismissed, !isLoading, !isEpgLoading {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text(aggregate.offerText)
                            .font(.subheadline)
                            .lineLimit(2)
                        Spacer()
                        Button(aggregate.failedCount > 0 ? "Retry" : "Load") {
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

    /// The expanded per-source list under the aggregate line:
    /// every enabled live source with its stage label (the
    /// shared wording — see SourceLoadPresentation) and its own
    /// Load / Retry when its snapshot says it needs one. Rows
    /// are reads of the same snapshots the aggregate derives
    /// from; tapping a button starts that source's load through
    /// the same entry point as the aggregate Load.
    private var loadSourceList: some View {
        VStack(spacing: 0) {
            Divider()
            ForEach(livePlaylists) { playlist in
                let snapshot = loadSnapshot(for: playlist)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                            .font(.subheadline)
                        Text(SourceLoadPresentation.label(for: snapshot, isVod: false))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if snapshot.needsLoad {
                        Button(snapshot.stage == .failed ? "Retry" : "Load") {
                            startLoad(for: [playlist])
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
    }

    /// One source's load snapshot: the playlist row's facts +
    /// the center's in-flight progress for its slug. A pure
    /// read — it never starts or changes a load.
    private func loadSnapshot(for playlist: UserPlaylist) -> SourceLoadSnapshot {
        SourceLoadState.snapshot(
            facts: SourceLoadFacts(playlist),
            progress: loadCenter.progress(for: playlist.slug))
    }

    /// The aggregate over every enabled live source, for the
    /// bar above the grid.
    private var loadAggregate: SourceLoadAggregate {
        SourceLoadAggregateBuilder.build(
            livePlaylists.map { (name: $0.name, snapshot: loadSnapshot(for: $0)) })
    }

    // MARK: - Loading

    /// THE missing-load entry point: channels first, then the
    /// guide — the tracked, cancellable job the load bar shows.
    /// Every Load / Retry button runs through here: the load
    /// bar's aggregate Load, its per-source Load / Retry (with a
    /// one-source target list), and the empty state's "Load
    /// guide data" in the state where the missing guide is why
    /// the Guide is empty (see GuideEmptyState). One flow, so
    /// they can never drift apart.
    private func startMissingLoad() {
        startLoad(for: livePlaylists)
    }

    /// Start the missing load for the given sources. A fresh
    /// attempt re-arms the offer (a previous "Not now" was for
    /// the previous state of the world).
    private func startLoad(for targets: [UserPlaylist]) {
        missingLoadDismissed = false
        Task { await runLoad(for: targets) }
    }

    /// The missing load itself, scoped to `targets`: any of
    /// them whose first channel load never finished (lastFetchedAt
    /// still nil — including one with channels already stored
    /// from an interrupted load: the refresh diffs against the
    /// stored rows, so resuming keeps them and only applies what
    /// changed, see PlaylistRefreshDiff), then any of them whose
    /// guide has never loaded. Called only from a Load / Retry
    /// tap — never automatically at launch. The channel phase
    /// runs as the tracked job, so the load bar's Cancel stops
    /// it (see refreshAll); a cancel records no error — the old
    /// rows stay and the offer returns — and skips the guide
    /// phase. Single-flight via isLoadingMissing: a second start
    /// while one runs is a no-op.
    private func runLoad(for targets: [UserPlaylist]) async {
        guard !isLoadingMissing else { return }
        isLoadingMissing = true
        defer { isLoadingMissing = false }
        let missing = targets.filter { $0.lastFetchedAt == nil }
        if !missing.isEmpty {
            // The full-screen loading state only when there is
            // nothing stored to show: a resumed load keeps the
            // stored channels on screen, with the load bar above
            // them, instead of blanking the Guide.
            isLoading = totalLiveChannels == 0
            refreshTask?.cancel()
            refreshGeneration += 1
            let generation = refreshGeneration
            let job = Task {
                for playlist in missing {
                    do {
                        _ = try await PlaylistLoader.refresh(playlist, context: modelContext)
                    } catch is CancellationError {
                        break
                    } catch {
                        playlist.lastFetchError = error.localizedDescription
                        loadError = error.localizedDescription
                        try? modelContext.save()
                    }
                }
            }
            refreshTask = job
            await job.value
            if generation == refreshGeneration { refreshTask = nil }
            isLoading = false
            // Rows may have been updated in place without any
            // count changing: rebuild the cached derived lists
            // (see refreshEpoch).
            refreshEpoch += 1
            // A cancelled channel load does not start a guide
            // download on top of it.
            guard !job.isCancelled else { return }
        }
        // Guide phase: EpgLoader.refreshMissing applies its own
        // missing test (guide URL present, never fetched) to the
        // same target list.
        if targets.contains(where: { !$0.epgURL.isEmpty && $0.epgLastFetchedAt == nil }) {
            isEpgLoading = true
            await EpgLoader.refreshMissing(targets, context: modelContext)
            isEpgLoading = false
            refreshEpoch += 1
        }
    }

    private func refreshAll() async {
        isLoading = true
        loadError = nil
        refreshMessage = nil
        defer { isLoading = false }
        // The playlist refresh runs as the tracked job: the
        // progress bar's Cancel button stops it (see cancelRefresh),
        // and a newer refresh joins the one still running instead
        // of starting — and cancelling — a second parse of the
        // same huge playlist (see runOncePerSlug). Cancelling the
        // view's job alone only stops waiting for the refresh;
        // the refresh itself keeps going in the background.
        refreshTask?.cancel()
        refreshGeneration += 1
        let generation = refreshGeneration
        let job = Task {
            _ = await PlaylistLoader.refreshAllReporting(livePlaylists, context: modelContext, onReport: { report in
                let line = "\(report.playlistName): \(report.summary)"
                refreshMessage = refreshMessage.map { $0 + " · " + line } ?? line
            })
        }
        refreshTask = job
        await job.value
        if generation == refreshGeneration { refreshTask = nil }
        // Rows may have been updated in place without any count
        // changing: rebuild the cached derived lists (see
        // refreshEpoch).
        refreshEpoch += 1
        if let failed = livePlaylists.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        }
        // A cancelled playlist refresh does not start a guide
        // download on top of it.
        guard !job.isCancelled else { return }
        // Pull-to-refresh also forces a fresh guide download.
        isEpgLoading = true
        defer { isEpgLoading = false }
        await EpgLoader.refreshAll(livePlaylists, context: modelContext, force: true)
        // An EPG load flips hasGuideData on rows without changing
        // any count: rebuild the cached derived lists (see
        // refreshEpoch).
        refreshEpoch += 1
    }

    // MARK: - Guide export

    /// Write the channels currently on screen as guide.m3u and
    /// open the share sheet for it (see GuideM3UExport.swift).
    /// The set is derivedVisibleChannels — enabled sources for the active
    /// profile, with every Guide filter in force — and the message
    /// says so plainly, including how many channels had no
    /// playable origin and were left out, and that no sign-in was
    /// written. An empty Guide exports nothing: a plain message
    /// instead of an empty file.
    private func exportGuide() {
        // The export covers the whole filtered set, as it did
        // when the Guide held every channel: materialise the
        // scan's full key list in chunks (see
        // GuideCatalog.fetchAll) rather than exporting only the
        // pages the grid has loaded so far. The key list is the
        // latest rebuild's, so an export tapped in the first
        // moments after a filter change — before that rebuild's
        // scan lands — sees the previous filter's list, exactly
        // as the grid does.
        let allMatching = GuideCatalog.fetchAll(keys: derivedKeys, in: modelContext)
        guard !allMatching.isEmpty else {
            let loaded = totalLiveChannels
            guideExportAlert = hasActiveFilters
                ? "Nothing to export — no channels match the current filters (\(loaded) channel\(loaded == 1 ? "" : "s") loaded)."
                : "Nothing to export — no channels are loaded yet. Add a playlist in Settings, or pull to refresh."
            return
        }
        let result = GuideM3UExporter.build(channels: allMatching)
        guard result.channelCount > 0 else {
            guideExportAlert = "Nothing to export — the \(allMatching.count) channel\(allMatching.count == 1 ? "" : "s") matching the current filters have no playable stream address."
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("guide.m3u")
        do {
            try result.text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            guideExportAlert = "Couldn't write the export file: \(error.localizedDescription)"
            return
        }
        guideExportURL = url
        var message = "Exported \(result.channelCount) channel\(result.channelCount == 1 ? "" : "s") to guide.m3u — the channels currently shown in the Guide, with the filters in force. Save it to Files or copy it to open it in another player."
        if result.skippedCount > 0 {
            message += " \(result.skippedCount) channel\(result.skippedCount == 1 ? "" : "s") on screen had no playable stream address and were left out."
        }
        if hasActiveFilters {
            message += " Filters in force: \(activeFilterDescriptions.joined(separator: ", "))."
        }
        message += " No sign-in was written — a channel that needs one will need it added again in the other player."
        guideExportMessage = message
        showingGuideExporter = true
    }

    // MARK: - Favorites

    private func toggleFavorite(_ channel: GuideChannel) {
        if let existing = favorites.first(where: { $0.key == channel.key }) {
            modelContext.delete(existing)
        } else {
            modelContext.insert(Favorite(
                key: channel.key,
                name: channel.name,
                tvgId: channel.tvgId,
                streamURL: channel.streamURL
            ))
        }
        try? modelContext.save()
    }
}

/// The grid's equality gate (used via EquatableView at the call
/// site): the body re-runs only when a compared input changes.
///
/// Why: GuideView's body re-evaluates for many reasons that have
/// nothing to do with the grid's content — the scroll view
/// writing the top-row id back into topRowID, the mini-player
/// collapse binding, singleton republications, search
/// keystrokes. Each such pass used to re-run this body too, and
/// SwiftUI then diffed the LazyVStack's ForEach over the full
/// channel array (~103k row identities) per pass. That diff —
/// not any single piece of work — is what kept the main thread
/// busy between the real updates in Eric's Instruments profile.
///
/// Compared: the channels VERSION (GuideView bumps it in the
/// same rebuildDerived pass that assigns a new array, and that
/// is the only writer of either — so equal versions guarantee
/// the same array, without an O(n) element comparison), the
/// clock (the TimelineView's minute tick must still re-render
/// progress/minutes), the two slug sets, the reset/now request
/// counters, and the favourite keys.
///
/// Deliberately NOT compared: the bindings and closures.
/// topRowID is write-through — the scroll view reports the top
/// row OUT through it, and GuideView's own writes to it happen
/// inside rebuildDerived, which always bumps the version in the
/// same pass, so the body re-runs and re-reads the binding then.
/// miniPlayerCollapsed is only written by the grid, never read
/// for its rendering. The closures call back into GuideView's
/// live state at tap time, and any favourites change refreshes
/// them via favoriteKeys above.
extension GuideView.GuideGridView: Equatable {
    static func == (lhs: GuideView.GuideGridView, rhs: GuideView.GuideGridView) -> Bool {
        lhs.channelsVersion == rhs.channelsVersion
            && lhs.now == rhs.now
            && lhs.epgLoadingSlugs == rhs.epgLoadingSlugs
            && lhs.vpnLockedSlugs == rhs.vpnLockedSlugs
            && lhs.resetRequest == rhs.resetRequest
            && lhs.nowRequest == rhs.nowRequest
            && lhs.favoriteKeys == rhs.favoriteKeys
    }
}


/// Channel details, with a Play button that opens the native player
/// (Checkpoint 3). The stream plays through the local proxy on the
/// device, with the headers the channel's playlist declared.
struct ChannelDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let channel: GuideChannel
    let isFavorite: Bool
    let nowPlaying: EpgProgramme?
    /// Whether this channel's playlist is VPN-only. The detail
    /// view doesn't fetch the playlist itself — the Guide passes
    /// it in, so the sheet stays a plain value view.
    let vpnOnly: Bool
    let onToggleFavorite: () -> Void

    @StateObject private var vpnMonitor = VpnMonitor.shared
    /// The shared live player, for the minimize behaviour below.
    @EnvironmentObject private var playerViewModel: PlayerViewModel
    @State private var showPlayer = false

    /// True when the playlist is VPN-only and no VPN is detected
    /// right now: Play is disabled and the reason is shown, instead
    /// of opening a player that would fail silently.
    private var isVpnLocked: Bool {
        vpnOnly && !vpnMonitor.isVpnDetected
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        CachedPosterImage(
                            urlString: channel.logoURL,
                            width: 56, height: 56,
                            cornerRadius: 8,
                            placeholderSystemImage: "tv"
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            Text(channel.name).font(.headline)
                            Text(channel.categories.joined(separator: " · "))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if !channel.country.isEmpty {
                                Text(channel.country.uppercased())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button {
                        showPlayer = true
                    } label: {
                        Label(isVpnLocked ? "Locked — VPN required" : "Play", systemImage: isVpnLocked ? "lock.fill" : "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(channel.origins.isEmpty || isVpnLocked)
                    if isVpnLocked {
                        Label(VpnMonitor.vpnRestrictedMessage, systemImage: "lock.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if vpnOnly {
                        Text("Restricted to VPN — a VPN is connected, so this channel can play.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if channel.origins.count > 1 {
                        Text("\(channel.origins.count) sources — the player tries them in order if one fails.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if channel.origins.isEmpty {
                        Text("This channel has no stream address saved.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Stream") {
                    Text(channel.streamURL)
                        .font(.caption)
                        .lineLimit(3)
                        .textSelection(.enabled)
                    if !channel.referer.isEmpty {
                        LabeledContent("Referer", value: channel.referer)
                    }
                    if !channel.userAgent.isEmpty {
                        LabeledContent("User-Agent", value: channel.userAgent)
                    }
                }
                Section {
                    Button {
                        onToggleFavorite()
                    } label: {
                        Label(
                            isFavorite ? "Remove from Favorites" : "Add to Favorites",
                            systemImage: isFavorite ? "star.fill" : "star"
                        )
                    }
                }
                if let nowPlaying {
                    Section("Now playing") {
                        Text(nowPlaying.title)
                            .font(.subheadline)
                        if !nowPlaying.desc.isEmpty {
                            Text(nowPlaying.desc)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text("\(nowPlaying.minutesLeft()) min left")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $showPlayer) {
                PlayerView(channel: channel)
            }
            .onChange(of: showPlayer) { _, isPresented in
                // Minimized while playing: the cover went away
                // but the session is still live, so the detail
                // sheet goes away too and the Guide list — with
                // its mini-player — is what the user lands on.
                // Stopped or failed: the session is over, so the
                // detail sheet stays, with Play to start again.
                if !isPresented, playerViewModel.isActive {
                    dismiss()
                }
            }
        }
    }
}

#Preview {
    GuideView()
        .environmentObject(PlayerViewModel())
        .environmentObject(VodPlayerViewModel())
        .environmentObject(AppPreload())
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ViewingProfile.self], inMemory: true)
}

#endif // os(iOS)
