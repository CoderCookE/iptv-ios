#if os(iOS)
// OnDemandViewV2.swift
//
// The v2 On Demand — Milestone 5 of the rebuild
// (docs/REBUILD.md B.7): v1's On Demand screen rebuilt
// on the M3 film catalog service, the M5 logic file
// (OnDemandViewLogicV2), and the B.4 view discipline.
// It is hosted from M5 on (ContentView shows this tab
// in place of v1's On Demand).
//
// The plumbing, and how it differs from v1's:
//
//   - The catalog is FilmRow VALUES paged in through
//     FilmCatalogService and held in @State — no @Query
//     over catalog tables, no @Model objects, nothing
//     derived in body (A.3). The rebuild runs from
//     .task(id:) on the catalog key; search runs from
//     .task(id:) on the full key and re-filters only
//     (the two-key split, OnDemandKeysV2).
//   - The first rebuild ADOPTS the launch preload's
//     warmed slice when the filter signature matches
//     (AppPreloadV2) and pages on from where it stopped;
//     on a mismatch it loads under its own filter — the
//     entry never lands on a page that still owes the
//     load the preload could have absorbed (A.5).
//   - Rails render from a RailFreezeV2, refrozen only
//     at the named boundaries: a catalog rebuild (an
//     appearance-gate reload, a load completion, a
//     dedupe completion — each moves the catalog key)
//     and pull-to-refresh. The A–Z grid and search read
//     the held rows live; Continue Watching reads the
//     resume rows live — v1's named exceptions (A.3.3).
//   - Missing sources are OFFERED, never auto-loaded
//     (A.5): the bar runs the shared GuideLoadRunner,
//     and a completed film load is followed by a dedupe
//     pass (the B.3 post-entry rule, applied to later
//     loads too), whose completion refreezes the rails.
//
// Deliberately NOT here, each with its milestone:
//   - Playback (M7): cards open the detail sheet,
//     which has no Play button yet, rather than a dead
//     one — the M4 channel detail set the same rule.
//
// M9e added the YouTube & Vimeo rail (live from the
// imported @Query, like Continue Watching) and taught
// Continue Watching's tap to route yt|… / vimeo|…
// resume keys to the imported player.
//
// M9d added the TMDB rails, and Dec 10, 2026 found
// them never on screen: the warm that filled them was
// cache-only and nothing ever populated the cache, and
// it ran at the end of a whole-catalog rebuild that
// every load tick restarted (the same restart collapsed
// the tab and jumped the scroll to All titles).
// Featured / Trending / the curated lists now load in
// their own task from the cache-first service, render
// at the top with an honest state when they cannot, and
// match the library by one indexed fetch; For you and
// Highest rated stay library rails, merged into the
// frozen set in place after a rebuild. Rebuilds run one
// at a time through OnDemandRebuildCoordinatorV2 —
// ticks coalesce, nothing on screen shrinks, only a
// filter change resets, deliberately, to the top.
// TMDB cards open TmdbTitleSheetV2, never a player.
//   - Archive / API On Demand sources are part of the
//     filter's source set, but LOADING them is not in
//     M5's B.7 line (the M2 ingest is playlist-shaped);
//     the missing-load bar covers playlist sources.
//     Flagged in the M5 report.

import Combine
import SwiftData
import SwiftUI

/// On Demand's v2 plumbing, owned by the shell view:
/// the catalog and related services, the load centre /
/// runner / dedupe the host shares between tabs (from
/// the preload holder when the host provides one), and
/// the load-finish epochs mirrored into @Published so
/// the content view's catalog key can key on them.
@MainActor
final class OnDemandServicesV2: ObservableObject {
    let container: ModelContainer
    let catalog: FilmCatalogService
    /// The TMDB rails' library-match reads, on their own
    /// actor instance (Dec 10, 2026): one indexed title
    /// fetch must not queue behind a 10,000-row catalog
    /// page, the same reason global search holds its own.
    let matchCatalog: FilmCatalogService
    let related: RelatedFilmsService
    let series: SeriesGroupingService
    /// The TMDB service for this tab's surfaces (M9):
    /// the film detail's Where to watch / TMDB sections
    /// and the TMDB rails read through it. Its own
    /// instance over the shared container, the M9a
    /// shape — cache rows are shared through the store.
    let tmdb: TmdbServiceV2
    /// The enrichment service (M9): the boundary warm
    /// that fills the TMDB rails is run on it. The
    /// preload holder's instance when the host provides
    /// one (the same service the post-entry sequence
    /// runs), else this tab's own.
    let enrichment: EnrichmentService
    /// The playback service the imported-video player
    /// reads/writes resume through (M9e): the centre's
    /// own when the host provided one, else this tab's.
    let importedPlaybackService: PlaybackService
    let center: GuideLoadCenter
    let runner: GuideLoadRunner
    let dedupe: DedupeService
    let dedupeCompletion: FilmDedupeCompletionV2
    let preload: AppPreloadV2?
    /// The host's playback centre (M7), when it
    /// provided one: the film detail's Play / Resume /
    /// per-source play and this tab's mini-player slot
    /// run on it. @Published and synced by the shell:
    /// the host builds the centre in its own task, which
    /// can land after this holder is built — the shell
    /// copies the centre in when it arrives, and the
    /// publish re-renders the slot (see OnDemandViewV2).
    @Published var playback: PlaybackCenterV2?

    /// Bumped when a load flow finishes (mirrors the
    /// shared load events when a preload holder exists).
    @Published var refreshEpoch = 0
    /// Bumped as each playlist inside a flow lands.
    @Published var loadTick = 0

    private var cancellables: Set<AnyCancellable> = []

    init(container: ModelContainer, preload: AppPreloadV2?, playback: PlaybackCenterV2? = nil) {
        self.preload = preload
        self.container = container
        self.playback = playback
        catalog = FilmCatalogService(container: container)
        matchCatalog = FilmCatalogService(container: container)
        related = RelatedFilmsService(container: container)
        series = SeriesGroupingService(container: container)
        tmdb = TmdbServiceV2(container: container)
        enrichment = preload?.enrichmentService ?? EnrichmentService(container: container)
        importedPlaybackService = playback?.service ?? PlaybackService(container: container)
        if let preload {
            center = preload.loadCenter
            runner = preload.loadRunner
            dedupe = preload.dedupeService
            dedupeCompletion = preload.dedupeCompletion
            preload.loadEvents.$finished
                .sink { [weak self] in self?.refreshEpoch = $0 }
                .store(in: &cancellables)
            preload.loadEvents.$playlistLoaded
                .sink { [weak self] in self?.loadTick = $0 }
                .store(in: &cancellables)
        } else {
            let center = GuideLoadCenter()
            self.center = center
            runner = GuideLoadRunner(container: container, center: center)
            dedupe = DedupeService(container: container)
            dedupeCompletion = .shared
            runner.onLoadsFinished = { [weak self] in
                self?.refreshEpoch += 1
            }
            runner.onPlaylistLoaded = { [weak self] _ in
                self?.loadTick += 1
            }
        }
    }
}

/// The shell: builds the services from the injected
/// container on first appearance, then hands over to
/// the content view. The host passes the preload holder
/// (entry wiring, M5) so the first rebuild can adopt
/// the warmed slice and share the load plumbing.
struct OnDemandViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @State private var services: OnDemandServicesV2?

    var preload: AppPreloadV2? = nil
    /// The host's playback centre (M7) — see
    /// OnDemandServicesV2.playback.
    var playback: PlaybackCenterV2? = nil

    var body: some View {
        Group {
            if let services {
                OnDemandContentViewV2(services: services)
            } else {
                ProgressView()
            }
        }
        .task {
            if services == nil {
                services = OnDemandServicesV2(
                    container: modelContext.container, preload: preload,
                    playback: playback)
            }
        }
        .onChange(of: playback == nil) { _, _ in
            // The host's centre can arrive after this
            // holder was built (both are task-built);
            // copy it in when it lands so the detail's
            // Play buttons and the mini-player slot see
            // it. Fires once, when the nil-ness flips.
            services?.playback = playback
        }
    }
}

struct OnDemandContentViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @Query(sort: \ResumePositionV2.updatedAt, order: .reverse)
    private var resumeRows: [ResumePositionV2]
    @Query(sort: \ImportedVideoV2.importedAt, order: .reverse)
    private var importedVideos: [ImportedVideoV2]
    @Query(sort: \FavoriteV2.createdAt) private var allFavorites: [FavoriteV2]
    /// This profile's stars (Dec 11, 2026): every read
    /// below - category, counts, star marks, toggles -
    /// is the current profile's list, never the table.
    private var favorites: [FavoriteV2] {
        allFavorites.filter { $0.profileId == HistoryProfileV2.currentId() }
    }

    @ObservedObject var services: OnDemandServicesV2
    @ObservedObject var runner: GuideLoadRunner
    @ObservedObject var dedupeCompletion: FilmDedupeCompletionV2
    /// The global search (Dec 10, 2026): its own guide
    /// service (held across queries) and per-kind film
    /// services, so no section queues behind this tab's
    /// catalog rebuild.
    @StateObject private var searchModel: GlobalSearchModelV2

    init(services: OnDemandServicesV2) {
        self.services = services
        self._runner = ObservedObject(wrappedValue: services.runner)
        self._dedupeCompletion = ObservedObject(wrappedValue: services.dedupeCompletion)
        _searchModel = StateObject(wrappedValue: GlobalSearchModelV2(
            container: services.container))
    }

    @AppStorage(AppSettingsKey.moviesOrTV) private var moviesOrTV: String = "movies"
    @AppStorage(AppSettingsKey.localOnly) private var localOnly: Bool = false
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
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
    @AppStorage(AppSettingsKey.kidsHiddenFilms) private var kidsHiddenFilmsRaw: String = "[]"
    @AppStorage(AppSettingsKey.kidsMovieCeiling) private var kidsMovieCeilingRaw: String = ""
    @AppStorage(AppSettingsKey.kidsTVCeiling) private var kidsTVCeilingRaw: String = ""
    @State private var kidsHistoryAllowed: Set<String> = []
    @AppStorage(AppSettingsKey.activeProfileId) private var activeProfileIdRaw: String = ""
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails: Bool = true
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails: Bool = true
    @AppStorage(AppSettingsKey.showNewlyAdded) private var showNewlyAdded: Bool = true
    @AppStorage(AppSettingsKey.showContinueWatching) private var showContinueWatching: Bool = true
    @AppStorage(AppSettingsKey.showFeatured) private var showFeatured: Bool = true
    @AppStorage(AppSettingsKey.showTrending) private var showTrending: Bool = true
    @AppStorage(AppSettingsKey.showSuggestions) private var showSuggestions: Bool = true
    @AppStorage(AppSettingsKey.showHighestRated) private var showHighestRated: Bool = true
    @AppStorage(AppSettingsKey.showImportedVideos) private var showImportedVideos: Bool = true
    @AppStorage(AppSettingsKey.hiddenGenreRails) private var hiddenGenreRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenDecadeRails) private var hiddenDecadeRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenCuratedRails) private var hiddenCuratedRailsRaw: String = ""

    @State private var searchText: String = ""
    /// The held catalog: FilmRow values in the service's
    /// title order, paged in by rebuildCatalog.
    @State private var heldRows: [FilmRow] = []
    @State private var toggleHiddenCount = 0
    /// The catalog key whose rebuild last reached the
    /// end of the store (Dec 10 cold launch). The empty
    /// state keys on THIS, not on a bare loaded flag:
    /// an empty grid whose current key has not finished
    /// is loading, however many films are stored — the
    /// old flag was written and never read, and a cold
    /// launch read "No titles match your filters" over
    /// 1.17M stored films.
    @State private var loadedCatalogKey: String?
    /// Titles published so far while a large catalog is
    /// still paging in (nil at rest) — browsable first,
    /// honest about the rest.
    @State private var catalogPagingCount: Int?
    /// Bounded-window paging (OnDemandWindowV2): where
    /// the held window starts in the service's raw
    /// offsets, where the next page resumes, and the
    /// starts Back can return to. Nothing here grows
    /// with the catalog.
    @State private var catalogFilter: FilmLoadFilterV2?
    @State private var catalogWindowStart = 0
    @State private var catalogNextOffset = 0
    @State private var catalogHasMore = false
    @State private var catalogIsPaging = false
    @State private var catalogPreviousStarts: [Int] = []
    @State private var catalogTotalCount: Int?
    @State private var railScanInFlight = false
    @State private var pendingRailScanFilter: FilmLoadFilterV2?
    /// The frozen rails (see the file header).
    @State private var railsFreeze = RailFreezeV2<OnDemandRailsV2>()
    /// The catalog key the last rebuild ran for. Only a
    /// filter change invalidates the freeze (Dec 10,
    /// 2026): a tick invalidating it was the collapse.
    @State private var frozenForKey = ""
    @State private var rebuildGate = AppearanceGateV2()
    @State private var didAdoptPreload = false
    /// First paints by catalog key (see
    /// OnDemandFirstPaintV2): a Movies/TV swap back to
    /// an unchanged catalog paints from here at once.
    @State private var firstPaintCache = OnDemandFirstPaintCacheV2()
    /// The filter the held rows belong to. A filter
    /// change (the Movies/TV swap above all) clears them
    /// before the new first slice: the old mode's grid
    /// standing under the new mode's title until a page
    /// returned was half of "very slow to swap" — it
    /// read as a frozen screen, and it was the wrong
    /// catalog besides. An epoch-only change (a refresh
    /// landing) keeps the rows browsable while it
    /// re-reads, as before.
    @State private var heldFilterSignature: String?
    /// Playlists with titles stored that this filter
    /// excludes (see OnDemandHiddenSourceV2), checked
    /// by indexed count whenever the playlist set, a
    /// kind, an enablement or the profile moves.
    @State private var hiddenStoredSources: [OnDemandHiddenSourceV2] = []
    @State private var selectedFilm: FilmRow?
    /// A channel picked from global search.
    @State private var selectedChannel: ChannelRow?
    /// The TMDB sheet's request (M9d): the tapped TMDB
    /// title plus the library row it matched, resolved
    /// at tap time through the boundary-built index.
    @State private var tmdbSheet: TmdbSheetRequestV2?
    /// The imported video whose player sheet is open
    /// (M9e) — from the YouTube & Vimeo rail or from a
    /// Continue Watching entry with an imported key.
    @State private var playingImportedVideo: ImportedVideoValueV2?
    /// The library index for TMDB matching (M9d), built
    /// from the held rows at each rebuild boundary —
    /// rendering a TMDB card is a dictionary lookup,
    /// never a catalog scan.
    @State private var libraryIndex: [String: [FilmRow]] = [:]
    /// The mini-player's collapse state (M7) — see
    /// GuideViewV2's note; the slot reads it, the
    /// expand-on-new-session rule writes it.
    @State private var miniPlayerCollapsed = false
    @State private var missingLoadDismissed = false
    /// The Load sample sources button's answer (the
    /// per-sample result's one line), shown at the top
    /// of the tab so it stays visible after the
    /// no-sources state it was tapped in is replaced.
    @State private var sampleSeedMessage: String?
    @State private var isSeedingSamples = false
    /// The load-finish epoch the post-load dedupe last
    /// ran for (one dedupe per finished film load).
    @State private var dedupedForEpoch = 0
    /// The TMDB rails (Dec 10, 2026): their own state and
    /// task, depending on the mode, the key and the
    /// filter — never on the catalog rebuild, its ticks
    /// or enrichment. See OnDemandTmdbRailsV2.
    @State private var tmdbRails = OnDemandTmdbRailsV2()
    @ObservedObject private var railsCenter = TmdbRailsCenterV2.shared
    /// Library rows the rails matched, by the match
    /// index's key — one indexed fetch per rails load.
    /// The whole-catalog index below still answers for
    /// case/decoration variants once a rebuild completes.
    @State private var tmdbMatchIndex: [String: [FilmRow]] = [:]
    /// Whether the rails' library-match read has answered
    /// for the lists on screen. Hide-unplayable needs the
    /// distinction: "still checking" is not "none of these
    /// are yours" (TmdbRailVisibilityV2).
    @State private var tmdbMatchesLoaded = false
    /// One catalog rebuild at a time; background ticks
    /// coalesce into one follow-up instead of cancelling
    /// the paging and collapsing the screen (Dec 10,
    /// 2026 — see OnDemandRebuildCoordinatorV2). The
    /// rebuild runs in a task this view owns, because
    /// .task(id:) cancels its work on every key change,
    /// which was the bug.
    @State private var rebuildCoordinator = OnDemandRebuildCoordinatorV2()
    @State private var rebuildTask: Task<Void, Never>?
    /// A same-filter re-read is paging in behind rows
    /// already on screen (said in the grid header; the
    /// rows and the scroll stay exactly where they are).
    @State private var catalogUpdating = false
    @ObservedObject private var seriesGrouping = SeriesGroupingCenterV2.shared
    /// The one invalidation signal (CatalogInvalidationV2):
    /// the Guides have observed it since Dec 11, 2026 -
    /// On Demand never did, and that is the kids-fence
    /// bug. A profile switch posts .iptvProfilesChanged,
    /// which bumps this epoch; without it in the catalog
    /// key below, an off-screen tab's key - built from
    /// @AppStorage mirrors - could stay at the PREVIOUS
    /// profile's value indefinitely, and the parent's
    /// held rows, frozen rails and first-paint cache kept
    /// serving inside the kid's session. Paige's row said
    /// 2 titles approved the whole time.
    @ObservedObject private var invalidation = CatalogInvalidationV2.shared

    // MARK: Inputs as values

    private var activeProfile: ViewingProfileV2? {
        GuideProfileSelection.activeProfile(
            profiles: profiles,
            activeId: activeProfileIdRaw.isEmpty ? nil : activeProfileIdRaw)
    }

    /// Playlists feeding On Demand for the active
    /// profile (enabled, film-carrying kinds).
    private var vodPlaylists: [PlaylistV2] {
        let profile = activeProfile
        return playlists.filter {
            GuideProfileSelection.isPlaylistEnabled($0, profile: profile) && $0.kind.isVod
        }
    }

    /// The current filter as a catalog value — the same
    /// construction V2PreloadBuilder uses, so the warmed
    /// signature can match it.
    private var filmFilter: FilmLoadFilterV2 {
        let settings = GuideProfileSelection.settings(of: activeProfile)
        var sourceIds = Set(vodPlaylists.map(\.slug))
        sourceIds.formUnion(archiveSources
            .filter { ProfileStoreV2.isSourceEnabled($0, profile: activeProfile) }
            .map(\.id))
        var filter = FilmLoadFilterV2(
            sourceIds: sourceIds, mode: moviesOrTV, localOnly: localOnly,
            hideWebmOnly: hideWebmOnly, hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            hiddenCategories: HiddenCategoriesV2.names(
                settings.hiddenCategories, kind: .vod))
        // From the active profile's row, never the
        // defaults snapshot the memberwise default would
        // capture (see CatalogInvalidationV2's header for
        // why mirrors cannot be trusted off screen).
        filter.kidsRestriction = KidsRestrictionV2.from(settings: settings)
        return filter
    }

    /// What the catalog rebuild keys on: the filter, the
    /// source set, and every store-change signal that
    /// reaches this tab — a load finishing, a playlist
    /// landing mid-load, a dedupe pass that changed the
    /// store. The search text is NOT in it (the two-key
    /// split).
    private var catalogKey: String {
        var parts: [String] = []
        parts.append(OnDemandKeysV2(filter: filmFilter, searchText: "").catalog)
        parts.append(String(services.refreshEpoch))
        parts.append(String(services.loadTick))
        parts.append(String(dedupeCompletion.changedPasses))
        let stamps: [String] = vodPlaylists.map { playlist in
            let stamp: Double = playlist.lastFetchedAt?.timeIntervalSince1970 ?? 0
            return playlist.slug + "@" + String(stamp)
        }
        parts.append(stamps.joined(separator: ","))
        parts.append("kids:" + kidsApprovedChannelsRaw + kidsApprovedFilmsRaw + kidsHiddenFilmsRaw + kidsMovieCeilingRaw + kidsTVCeilingRaw)
        // A profile switch ALWAYS rebuilds, even before
        // any mirror republishes: the active id read
        // directly, plus the invalidation epoch every
        // profiles-changed note bumps.
        parts.append("profile:" + (ProfileStoreV2.activeProfileId ?? ""))
        parts.append("epoch:" + String(invalidation.epoch))
        return parts.joined(separator: "|")
    }


    private var hiddenGenreRails: Set<String> { HiddenRailSet.decode(hiddenGenreRailsRaw) }
    private var hiddenDecadeRails: Set<String> { HiddenRailSet.decode(hiddenDecadeRailsRaw) }
    private var hiddenCuratedRails: Set<String> { HiddenRailSet.decode(hiddenCuratedRailsRaw) }

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    /// Vod playlists whose first load never finished, or
    /// whose load was interrupted (Dec 10: a stamped
    /// playlist partial under its old stamp got no offer
    /// anywhere) — the missing-load offer's targets. The
    /// launch resume normally beats this bar to it; it
    /// stands for a load interrupted since, or one the
    /// resume could not run.
    private var missingPlaylists: [PlaylistV2] {
        vodPlaylists.filter {
            $0.lastFetchedAt == nil
                || services.center.interrupted(for: $0.slug)?.work == .playlist
        }
    }

    private var interruptedPlaylists: [PlaylistV2] {
        missingPlaylists.filter {
            services.center.interrupted(for: $0.slug)?.work == .playlist
        }
    }

    /// Continue Watching's live values (the named
    /// RailFreeze exception): resume rows copied to
    /// snapshots, newest first.
    private var continueWatching: [ResumeSnapshotV2] {
        // This profile's history only (Dec 10, 2026), and
        // a kids profile only its approved titles in it.
        let restriction = KidsRestrictionV2.current()
        let importedOn = Set(importedValues.map(\.key))
        return ContinueWatchingBuilderV2.entries(resumeRows
            .filter { $0.profileId == HistoryProfileV2.currentId()
                && (!restriction.isKids || kidsHistoryAllowed.contains($0.contentKey)
                    || importedOn.contains($0.contentKey)) }
            .map {
            ResumeSnapshotV2(
                key: $0.contentKey, title: $0.title, year: $0.year,
                posterURL: $0.posterURL, group: $0.group,
                positionSeconds: $0.positionSeconds,
                durationSeconds: $0.durationSeconds, updatedAt: $0.updatedAt)
        })
    }

    /// The imported videos as values (M9e): the rail
    /// renders these and Continue Watching's imported
    /// entries resolve through them. The imported
    /// table is user-scale (tens of rows), so the
    /// conversion is a render-time map, not a catalog
    /// walk.
    private var importedValues: [ImportedVideoValueV2] {
        let profile = activeProfile
        return importedVideos.map(ImportedVideoValueV2.init).filter {
            ImportedEnablementV2.isEnabled(
                explicit: profile?.settings.importedGroupEnabled[$0.groupKey],
                importedByProfileId: $0.importedByProfileId,
                profileId: profile?.id, isKids: isKidsProfile)
        }
    }

    /// Browse is always the held catalog (Dec 10, 2026):
    /// global search is an overlay on its own model, so
    /// rails, mode, filters and scroll stay in the
    /// hierarchy underneath and Cancel lands exactly
    /// where Eric was — no saved scroll to restore, and
    /// nothing that can miss.
    private var gridRows: [FilmRow] { heldRows }
    @State private var catalogScroll = ScrollPosition()
    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: Global search inputs

    /// The guide filter the Live section runs under: the
    /// Guide's own construction minus its narrowing
    /// (paused under a search anyway) — enabled live
    /// slugs, favourites, adult/playable switches, hidden
    /// live categories.
    private var searchGuideFilter: GuideFilterV2 {
        let profile = activeProfile
        return GuideFilterV2(
            slugs: playlists.filter {
                GuideProfileSelection.isPlaylistEnabled($0, profile: profile)
                    && $0.kind.isLive
            }.map(\.slug),
            favoriteKeys: favorites.map(\.contentKey),
            hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            hiddenCategories: HiddenCategoriesV2.names(
                GuideProfileSelection.settings(of: profile).hiddenCategories,
                kind: .live))
    }

    private var searchInputs: GlobalSearchInputsV2 {
        GlobalSearchInputsV2(
            origin: GlobalSearchOriginV2(
                section: moviesOrTV == "tv" ? .tvShows : .movies),
            guideFilter: searchGuideFilter,
            filmFilter: filmFilter,
            refreshEpoch: services.refreshEpoch,
            refreshCompleted: services.loadTick)
    }

    private var searchKey: String {
        searchText + "|\(moviesOrTV)|favs:\(FavoriteProfileV2.signature(favorites.map(\.contentKey)))"
            + "|\(services.refreshEpoch)|\(filmFilter.signature)"
            + "|\(searchGuideFilter.slugs.joined(separator: ","))"
            + "|hidden:" + HiddenCategoriesV2.signature(
                searchGuideFilter.hiddenCategories)
    }

    private func toggleFavorite(_ channel: ChannelRow) {
        FavoritesProfileV2.toggle(channel, context: modelContext)
    }

    // MARK: Body

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(hiddenStoredSources) { hidden in
                        hiddenSourceBar(hidden)
                    }
                    if !missingPlaylists.isEmpty && !missingLoadDismissed
                        && !runner.isLoadingMissing {
                        missingLoadBar
                    }
                    if let error = runner.loadError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .padding(.horizontal)
                    }
                    if let sampleSeedMessage {
                        Text(sampleSeedMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    if playlists.isEmpty && archiveSources.isEmpty {
                        noSourcesEmptyState
                    } else {
                        railsSections
                        gridSection
                    }
                }
                .padding(.vertical)
            }
            .scrollPosition($catalogScroll)
            .overlay {
                if isSearching {
                    GlobalSearchViewV2(
                        model: searchModel,
                        query: searchText.trimmingCharacters(in: .whitespaces),
                        favoriteKeys: Set(favorites.map(\.contentKey)),
                        onToggleFavorite: { toggleFavorite($0) },
                        onSelectChannel: { selectedChannel = $0 },
                        onSelectFilm: { selectedFilm = $0 },
                        kidsProfiles: KidsApprovalV2.menuKids(
                            profiles: profiles,
                            activeIsKids: isKidsProfile))
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // The mini-player slot (M7): pinned above
                // the tab bar while a film AVPlayer
                // session is active, in a fixed-height
                // slot so its appearing never jumps the
                // rails. Without a centre there is no
                // slot at all.
                if let playback = services.playback {
                    MiniPlayerSlotV2(
                        model: playback.filmPlayer,
                        collapsed: $miniPlayerCollapsed,
                        onOpenPlayer: { playback.reopenFilm() })
                }
            }
            .navigationTitle(moviesOrTV == "tv" ? "TV Shows" : "Movies")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    ProfileIndicatorV2()
                }
                ToolbarItem(placement: .primaryAction) {
                    Picker("Type", selection: $moviesOrTV) {
                        Text("Movies").tag("movies")
                        Text("TV").tag("tv")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 160)
                }
            }
            // Search below the bar and the bars declared
            // visible, for the Guide's Dec 10 reason: on
            // iPad the floating tab bar shares its row with
            // the navigation bar, and a crowded row is how
            // the top nav went missing there.
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search Live, Movies and TV Shows")
            .toolbar(.visible, for: .tabBar)
            .toolbar(.visible, for: .navigationBar)
            .refreshable {
                runner.refreshAll(targets: vodPlaylists)
            }
            .sheet(item: $selectedFilm) { film in
                FilmDetailViewV2(
                    film: film, services: services,
                    enabledSourceIds: filmFilter.sourceIds,
                    onSelectFilm: { selectedFilm = $0 },
                    hiddenCategories: filmFilter.hiddenCategories)
            }
            .sheet(item: $selectedChannel) { channel in
                ChannelDetailViewV2(
                    channel: channel,
                    isFavorite: favorites.contains { $0.contentKey == channel.key },
                    vpnOnly: playlists.first(where: { $0.slug == channel.playlistSlug })?.vpnOnly ?? false,
                    service: searchModel.guide,
                    playback: services.playback
                ) {
                    toggleFavorite(channel)
                }
            }
            .sheet(item: $tmdbSheet) { request in
                TmdbTitleSheetV2(
                    title: request.title, services: services,
                    libraryFilm: request.libraryFilm,
                    enabledSourceIds: filmFilter.sourceIds,
                    hiddenCategories: filmFilter.hiddenCategories,
                    onOpenLibraryFilm: { selectedFilm = $0 })
            }
            .fullScreenCover(item: $playingImportedVideo) { video in
                ImportedVideoPlayerViewV2(
                    video: video, service: services.importedPlaybackService)
            }
        }
        .task(id: catalogKey) { requestCatalogRebuild() }
        .task(id: "history|" + catalogKey + "|\(resumeRows.count)") {
            kidsHistoryAllowed = KidsHistoryFenceV2.allowedKeys(
                resumeRows.filter { $0.profileId == HistoryProfileV2.currentId() }
                    .map(\.contentKey),
                restriction: KidsRestrictionV2.current(), context: modelContext)
        }
        .task(id: tmdbRailsKey) { await loadTmdbRails() }
        .onChange(of: railsCenter.entries) { _, _ in
            // A background revalidate landed: swap whole,
            // never blank first.
            if let held = railsCenter.entry(
                forKey: TmdbRailsCenterV2.currentKey(filter: filmFilter)) {
                tmdbRails = held.rails
                tmdbMatchIndex = held.matchIndex
                tmdbMatchesLoaded = held.matchesLoaded
            }
        }
        .onChange(of: moviesOrTV) { _, _ in
            // The one deliberate reset (Dec 10, 2026):
            // Eric asked for the other catalog, so it
            // starts at its top. Background ticks never
            // come through here.
            catalogScroll.scrollTo(edge: .top)
        }
        .task(id: hiddenSourceCheckKey) { await checkHiddenStoredSources() }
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
        .onChange(of: services.refreshEpoch) { _, epoch in
            // A finished load flow that included film
            // sources is followed by a dedupe pass (the
            // B.3 rule); its completion moves the catalog
            // key and refreezes the rails. Single-flight
            // inside the service makes a Guide-side
            // finish harmless.
            guard epoch > dedupedForEpoch else { return }
            dedupedForEpoch = epoch
            guard vodPlaylists.contains(where: { $0.lastFetchedAt != nil }) else { return }
            Task {
                let outcome = await services.dedupe.run()
                services.dedupeCompletion.record(outcome: outcome)
            }
        }
    }

    // MARK: Sections

    /// The no-sources state: neither a playlist nor an
    /// Archive/API source exists at all (the raw @Query
    /// tables are empty — sources merely switched off
    /// don't land here, and neither does a search). It
    /// carries the Load sample sources button beside
    /// the Settings guidance: the per-sample core
    /// inserts whichever samples are missing, and the
    /// inserted rows arrive through this view's own
    /// @Querys — the Archive sample joins the filter's
    /// source set, which moves the catalog key and
    /// rebuilds, the same path as a source added in
    /// Settings. Its titles then load through the
    /// existing offers (the missing-load bar for
    /// playlists; Settings' Load missing titles for
    /// Archive sources — this tab's bar is
    /// playlist-shaped, as the header records).
    @ViewBuilder
    private var noSourcesEmptyState: some View {
        if isKidsProfile {
            // Samples are a Settings door; Settings is
            // behind the parent PIN here (Dec 11, 2026).
            KidsEmptyApprovalViewV2()
        } else {
        VStack(alignment: .leading, spacing: 8) {
            Text("No sources yet")
                .font(.headline)
            Text("Add a playlist or an Archive source in Settings, or load the two free sample sources to try the app.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Load sample sources") {
                loadSampleSources()
            }
            .buttonStyle(.borderedProminent)
            .disabled(isSeedingSamples)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        }
    }

    private func loadSampleSources() {
        isSeedingSamples = true
        Task {
            let result = await SampleSeedService(
                container: modelContext.container).loadSamples()
            sampleSeedMessage = result.message
            isSeedingSamples = false
        }
    }

    private var missingLoadBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(!interruptedPlaylists.isEmpty
                 ? "\(interruptedPlaylists[0].name) — "
                    + (services.center.interrupted(
                        for: interruptedPlaylists[0].slug)?.interruptedText
                       ?? "load was interrupted.")
                 : missingPlaylists.count == 1
                 ? "1 source hasn't been loaded yet"
                 : "\(missingPlaylists.count) sources haven't been loaded yet")
                .font(.subheadline.weight(.semibold))
            Text(interruptedPlaylists.isEmpty
                 ? "Loading fetches their film lists. Nothing loads automatically."
                 : "Resume continues the load you already started; stored titles stay.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                Button(interruptedPlaylists.isEmpty ? "Load" : "Resume") {
                    runner.startLoad(for: missingPlaylists, guideIsEmpty: heldRows.isEmpty)
                }
                .buttonStyle(.borderedProminent)
                Button("Not now") { missingLoadDismissed = true }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
    }

    /// Whether any TMDB rail is switched on for this
    /// mode — the status line (no key, loading,
    /// unavailable) is for rails Eric asked to see, not
    /// for rails he switched off.
    private var tmdbRailsWanted: Bool {
        showFeatured || showTrending
            || TmdbCuratedListV2.forMode(moviesOrTV)
                .contains { !hiddenCuratedRails.contains($0.rawValue) }
    }

    /// A TMDB title's library row: the rails' own
    /// indexed match first, the whole-catalog index
    /// (once a rebuild has completed) for the variants
    /// an exact-title fetch can miss.
    private func libraryMatch(for title: TmdbTitleV2) -> FilmRow? {
        TmdbLibraryMatchV2.match(for: title, in: tmdbMatchIndex)
            ?? TmdbLibraryMatchV2.match(for: title, in: libraryIndex)
    }

    /// Hide titles with no playable source, for one TMDB
    /// rail (TmdbRailVisibilityV2). A match counts only
    /// when its library row actually routes to a player -
    /// the match fetch already applies the filter, but the
    /// whole-catalog index can briefly hold rows from
    /// before a toggle change, and the rail must not.
    private func tmdbVisibility(_ titles: [TmdbTitleV2]) -> TmdbRailVisibilityV2 {
        TmdbRailVisibilityV2.decide(
            // Kids rails approved-only whatever the toggle
            // says (the match is approved-only already).
            titles: titles, hideUnplayable: hideUnplayable || isKidsProfile,
            matchesLoaded: tmdbMatchesLoaded,
            isPlayableMatch: { libraryMatch(for: $0)?.isPlayable == true })
    }

    @ViewBuilder
    private var railsSections: some View {
        // The TMDB rails first (Dec 10, 2026, Eric: "I
        // don't see any of the TMDB rails at the top") —
        // Featured, then Continue Watching, Trending and
        // the curated lists, before the library rails.
        // They render from their own state, so a catalog
        // still paging in, a load running, or enrichment
        // that has never finished cannot keep them off
        // the screen; and when there are none, the reason
        // is on screen instead of silence.
        if tmdbRailsWanted, tmdbRails.mode == moviesOrTV {
            if showFeatured {
                // The hero obeys Hide titles with no playable
                // source too: first trending title the setting
                // allows, an honest line when that is none.
                let visibility = tmdbVisibility(tmdbRails.trending)
                if let featured = visibility.shown.first {
                    featuredSection(featured)
                } else if hideUnplayable, tmdbMatchesLoaded,
                          !tmdbRails.trending.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Featured today").font(.headline)
                        Text("None of today's trending titles are in your library with a playable source.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)
                }
            }
            if let message = tmdbRails.statusMessage {
                HStack(spacing: 10) {
                    if tmdbRails.status == .loading {
                        ProgressView()
                    }
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            }
        }
        if showContinueWatching && !continueWatching.isEmpty {
            continueWatchingSection
        }
        if tmdbRails.mode == moviesOrTV {
            if showTrending && !tmdbRails.trending.isEmpty {
                tmdbRailSection(title: "Trending", titles: tmdbRails.trending)
            }
            ForEach(tmdbRails.curated.filter { !hiddenCuratedRails.contains($0.id) }) { rail in
                tmdbRailSection(title: rail.title, titles: rail.titles)
            }
        }
        if let rails = railsFreeze.current {
            if showSuggestions && !rails.suggestions.isEmpty {
                filmRailSection(title: "For you", rows: rails.suggestions)
            }
            if showGenreRails {
                ForEach(rails.genreRails.filter { !hiddenGenreRails.contains($0.id) }) { rail in
                    railSection(rail)
                }
            }
            if showNewlyAdded && !rails.newlyAdded.isEmpty {
                filmRailSection(title: "Newly added", rows: rails.newlyAdded)
            }
            if showDecadeRails {
                ForEach(rails.decadeRails.filter { !hiddenDecadeRails.contains($0.id) }) { rail in
                    railSection(rail)
                }
            }
            if showImportedVideos && !importedValues.isEmpty {
                importedVideosSection
            }
            if showHighestRated && !rails.highestRated.isEmpty {
                highestRatedSection(rows: rails.highestRated, ratings: rails.ratingsByKey)
            }
        }
    }

    /// The featured hero (M9d): the warm's first
    /// trending title, backdrop-wide, opening the TMDB
    /// sheet like every TMDB card.
    private func featuredSection(_ title: TmdbTitleV2) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Featured today")
                .font(.headline)
                .padding(.horizontal)
            GeometryReader { geo in
                Button { openTmdbTitle(title) } label: {
                    ZStack(alignment: .bottomLeading) {
                        CachedPosterImage(
                            urlString: title.backdropURL,
                            width: geo.size.width, height: 200,
                            cornerRadius: 12,
                            placeholderSystemImage: "film")
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.75)],
                            startPoint: .center, endPoint: .bottom)
                            .cornerRadius(12)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title.displayTitle)
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if let overview = title.overview, !overview.isEmpty {
                                Text(overview)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.85))
                                    .lineLimit(2)
                            }
                        }
                        .padding(12)
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(height: 200)
            .padding(.horizontal)
        }
    }

    /// A rail of TMDB titles (Trending, the curated
    /// lists): cards open the TMDB sheet; a title in
    /// the library says so on its card.
    private func tmdbRailSection(title: String, titles: [TmdbTitleV2]) -> some View {
        let visibility = tmdbVisibility(titles)
        // Settled-empty TMDB rails do not render either
        // (RailVisibilityV2): while the library match is
        // still loading the section keeps its header and
        // note; once it has settled with nothing visible,
        // header, note and shelf all go.
        return Group {
            if RailVisibilityV2.shouldShow(
                visibleCount: visibility.shown.count,
                settled: tmdbMatchesLoaded) {
                tmdbRailContent(title: title, visibility: visibility)
            }
        }
    }

    private func tmdbRailContent(title: String, visibility: TmdbRailVisibilityV2) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .padding(.horizontal)
            if let note = visibility.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            if !visibility.shown.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(visibility.shown) { tmdbTitle in
                            Button { openTmdbTitle(tmdbTitle) } label: {
                                TmdbCardV2(
                                    title: tmdbTitle,
                                    inLibrary: libraryMatch(for: tmdbTitle) != nil,
                                    libraryKnown: tmdbMatchesLoaded)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                // One tap to play, from the rail
                                // itself, when there is something
                                // to play (Dec 10, 2026).
                                if let film = libraryMatch(for: tmdbTitle),
                                   film.isPlayable, !film.isEpisode,
                                   services.playback != nil {
                                    Button {
                                        playLibraryFilm(film)
                                    } label: {
                                        Label("Play", systemImage: "play.fill")
                                    }
                                }
                                Button { openTmdbTitle(tmdbTitle) } label: {
                                    Label("Details", systemImage: "info.circle")
                                }
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    /// Play a library film through the centre - the same
    /// call the film detail's Play makes, default source,
    /// fresh play data at tap time.
    private func playLibraryFilm(_ film: FilmRow, resumeFrom: Double? = nil) {
        guard let playback = services.playback else { return }
        Task {
            await playback.playFilm(
                filmKey: film.key,
                enabledSourceIds: filmFilter.sourceIds,
                resumeFrom: resumeFrom)
        }
    }

    /// The Highest rated rail: library cards carrying
    /// their cached rating.
    private func highestRatedSection(rows: [FilmRow], ratings: [String: Double]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Highest rated")
                .font(.headline)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(rows) { film in
                        Button { selectedFilm = film } label: {
                            FilmCardV2(
                                title: film.cardTitle, year: film.year,
                                posterURL: film.posterURL,
                                rating: ratings[film.key])
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func openTmdbTitle(_ title: TmdbTitleV2) {
        // One detail (Dec 11, 2026): in the library opens
        // the film/show detail itself - episodes, Play
        // from, You may also like - exactly as the TV
        // already did. The TMDB sheet is only for titles
        // the library does not have.
        if let film = libraryMatch(for: title) {
            selectedFilm = film
        } else {
            tmdbSheet = TmdbSheetRequestV2(title: title, libraryFilm: nil)
        }
    }

    /// The YouTube & Vimeo rail (M9e): imported videos
    /// as cards; a tap opens the imported player
    /// directly (v1 interposed a detail view; in v2 the
    /// player sheet is the detail — management lives in
    /// Settings). Not part of the frozen film rails: it
    /// reads the imported @Query live, like Continue
    /// Watching.
    private var importedVideosSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("YouTube & Vimeo")
                .font(.headline)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(importedValues) { video in
                        Button { playingImportedVideo = video } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                CachedPosterImage(
                                    urlString: video.posterURL,
                                    width: 110, height: 165,
                                    cornerRadius: 8,
                                    placeholderSystemImage: "play.rectangle")
                                Text(video.title)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(2)
                                    .frame(width: 110, alignment: .leading)
                                Text(video.platform.label)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Continue Watching")
                .font(.headline)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(continueWatching) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Button { playContinueWatching(entry) } label: {
                                FilmCardV2(
                                    title: entry.title, year: entry.year,
                                    posterURL: entry.posterURL)
                            }
                            .buttonStyle(.plain)
                            ProgressView(value: entry.progress)
                                .frame(width: 110)
                            if let label = entry.timeLeftLabel {
                                Text(label)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contextMenu {
                            Button { openContinueWatching(entry) } label: {
                                Label("Details", systemImage: "info.circle")
                            }
                            Button("Remove", role: .destructive) {
                                removeContinueWatching(entry)
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func railSection(_ rail: FilmRailV2) -> some View {
        filmRailSection(title: rail.title, rows: rail.rows)
    }

    @ViewBuilder
    private func filmRailSection(title: String, rows: [FilmRow]) -> some View {
        // Settled-empty rails do not render (RailVisibilityV2):
        // header and shelf go together.
        if RailVisibilityV2.shouldShow(visibleCount: rows.count, settled: true) {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(rows) { film in
                        Button { selectedFilm = film } label: {
                            FilmCardV2(
                                title: film.cardTitle, year: film.year,
                                posterURL: film.posterURL, detail: film.cardDetail)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if film.isPlayable, services.playback != nil,
                               !(film.isEpisode && seriesGrouping.status.isGrouped) {
                                Button { playLibraryFilm(film) } label: {
                                    Label("Play", systemImage: "play.fill")
                                }
                            }
                            Button { selectedFilm = film } label: {
                                Label("Details", systemImage: "info.circle")
                            }
                            // Per title, never a show card.
                            if !(film.isEpisode && seriesGrouping.status.isGrouped) {
                                ApproveForKidsV2(
                                    key: film.key, isFilm: true, showHint: false)
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
        }
    }

    private var gridSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if moviesOrTV == "tv",
               let line = seriesGrouping.status.line(
                   isRunning: seriesGrouping.isRunning) {
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            if catalogUpdating {
                Text("New titles are loading in the background — your place here is kept, and the list grows when they land.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            if let catalogPagingCount {
                Text("Showing \(catalogPagingCount.formatted()) titles so far — the rest of the catalog is still paging in.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            Text(moviesOrTV == "tv" && seriesGrouping.status.isGrouped ? "All shows" : "All titles")
                .font(.headline)
                .padding(.horizontal)
            if !catalogPreviousStarts.isEmpty {
                Button("Back to earlier titles") { previousCatalogWindow() }
                    .font(.subheadline)
                    .padding(.horizontal)
            }
            if gridRows.isEmpty {
                emptyGridState
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 110), spacing: 12)],
                    spacing: 16
                ) {
                    ForEach(gridRows) { film in
                        Button { selectedFilm = film } label: {
                            FilmCardV2(
                                title: film.cardTitle, year: film.year,
                                posterURL: film.posterURL, detail: film.cardDetail)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
                if let catalogTotalCount, catalogTotalCount > heldRows.count {
                    Text("Showing \(heldRows.count.formatted()) of \(catalogTotalCount.formatted()) titles — scroll for more, or search to jump straight to one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                }
                if OnDemandWindowV2.canAppend(
                    heldCount: heldRows.count, hasMore: catalogHasMore) {
                    // The sentinel: reaching it asks for the
                    // next page. Appending below the scroll
                    // position moves nothing on screen.
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .onAppear { loadMoreCatalog() }
                } else if OnDemandWindowV2.atCap(
                    heldCount: heldRows.count, hasMore: catalogHasMore) {
                    Button("Continue with the next titles") {
                        continueCatalogWindow()
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
            }
            if toggleHiddenCount > 0 {
                Text("\(toggleHiddenCount) titles hidden by your filters")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
        }
    }

    /// What the empty grid means right now — the pure
    /// decision over this view's values (see
    /// OnDemandCatalogStateV2). The enabled count is the
    /// filter's own source set, so sources switched off
    /// for this profile are named as such instead of
    /// reading as an empty catalog.
    private var catalogState: OnDemandCatalogStateV2 {
        OnDemandCatalogStateV2.decide(
            rowCount: gridRows.count,
            isSearching: false,
            searchFinished: true,
            sourcesExist: !playlists.isEmpty || !archiveSources.isEmpty,
            enabledFilmSourceCount: filmFilter.sourceIds.count,
            missingSourceCount: missingPlaylists.count,
            finishedCurrentKey: loadedCatalogKey == catalogKey)
    }

    /// The empty grid, honestly: a spinner while the
    /// stored catalog is still being read, a named
    /// reason otherwise. Never nothing, and never
    /// "no matches" for a catalog that has not finished
    /// loading (Dec 10 cold launch).
    @ViewBuilder
    private var emptyGridState: some View {
        switch catalogState {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading your library…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal)
            .padding(.vertical, 24)
        case .rows:
            EmptyView()
        case .noSources:
            emptyText("No sources yet — add one in Settings.")
        case .sourcesOff:
            emptyText("No film sources are switched on for this profile. Switch one on in Settings.")
        case .notLoadedYet:
            emptyText("Nothing loaded yet — load a source above to fill this in.")
        case .noMatches:
            if isKidsProfile { KidsEmptyApprovalViewV2() }
            else { emptyText("No titles match your filters.") }
        case .searchNoMatches:
            if isKidsProfile { KidsEmptyApprovalViewV2() }
            else { emptyText("No titles match your search.") }
        }
    }

    private func emptyText(_ message: String) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal)
    }

    // MARK: Stored but excluded (Dec 10 Xtream)

    /// What the hidden-source check keys on: every
    /// playlist's slug, kind and enablement for the
    /// active profile, plus the load epochs (a load
    /// landing can store titles under a playlist the
    /// filter excludes). User-scale strings only.
    private var hiddenSourceCheckKey: String {
        let profile = activeProfile
        return playlists.map {
            "\($0.slug)|\($0.kindRaw)|\(GuideProfileSelection.isPlaylistEnabled($0, profile: profile))"
        }.joined(separator: ",")
            + "|\(services.refreshEpoch)|\(activeProfileIdRaw)"
    }

    /// Ask the store what the excluded playlists hold:
    /// one indexed fetchCount per excluded slug, in the
    /// catalog actor, never a walk. A playlist in the
    /// filter is never asked about.
    private func checkHiddenStoredSources() async {
        let profile = activeProfile
        let excluded = playlists.filter {
            !($0.kind.isVod && GuideProfileSelection.isPlaylistEnabled($0, profile: profile))
        }
        guard !excluded.isEmpty else {
            hiddenStoredSources = []
            return
        }
        let counts = await services.catalog.storedSourceCounts(
            slugs: excluded.map(\.slug))
        guard !Task.isCancelled else { return }
        hiddenStoredSources = excluded.compactMap { playlist in
            OnDemandHiddenSourceV2.decide(
                slug: playlist.slug, name: playlist.name,
                isVodKind: playlist.kind.isVod,
                isEnabled: GuideProfileSelection.isPlaylistEnabled(
                    playlist, profile: profile),
                storedCount: counts[playlist.slug] ?? 0)
        }
    }

    private func hiddenSourceBar(_ hidden: OnDemandHiddenSourceV2) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(hidden.message)
                .font(.subheadline.weight(.semibold))
            Button("Show them") { showHiddenSource(hidden) }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
    }

    /// The fix, in place: a live-only playlist holding
    /// films becomes Live + On Demand (its channels
    /// stay exactly as they are), and a switched-off
    /// one switches on for this profile. Both move the
    /// catalog key, so the list rebuilds with the
    /// stored titles in it — no reload, nothing
    /// re-fetched.
    private func showHiddenSource(_ hidden: OnDemandHiddenSourceV2) {
        guard let playlist = playlists.first(where: { $0.slug == hidden.slug })
        else { return }
        if !playlist.kind.isVod { playlist.kind = .both }
        if let profile = activeProfile {
            ProfileStoreV2.setPlaylistEnabled(
                true, for: playlist, profile: profile, context: modelContext)
        } else {
            playlist.isEnabled = true
        }
        try? modelContext.save()
        hiddenStoredSources.removeAll { $0.slug == hidden.slug }
    }

    // MARK: Rebuild + search (never in body, A.3)

    /// What the TMDB rails key on: the filter (the mode
    /// is in it, and the library match must honour the
    /// same visible set) and the key's presence — never
    /// a load tick, an epoch or a dedupe pass.
    private var tmdbRailsKey: String {
        filmFilter.signature + "|tmdbKey:\(hasTmdbKey)"
    }

    /// Load Featured / Trending / the curated lists and
    /// match them against the library (Dec 10, 2026).
    /// Five cache-first list reads in the TMDB actor and
    /// one indexed title fetch in the match actor; the
    /// catalog rebuild, any load running, and enrichment
    /// are all beside the point. Rails already on screen
    /// for this mode stay on screen while a filter-only
    /// change re-reads them — blanking the top of the tab
    /// to reload identical lists is a scroll jump too.
    private func loadTmdbRails() async {
        // Held rails (TmdbRailsCenterV2, Eric Dec 10,
        // 2026 23:16): a swap back is instant, a stale
        // entry revalidates behind what is on screen, and
        // nothing here blanks the top of the tab first.
        let filter = filmFilter
        let key = TmdbRailsCenterV2.currentKey(filter: filter)
        if let held = TmdbRailsCenterV2.shared.entry(forKey: key) {
            tmdbRails = held.rails
            tmdbMatchIndex = held.matchIndex
            tmdbMatchesLoaded = held.matchesLoaded
        } else if tmdbRails.mode != filter.mode {
            tmdbRails = OnDemandTmdbRailsV2(mode: filter.mode, status: .loading)
            tmdbMatchIndex = [:]
            tmdbMatchesLoaded = false
        }
        guard let entry = await TmdbRailsCenterV2.shared.load(
            filter: filter, container: services.container),
              !Task.isCancelled else { return }
        tmdbRails = entry.rails
        tmdbMatchIndex = entry.matchIndex
        tmdbMatchesLoaded = entry.matchesLoaded
    }

    /// A catalog key arrived (appearance, a tick, a
    /// swap). The coordinator decides: run, coalesce
    /// behind the rebuild in flight, or — a different
    /// filter only — cancel and run. See
    /// OnDemandRebuildCoordinatorV2 for the jump this
    /// replaces.
    private func requestCatalogRebuild() {
        let key = catalogKey
        let filter = filmFilter
        switch rebuildCoordinator.request(
            key: key, filter: filter.signature)
        {
        case .coalesced:
            return
        case .start(let generation, let cancelCurrent):
            if cancelCurrent { rebuildTask?.cancel() }
            rebuildTask = Task {
                await runRebuilds(
                    generation: generation, key: key, filter: filter)
            }
        }
    }

    /// One rebuild, then the one follow-up any ticks
    /// that landed while it ran are owed — under the
    /// freshest key and filter, not the tick that
    /// happened to be remembered first.
    private func runRebuilds(
        generation: Int, key: String, filter: FilmLoadFilterV2
    ) async {
        var generation = generation
        var key = key
        var filter = filter
        while true {
            await rebuildCatalog(key: key, filter: filter)
            guard rebuildCoordinator.finished(
                generation: generation) != nil else { return }
            let nextKey = catalogKey
            let nextFilter = filmFilter
            guard nextKey != key else { return }
            switch rebuildCoordinator.request(
                key: nextKey, filter: nextFilter.signature)
            {
            case .coalesced:
                return
            case .start(let next, _):
                generation = next
                key = nextKey
                filter = nextFilter
            }
        }
    }

    /// Put a paging rebuild's rows on screen when the
    /// publish rule allows it (OnDemandCatalogPublishV2):
    /// a same-filter re-read that has not caught up with
    /// the held catalog changes nothing Eric can see.
    @discardableResult
    private func publishCatalog(
        rows: [FilmRow], hidden: Int,
        sameFilter: Bool, isComplete: Bool
    ) -> Bool {
        guard OnDemandCatalogPublishV2.shouldPublish(
            heldCount: heldRows.count, incomingCount: rows.count,
            sameFilter: sameFilter, isComplete: isComplete)
        else { return false }
        heldRows = rows
        toggleHiddenCount = hidden
        catalogPagingCount = isComplete ? nil : rows.count
        return true
    }

    /// Load the catalog for one catalog key: adopt the
    /// preload's slice on the first rebuild when the
    /// signature matches, then page through the service
    /// until the store is exhausted, and freeze the
    /// library rails from the held rows. Runs only from
    /// the coordinator above; a background tick can
    /// neither cancel it nor shrink what it has put on
    /// screen (Dec 10, 2026).
    private func rebuildCatalog(key: String, filter: FilmLoadFilterV2) async {
        guard rebuildGate.shouldLoad(forKey: key) else { return }
        defer {
            if !Task.isCancelled { rebuildGate.markLoaded(key) }
            catalogUpdating = false
        }
        let sameFilter = heldFilterSignature == filter.signature
        if OnDemandCatalogPublishV2.shouldInvalidateRails(sameFilter: sameFilter) {
            railsFreeze.invalidate()
        }
        frozenForKey = key
        if !sameFilter {
            heldFilterSignature = filter.signature
            heldRows = []
            libraryIndex = [:]
            catalogPagingCount = nil
        } else if !heldRows.isEmpty {
            catalogUpdating = true
        }
        catalogFilter = filter
        if !sameFilter {
            catalogWindowStart = 0
            catalogNextOffset = 0
            catalogHasMore = false
            catalogPreviousStarts = []
            catalogTotalCount = nil
        }
        var rows: [FilmRow] = []
        var offset = catalogWindowStart
        var hidden = 0
        var exhausted = false
        var haveSlice = false

        if sameFilter, !heldRows.isEmpty {
            // A background tick re-reads only the window
            // already on screen (bounded by the ceiling),
            // and swaps it whole when the read lands: no
            // shrink to a first slice, no scroll jump, and
            // no walk of the rest of the mode.
            let slice = await services.catalog.page(
                filter: filter, offset: catalogWindowStart,
                limit: heldRows.count)
            guard !Task.isCancelled else { return }
            hidden = slice.toggleHiddenCount
            offset = slice.nextOffset
            exhausted = slice.isExhausted
            if !slice.keys.isEmpty {
                rows = await services.catalog.byKeys(slice.keys).rows
                guard !Task.isCancelled else { return }
                if !rows.isEmpty { heldRows = rows }
            } else {
                rows = heldRows
                exhausted = true
            }
            haveSlice = true
        } else if let cached = firstPaintCache.paint(forKey: key) {
            rows = cached.rows
            offset = cached.nextOffset
            hidden = cached.toggleHiddenCount
            exhausted = cached.isComplete
            heldRows = rows
            toggleHiddenCount = hidden
            haveSlice = true
            if let cachedRails = cached.rails, railsFreeze.current == nil {
                railsFreeze.refresh { cachedRails }
            } else {
                await freezeEarlyRailsIfNeeded(rows: rows)
                guard !Task.isCancelled else { return }
            }
        } else if !didAdoptPreload, let preload = services.preload,
           let taken = preload.takeFilmPreload(matching: filter.signature),
           !taken.rows.isEmpty {
            didAdoptPreload = true
            rows = taken.rows
            offset = taken.nextOffset
            hidden = taken.toggleHiddenCount
            exhausted = taken.isComplete
            heldRows = rows
            toggleHiddenCount = hidden
            haveSlice = true
            await freezeEarlyRailsIfNeeded(rows: rows)
            guard !Task.isCancelled else { return }
            firstPaintCache.store(
                OnDemandFirstPaintV2(
                    rows: rows, nextOffset: offset,
                    toggleHiddenCount: hidden,
                    isComplete: exhausted,
                    rails: railsFreeze.current),
                forKey: key)
        }
        if !haveSlice {
            // One bounded first slice. The rest arrives
            // only when Eric scrolls to it (loadMoreCatalog)
            // — never automatically, however large the mode.
            let slice = await services.catalog.page(
                filter: filter, offset: 0,
                limit: FilmCatalogConstants.firstSliceSize)
            guard !Task.isCancelled else { return }
            hidden = slice.toggleHiddenCount
            offset = slice.nextOffset
            exhausted = slice.isExhausted || slice.keys.isEmpty
            if !slice.keys.isEmpty {
                rows = await services.catalog.byKeys(slice.keys).rows
                guard !Task.isCancelled else { return }
            }
            heldRows = rows
            toggleHiddenCount = hidden
            await freezeEarlyRailsIfNeeded(rows: rows)
            guard !Task.isCancelled else { return }
            if !rows.isEmpty {
                firstPaintCache.store(
                    OnDemandFirstPaintV2(
                        rows: rows, nextOffset: offset,
                        toggleHiddenCount: hidden,
                        isComplete: exhausted,
                        rails: railsFreeze.current),
                    forKey: key)
            }
        }
        catalogNextOffset = offset
        catalogHasMore = !exhausted && !heldRows.isEmpty
        catalogPagingCount = nil
        // The first slice has answered: an empty grid is
        // a real answer, not a load still in flight.
        loadedCatalogKey = key
        // Shelves, true total and the hidden count come
        // from the bounded rail scan the TV already uses
        // (keys plus counts, one raw page at a time),
        // behind the painted grid — not from holding the
        // mode. The TMDB rails center is untouched.
        requestRailScan(filter: filter)
    }

    /// Scroll reached the sentinel: append one page,
    /// never past the ceiling. One page in flight; a
    /// page for a filter no longer on screen is dropped.
    private func loadMoreCatalog() {
        guard !catalogIsPaging, let filter = catalogFilter,
              OnDemandWindowV2.canAppend(
                heldCount: heldRows.count, hasMore: catalogHasMore)
        else { return }
        let limit = OnDemandWindowV2.appendLimit(heldCount: heldRows.count)
        guard limit > 0 else { return }
        let offset = catalogNextOffset
        catalogIsPaging = true
        Task {
            let slice = await services.catalog.page(
                filter: filter, offset: offset, limit: limit)
            let page = slice.keys.isEmpty
                ? [] : (await services.catalog.byKeys(slice.keys)).rows
            catalogIsPaging = false
            guard heldFilterSignature == filter.signature,
                  catalogNextOffset == offset else { return }
            catalogNextOffset = slice.nextOffset
            catalogHasMore = !slice.isExhausted && !slice.keys.isEmpty
            let held = Set(heldRows.map(\.key))
            heldRows.append(contentsOf: page.filter { !held.contains($0.key) })
        }
    }

    /// At the ceiling, an explicit tap replaces the
    /// window with the next stretch. Deliberate, so the
    /// scroll reset is Eric's own move, never a tick's.
    private func continueCatalogWindow() {
        guard !catalogIsPaging, catalogHasMore, let filter = catalogFilter
        else { return }
        catalogPreviousStarts.append(catalogWindowStart)
        replaceCatalogWindow(start: catalogNextOffset, filter: filter)
    }

    private func previousCatalogWindow() {
        guard !catalogIsPaging, let filter = catalogFilter,
              let start = catalogPreviousStarts.popLast() else { return }
        replaceCatalogWindow(start: start, filter: filter)
    }

    private func replaceCatalogWindow(start: Int, filter: FilmLoadFilterV2) {
        catalogIsPaging = true
        Task {
            let slice = await services.catalog.page(
                filter: filter, offset: start,
                limit: FilmCatalogConstants.firstSliceSize)
            let page = slice.keys.isEmpty
                ? [] : (await services.catalog.byKeys(slice.keys)).rows
            catalogIsPaging = false
            guard heldFilterSignature == filter.signature, !page.isEmpty
            else { return }
            catalogWindowStart = start
            catalogNextOffset = slice.nextOffset
            catalogHasMore = !slice.isExhausted
            heldRows = page
        }
    }

    /// One rail scan at a time; ticks that land during a
    /// scan coalesce into one follow-up under the newest
    /// filter, exactly like the rebuild coordinator.
    private func requestRailScan(filter: FilmLoadFilterV2) {
        if railScanInFlight {
            pendingRailScanFilter = filter
            return
        }
        railScanInFlight = true
        Task {
            var current = filter
            while true {
                let scan = await services.catalog.railScan(
                    filter: current, perRailLimit: 80)
                if heldFilterSignature == current.signature {
                    await applyRailScan(scan, filter: current)
                }
                guard let next = pendingRailScanFilter else { break }
                pendingRailScanFilter = nil
                current = next
            }
            railScanInFlight = false
        }
    }

    /// Install the scan's shelves whole (one byKeys over
    /// the bounded union), keeping For you / Highest
    /// rated until enrichment replaces them in place.
    /// The library index is now this bounded union only:
    /// the TMDB rails center's indexed match is the
    /// primary answer, and a million-row index to catch
    /// title variants was the memory problem itself.
    private func applyRailScan(
        _ scan: FilmRailScanResultV2, filter: FilmLoadFilterV2
    ) async {
        var union: [String] = []
        var seen: Set<String> = []
        for key in scan.genreRails.flatMap(\.keys)
            + scan.decadeRails.flatMap(\.keys)
            + scan.newlyAddedKeys
        where seen.insert(key).inserted {
            union.append(key)
        }
        let unionRows = union.isEmpty
            ? [] : (await services.catalog.byKeys(union)).rows
        guard heldFilterSignature == filter.signature else { return }
        let byKey = Dictionary(
            unionRows.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first })
        func rail(_ keys: FilmRailKeysV2) -> FilmRailV2 {
            FilmRailV2(
                id: keys.id, title: keys.title,
                rows: keys.keys.compactMap { byKey[$0] })
        }
        var rails = OnDemandRailsV2(
            genreRails: scan.genreRails.map(rail).filter { !$0.rows.isEmpty },
            decadeRails: scan.decadeRails.map(rail).filter { !$0.rows.isEmpty },
            newlyAdded: scan.newlyAddedKeys.compactMap { byKey[$0] })
        if let previous = railsFreeze.current {
            rails.suggestions = previous.suggestions
            rails.highestRated = previous.highestRated
            rails.ratingsByKey = previous.ratingsByKey
        }
        railsFreeze.refresh { rails }
        catalogTotalCount = scan.totalCount
        toggleHiddenCount = scan.toggleHiddenCount
        libraryIndex = await Task.detached {
            TmdbLibraryMatchV2.index(rows: unionRows)
        }.value
        guard heldFilterSignature == filter.signature,
              hasTmdbKey, !unionRows.isEmpty else { return }
        // For you / Highest rated now score the bounded
        // shelf union, not the mode: a real narrowing,
        // named plainly — the alternative was holding
        // and enriching a million rows to fill two
        // shelves of twenty.
        Task { await enrichLibraryRails(rows: unionRows, filter: filter) }
    }

    /// For you and Highest rated from the cached TMDB
    /// data over the held rows — the two rails that
    /// genuinely are about the library. Featured,
    /// Trending and the curated lists are NOT here any
    /// more: they load on their own task, at the top,
    /// whatever this takes.
    private func enrichLibraryRails(
        rows: [FilmRow], filter: FilmLoadFilterV2
    ) async {
        let inputs = await Task.detached {
            rows.map {
                TmdbFilmInputV2(key: $0.key, title: $0.title, year: $0.year, kind: $0.kind)
            }
        }.value
        guard heldFilterSignature == filter.signature else { return }
        let warm = await services.enrichment.warm(mode: filter.mode, films: inputs)
        guard heldFilterSignature == filter.signature else { return }
        // Trending from the rails task when it has them
        // (it fetched and cached them); the warm's
        // cache-only read is the fallback, not the plan.
        let trending = tmdbRails.mode == filter.mode && !tmdbRails.trending.isEmpty
            ? tmdbRails.trending : warm.trending
        var suggestions: [FilmRow] = []
        if !trending.isEmpty {
            let genreIds = TmdbTitleV2.genreIds(in: trending)
            let names = await services.tmdb.genreNames(
                forIds: genreIds,
                mediaKind: filter.mode == "tv" ? "tv" : "movie")
            guard heldFilterSignature == filter.signature else { return }
            let genresByFilmKey = warm.genresByFilmKey
            suggestions = await Task.detached {
                OnDemandRailBuilderV2.suggestions(
                    rows: rows, genresByFilmKey: genresByFilmKey,
                    trendingGenreNames: names)
            }.value
        }
        let ratings = await services.tmdb.cachedRatings(for: inputs)
        let highestRated = await Task.detached {
            OnDemandRailBuilderV2.highestRated(
                rows: rows, ratings: ratings)
        }.value
        guard heldFilterSignature == filter.signature,
              var current = railsFreeze.current else { return }
        current.suggestions = suggestions
        current.highestRated = highestRated
        current.ratingsByKey = ratings
        railsFreeze.refresh { current }
    }

    /// Freeze the rails from the first rows in hand, if
    /// no rails are frozen yet — the shelves paint with
    /// the first slice instead of waiting for the whole
    /// catalog, and the rebuild's end refreezes them
    /// from the full set at the same boundary. Off main:
    /// rail building is not view work, even bounded.
    private func freezeEarlyRailsIfNeeded(rows: [FilmRow]) async {
        guard railsFreeze.current == nil, !rows.isEmpty else { return }
        let early = await Task.detached {
            OnDemandRailBuilderV2.rails(rows: rows, perRailLimit: 80)
        }.value
        guard !Task.isCancelled else { return }
        railsFreeze.refresh { early }
    }

    // MARK: Continue Watching actions

    /// Continue Watching's tap (Dec 10, 2026, Eric on the
    /// TMDB card: "we should just play from here there's no
    /// reason to bring you to another card to click play" -
    /// this rail had the same two taps): resume directly
    /// through the centre, at the saved position. Imported
    /// videos already opened their player; the detail card
    /// is one long-press away. No centre (a host without
    /// playback) falls back to the detail.
    private func playContinueWatching(_ entry: ResumeSnapshotV2) {
        if entry.key.hasPrefix("yt|") || entry.key.hasPrefix("vimeo|")
            || services.playback == nil {
            openContinueWatching(entry)
            return
        }
        guard let playback = services.playback else { return }
        Task {
            await playback.playFilm(
                filmKey: entry.key,
                enabledSourceIds: filmFilter.sourceIds,
                resumeFrom: entry.positionSeconds > 0 ? entry.positionSeconds : nil)
        }
    }

    private func openContinueWatching(_ entry: ResumeSnapshotV2) {
        if entry.key.hasPrefix("yt|") || entry.key.hasPrefix("vimeo|") {
            // An imported video's resume row (M9e): the
            // entry opens the imported player, not a
            // film detail. If the video itself was
            // removed in Settings, the entry is stale —
            // its Remove action (the row's context menu)
            // is the cleanup, as for films.
            if let video = importedValues.first(where: { $0.key == entry.key }) {
                playingImportedVideo = video
            }
            return
        }
        if let held = heldRows.first(where: { $0.key == entry.key }) {
            selectedFilm = held
            return
        }
        Task {
            let rows = await services.catalog.byKeys([entry.key])
            if let film = rows.rows.first { selectedFilm = film }
        }
    }

    /// Remove a Continue Watching entry: the resume row
    /// goes, and any recently-watched row for the same
    /// film with it (v1's remove did both).
    private func removeContinueWatching(_ entry: ResumeSnapshotV2) {
        if let row = resumeRows.first(where: { $0.contentKey == entry.key && $0.profileId == HistoryProfileV2.currentId() }) {
            modelContext.delete(row)
        }
        let key = HistoryProfileV2.currentKey(entry.key)
        let watched = (try? modelContext.fetch(
            FetchDescriptor<RecentlyWatchedV2>(
                predicate: #Predicate { $0.key == key }))) ?? []
        for row in watched { modelContext.delete(row) }
        try? modelContext.save()
    }
}

/// One film card: poster, title, year. Posters load
/// async inside the card (CachedPosterImage), so a
/// frozen rail's rows never block on the network.
struct FilmCardV2: View {
    var title: String
    var year: Int
    var posterURL: String
    /// The cached TMDB rating, shown when the rail is
    /// the rating rail (M9d); nil everywhere else.
    var rating: Double? = nil
    /// "3 seasons · 28 episodes" on a show card.
    var detail: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CachedPosterImage(
                urlString: posterURL,
                width: 110, height: 165,
                cornerRadius: 8,
                placeholderSystemImage: "film")
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .frame(width: 110, alignment: .leading)
            if year > 0 {
                Text(String(year))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let rating {
                Text("★ \(String(format: "%.1f", rating))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One TMDB card (M9d): poster, title, year, the TMDB
/// rating, and — when the title is in the library —
/// the marker that says so.
struct TmdbCardV2: View {
    var title: TmdbTitleV2
    var inLibrary: Bool
    /// False while the match read is in flight: no badge
    /// either way, rather than a wrong one.
    var libraryKnown: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CachedPosterImage(
                urlString: title.posterURL,
                width: 110, height: 165,
                cornerRadius: 8,
                placeholderSystemImage: "film")
            Text(title.displayTitle)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .frame(width: 110, alignment: .leading)
            HStack(spacing: 6) {
                if title.year > 0 {
                    Text(String(title.year))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let vote = title.voteAverage, vote > 0 {
                    Text("★ \(String(format: "%.1f", vote))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if inLibrary {
                Text("In your library")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
            } else if libraryKnown {
                Text("Not in your library")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// What a TMDB card tap hands the sheet (M9d): the
/// title and the library row it matched at tap time.
private struct TmdbSheetRequestV2: Identifiable {
    var title: TmdbTitleV2
    var libraryFilm: FilmRow?
    var id: String { "\(title.resolvedMediaKind)-\(title.id)" }
}
#endif // os(iOS)
