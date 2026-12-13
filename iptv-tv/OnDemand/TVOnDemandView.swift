// TVOnDemandView.swift
//
// The Apple TV On Demand tab — M11c of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan).
//
// The library at ten feet, on the same services as the
// iPhone tab and none of its held catalog: rails from
// the bounded scan (TVOnDemandModel — Continue
// Watching live, Newly added, canonical genres,
// decades, each capped and saying its true count), a
// genre menu that turns the grid into one genre's
// paged walk, and the All titles grid paging sixty
// posters at a time as focus travels. Movies/TV is a
// header control, so the mode filter is applied; the
// iPhone's Settings toggles and rail switches have no
// TV controls until M11d and are not applied (M11b's
// rule, TVFilmFilterLogic). No catalog @Query: the
// queries here are user-scale (playlists, Archive
// sources, profiles, resume rows).
//
// Scope, stated honestly: this slice is the LIBRARY.
// TMDB enrichment rides the film detail (backdrop,
// overview, rating, cast, where-to-watch as display,
// TMDB-aware related — the M9 services, cache-first),
// but the TMDB rails (Featured / Trending / curated /
// For you / Highest rated) are NOT here: the iPhone's
// boundary warm takes the held catalog as its input,
// which is the exact shape the TV tab exists to avoid,
// and a TMDB title detail that cannot Play is a second
// surface to build properly, not half of this one.
// Imported YouTube/Vimeo videos are likewise absent
// (no TV imported player; their resume rows are left
// untouched). Both are recorded in REBUILD.md for a
// later slice to pick up with a bounded warm.
//
// Loading: missing film sources are OFFERED on this
// tab, never auto-loaded at launch — the app opens on
// the Guide, the launch load is the Guide's live
// sources, and a 30k-title Archive fetch must not
// stand in front of either (the iPhone's A.5 rule, TV
// spelling; TVFilmLoadLogic). An explicit sample Load
// or Add source loads immediately, because the user
// just asked for exactly that. A finished film load is
// followed by a dedupe pass whose completion is a
// rails boundary, as on iPhone.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

/// The film services a TV surface builds on its
/// container — the TV's own holder, because
/// OnDemandServicesV2 lives inside the iOS-gated view
/// and carries the preload and playback centre the TV
/// does not have (the TVLoadSignals precedent). Actors
/// all; cache rows are shared through the store.
@MainActor
final class TVOnDemandServices {
    let related: RelatedFilmsService
    let tmdb: TmdbServiceV2
    let archive: ArchiveSourceService
    let dedupe: DedupeService
    let playback: PlaybackService
    let series: SeriesGroupingService
    let catalog: FilmCatalogService

    init(container: ModelContainer) {
        related = RelatedFilmsService(container: container)
        tmdb = TmdbServiceV2(container: container)
        archive = ArchiveSourceService(container: container)
        dedupe = DedupeService(container: container)
        playback = PlaybackService(container: container)
        series = SeriesGroupingService(container: container)
        catalog = FilmCatalogService(container: container)
    }
}

/// The inputs both film surfaces (On Demand, Search)
/// derive the same way, in one place so they cannot
/// drift — TVChannelSurface's film twin.
enum TVFilmSurface {
    static func vodPlaylists(
        playlists: [PlaylistV2], profiles: [ViewingProfileV2]
    ) -> [PlaylistV2] {
        let profile = ProfileStoreV2.activeProfile(profiles: profiles)
        return playlists.filter {
            ProfileStoreV2.isPlaylistEnabled($0, profile: profile) && $0.kind.isVod
        }
    }

    static func enabledArchiveSources(
        sources: [OnDemandSourceV2], profiles: [ViewingProfileV2]
    ) -> [OnDemandSourceV2] {
        let profile = ProfileStoreV2.activeProfile(profiles: profiles)
        return sources.filter {
            ProfileStoreV2.isSourceEnabled($0, profile: profile)
        }
    }

    static func sourceIds(
        vodPlaylists: [PlaylistV2], archiveSources: [OnDemandSourceV2]
    ) -> Set<String> {
        Set(vodPlaylists.map(\.slug)).union(archiveSources.map(\.id))
    }

    /// Slug/id → the name a person gave the source, for
    /// the detail's source rows (a raw slug at ten feet
    /// is a UUID).
    static func namesBySlug(
        playlists: [PlaylistV2], archiveSources: [OnDemandSourceV2]
    ) -> [String: String] {
        var names: [String: String] = [:]
        for playlist in playlists { names[playlist.slug] = playlist.name }
        for source in archiveSources { names[source.id] = source.name }
        return names
    }

    /// The source stamps a catalog key must move with:
    /// an Archive load raises no runner signal, so the
    /// rows' own fetched-at stamps are the news that
    /// titles landed. User-scale, cheap.
    static func stampSignature(
        vodPlaylists: [PlaylistV2], archiveSources: [OnDemandSourceV2]
    ) -> String {
        let playlistStamps = vodPlaylists.map {
            "\($0.slug):\(Int($0.lastFetchedAt?.timeIntervalSince1970 ?? 0))"
        }
        let archiveStamps = archiveSources.map {
            "\($0.id):\(Int($0.lastFetchedAt?.timeIntervalSince1970 ?? 0))"
        }
        return (playlistStamps + archiveStamps).joined(separator: ",")
    }
}

struct TVOnDemandView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query private var profiles: [ViewingProfileV2]
    @Query(sort: \ResumePositionV2.updatedAt, order: .reverse)
    private var resumeRows: [ResumePositionV2]
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var center: GuideLoadCenter
    @EnvironmentObject private var signals: TVLoadSignals
    @EnvironmentObject private var presenter: TVPlaybackPresenter
    @ObservedObject private var dedupeCompletion = FilmDedupeCompletionV2.shared
    /// See OnDemandViewV2: On Demand never observed the
    /// invalidation signal, so a profile switch could
    /// leave the previous profile's catalog standing.
    @ObservedObject private var invalidation = CatalogInvalidationV2.shared

    let container: ModelContainer
    @StateObject private var model: TVOnDemandModel
    @State private var services: TVOnDemandServices

    @AppStorage(AppSettingsKey.moviesOrTV) private var moviesOrTV: String = "movies"
    @ObservedObject private var seriesGrouping = SeriesGroupingCenterV2.shared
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
    @AppStorage(AppSettingsKey.kidsHiddenFilms) private var kidsHiddenFilmsRaw: String = "[]"
    @AppStorage(AppSettingsKey.kidsMovieCeiling) private var kidsMovieCeilingRaw: String = ""
    @AppStorage(AppSettingsKey.kidsTVCeiling) private var kidsTVCeilingRaw: String = ""
    @State private var kidsHistoryAllowed: Set<String> = []
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly = false
    @AppStorage(AppSettingsKey.localOnly) private var localOnly = false
    @AppStorage(AppSettingsKey.showContinueWatching) private var showContinueWatching = true
    @AppStorage(AppSettingsKey.showNewlyAdded) private var showNewlyAdded = true
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails = true
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails = true
    @AppStorage(AppSettingsKey.hiddenGenreRails) private var hiddenGenreRailsRaw = ""
    @AppStorage(AppSettingsKey.hiddenDecadeRails) private var hiddenDecadeRailsRaw = ""
    @AppStorage(AppSettingsKey.showFeatured) private var showFeatured = true
    @AppStorage(AppSettingsKey.showTrending) private var showTrending = true
    @AppStorage(AppSettingsKey.showImportedVideos) private var showImportedVideos = true
    @AppStorage(AppSettingsKey.hiddenCuratedRails) private var hiddenCuratedRailsRaw = ""
    @State private var tmdbRails = OnDemandTmdbRailsV2()
    @ObservedObject private var railsCenter = TmdbRailsCenterV2.shared
    @State private var tmdbMatchIndex: [String: [FilmRow]] = [:]
    @State private var tmdbMatchesLoaded = false
    @State private var selectedTmdb: TmdbTitleV2?
    private var hiddenCuratedRails: Set<String> { HiddenRailSet.decode(hiddenCuratedRailsRaw) }

    @State private var selectedGenre: String?
    @State private var selectedFilm: FilmRow?
    @State private var playingImported: ImportedVideoValueV2?
    @State private var missingLoadDismissed = false
    @State private var archiveLoadInFlight = false
    @State private var loadMessage: String?
    @State private var sampleMessage: String?
    @State private var isSeedingSample = false
    @State private var showingAddSource = false
    /// The load-finish epoch the post-load dedupe last
    /// ran for (one dedupe per finished film load, the
    /// iPhone tab's rule).
    @State private var dedupedForEpoch = 0

    init(container: ModelContainer, model: TVOnDemandModel? = nil) {
        self.container = container
        _model = StateObject(wrappedValue: model
            ?? TVOnDemandModel(container: container))
        _services = State(initialValue: TVOnDemandServices(container: container))
    }

    // MARK: - Inputs as values

    private var vodPlaylists: [PlaylistV2] {
        TVFilmSurface.vodPlaylists(playlists: playlists, profiles: profiles)
    }

    private var enabledArchive: [OnDemandSourceV2] {
        TVFilmSurface.enabledArchiveSources(
            sources: archiveSources, profiles: profiles)
    }

    private var sourceIds: Set<String> {
        TVFilmSurface.sourceIds(
            vodPlaylists: vodPlaylists, archiveSources: enabledArchive)
    }

    private var hiddenLiveCategories: [String: Set<String>] {
        HiddenCategoriesV2.names(
            ProfileStoreV2.activeProfile(profiles: profiles)?.settings.hiddenCategories ?? [:],
            kind: .live)
    }
    private var hiddenVodCategories: [String: Set<String>] {
        HiddenCategoriesV2.names(
            ProfileStoreV2.activeProfile(profiles: profiles)?.settings.hiddenCategories ?? [:],
            kind: .vod)
    }

    private var filter: FilmLoadFilterV2 {
        TVFilmFilterLogic.filter(
            sourceIds: sourceIds, mode: moviesOrTV,
            adultVisible: adultVisible,
            hideUnplayable: hideUnplayable,
            hideWebmOnly: hideWebmOnly,
            localOnly: localOnly,
            hiddenCategories: hiddenVodCategories,
            kidsRestriction: KidsRestrictionV2.active(profiles: profiles))
    }

    /// What the rails are built from: the filter, every
    /// store-change signal that reaches this tab (a load
    /// finishing, a playlist landing, a dedupe pass, an
    /// Archive stamp moving). The genre is NOT in it —
    /// it keys only the grid, inside the model.
    private var catalogKey: String {
        filter.signature
            + "|\(signals.refreshEpoch)|\(signals.loadProgressTick)"
            + "|\(dedupeCompletion.changedPasses)"
            + "|" + TVFilmSurface.stampSignature(
                vodPlaylists: vodPlaylists, archiveSources: enabledArchive)
            + "|kids:" + kidsApprovedChannelsRaw + kidsApprovedFilmsRaw + kidsHiddenFilmsRaw + kidsMovieCeilingRaw + kidsTVCeilingRaw
            + "|profile:" + (ProfileStoreV2.activeProfileId ?? "")
            + "|epoch:" + String(invalidation.epoch)
    }

    private var missingPlaylists: [PlaylistV2] {
        vodPlaylists.filter { $0.lastFetchedAt == nil }
    }

    private var missingArchive: [OnDemandSourceV2] {
        enabledArchive.filter { $0.lastFetchedAt == nil && $0.type != .m3u }
    }

    private var loadInFlight: Bool {
        runner.isLoading || runner.isLoadingMissing || archiveLoadInFlight
    }

    private var hasAnyFilmSource: Bool {
        !vodPlaylists.isEmpty || !enabledArchive.isEmpty
    }

    private var continueWatching: [ResumeSnapshotV2] {
        TVContinueWatchingLogic.filmEntries(resumeRows
            .filter { $0.profileId == HistoryProfileV2.currentId()
                && (!KidsRestrictionV2.current().isKids
                    || kidsHistoryAllowed.contains($0.contentKey)) }
            .map {
            ResumeSnapshotV2(
                key: $0.contentKey, title: $0.title, year: $0.year,
                posterURL: $0.posterURL, group: $0.group,
                positionSeconds: $0.positionSeconds,
                durationSeconds: $0.durationSeconds, updatedAt: $0.updatedAt)
        }, includeImported: true)
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            content
                .navigationDestination(item: $selectedFilm) { film in
                    TVFilmDetailView(
                        film: film,
                        catalog: model.catalog,
                        services: services,
                        enabledSourceIds: sourceIds,
                        namesBySlug: TVFilmSurface.namesBySlug(
                            playlists: playlists,
                            archiveSources: archiveSources),
                        hiddenCategories: filter.hiddenCategories)
                }
                .navigationDestination(item: $selectedTmdb) { title in
                    TVTmdbDetailView(
                        title: title, mode: moviesOrTV, services: services,
                        enabledSourceIds: sourceIds,
                        hiddenCategories: filter.hiddenCategories,
                        namesBySlug: TVFilmSurface.namesBySlug(
                            playlists: playlists,
                            archiveSources: archiveSources))
                }
                .sheet(isPresented: $showingAddSource) { TVAddSourceView() }
                .fullScreenCover(item: $playingImported) { video in
                    TVImportedPlayerView(video: video, playback: services.playback)
                }
        }
        .task(id: catalogKey + "|genre:" + (selectedGenre ?? "")) {
            guard hasAnyFilmSource else { return }
            await model.rebuild(
                catalogKey: catalogKey,
                filter: filter,
                genre: selectedGenre,
                loadInFlight: loadInFlight)
        }
        .onChange(of: signals.refreshEpoch) { _, epoch in
            // A finished load flow that included film
            // sources is followed by a dedupe pass (the
            // B.3 rule); single-flight inside the service
            // makes a Guide-side finish harmless.
            guard epoch > dedupedForEpoch else { return }
            dedupedForEpoch = epoch
            guard vodPlaylists.contains(where: { $0.lastFetchedAt != nil })
            else { return }
            Task {
                let outcome = await services.dedupe.run()
                dedupeCompletion.record(outcome: outcome)
            }
        }
        .task(id: "tmdb|" + filter.signature) { await loadTmdbRails() }
        .task(id: historyFenceKey) { refreshKidsHistory() }
        .onChange(of: railsCenter.entries) { _, _ in
            if let held = railsCenter.entry(
                forKey: TmdbRailsCenterV2.currentKey(filter: filter)) {
                tmdbRails = held.rails
                tmdbMatchIndex = held.matchIndex
                tmdbMatchesLoaded = held.matchesLoaded
            }
        }
        .onChange(of: moviesOrTV) { _, _ in
            // A genre picked among movies is not a promise
            // about shows; the grid reopens whole.
            selectedGenre = nil
        }
    }

    private var historyFenceKey: String {
        "history|" + catalogKey + "|" + String(resumeRows.count)
    }
    private func refreshKidsHistory() {
        let mine: [String] = resumeRows
            .filter { $0.profileId == HistoryProfileV2.currentId() }
            .map(\.contentKey)
        let films: Set<String> = KidsHistoryFenceV2.allowedKeys(
            mine, restriction: KidsRestrictionV2.current(),
            context: modelContext)
        let imported: Set<String> = KidsHistoryFenceV2.importedAllowedKeys(
            profile: ProfileStoreV2.activeProfile(profiles: profiles),
            isKids: isKidsProfile, context: modelContext)
        kidsHistoryAllowed = films.union(imported)
    }

    @ViewBuilder
    private var content: some View {
        if !hasAnyFilmSource, isKidsProfile {
            KidsEmptyApprovalViewV2()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !hasAnyFilmSource {
            noSourcesState
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 36) {
                    header
                    if TVFilmLoadLogic.shouldOffer(
                        missingPlaylists: missingPlaylists.count,
                        missingArchiveSources: missingArchive.count,
                        dismissed: missingLoadDismissed,
                        loadInFlight: loadInFlight) {
                        missingLoadBar
                    }
                    if let loadMessage {
                        Text(loadMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if let error = runner.loadError {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                    if !model.hasLoadedOnce {
                        HStack(spacing: 16) {
                            ProgressView()
                            Text("Loading your library…")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 60)
                    } else if selectedGenre == nil {
                        railsSections
                        gridSection
                    } else {
                        gridSection
                    }
                }
                .padding(.horizontal, 48)
                .padding(.vertical, 24)
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 24) {
                Text("On Demand")
                    .font(.largeTitle)
                    .bold()
                if model.hasScannedOnce {
                    Text("\(model.totalCount) \(moviesOrTV == "tv" ? "shows" : "titles") · \(vodPlaylists.count + enabledArchive.count) sources")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if loadInFlight {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading sources…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if moviesOrTV == "tv",
               let line = seriesGrouping.status.line(
                   isRunning: seriesGrouping.isRunning) {
                Text(line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 20) {
                Button { moviesOrTV = "movies" } label: {
                    Label("Movies", systemImage: moviesOrTV == "tv"
                        ? "film" : "checkmark.circle.fill")
                }
                Button { moviesOrTV = "tv" } label: {
                    Label("TV Shows", systemImage: moviesOrTV == "tv"
                        ? "checkmark.circle.fill" : "tv")
                }
                genreMenu
                Spacer()
                Button("Refresh") { refreshSources() }
                    .disabled(loadInFlight)
            }
            .focusSection()
        }
    }

    /// Genres with the scan's true counts — picking one
    /// pages the grid through that genre alone.
    private var genreMenu: some View {
        Menu {
            Button("All genres") { selectedGenre = nil }
            ForEach(model.genreRails) { rail in
                Button("\(rail.title) (\(rail.totalCount))") {
                    selectedGenre = rail.id
                }
            }
        } label: {
            Label(selectedGenre ?? "Genres",
                  systemImage: "line.3.horizontal.decrease")
        }
        .disabled(model.genreRails.isEmpty)
    }

    private var missingLoadBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TVFilmLoadLogic.offerTitle(
                missingPlaylists: missingPlaylists.count,
                missingArchiveSources: missingArchive.count))
                .font(.title3)
                .bold()
            Text("Loading fetches their film lists. Nothing loads automatically — the Guide's launch load never waits on a film catalog.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Button("Load") { loadMissing() }
                    .buttonStyle(.borderedProminent)
                Button("Not now") { missingLoadDismissed = true }
            }
        }
        .padding(24)
        .background(Color.secondary.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .focusSection()
    }

    // MARK: - Rails and grid

    @ViewBuilder
    private var railsSections: some View {
        // The Profile rail switches (M11d), applied to
        // the held rails: hiding a rail never rescans,
        // and the grid below keeps every title reachable.
        // TMDB rails first, the iPhone order (Dec 10, 2026
        // night - the recorded M11 cut, closed): Featured,
        // the honest status line, Continue Watching,
        // Trending and the curated lists. Their own task
        // and state, so the library scan can never keep
        // them off the screen; kids approved-only whatever
        // the toggle says, through the same visibility rule.
        if tmdbRails.mode == moviesOrTV {
            if showFeatured,
               let featured = tmdbVisibility(tmdbRails.trending).shown.first {
                tmdbRailSection(title: "Featured today", titles: [featured])
            }
            if let message = tmdbRails.statusMessage {
                HStack(spacing: 16) {
                    if tmdbRails.status == .loading { ProgressView() }
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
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
        if showImportedVideos {
            TVImportedRailView(playback: services.playback)
        }
        if showNewlyAdded && !model.newlyAdded.isEmpty {
            railSection(title: "Newly added", rows: model.newlyAdded, total: nil)
        }
        ForEach(TVRailVisibilityLogic.shown(
            model.genreRails, masterOn: showGenreRails,
            hiddenRaw: hiddenGenreRailsRaw)) { rail in
            railSection(title: rail.title, rows: rail.rows, total: rail.totalCount)
        }
        ForEach(TVRailVisibilityLogic.shown(
            model.decadeRails, masterOn: showDecadeRails,
            hiddenRaw: hiddenDecadeRailsRaw)) { rail in
            railSection(title: rail.title, rows: rail.rows, total: rail.totalCount)
        }
    }


    private func libraryMatch(for title: TmdbTitleV2) -> FilmRow? {
        TmdbLibraryMatchV2.match(for: title, in: tmdbMatchIndex)
    }

    private func tmdbVisibility(_ titles: [TmdbTitleV2]) -> TmdbRailVisibilityV2 {
        TmdbRailVisibilityV2.decide(
            titles: titles, hideUnplayable: hideUnplayable || isKidsProfile,
            matchesLoaded: tmdbMatchesLoaded,
            isPlayableMatch: { libraryMatch(for: $0)?.isPlayable == true })
    }

    private func tmdbRailSection(title: String, titles: [TmdbTitleV2]) -> some View {
        let visibility = tmdbVisibility(titles)
        // Settled-empty rails do not render (RailVisibilityV2);
        // a match still loading keeps header and note.
        return Group {
            if RailVisibilityV2.shouldShow(
                visibleCount: visibility.shown.count,
                settled: tmdbMatchesLoaded) {
                tmdbRailContent(title: title, visibility: visibility)
            }
        }
    }

    private func tmdbRailContent(title: String, visibility: TmdbRailVisibilityV2) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2).bold()
            if let note = visibility.note {
                Text(note).font(.callout).foregroundStyle(.secondary)
            }
            if !visibility.shown.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 32) {
                        ForEach(visibility.shown) { tmdbTitle in
                            Button {
                                // In the library: the film/show
                                // detail itself, Play direct.
                                if let film = libraryMatch(for: tmdbTitle) {
                                    selectedFilm = film
                                } else {
                                    selectedTmdb = tmdbTitle
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    TVFilmCard(
                                        title: tmdbTitle.displayTitle,
                                        year: tmdbTitle.year,
                                        posterURL: tmdbTitle.posterURL,
                                        detail: tmdbTitle.voteAverage.map {
                                            $0 > 0 ? "★ \(String(format: "%.1f", $0))" : ""
                                        })
                                    Text(libraryMatch(for: tmdbTitle) != nil
                                         ? "In your library"
                                         : (tmdbMatchesLoaded ? "Not in your library" : " "))
                                        .font(.callout)
                                        .foregroundStyle(libraryMatch(for: tmdbTitle) != nil
                                                         ? Color.green : Color.secondary)
                                }
                            }
                            .buttonStyle(TVPosterButtonStyle())
                            .contextMenu {
                                if let film = libraryMatch(for: tmdbTitle),
                                   film.isPlayable, !film.isEpisode {
                                    Button("Play") {
                                        presenter.playFilm(
                                            filmKey: film.key,
                                            enabledSourceIds: sourceIds,
                                            resumeFrom: nil, title: film.title)
                                    }
                                }
                                Button("Details") {
                                    if let film = libraryMatch(for: tmdbTitle) {
                                        selectedFilm = film
                                    } else {
                                        selectedTmdb = tmdbTitle
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 16)
                    .padding(.horizontal, 8)
                }
                .focusSection()
            }
        }
    }

    /// The iPhone loader, same service and rules: cache-
    /// first lists, one bounded indexed library match
    /// (show-level since grouping), honest states.
    private func loadTmdbRails() async {
        // Held rails (TmdbRailsCenterV2, Eric Dec 10,
        // 2026 23:16): a swap back is instant, a stale
        // entry revalidates behind what is on screen, and
        // nothing here blanks the top of the tab first.
        let filter = filter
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
            filter: filter, container: container),
              !Task.isCancelled else { return }
        tmdbRails = entry.rails
        tmdbMatchIndex = entry.matchIndex
        tmdbMatchesLoaded = entry.matchesLoaded
    }

    @ViewBuilder
    private func railSection(
        title: String, rows: [FilmRow], total: Int?
    ) -> some View {
        // Settled-empty rails do not render (RailVisibilityV2).
        if RailVisibilityV2.shouldShow(visibleCount: rows.count, settled: true) {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                Text(title)
                    .font(.title2)
                    .bold()
                if let total, total > rows.count {
                    // A capped rail says so; the genre menu
                    // (or All titles) is where the rest are.
                    Text("\(total) titles")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 32) {
                    ForEach(rows) { film in
                        Button { selectedFilm = film } label: {
                            TVFilmCard(
                                title: film.cardTitle, year: film.year,
                                posterURL: film.posterURL, detail: film.cardDetail)
                        }
                        .buttonStyle(TVPosterButtonStyle())
                    }
                }
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
            }
            .focusSection()
        }
        }
    }

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Continue Watching")
                .font(.title2)
                .bold()
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 32) {
                    ForEach(continueWatching) { entry in
                        VStack(alignment: .leading, spacing: 8) {
                            Button { openContinueWatching(entry) } label: {
                                TVFilmCard(
                                    title: entry.title, year: entry.year,
                                    posterURL: entry.posterURL)
                            }
                            .buttonStyle(TVPosterButtonStyle())
                            ProgressView(value: entry.progress)
                                .frame(width: TVFilmCard.width)
                            if let label = entry.timeLeftLabel {
                                Text(label)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contextMenu {
                            Button("Remove", role: .destructive) {
                                removeContinueWatching(entry)
                            }
                        }
                    }
                }
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
            }
            .focusSection()
        }
    }

    private var gridSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(TVFilmDetailLogic.gridTitle(
                genre: selectedGenre, mode: moviesOrTV))
                .font(.title2)
                .bold()
            if model.gridRows.isEmpty && isKidsProfile {
                KidsEmptyApprovalViewV2()
            } else if model.gridRows.isEmpty {
                Text(emptyMessage)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            } else {
                LazyVGrid(
                    columns: [GridItem(
                        .adaptive(minimum: TVFilmCard.width), spacing: 32)],
                    spacing: 36
                ) {
                    ForEach(model.gridRows) { film in
                        Button { selectedFilm = film } label: {
                            TVFilmCard(
                                title: film.cardTitle, year: film.year,
                                posterURL: film.posterURL, detail: film.cardDetail)
                        }
                        .buttonStyle(TVPosterButtonStyle())
                        .onAppear { model.gridRowAppeared(film.key) }
                    }
                }
                .focusSection()
                if model.gridAtWindowCap {
                    Button("Continue with the next titles") {
                        model.continueGridWindow()
                    }
                }
            }
            if model.gridCanGoBack {
                Button("Back to earlier titles") {
                    model.previousGridWindow()
                }
            }
            if model.toggleHiddenCount > 0 && selectedGenre == nil {
                Text("\(model.toggleHiddenCount) titles are hidden by the On Demand filters in Settings → Guide & On Demand")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyMessage: String {
        if !missingPlaylists.isEmpty || !missingArchive.isEmpty {
            return "Nothing loaded yet — load a source above to fill this in."
        }
        if let selectedGenre {
            return "No \(selectedGenre) titles in the sources that are switched on."
        }
        return moviesOrTV == "tv"
            ? "No shows in the sources that are switched on."
            : "No titles in the sources that are switched on."
    }

    // MARK: - Empty state

    private var noSourcesState: some View {
        VStack(spacing: 24) {
            ContentUnavailableView {
                Label("No On Demand sources yet", systemImage: "film")
            } description: {
                Text("Add a playlist or an Archive source in Settings, or load the two free sample sources to try the app — the Internet Archive films load right away. The full sample list is in Settings → Sources → Sample sources.")
            }
            HStack(spacing: 24) {
                Button("Load sample sources") { loadArchiveSample() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSeedingSample)
                Button("Add source") { showingAddSource = true }
            }
            if let sampleMessage {
                Text(sampleMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Text("Sources sync between your devices through iCloud; titles download on each device, and passwords never sync.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Loading actions

    /// The missing load: playlists through the runner
    /// (the one load path), Archive sources through
    /// their service with the load centre reporting, a
    /// dedupe pass after Archive titles land (the
    /// runner's finish triggers its own). Failures are
    /// said, per source, never swallowed.
    private func loadMissing() {
        loadMessage = nil
        if !missingPlaylists.isEmpty {
            runner.startLoad(
                for: missingPlaylists, guideIsEmpty: model.totalCount == 0)
        }
        loadArchiveSources(missingArchive)
    }

    /// Refresh what is switched on: VOD playlists
    /// through the runner's full refresh, Archive
    /// sources through their service (a refresh resolves
    /// titles the store does not have yet — the Archive
    /// service's own bound).
    private func refreshSources() {
        loadMessage = nil
        if !vodPlaylists.isEmpty {
            runner.refreshAll(targets: vodPlaylists)
        }
        loadArchiveSources(enabledArchive.filter { $0.type != .m3u })
    }

    private func loadArchiveSources(_ targets: [OnDemandSourceV2]) {
        guard !targets.isEmpty, !archiveLoadInFlight else { return }
        archiveLoadInFlight = true
        Task {
            var loaded = 0
            var failed: [String] = []
            for source in targets {
                center.report(
                    slug: source.id,
                    progress: SourceLoadProgressV2(stage: .loadingChannels))
                do {
                    let result = try await services.archive.refresh(
                        spec: ArchiveSourceSpecV2(source))
                    loaded += result.resolvedCount
                } catch {
                    failed.append("\(source.name): \(error.localizedDescription)")
                }
                center.finish(slug: source.id)
            }
            if loaded > 0 {
                let outcome = await services.dedupe.run()
                dedupeCompletion.record(outcome: outcome)
            }
            archiveLoadInFlight = false
            if !failed.isEmpty {
                loadMessage = failed.joined(separator: "\n")
            } else if loaded > 0 {
                loadMessage = "Loaded \(loaded) new titles."
            }
        }
    }

    /// The sample pair, from the empty state (Dec 10, 2026
    /// parity): the iPhone On Demand tab's "Load sample
    /// sources" is loadSamples() - Free-TV AND the Internet
    /// Archive feature films, whichever is missing - where
    /// the TV inserted the Archive alone, so the same button
    /// in the same place built a different store. Then the
    /// TV-shaped half, kept: the Archive titles load at once
    /// through the background Archive service (the missing-
    /// load offer would be asking the same question twice),
    /// and a just-inserted Free-TV loads through the runner
    /// so the Guide is not left seeded-but-empty. 30,758
    /// films need no tvOS exception: same checkpointed
    /// background ingest, same store, paged reads - nothing
    /// here parses a catalogue on the main thread.
    private func loadArchiveSample() {
        guard !isSeedingSample else { return }
        isSeedingSample = true
        Task {
            let result = await SampleSeedService(container: container)
                .loadSamples()
            sampleMessage = result.message
            isSeedingSample = false
            guard result.archiveSource != .failed else { return }
            ICloudSettingsSync.shared.pushSoon()
            if result.livePlaylist == .inserted {
                let slug = SampleSeedV2.livePlaylistSlug
                if let playlist = (try? modelContext.fetch(
                    FetchDescriptor<PlaylistV2>(
                        predicate: #Predicate { $0.slug == slug })))?.first {
                    runner.startLoad(for: [playlist], guideIsEmpty: true)
                }
            }
            let sampleId = SampleSeedV2.archiveSourceId
            if let source = (try? modelContext.fetch(FetchDescriptor<OnDemandSourceV2>(
                predicate: #Predicate { $0.id == sampleId })))?.first {
                loadArchiveSources([source])
            }
        }
    }

    // MARK: - Continue Watching actions

    private func openContinueWatching(_ entry: ResumeSnapshotV2) {
        if TVContinueWatchingLogic.isImported(entry.key) {
            let key = entry.key
            if let row = (try? modelContext.fetch(FetchDescriptor<ImportedVideoV2>(
                predicate: #Predicate { $0.key == key })))?.first {
                playingImported = ImportedVideoValueV2(row)
            } else {
                loadMessage = "\u{201C}\(entry.title)\u{201D} is no longer imported. Hold Select on it to remove the entry."
            }
            return
        }
        Task {
            let rows = await model.catalog.byKeys([entry.key])
            if let film = rows.rows.first {
                selectedFilm = film
            } else {
                loadMessage = "“\(entry.title)” is no longer in your library. Hold Select on it to remove the entry."
            }
        }
    }

    /// Remove an entry: the resume row and any
    /// recently-watched row for the same film (the
    /// iPhone's remove did both).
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

// MARK: - Poster card

/// One film poster at ten feet: the poster, two lines
/// of title, the year. Posters load async inside the
/// card (CachedPosterImage), so a rail never blocks on
/// the network.
struct TVFilmCard: View {
    static let width: CGFloat = 220
    static let posterHeight: CGFloat = 330

    var title: String
    var year: Int
    var posterURL: String
    var detail: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CachedPosterImage(
                urlString: posterURL,
                width: Self.width, height: Self.posterHeight,
                cornerRadius: 12,
                placeholderSystemImage: "film")
            // Reserved boxes (Dec 10, 2026 layout sweep):
            // a one-line title or a missing year used to
            // make a shorter card, so rails and grids
            // reflowed by title. Explicit sizes, same
            // card every time.
            Text(title)
                .font(.system(size: 23, weight: .semibold))
                .lineLimit(2)
                .frame(width: Self.width, height: 60, alignment: .topLeading)
            Text([year > 0 ? String(year) : nil, detail].compactMap { $0 }.joined(separator: " · ").isEmpty ? " " : [year > 0 ? String(year) : nil, detail].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 19))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: 24, alignment: .leading)
        }
        .frame(width: Self.width, alignment: .leading)
    }
}

/// Focused posters lift; unfocused stay flat — the row
/// style's poster twin (the chrome in a wrapper view,
/// because ButtonStyleConfiguration has no focus
/// member; see TVRowButtonStyle). The scale is the
/// tvOS idiom, kept modest so a focused poster never
/// covers its neighbours' titles.
struct TVPosterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVPosterBody(label: configuration.label)
    }
}

private struct TVPosterBody<Label: View>: View {
    @Environment(\.isFocused) private var isFocused
    let label: Label

    var body: some View {
        label
            .padding(10)
            .background(isFocused
                ? Color.accentColor.opacity(0.22)
                : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .scaleEffect(isFocused ? 1.06 : 1.0)
    }
}
#endif // os(tvOS)
