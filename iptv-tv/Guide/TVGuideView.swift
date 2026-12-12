// TVGuideView.swift
//
// The Apple TV Guide tab — Checkpoint 8's list, moved
// onto the v2 layer at M10, rebuilt as the time-grid at
// M11b (docs/REBUILD.md B.7, the M11 slice plan).
//
// What M11b deleted: the @Query over ALL ChannelV2 and
// ALL ProgrammeV2 this view carried since v1 — every
// channel and programme in the store as live @Model
// objects, filtered and grouped in computed properties
// the body read. At sample scale (2,190 + 458 channels)
// it merely felt slow; at a real panel's scale it was
// the exact A.3 trace the rebuild exists to kill, and
// B.3/B.4 have no TV exemption.
//
// What it reads now is what the iPhone Guide reads:
// TVChannelListModel over GuideCatalogService (stage-1
// scan with counts as byproducts, stage-2 pages over
// the key list), programmes from GuideWindowStoreV2's
// one 12-hour window fetch keyed by the stored tvg key,
// load state from GuideLoadCenter's published progress
// and the runner, rebuilds keyed by the derivation's
// true inputs plus TVLoadSignals. The @Query here are
// user-scale only: playlists, profiles, favourites.
//
// The surface: header (count, load state, category menu
// with scan counts, favourites, hour steps, Now,
// Refresh), a now/next detail strip following the last
// focused channel, and TVGuideGridView's three visible
// hours, one focusable row per channel. Select plays
// through the root's presenter; hold Select favourites.
// No "Show everything" reset (Eric's Guide rule, B.4):
// the header stays on screen above an empty result, so
// the filter that emptied it is the control that
// un-empties it, and the empty state names the active
// filters in the shared wording.
//
// Deliberately not here: country and only-guide-data
// filters (no TV control until M11d — see
// TVGuideFilterLogic), programme descriptions (the
// shared window fetch carries title/start/end only, by
// design; a description would be a per-focus fetch or a
// much heavier window, and neither belongs in a grid
// slice), and search (its own tab, TVSearchView).
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

/// Which element the Siri Remote is focused on. The
/// focus engine moves between them spatially; this only
/// tracks it so the detail strip follows the focused
/// channel and initial focus can be claimed honestly.
enum TVGuideFocus: Hashable {
    case channel(String)
    case category
    case earlier
    case now
    case later
    case refresh
    case loadAction
}

/// The inputs both channel tabs (Guide, Search) derive
/// the same way, in one place so they cannot drift:
/// which playlists are on, and the signature a rebuild
/// keys on.
enum TVChannelSurface {
    /// Playlists feeding the Guide for the active
    /// profile: profiles share the playlists — a profile
    /// only decides which of them are switched on for it.
    static func livePlaylists(
        playlists: [PlaylistV2], profiles: [ViewingProfileV2]
    ) -> [PlaylistV2] {
        let profile = ProfileStoreV2.activeProfile(profiles: profiles)
        return playlists.filter {
            ProfileStoreV2.isPlaylistEnabled($0, profile: profile) && $0.kind.isLive
        }
    }

    /// What a derived list is built from. Cheap to
    /// compute; the expensive rebuild runs only when it
    /// changes, via .task(id:). Outputs of the rebuild
    /// are deliberately NOT in this key (A.3). Every real
    /// store change moves it through its own signal: the
    /// slug list, the favourites count, a load finishing,
    /// a playlist landing mid-load, a finished programme
    /// search (Search's epoch).
    static func derivedKey(
        signals: TVLoadSignals,
        searchProgrammesEpoch: Int = 0,
        category: String? = nil,
        searchText: String = "",
        favoritesOnly: Bool = false,
        adultVisible: Bool,
        defaultCountry: String = "",
        onlyGuideData: Bool = false,
        favoritesCount: Int,
        slugs: [String]
    ) -> String {
        let signature = GuideFilterSignatureV2.build(
            country: GuideSettingsCountryV2.filterValue(
                forDefaultCountry: defaultCountry),
            category: category, searchText: searchText,
            favoritesOnly: favoritesOnly, onlyGuideData: onlyGuideData,
            adultVisible: adultVisible, hideUnplayable: true)
        return "\(signals.refreshEpoch)|\(signals.loadProgressTick)|\(signals.guideTick)"
            + "|\(searchProgrammesEpoch)|\(signature)"
            + "|\(favoritesCount)|\(slugs.joined(separator: ","))"
    }

    /// Star or unstar one channel — the iPhone Guide's
    /// toggle, over the same FavoriteV2 rows. User-scale
    /// write on the view's context (B.3.3).
    static func toggleFavorite(
        _ row: ChannelRow, favorites: [FavoriteV2], context: ModelContext
    ) {
        // The one toggle, read fresh by composite key
        // (FavoritesProfileV2); the passed list stays in
        // the signature for the callers that already hold
        // it, and is never the truth a write trusts.
        _ = favorites
        FavoritesProfileV2.toggle(row, context: context)
    }
}

struct TVGuideView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query private var profiles: [ViewingProfileV2]
    @Query private var allFavorites: [FavoriteV2]
    /// This profile's stars (Dec 11, 2026): every read
    /// below - category, counts, star marks, toggles -
    /// is the current profile's list, never the table.
    private var favorites: [FavoriteV2] {
        allFavorites.filter { $0.profileId == HistoryProfileV2.currentId() }
    }
    @Query(sort: \RecentlyWatchedV2.watchedAt, order: .reverse) private var allRecentlyWatched: [RecentlyWatchedV2]
    @State private var recentlyViewedOnly = false
    @State private var showingCategories = false
    /// One invalidation signal (Dec 11, 2026, cleared in
    /// Settings and the Guide never noticed): when it
    /// moves, user-scale inputs are re-read fresh from
    /// the store, never trusted to an off-screen query.
    @ObservedObject private var invalidation = CatalogInvalidationV2.shared
    @State private var freshInputs: GuideUserInputsV2?
    @State private var sourcePickerData: ChannelPlayDataV2?
    @State private var showingSourcePicker = false
    @State private var sourcePickerName = ""
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var center: GuideLoadCenter
    @EnvironmentObject private var signals: TVLoadSignals
    @EnvironmentObject private var presenter: TVPlaybackPresenter

    /// The TV store, handed down by the root: services
    /// are built on it, never on the view's context.
    let container: ModelContainer

    @StateObject private var model: TVChannelListModel
    @StateObject private var windowStore = GuideWindowStoreV2()

    /// SESSION selection, not a synced default (Eric,
    /// Dec 11, 2026 00:24 EST: "on the TV it looks like
    /// I can't change away form favorites at all"). This
    /// was @AppStorage on a key iCloud toggle sync also
    /// reconciled every 90 seconds and on every defaults
    /// change, with the phone landing on Favorites too -
    /// a category pick was a write other machinery could
    /// answer. Now the landing default is read once when
    /// this view is made (after the gate chose) and once
    /// per profile switch below; a manual pick is @State
    /// nothing else can write, for the whole session.
    @State private var favoritesOnly =
        UserDefaults.standard.bool(forKey: AppSettingsKey.favoritesOnly)
    @AppStorage(AppSettingsKey.activeProfileId) private var activeProfileIdRaw: String = ""
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisibleSetting: Bool = false
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeProfileKind: String = "standard"
    /// Kids profiles never see adult categories, whatever
    /// the stored toggle says (ProfileKindV2).
    private var adultVisible: Bool {
        ProfileKindV2.effectiveAdultVisible(
            setting: adultVisibleSetting, kindRaw: activeProfileKind)
    }
    private var isKidsProfile: Bool { activeProfileKind == ProfileKindV2.kids.rawValue }
    /// Observed so a parent approval (KidsApprovalV2)
    /// moves this screen at once - the filters read these
    /// defaults, and the cache keys below carry them.
    @AppStorage(AppSettingsKey.kidsApprovedChannels) private var kidsApprovedChannelsRaw: String = "[]"
    @AppStorage(AppSettingsKey.kidsApprovedFilms) private var kidsApprovedFilmsRaw: String = "[]"
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData = false
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry = ""

    /// Owned by the root (Dec 10, 2026) so the Search tab
    /// knows which category you came from.
    @Binding var selectedCategory: String?
    @State private var hourOffset = TVGuideGridMath.defaultHourOffset
    @FocusState private var focus: TVGuideFocus?
    /// Key of the channel the detail strip shows. It
    /// follows the focused ROW only — focus on a header
    /// button must not move the strip (see
    /// TVGuideSelectionLogic).
    @State private var detailChannelKey: String?
    @State private var showingAddSource = false
    @State private var isSeedingSamples = false
    @State private var sampleSeedMessage: String?
    @State private var now = Date()

    init(container: ModelContainer, selectedCategory: Binding<String?>,
         model: TVChannelListModel? = nil) {
        self.container = container
        _selectedCategory = selectedCategory
        // The profile window's model when the root hands
        // one over: landing shows what it loaded.
        _model = StateObject(wrappedValue: model
            ?? TVChannelListModel(container: container))
    }

    // MARK: - Inputs as values

    private var livePlaylists: [PlaylistV2] {
        TVChannelSurface.livePlaylists(playlists: playlists, profiles: profiles)
    }

    private var favoriteKeys: Set<String> {
        freshInputs?.favoriteKeys ?? Set(favorites.map(\.contentKey))
    }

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
    /// Hold-Select removal (Eric, Dec 11, 2026): this
    /// profile's row only, tombstoned by the next recents
    /// sync, focus handed to the neighbour before the
    /// rebuild takes the row away - never nowhere.
    private func removeRecentRow(_ row: ChannelRow) {
        let landing = RecentlyViewedV2.focusAfterRemoval(
            keys: model.rows.map(\.key), removing: row.key)
        removeRecent(row.key)
        focus = landing.map { TVGuideFocus.channel($0) } ?? .category
        detailChannelKey = landing
    }
    private func clearRecents() {
        WatchHistoryV2.clearChannels(context: modelContext)
    }

    private var hiddenLiveCategories: [String: Set<String>] {
        if let freshInputs { return freshInputs.hiddenLive }
        return HiddenCategoriesV2.names(
            ProfileStoreV2.activeProfile(profiles: profiles)?.settings.hiddenCategories ?? [:],
            kind: .live)
    }

    private var derivedKey: String {
        // Typed parts (type-checker timeout class, Dec 11).
        let base: String = TVChannelSurface.derivedKey(
            signals: signals,
            category: favoritesOnly ? nil : selectedCategory,
            favoritesOnly: favoritesOnly,
            adultVisible: adultVisible,
            defaultCountry: defaultGuideCountry,
            onlyGuideData: onlyGuideData,
            favoritesCount: favorites.count,
            slugs: livePlaylists.map(\.slug))
        var parts: [String] = [base]
        parts.append("favs:" + FavoriteProfileV2.signature(favoriteKeys))
        parts.append("hidden:" + HiddenCategoriesV2.signature(hiddenLiveCategories))
        parts.append("kids:" + kidsApprovedChannelsRaw + kidsApprovedFilmsRaw)
        parts.append("recents:" + String(recentlyViewedOnly) + ":"
            + recentlyViewedKeys.joined(separator: ","))
        parts.append("epoch:" + String(invalidation.epoch))
        return parts.joined(separator: "|")
    }

    private var loadInFlight: Bool {
        runner.isLoading || runner.isLoadingMissing
            || !center.progressBySlug.isEmpty
    }

    /// Slugs whose guide is downloading right now, from
    /// the centre's published progress — the grid's
    /// Loading… rows and the window signature read this,
    /// so a guide load finishing refetches the window
    /// once and the programmes appear. (M10 could only
    /// say "a load is running somewhere"; the centre is
    /// injected since M11a.)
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

    /// VPN-only playlists with no VPN detected. On tvOS
    /// the stub VpnMonitor never detects one (see
    /// VpnMonitor.swift), so VPN-only sources stay locked
    /// on TV — the row and the strip say so instead of
    /// failing silently in the player.
    private var vpnLockedSlugs: Set<String> {
        guard !VpnMonitor.shared.isVpnDetected else { return [] }
        return Set(playlists.filter { $0.vpnOnly }.map(\.slug))
    }

    /// The aggregate load state over the enabled sources,
    /// in the shared wording.
    private var loadAggregate: SourceLoadAggregateV2 {
        SourceLoadAggregateBuilderV2.build(livePlaylists.map { playlist in
            (name: playlist.name,
             snapshot: SourceLoadStateV2.snapshot(
                facts: SourceLoadFactsV2(playlist),
                progress: center.progress(for: playlist.slug),
                interrupted: center.interrupted(for: playlist.slug)))
        })
    }

    private var windowStart: Date { GuideWindowMath.windowStart(for: now) }

    /// The window fetch's identity as scalars: the catalog
    /// version (which moves exactly when the rows do), the
    /// window, and the EPG-loading set. The full signature
    /// — with every loaded row's tvg key — is built inside
    /// the task, once per change, never in a body that
    /// re-runs on every focus move.
    private var windowKey: String {
        "\(model.channelsVersion)|\(Int(windowStart.timeIntervalSince1970))"
            + "|\(epgLoadingSlugs.sorted().joined(separator: ","))"
    }

    /// Typed, out of body (Dec 10, 2026 compile fix:
    /// the body mega-expression timed the type checker
    /// out at line 280 on Eric's Mac). Same identity,
    /// same values - only the expression is broken up.
    private var owedGuideKey: String {
        let owed: [String] = livePlaylists.filter(\.epgRefetchOwed).map(\.slug)
        let profile: String = ProfileStoreV2.activeProfileId ?? ""
        return owed.joined(separator: ",") + "|" + profile
    }

    private func rebuildGuide() async {
        guard !livePlaylists.isEmpty else { return }
        let filter = TVGuideFilterLogic.filter(
            slugs: livePlaylists.map(\.slug),
            category: favoritesOnly || recentlyViewedOnly ? nil : selectedCategory,
            favoritesOnly: favoritesOnly && !recentlyViewedOnly,
            favoriteKeys: Array(favoriteKeys),
            adultVisible: adultVisible,
            defaultCountry: defaultGuideCountry,
            onlyGuideData: onlyGuideData,
            hiddenCategories: hiddenLiveCategories,
            recentlyViewedOnly: recentlyViewedOnly,
            recentlyViewedKeys: recentlyViewedKeys,
            kidsRestriction: KidsRestrictionV2.active(profiles: profiles))
        let tick: Int = signals.loadProgressTick + signals.guideTick
        await model.rebuild(
            key: derivedKey, filter: filter,
            refreshEpoch: signals.refreshEpoch,
            loadProgressTick: tick, loadInFlight: loadInFlight)
        ensureFocus()
    }

    private func loadWindow() async {
        guard !model.rows.isEmpty else { return }
        let signature = GuideWindowSignatureV2(
            channelIds: model.rows.map(\.tvgKey),
            windowStart: windowStart,
            hoursShown: TVGuideGridMath.fetchedHours,
            epgLoadingSlugs: epgLoadingSlugs,
            channelsVersion: model.channelsVersion)
        await windowStore.loadIfNeeded(signature, service: model.catalog)
    }

    @ViewBuilder private var guideContent: some View {
        if livePlaylists.isEmpty, isKidsProfile {
            // Add source and samples are Settings doors,
            // and Settings is behind the parent PIN here
            // (Dec 11, 2026). A kid whose sources are all
            // off - a new source is its adder's alone now -
            // gets the approval door, not an add form.
            KidsEmptyApprovalViewV2()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if livePlaylists.isEmpty {
            TVEmptySourcesView(
                sourcesSwitchedOff: playlists.contains { $0.kind.isLive },
                isSeeding: isSeedingSamples,
                message: sampleSeedMessage,
                onAddSource: { showingAddSource = true },
                onLoadSamples: { loadSampleSources() },
                onLoadPluto: { loadPlutoSample() })
        } else {
            VStack(alignment: .leading, spacing: 8) {
                header
                if !model.hasLoadedOnce {
                    loadingState
                } else if model.rows.isEmpty {
                    emptyState
                } else {
                    detailStrip
                    guideGrid
                    footer
                }
            }
            .padding(.horizontal, 48)
        }
    }

    private var guideGrid: some View {
        TVGuideGridView(
            rows: model.rows,
            windowStore: windowStore,
            windowStart: windowStart,
            hourOffset: hourOffset,
            now: now,
            epgLoadingSlugs: epgLoadingSlugs,
            vpnLockedSlugs: vpnLockedSlugs,
            favoriteKeys: favoriteKeys,
            focus: $focus,
            onPlay: { presenter.play(channelKey: $0.key, name: $0.name) },
            onToggleFavorite: { toggleFavorite($0) },
            onPlayFrom: { row in
                sourcePickerData = nil
                sourcePickerName = row.name
                showingSourcePicker = true
                Task {
                    sourcePickerData = await presenter.playData(channelKey: row.key)
                }
            },
            recentKeys: Set(recentlyViewedKeys),
            onRemoveRecent: { removeRecentRow($0) },
            kidsProfiles: KidsApprovalV2.menuKids(
                profiles: profiles, activeIsKids: isKidsProfile),
            onRowAppeared: { model.rowAppeared($0) })
    }

    // MARK: - Body

    var body: some View {
        Group { guideContent }
        .fullScreenCover(isPresented: $showingSourcePicker) {
            OriginPickerV2(data: sourcePickerData,
                           channelName: sourcePickerName) { chosen in
                presenter.play(data: chosen)
            }
        }
        .fullScreenCover(isPresented: $showingCategories) {
            TVGuideCategoryView(
                categories: model.categories,
                favoritesCount: model.favoritesCount,
                recentsCount: model.recentlyViewedCount,
                recentsStored: freshInputs?.recentsStored ?? !recentRows.isEmpty,
                current: currentCategoryPick,
                categorySlugs: model.categorySlugs,
                activeIsKids: isKidsProfile,
                activeProfile: ProfileStoreV2.activeProfile(profiles: profiles),
                kids: isKidsProfile ? [] : (ProfileStoreV2.activeProfile(profiles: profiles)
                    .map { KidsParentV2.kids(of: $0, in: profiles) } ?? []),
                profiles: profiles,
                playlists: playlists,
                onPick: { applyCategoryPick($0) },
                onClearRecents: { clearRecents() },
                onHidden: { name in
                    // Hiding the standing pick lands on All
                    // categories; any other hide leaves the
                    // session selection exactly alone.
                    selectedCategory = CategoryActionsLogicV2
                        .selectionAfterHiding(
                            hidden: name, selected: selectedCategory)
                })
        }
        .onChange(of: invalidation.epoch) { _, _ in
            freshInputs = GuideUserInputsV2.read(context: modelContext)
        }
        .onChange(of: activeProfileIdRaw) { _, _ in
            freshInputs = GuideUserInputsV2.read(context: modelContext)
            // A new profile lands on its Favorites (or its
            // default), never the last profile's Recently
            // Viewed session state.
            recentlyViewedOnly = false
            favoritesOnly = UserDefaults.standard.bool(
                forKey: AppSettingsKey.favoritesOnly)
            if favoritesOnly { selectedCategory = nil }
        }
        .onChange(of: favoritesOnly) { _, value in
            // Write-through for Search's context and the
            // next preload only; the session state above
            // is the truth, and sync no longer carries it.
            UserDefaults.standard.set(value, forKey: AppSettingsKey.favoritesOnly)
        }
        .task(id: owedGuideKey) { await runner.fetchOwedGuides() }
        .task(id: derivedKey) { await rebuildGuide() }
        .task(id: windowKey) { await loadWindow() }
        .task {
            // Re-render now/next and the now line about
            // once a minute; the window rolls with the hour
            // through windowKey.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                now = Date()
            }
        }
        .onChange(of: focus) { _, newFocus in
            if case .channel(let key) = newFocus {
                detailChannelKey = key
            }
        }
        .onChange(of: model.channelsVersion) { _, _ in
            ensureFocus()
            ProfilePreloadLogV2.shared.noteFirstPaint(
                rows: model.rows.count, surface: "Guide")
        }
        .onAppear {
            // Back from Settings above all: what changed
            // there is read fresh, not remembered.
            freshInputs = GuideUserInputsV2.read(context: modelContext)
            ProfilePreloadLogV2.shared.noteFirstPaint(
                rows: model.rows.count, surface: "Guide")
            // Back from a player: focus re-lands on a row
            // if the cover took it with it (Dec 11, 2026).
            ensureFocus()
        }
        .sheet(isPresented: $showingAddSource) { TVAddSourceView() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 24) {
                Text("Guide")
                    .font(.system(size: 42, weight: .bold))
                    .lineLimit(1)
                // Who is watching (Dec 10, 2026): avatar and
                // name in the header, not focusable - switching
                // lives in Settings -> Profile on TV, where the
                // remote already goes.
                if let profile = ProfileStoreV2.activeProfile(profiles: profiles) {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle().fill(Color.accentColor.opacity(0.9))
                                .frame(width: 40, height: 40)
                            Text(String(profile.name.prefix(1)).uppercased())
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        Text(profile.settings.kind == .kids
                            ? "\(profile.name) (Kids)" : profile.name)
                            .font(.system(size: 24, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                Text("\(model.matchingCount) channels · \(livePlaylists.count) sources")
                    .font(.system(size: 24))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Spacer()
                // One status area (Dec 10, 2026): the
                // full-screen load view owns the counts while
                // it is up; the header repeats none of it.
                // Explicit size, bounded width - tvOS text
                // styles in a shared HStack are how header
                // lines collide.
                if let loading = loadAggregate.loadingText,
                   model.hasLoadedOnce, !model.rows.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(loading)
                            .font(.system(size: 22))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: 760, alignment: .trailing)
                    .clipped()
                } else if !loadAggregate.allUpToDate, loadAggregate.loadingText == nil {
                    Text(loadAggregate.offerText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(loadAggregate.interruptedCount > 0 ? "Resume"
                           : loadAggregate.failedCount > 0 ? "Retry" : "Load") {
                        runner.startLoad(
                            for: livePlaylists,
                            guideIsEmpty: model.total == 0)
                    }
                    .focused($focus, equals: .loadAction)
                }
            }
            HStack(spacing: 20) {
                categoryMenu
                // No Favorites pill (Dec 10, 2026): Favorites
                // is a pinned category in the menu beside this.
                Spacer()
                Button {
                    hourOffset = TVGuideGridMath.clampedHourOffset(hourOffset - 1)
                } label: {
                    Label("Earlier", systemImage: "chevron.left")
                }
                .disabled(!TVGuideGridMath.canStepEarlier(hourOffset))
                .focused($focus, equals: .earlier)
                Button("Now") {
                    now = Date()
                    hourOffset = TVGuideGridMath.defaultHourOffset
                }
                .focused($focus, equals: .now)
                Button {
                    hourOffset = TVGuideGridMath.clampedHourOffset(hourOffset + 1)
                } label: {
                    Label("Later", systemImage: "chevron.right")
                }
                .disabled(!TVGuideGridMath.canStepLater(hourOffset))
                .focused($focus, equals: .later)
                Button("Refresh") { runner.refreshAll(targets: livePlaylists) }
                    .disabled(runner.isLoading || runner.isLoadingMissing)
                    .focused($focus, equals: .refresh)
            }
            .focusSection()
        }
        .padding(.top, 8)
    }

    /// Categories are a real screen now (Dec 11, 2026,
    /// Eric: "pressing and holding the recently viewed
    /// doesn't let me clear it"). This was a Menu with a
    /// context menu stacked on the same control - the
    /// Menu consumes the press, its items cannot carry
    /// context menus, so the hold could never fire.
    /// TVGuideCategoryView's rows are plain focusable
    /// buttons, the shape a channel row's hold already
    /// proves on this remote.
    private var categoryMenu: some View {
        Button {
            showingCategories = true
        } label: {
            Label(recentlyViewedOnly ? "◷ Recently Viewed" : favoritesOnly ? "★ Favorites" : selectedCategory ?? "Categories",
                  systemImage: "line.3.horizontal.decrease")
                .lineLimit(1)
        }
        .focused($focus, equals: .category)
    }

    /// The standing session pick, as the category
    /// screen's value.
    private var currentCategoryPick: TVGuideCategoryPick {
        if recentlyViewedOnly { return .recentlyViewed }
        if favoritesOnly { return .favorites }
        return selectedCategory.map { .named($0) } ?? .all
    }

    /// Apply one category-screen pick to the session
    /// state - the only writer, so the 4fb3a8ba rule
    /// (a manual pick sticks for the session) holds.
    private func applyCategoryPick(_ value: TVGuideCategoryPick) {
        switch value {
        case .all:
            pick(category: nil)
        case .favorites:
            let state = GuideFavoritesCategoryV2.state(
                pickingFavorites: true, category: nil)
            selectedCategory = state.category
            favoritesOnly = state.favoritesOnly
            recentlyViewedOnly = false
        case .recentlyViewed:
            selectedCategory = nil
            favoritesOnly = false
            recentlyViewedOnly = true
        case .named(let name):
            pick(category: name)
        }
        focus = .category
    }

    /// One category pick, one state (Favorites included).
    private func pick(category: String?) {
        let state = GuideFavoritesCategoryV2.state(
            pickingFavorites: false, category: category)
        selectedCategory = state.category
        favoritesOnly = state.favoritesOnly
        recentlyViewedOnly = false
    }

    private var footer: some View {
        Text(model.categoriesHiddenByFilters > 0
            ? "Select plays · hold Select to favorite · \(model.categoriesHiddenByFilters) live categories not listed: " + model.categoriesHiddenByReason.sorted { $0.value > $1.value }.map { "\($0.value) by \($0.key)" }.joined(separator: " · ") + " — Settings lists every category."
            : "Select plays · hold Select to favorite · Earlier/Later steps the grid an hour. Sources are in Settings.")
            .font(.system(size: 19))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.vertical, 6)
    }

    // MARK: - Detail strip

    /// Now/next for the last focused channel, in a region
    /// that is really its own (Dec 10, 2026 — Eric's
    /// screenshot: the strip drawn through the ruler and
    /// the first row). The cause was arithmetic nobody had
    /// done: 132pt reserved for five lines of tvOS text
    /// styles — title plus title3 plus callouts is well
    /// past 200pt — and a frame does not clip, so the
    /// overflow painted over the grid below. Now explicit
    /// sizes (34/27/21/21 plus a possible VPN line, one
    /// line each, ~164pt worst case), 168pt reserved, clipped: the strip can
    /// neither overlap nor reflow, whatever focus lands on.
    private var detailStrip: some View {
        Group {
            if let row = TVGuideSelectionLogic.detailRow(
                rows: model.rows, detailKey: detailChannelKey) {
                let programmes = windowStore.programmes(for: row.tvgKey)
                let nowNext = TVNowNextLogic.nowNext(programmes: programmes, now: now)
                HStack(alignment: .top, spacing: 20) {
                    CachedPosterImage(
                        urlString: row.logoURL,
                        width: 128, height: 96,
                        placeholderSystemImage: "tv")
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 12) {
                            Text(row.name)
                                .font(.system(size: 34, weight: .bold))
                                .lineLimit(1)
                            if favoriteKeys.contains(row.key) {
                                Image(systemName: "star.fill")
                                    .foregroundStyle(.yellow)
                            }
                            if let playlist = playlists.first(
                                where: { $0.slug == row.playlistSlug }) {
                                Text(playlist.name)
                                    .font(.system(size: 21))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        if vpnLockedSlugs.contains(row.playlistSlug) {
                            Label(VpnMonitor.vpnRestrictedMessage,
                                  systemImage: "lock.fill")
                                .font(.system(size: 21))
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        }
                        if let current = nowNext.current {
                            Text("Now: \(current.title)")
                                .font(.system(size: 27, weight: .semibold))
                                .lineLimit(1)
                            HStack(spacing: 16) {
                                Text("\(TVTimeFormat.time.string(from: current.start)) – \(TVTimeFormat.time.string(from: current.end)) · \(current.minutesLeft(from: now)) min left")
                                    .font(.system(size: 21))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                ProgressView(value: current.progress(at: now))
                                    .frame(width: 320)
                            }
                        } else if programmes.isEmpty {
                            Text(epgLoadingSlugs.contains(row.playlistSlug)
                                ? "Guide data is loading…"
                                : "No guide data for this channel.")
                                .font(.system(size: 27))
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Nothing listed right now.")
                                .font(.system(size: 27))
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                        }
                        if let next = nowNext.next {
                            Text("Next: \(next.title) · \(TVTimeFormat.time.string(from: next.start))")
                                .font(.system(size: 21))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    // Visible, labelled, no gesture to know:
                    // the focused channel can be approved for
                    // a kid right here (hold Select on the row
                    // still works too).
                    kidsApprovalMenu(row)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 168, maxHeight: 168, alignment: .topLeading)
        .clipped()
    }

    /// The strip's visible half of the row hold menu's
    /// kids block: same builder, same adult block, and
    /// no Menu at all when the block would be empty
    /// (kids profile, no kids of this parent's, or an
    /// adult channel no kid has).
    @ViewBuilder
    private func kidsApprovalMenu(_ row: ChannelRow) -> some View {
        let kids = KidsApprovalV2.menuKids(
            profiles: profiles, activeIsKids: isKidsProfile)
        if KidsApprovalLogicV2.showsChannelKidsMenu(
            activeIsKids: isKidsProfile, kidsCount: kids.count,
            categoryKeys: row.categoryKeys,
            anyApproved: kids.contains {
                $0.settings.approvedChannelKeys.contains(row.key)
            }) {
            Menu {
                ChannelKidsMenuItemsV2(
                    key: row.key, categoryKeys: row.categoryKeys,
                    kids: kids, asSubmenu: false)
            } label: {
                Label("Kids approvals", systemImage: "figure.child")
            }
        }
    }

    // MARK: - States

    private var loadingState: some View {
        // Name, phase, live chunk counts, a bar when a
        // real fraction exists (M11d) — the shared view,
        // fed by the centre the runner reports into.
        SourceLoadProgressViewV2(aggregate: loadAggregate)
    }

    @ViewBuilder
    private var emptyState: some View {
        if loadInFlight, model.total == 0 {
            // Nothing stored and a load running: the load
            // IS the state, with its counts — not an empty
            // grid apologising while 103,000 entries land.
            SourceLoadProgressViewV2(aggregate: loadAggregate)
        } else {
            emptyGridState
        }
    }

    @ViewBuilder
    private var emptyGridState: some View {
        if isKidsProfile {
            // Not "No channels to show" over filter copy:
            // whose list is empty, where approval lives,
            // and the PIN-gated parent door right here
            // (Eric, Dec 10, 2026 21:33).
            KidsEmptyApprovalViewV2()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
        ContentUnavailableView {
            Label("No channels to show", systemImage: "tv.slash")
        } description: {
            Text(emptyReason)
        } actions: {
            Button("Refresh") { runner.refreshAll(targets: livePlaylists) }
                .buttonStyle(.borderedProminent)
                .disabled(runner.isLoading || runner.isLoadingMissing)
            Button("Add source") { showingAddSource = true }
        }
        .frame(maxHeight: .infinity)
        }
    }

    /// Why the grid is empty, plainly: a load error, a
    /// load still running, nothing stored yet, or the
    /// active filters by name (the shared wording). The
    /// header above holds the controls that change it.
    private var emptyReason: String {
        if recentlyViewedOnly {
            return RecentlyViewedV2.empty(
                stored: recentlyViewedKeys.count,
                present: model.recentsPresent,
                heldBack: model.recentsHeldBack,
                loading: !model.hasLoadedOnce)
        }
        if let favorites = GuideFavoritesCategoryV2.emptyMessage(
            favoritesSelected: favoritesOnly,
            storedFavorites: favorites.count,
            starHowTo: "Hold Select on any channel and choose Add favorite") {
            return favorites
        }
        if let loadError = runner.loadError { return loadError }
        if loadInFlight {
            return loadAggregate.loadingText ?? "Sources are loading…"
        }
        if model.total == 0 {
            return "The sources are added but no channels loaded yet."
        }
        if let guideSentence = GuideOnlyEmptyV2.sentence(
            onlyGuideData: onlyGuideData,
            blockedCount: model.guideDataBlockedCount,
            guideDataCount: model.guideDataCount,
            total: model.total,
            epgLoading: !epgLoadingSlugs.isEmpty,
            epgAbsent: livePlaylists.allSatisfy { $0.epgURL.isEmpty },
            epgNeverLoaded: !livePlaylists.filter { !$0.epgURL.isEmpty }.isEmpty
                && livePlaylists.filter { !$0.epgURL.isEmpty }
                    .allSatisfy { $0.epgLastFetchedAt == nil },
            epgError: livePlaylists.compactMap(\.epgLastFetchError).first) {
            return guideSentence
        }
        let filters = GuideActiveFilterText.descriptions(
            searchText: "",
            country: GuideSettingsCountryV2.filterValue(
                forDefaultCountry: defaultGuideCountry),
            category: favoritesOnly ? nil : selectedCategory,
            favoritesOnly: favoritesOnly,
            onlyGuideData: onlyGuideData,
            adultVisible: adultVisible,
            hasAdultChannels: model.hasAdultChannels,
            hideUnplayable: true,
            hasUnplayableChannels: model.hasUnplayableChannels)
        if filters.isEmpty {
            return "\(model.total) channels are loaded, but none can be shown."
        }
        return "No channel matches \(filters.joined(separator: ", ")). "
            + "The controls above and Settings → Guide & On Demand → Guide filters change that."
    }

    // MARK: - Actions

    /// Claim focus for the first row when nothing holds
    /// it, or when the focused row left the list (a
    /// filter change from the menu keeps focus in the
    /// header, and that focus is the user's — only a lost
    /// or absent focus is repaired).
    private func ensureFocus() {
        if TVGuideSelectionLogic.shouldClaimInitialFocus(
            focusIsNil: focus == nil, rowsEmpty: model.rows.isEmpty),
           let first = model.rows.first {
            focus = .channel(first.key)
            detailChannelKey = first.key
            return
        }
        if case .channel(let key) = focus,
           !model.rows.contains(where: { $0.key == key }),
           let first = model.rows.first {
            focus = .channel(first.key)
            detailChannelKey = first.key
        }
    }

    private func toggleFavorite(_ row: ChannelRow) {
        TVChannelSurface.toggleFavorite(
            row, favorites: favorites, context: modelContext)
    }

    /// The empty state's sample buttons, the iPhone
    /// Guide's pair exactly (Dec 10, 2026 parity):
    /// "Load sample sources" is the shared per-sample
    /// loadSamples() - Free-TV AND the Internet Archive
    /// feature films, whichever is missing - where the TV
    /// used to offer Free-TV alone and never inserted the
    /// Archive row from here; Pluto stays its own opt-in
    /// button, never part of the pair. The one TV-shaped
    /// difference is kept deliberately: the iPhone inserts
    /// and lets its load bar offer the first load, the TV
    /// starts that load through the runner at once,
    /// because the person holding the remote just asked
    /// for exactly this source. Same rows, same slugs,
    /// idempotent in the service, and the outcome is said
    /// on screen instead of discarded.
    private func loadSampleSources() {
        guard !isSeedingSamples else { return }
        isSeedingSamples = true
        let container = container
        Task {
            let result = await SampleSeedService(container: container).loadSamples()
            sampleSeedMessage = result.message
            isSeedingSamples = false
            guard result.livePlaylist != .failed else { return }
            ICloudSettingsSync.shared.pushSoon()
            startSampleLoad(slug: SampleSeedV2.livePlaylistSlug)
        }
    }

    private func loadPlutoSample() {
        guard !isSeedingSamples else { return }
        isSeedingSamples = true
        let container = container
        Task {
            let outcome = await SampleSeedService(container: container)
                .loadSample(.pluto)
            sampleSeedMessage = SampleSourceV2.pluto.message(for: outcome)
            isSeedingSamples = false
            guard outcome != .failed else { return }
            ICloudSettingsSync.shared.pushSoon()
            startSampleLoad(slug: SampleSeedV2.plutoPlaylistSlug)
        }
    }

    /// Load a just-inserted live sample through the runner
    /// exactly like an added source. There were no live
    /// sources a moment ago, so the full-screen loading
    /// state is the honest one while this lands.
    private func startSampleLoad(slug: String) {
        guard let playlist = (try? modelContext.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first
        else { return }
        runner.startLoad(for: [playlist], guideIsEmpty: true)
    }
}

// MARK: - Empty state (no sources)

/// The TV empty state, in the iPhone Guide's words and
/// with its buttons: Load sample sources (Free-TV + the
/// Internet Archive), Load Pluto TV sample, and a pointer
/// to the full 51-row list in Settings - plus Add source,
/// which the TV can offer right here. Focusable in every
/// state, the switched-off one included (the navigation
/// law: a screen with nothing to focus drops the remote
/// to the tab bar and Menu leaves the app).
private struct TVEmptySourcesView: View {
    let sourcesSwitchedOff: Bool
    let isSeeding: Bool
    let message: String?
    let onAddSource: () -> Void
    let onLoadSamples: () -> Void
    let onLoadPluto: () -> Void

    var body: some View {
        if sourcesSwitchedOff {
            ContentUnavailableView {
                Label("Live sources are switched off", systemImage: "tv.slash")
            } description: {
                Text("Your playlists and their channels are still stored — this profile has every live source switched off. Turn one on in Settings → Sources.")
            } actions: {
                Button("Add source", action: onAddSource)
            }
        } else {
            ContentUnavailableView {
                Label("No playlists yet", systemImage: "tv")
            } description: {
                Text("This app ships with no channels. Add a playlist, or load the free sample sources to get started.")
            } actions: {
                VStack(spacing: 16) {
                    Button("Load sample sources", action: onLoadSamples)
                        .buttonStyle(.borderedProminent)
                        .disabled(isSeeding)
                    Button("Load Pluto TV sample", action: onLoadPluto)
                        .disabled(isSeeding)
                    Button("Add source", action: onAddSource)
                    Text("The full sample list — \(SampleCatalogueV2.all.count) free sources — is in Settings → Sources → Sample sources.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if let message {
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
#endif // os(tvOS)
