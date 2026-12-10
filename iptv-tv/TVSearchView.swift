// TVSearchView.swift
//
// The Apple TV Search tab — M11b of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan).
//
// Its own tab because that is the tvOS idiom: the system
// search field and remote keyboard own the top of the
// screen, results below, Menu back to the tab bar. A
// search field squeezed into the Guide header would
// fight the grid for focus on every visit.
//
// The data path is the Guide's, through this tab's own
// TVChannelListModel (own scan cache, own pages): the
// typed query goes into the catalog filter — channel
// names via the stored nameSearch, programme titles via
// the service's bounded programme search feeding
// programmeTvgKeys, exactly the iPhone Guide's two
// halves — and results page over the key list. Nothing
// filters rows in a view body, and an empty query scans
// nothing at all: a 100k-channel store is never scanned
// to fill a screen nobody typed into yet
// (TVSearchLogic).
//
// Keystrokes are debounced before either service call:
// the remote keyboard reports text as it changes, and a
// scan per character over a large panel is work nobody
// asked for. The .task(id:) cancellation does the rest —
// a superseded scan's result is discarded by the model.
//
// Results are rows, not a grid: what a searcher needs is
// the channel, what is on it now, and Select to play
// (hold Select to favourite, as in the Guide). The
// now/next line reads the same window store shape, one
// fetch per result version.
//
// M11c added the film half: the same query runs the
// film catalog's bounded title search in BOTH modes
// (Search does not inherit the On Demand tab's
// Movies/TV switch — a person typing a title has
// already decided what they want), and matches land
// as a poster section under the channels, opening the
// same film detail. Sections exist only when they
// have rows (TVSearchSectionsLogic); either half alone
// is a complete answer, and a TV with only film
// sources searches films instead of saying it has no
// sources.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVSearchView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query private var profiles: [ViewingProfileV2]
    @Query private var favorites: [FavoriteV2]
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var center: GuideLoadCenter
    @EnvironmentObject private var signals: TVLoadSignals
    @EnvironmentObject private var presenter: TVPlaybackPresenter

    let container: ModelContainer

    @StateObject private var model: TVChannelListModel
    @StateObject private var windowStore = GuideWindowStoreV2()
    /// This tab's own film model (its own catalog
    /// service, as the channel model is its own) and the
    /// detail's services.
    @StateObject private var filmModel: TVOnDemandModel
    @State private var filmServices: TVOnDemandServices

    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData = false
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry = ""
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly = false
    @AppStorage(AppSettingsKey.localOnly) private var localOnly = false

    @State private var searchText = ""
    /// Normalised channel ids whose programme titles match
    /// the current query, from the service's bounded
    /// search. The epoch is what re-runs the rebuild when
    /// a finished programme search changes the set (the
    /// iPhone Guide's pair).
    @State private var programmeTvgKeys: Set<String> = []
    @State private var programmeEpoch = 0
    /// The query whose results are on screen, so a new
    /// query still being scanned says so instead of
    /// showing the previous query's rows as its own.
    /// The QUERY, not the full derived key: a favourite
    /// toggled in the results or a load landing rebuilds
    /// the same query underneath, and those rows stay up
    /// while it does (a reload never blanks content).
    @State private var completedQuery: String?
    @State private var filmRows: [FilmRow] = []
    /// The film half's completed key, so a programme
    /// epoch or a favourite rebuilds the channels
    /// without rescanning the film catalog for a query
    /// it already answered.
    @State private var filmCompletedKey: String?
    @State private var selectedFilm: FilmRow?
    @State private var now = Date()

    init(container: ModelContainer) {
        self.container = container
        _model = StateObject(wrappedValue: TVChannelListModel(container: container))
        _filmModel = StateObject(wrappedValue: TVOnDemandModel(container: container))
        _filmServices = State(initialValue: TVOnDemandServices(container: container))
    }

    private var livePlaylists: [PlaylistV2] {
        TVChannelSurface.livePlaylists(playlists: playlists, profiles: profiles)
    }

    private var vodPlaylists: [PlaylistV2] {
        TVFilmSurface.vodPlaylists(playlists: playlists, profiles: profiles)
    }

    private var enabledArchive: [OnDemandSourceV2] {
        TVFilmSurface.enabledArchiveSources(
            sources: archiveSources, profiles: profiles)
    }

    private var filmSourceIds: Set<String> {
        TVFilmSurface.sourceIds(
            vodPlaylists: vodPlaylists, archiveSources: enabledArchive)
    }

    private var hasFilmSources: Bool {
        !vodPlaylists.isEmpty || !enabledArchive.isEmpty
    }

    /// What the film half is built from: the query, the
    /// source set and stamps, the adult setting, the
    /// load signals — never the programme epoch or the
    /// favourites count, which cannot move a film title.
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

    private var filmKey: String {
        query + "|\(signals.refreshEpoch)|\(adultVisible)|\(hideUnplayable)|\(hideWebmOnly)|\(localOnly)"
            + "|" + filmSourceIds.sorted().joined(separator: ",")
            + "|" + TVFilmSurface.stampSignature(
                vodPlaylists: vodPlaylists, archiveSources: enabledArchive)
            + "|hidden:" + HiddenCategoriesV2.signature(hiddenVodCategories)
    }

    private var favoriteKeys: Set<String> { Set(favorites.map(\.key)) }

    private var query: String { TVSearchLogic.query(searchText) }

    private var derivedKey: String {
        TVChannelSurface.derivedKey(
            signals: signals,
            searchProgrammesEpoch: programmeEpoch,
            searchText: query,
            adultVisible: adultVisible,
            defaultCountry: defaultGuideCountry,
            onlyGuideData: onlyGuideData,
            favoritesCount: favorites.count,
            slugs: livePlaylists.map(\.slug))
            + "|hidden:" + HiddenCategoriesV2.signature(hiddenLiveCategories)
    }

    private var vpnLockedSlugs: Set<String> {
        guard !VpnMonitor.shared.isVpnDetected else { return [] }
        return Set(playlists.filter { $0.vpnOnly }.map(\.slug))
    }

    private var epgLoadingSlugs: Set<String> {
        Set(center.progressBySlug.compactMap { slug, progress in
            progress.stage == .loadingGuide ? slug : nil
        })
    }

    private var windowStart: Date { GuideWindowMath.windowStart(for: now) }

    private var windowKey: String {
        "\(model.channelsVersion)|\(Int(windowStart.timeIntervalSince1970))"
            + "|\(epgLoadingSlugs.sorted().joined(separator: ","))"
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Search")
                .searchable(text: $searchText, prompt: "Search channels, programmes and films")
                .navigationDestination(item: $selectedFilm) { film in
                    TVFilmDetailView(
                        film: film,
                        catalog: filmModel.catalog,
                        services: filmServices,
                        enabledSourceIds: filmSourceIds,
                        namesBySlug: TVFilmSurface.namesBySlug(
                            playlists: playlists,
                            archiveSources: archiveSources))
                }
        }
        .task(id: searchText) {
            await updateProgrammeMatches()
        }
        .task(id: derivedKey + "|" + filmKey) {
            guard TVSearchLogic.isActive(searchText),
                  !livePlaylists.isEmpty || hasFilmSources else {
                return
            }
            // Debounce the keyboard: the next character
            // cancels this task and restarts the wait, so
            // the scan runs for the query the user settled
            // on, not every prefix of it.
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
            } catch {
                return
            }
            if !livePlaylists.isEmpty {
                await model.rebuild(
                    key: derivedKey,
                    filter: TVGuideFilterLogic.filter(
                        slugs: livePlaylists.map(\.slug),
                        favoriteKeys: Array(favoriteKeys),
                        adultVisible: adultVisible,
                        defaultCountry: defaultGuideCountry,
                        onlyGuideData: onlyGuideData,
                        searchQuery: query,
                        programmeTvgKeys: programmeTvgKeys,
                        hiddenCategories: hiddenLiveCategories),
                    refreshEpoch: signals.refreshEpoch,
                    loadProgressTick: signals.loadProgressTick + signals.guideTick,
                    loadInFlight: runner.isLoading || runner.isLoadingMissing)
                guard !Task.isCancelled else { return }
            }
            if hasFilmSources && filmCompletedKey != filmKey {
                await searchFilms()
                guard !Task.isCancelled else { return }
            }
            completedQuery = query
        }
        .task(id: windowKey) {
            guard !model.rows.isEmpty else { return }
            await windowStore.loadIfNeeded(
                GuideWindowSignatureV2(
                    channelIds: model.rows.map(\.tvgKey),
                    windowStart: windowStart,
                    hoursShown: TVGuideGridMath.fetchedHours,
                    epgLoadingSlugs: epgLoadingSlugs,
                    channelsVersion: model.channelsVersion),
                service: model.catalog)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                now = Date()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if livePlaylists.isEmpty && !hasFilmSources {
            ContentUnavailableView {
                Label("No sources yet", systemImage: "tv.slash")
            } description: {
                Text("Add a source or load a sample in the Guide, On Demand or Settings tab, then search it here.")
            }
        } else if !TVSearchLogic.isActive(searchText) {
            ContentUnavailableView {
                Label("Search channels, programmes and films", systemImage: "magnifyingglass")
            } description: {
                Text("Type a channel name, a film or show title, or the name of a programme on in the next few hours.")
            }
        } else if completedQuery != query {
            VStack(spacing: 20) {
                ProgressView()
                Text("Searching for “\(query)”…")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if TVSearchSectionsLogic.sections(
            channelCount: livePlaylists.isEmpty ? 0 : model.rows.count,
            filmCount: filmRows.count).isEmpty {
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } description: {
                Text("No channel, upcoming programme or film matches “\(query)” in the sources that are switched on.")
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 36) {
                    if !livePlaylists.isEmpty && !model.rows.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("\(model.matchingCount) \(model.matchingCount == 1 ? "channel" : "channels") for “\(query)”")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            LazyVStack(spacing: 10) {
                                ForEach(model.rows) { row in
                                    resultRow(row)
                                        .onAppear { model.rowAppeared(row.key) }
                                }
                            }
                            .focusSection()
                        }
                    }
                    if !filmRows.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("\(filmRows.count) \(filmRows.count == 1 ? "title" : "titles") in On Demand")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            LazyVGrid(
                                columns: [GridItem(
                                    .adaptive(minimum: TVFilmCard.width), spacing: 32)],
                                spacing: 36
                            ) {
                                ForEach(filmRows) { film in
                                    Button { selectedFilm = film } label: {
                                        TVFilmCard(
                                            title: film.title, year: film.year,
                                            posterURL: film.posterURL)
                                    }
                                    .buttonStyle(TVPosterButtonStyle())
                                }
                            }
                            .focusSection()
                        }
                    }
                }
                .padding(.vertical, 16)
            }
            .padding(.horizontal, 48)
        }
    }

    /// The film half: both modes through the bounded
    /// service search under the TV film filter, merged
    /// in the shared title order. Each mode is capped at
    /// half the search limit so a flood of movies cannot
    /// crowd the one show out of its own search.
    private func searchFilms() async {
        let key = filmKey
        var rows: [FilmRow] = []
        for mode in ["movies", "tv"] {
            let found = await filmModel.searchFilms(
                filter: TVFilmFilterLogic.filter(
                    sourceIds: filmSourceIds, mode: mode,
                    adultVisible: adultVisible,
                    hideUnplayable: hideUnplayable,
                    hideWebmOnly: hideWebmOnly,
                    localOnly: localOnly,
                    hiddenCategories: hiddenVodCategories),
                query: query,
                limit: TVFilmPaging.searchLimit / 2)
            guard !Task.isCancelled else { return }
            rows.append(contentsOf: found)
        }
        filmRows = rows.sorted(by: OnDemandRailBuilderV2.titleOrder)
        filmCompletedKey = key
    }

    private func resultRow(_ row: ChannelRow) -> some View {
        let locked = vpnLockedSlugs.contains(row.playlistSlug)
        let programmes = windowStore.programmes(for: row.tvgKey)
        let nowNext = TVNowNextLogic.nowNext(programmes: programmes, now: now)
        return Button {
            // Locked rows stay focusable and explain
            // themselves; Select does not play them (the
            // Guide grid's rule, the models' refusal as
            // backstop).
            if !locked { presenter.play(channelKey: row.key) }
        } label: {
            HStack(spacing: 20) {
                CachedPosterImage(
                    urlString: row.logoURL,
                    width: 96, height: 72,
                    placeholderSystemImage: "tv")
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(row.name)
                            .font(.title3)
                            .bold()
                            .lineLimit(1)
                        if favoriteKeys.contains(row.key) {
                            Image(systemName: "star.fill")
                                .foregroundStyle(.yellow)
                        }
                        if locked {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.red)
                        }
                        Text(IngestProjection.keys(in: row.categoryKeys).first ?? "Uncategorized")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if locked {
                        Text(VpnMonitor.vpnRestrictedMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else if let current = nowNext.current {
                        Text("Now: \(current.title) · until \(TVTimeFormat.time.string(from: current.end))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let next = nowNext.next {
                        Text("Next: \(next.title) · \(TVTimeFormat.time.string(from: next.start))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(epgLoadingSlugs.contains(row.playlistSlug)
                            ? "Loading…" : "Unknown")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
        }
        .buttonStyle(TVRowButtonStyle())
        .contextMenu {
            if !locked {
                Button("Play") { presenter.play(channelKey: row.key) }
            }
            Button(favoriteKeys.contains(row.key)
                ? "Remove favorite" : "Add favorite") {
                TVChannelSurface.toggleFavorite(
                    row, favorites: favorites, context: modelContext)
            }
        }
    }

    /// The programme-title half, debounced a beat shorter
    /// than the scan so its keys usually land first and
    /// the epoch rebuild is the only second scan — and
    /// only when the set actually changed (the iPhone
    /// Guide's rule).
    private func updateProgrammeMatches() async {
        guard TVSearchLogic.isActive(searchText) else {
            if !programmeTvgKeys.isEmpty {
                programmeTvgKeys = []
                programmeEpoch += 1
            }
            return
        }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
        } catch {
            return
        }
        let keys = await model.programmeTvgKeys(query: query, now: Date())
        guard !Task.isCancelled else { return }
        if keys != programmeTvgKeys {
            programmeTvgKeys = keys
            programmeEpoch += 1
        }
    }
}
#endif // os(tvOS)
