// TVSearchView.swift
//
// The Apple TV Search tab — M11b/M11c of the rebuild,
// rebuilt on the global search Dec 10, 2026 (Eric:
// "Should it be maybe a global search for Movies TV and
// Live, but it just puts whatever category you are in
// first?").
//
// Its own tab because that is the tvOS idiom: the system
// search field and remote keyboard own the top of the
// screen, results below, Menu back to the tab bar. What
// changed is everything under the field. It used to be
// two halves run in sequence — channels, then both film
// modes merged into one undifferentiated grid, the whole
// screen a spinner until the slowest half landed. Now it
// is the same GlobalSearchModelV2 the iPhone runs: Live,
// Movies and TV Shows concurrently, each section
// publishing as it lands with its own count, bounded
// with Show more, and the tab you came FROM first — the
// root remembers it, with the Guide's selected category
// (or Favorites) leading Live, or On Demand's mode
// leading when you came from there. Same filters as the
// tabs: hidden categories, the adult rule, playable,
// source toggles; narrowing paused.
//
// Focus, every state: the search field is the system's,
// results are buttons in focus sections, Show more is a
// button, and the searching/empty states carry a Clear
// search button so the remote is never stranded on a
// screen with nothing to land on. Explicit point sizes
// and reserved row heights throughout (the Dec 10 Guide
// layout lesson: tvOS text styles outgrow fixed frames
// and frames do not clip).
//
// Select on a channel plays it (a programme match is a
// channel row, with its now/next line); Select on a
// poster pushes the film detail. Hold Select favourites.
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
    @Query private var allFavorites: [FavoriteV2]
    /// This profile's stars (Dec 11, 2026): every read
    /// below - category, counts, star marks, toggles -
    /// is the current profile's list, never the table.
    private var favorites: [FavoriteV2] {
        allFavorites.filter { $0.profileId == HistoryProfileV2.currentId() }
    }
    @EnvironmentObject private var center: GuideLoadCenter
    @EnvironmentObject private var signals: TVLoadSignals
    @EnvironmentObject private var presenter: TVPlaybackPresenter

    let container: ModelContainer
    /// The tab the user came from and the Guide's category
    /// there (the root owns both) — what "your category
    /// first" means on a platform where search is its own
    /// tab.
    let originTab: TVTab
    let guideCategory: String?

    @StateObject private var model: GlobalSearchModelV2
    @StateObject private var windowStore = GuideWindowStoreV2()
    @State private var filmCatalog: FilmCatalogService
    @State private var kidsSheetRow: ChannelRow?
    @State private var filmServices: TVOnDemandServices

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
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly = false
    @AppStorage(AppSettingsKey.moviesOrTV) private var moviesOrTV: String = "movies"
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly = false
    @AppStorage(AppSettingsKey.localOnly) private var localOnly = false

    @State private var searchText = ""
    @State private var selectedFilm: FilmRow?
    @State private var now = Date()

    init(container: ModelContainer, originTab: TVTab, guideCategory: String?) {
        self.container = container
        self.originTab = originTab
        self.guideCategory = guideCategory
        _model = StateObject(wrappedValue: GlobalSearchModelV2(container: container))
        _filmCatalog = State(initialValue: FilmCatalogService(container: container))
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

    private var favoriteKeys: Set<String> { Set(favorites.map(\.contentKey)) }
    private var query: String { TVSearchLogic.query(searchText) }
    private var results: GlobalSearchResultsV2 { model.results }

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

    private var origin: GlobalSearchOriginV2 {
        if originTab == .onDemand {
            return GlobalSearchOriginV2(
                section: moviesOrTV == "tv" ? .tvShows : .movies)
        }
        return GlobalSearchOriginV2(
            section: .live,
            liveCategory: favoritesOnly ? nil : guideCategory,
            favoritesFirst: favoritesOnly)
    }

    private var inputs: GlobalSearchInputsV2 {
        GlobalSearchInputsV2(
            origin: origin,
            guideFilter: TVGuideFilterLogic.filter(
                slugs: livePlaylists.map(\.slug),
                favoriteKeys: Array(favoriteKeys),
                adultVisible: adultVisible,
                defaultCountry: defaultGuideCountry,
                onlyGuideData: onlyGuideData,
                hiddenCategories: hiddenLiveCategories),
            filmFilter: TVFilmFilterLogic.filter(
                sourceIds: filmSourceIds, mode: "movies",
                adultVisible: adultVisible,
                hideUnplayable: hideUnplayable,
                hideWebmOnly: hideWebmOnly,
                localOnly: localOnly,
                hiddenCategories: hiddenVodCategories),
            refreshEpoch: signals.refreshEpoch,
            refreshCompleted: signals.loadProgressTick + signals.guideTick)
    }

    private var searchKey: String {
        query + "|\(originTab.rawValue)|\(guideCategory ?? "-")|\(favoritesOnly)"
            + "|\(moviesOrTV)|favs:\(FavoriteProfileV2.signature(favoriteKeys))|\(signals.refreshEpoch)"
            + "|\(adultVisible)|\(livePlaylists.map(\.slug).joined(separator: ","))"
            + "|\(inputs.filmFilter.signature)"
            + "|hidden:" + HiddenCategoriesV2.signature(hiddenLiveCategories)
            + "|kids:" + kidsApprovedChannelsRaw + kidsApprovedFilmsRaw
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
        "\(results.query)|\(results.liveRows.count)"
            + "|\(Int(windowStart.timeIntervalSince1970))"
            + "|\(epgLoadingSlugs.sorted().joined(separator: ","))"
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Search")
                .searchable(text: $searchText, prompt: "Search Live, Movies and TV Shows")
                .sheet(item: $kidsSheetRow) { row in
                    ChannelKidsApprovalSheetV2(
                        key: row.key, categoryKeys: row.categoryKeys,
                        kids: KidsApprovalV2.menuKids(
                            profiles: profiles, activeIsKids: isKidsProfile))
                }
                .navigationDestination(item: $selectedFilm) { film in
                    TVFilmDetailView(
                        film: film,
                        catalog: filmCatalog,
                        services: filmServices,
                        enabledSourceIds: filmSourceIds,
                        namesBySlug: TVFilmSurface.namesBySlug(
                            playlists: playlists,
                            archiveSources: archiveSources))
                }
        }
        .task(id: searchKey) {
            guard TVSearchLogic.isActive(searchText) else {
                model.clear()
                return
            }
            // The remote keyboard settles a beat longer
            // than a phone's (the old tab's 400ms).
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
            } catch {
                return
            }
            await model.run(query: query, inputs: inputs)
        }
        .task(id: windowKey) {
            guard !results.liveRows.isEmpty else { return }
            await windowStore.loadIfNeeded(
                GuideWindowSignatureV2(
                    channelIds: results.liveRows.map(\.tvgKey),
                    windowStart: windowStart,
                    hoursShown: TVGuideGridMath.fetchedHours,
                    epgLoadingSlugs: epgLoadingSlugs,
                    channelsVersion: results.liveRows.count),
                service: model.guide)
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
        if livePlaylists.isEmpty && filmSourceIds.isEmpty {
            ContentUnavailableView {
                Label("No sources yet", systemImage: "tv.slash")
            } description: {
                Text("Add a source or load a sample in the Guide, On Demand or Settings tab, then search it here.")
            }
        } else if !TVSearchLogic.isActive(searchText) && isKidsProfile {
            VStack(spacing: 24) {
                Text("Search shows only approved channels and titles in a kids profile.")
                    .font(.title3).foregroundStyle(.secondary)
                KidsEmptyApprovalViewV2()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !TVSearchLogic.isActive(searchText) {
            ContentUnavailableView {
                Label("Search Live, Movies and TV Shows", systemImage: "magnifyingglass")
            } description: {
                Text("Type a channel, a film or show title, or a program on in the next few hours. Where you came from comes first.")
            }
        } else if results.query != query {
            stateWithClear {
                ProgressView()
                Text("Searching for “\(query)”…")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
            }
        } else if results.isComplete && !results.hasAnyRows {
            stateWithClear {
                Label("No matches", systemImage: "magnifyingglass")
                    .font(.system(size: 34, weight: .semibold))
                Text("No channel, upcoming program, movie or show matches “\(query)” in the sources that are switched on. Hidden categories and source switches still apply.")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 1100)
                if isKidsProfile { KidsEmptyApprovalViewV2() }
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 40) {
                    ForEach(results.origin.sectionOrder, id: \.self) { section in
                        sectionView(section)
                    }
                }
                .padding(.vertical, 16)
            }
            .padding(.horizontal, 48)
        }
    }

    /// A state with somewhere for the remote to land.
    private func stateWithClear<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 24) {
            content()
            Button("Clear search") { searchText = "" }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }

    @ViewBuilder
    private func sectionView(_ section: GlobalSearchSectionV2) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Text(section == .live ? "Channels" : section.title)
                    .font(.system(size: 34, weight: .bold))
                    .lineLimit(1)
                Text(countLine(section))
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if results.status(of: section) != .done {
                    ProgressView()
                }
            }
            switch section {
            case .live:
                liveSection
                programmingSection
            case .movies:
                filmSection(
                    rows: results.movieRows, shown: results.moviesShown,
                    section: .movies)
            case .tvShows:
                filmSection(
                    rows: results.tvRows, shown: results.tvShown,
                    section: .tvShows)
            }
        }
    }

    private func countLine(_ section: GlobalSearchSectionV2) -> String {
        switch section {
        case .live:
            if results.liveStatus == .searching { return "Searching…" }
            let count = results.liveKeys.count
            let checking = results.liveStatus == .checkingProgrammes
                ? " · checking programs…" : ""
            return "\(count) channel\(count == 1 ? "" : "s")\(checking)"
        case .movies, .tvShows:
            if results.status(of: section) == .searching { return "Searching…" }
            let rows = section == .movies ? results.movieRows : results.tvRows
            let capped = section == .movies ? results.moviesCapped : results.tvCapped
            return capped
                ? "first \(rows.count) — add a word to narrow"
                : "\(rows.count) title\(rows.count == 1 ? "" : "s")"
        }
    }

    @ViewBuilder
    private var liveSection: some View {
        if results.liveRows.isEmpty {
            if results.liveStatus == .done {
                emptyLine("No channels match.")
            }
        } else {
            LazyVStack(spacing: 8) {
                ForEach(Array(results.liveRows.enumerated()), id: \.element.key) { index, row in
                    resultRow(row, preferred: index < results.livePreferredCount)
                }
            }
            .focusSection()
            if results.liveKeysLoaded < results.liveKeys.count {
                Button("Show more channels (\(results.liveRows.count) of \(results.liveKeys.count))") {
                    Task { await model.showMoreLive() }
                }
            }
        }
    }

    /// Programming, under Channels (Dec 10, 2026), in
    /// its own focus section: on now first, then soonest.
    /// Select plays the channel - the TV search's one
    /// channel idiom, for an upcoming programme too (the
    /// row says when it starts; there is no reminder
    /// system to hand it to, and inventing one here would
    /// be scope nobody asked for).
    @ViewBuilder
    private var programmingSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Text("Programming")
                    .font(.system(size: 34, weight: .bold))
                    .lineLimit(1)
                Text(ProgrammingTextV2.countLine(
                    results.programming,
                    searching: results.liveStatus != .done))
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if results.liveStatus == .checkingProgrammes {
                    ProgressView()
                }
            }
            if results.programming.rows.isEmpty {
                if results.liveStatus == .done {
                    emptyLine(ProgrammingTextV2.emptyLine(results.programming))
                }
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(results.programming.rows.prefix(
                        results.programmingShown)) { row in
                        programmeRow(row)
                    }
                }
                .focusSection()
                if results.programmingShown < results.programming.rows.count {
                    Button("Show more programs (\(results.programmingShown) of \(results.programming.rows.count)\(results.programming.capped ? "+" : ""))") {
                        model.showMoreProgramming()
                    }
                }
            }
        }
        .padding(.top, 24)
    }

    private func programmeRow(_ row: ProgrammingRowV2) -> some View {
        let locked = vpnLockedSlugs.contains(row.channel.playlistSlug)
        return Button {
            if !locked { presenter.play(channelKey: row.channel.key) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(row.title)
                        .font(.system(size: 27, weight: .semibold))
                        .lineLimit(1)
                    if locked {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.red)
                    }
                }
                Text(locked ? VpnMonitor.vpnRestrictedMessage
                     : ProgrammingTextV2.timeLine(row, now: now)
                        + (row.desc.isEmpty ? "" : " · \(row.desc)"))
                    .font(.system(size: 21))
                    .foregroundStyle(locked ? Color.red
                        : row.isOnNow(at: now) ? Color.accentColor
                        : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .frame(height: 84)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
        }
        .buttonStyle(TVRowButtonStyle())
    }

    @ViewBuilder
    private func filmSection(
        rows: [FilmRow], shown: Int, section: GlobalSearchSectionV2
    ) -> some View {
        if rows.isEmpty {
            if results.status(of: section) == .done {
                emptyLine("No \(section.title.lowercased()) match.")
            }
        } else {
            LazyVGrid(
                columns: [GridItem(
                    .adaptive(minimum: TVFilmCard.width), spacing: 32)],
                spacing: 36
            ) {
                ForEach(rows.prefix(shown)) { film in
                    Button { selectedFilm = film } label: {
                        TVFilmCard(
                            title: film.cardTitle, year: film.year,
                            posterURL: film.posterURL, detail: film.cardDetail)
                    }
                    .buttonStyle(TVPosterButtonStyle())
                }
            }
            .focusSection()
            if shown < rows.count {
                Button("Show more (\(min(shown, rows.count)) of \(rows.count))") {
                    model.showMoreFilms(section)
                }
            }
        }
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 24))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private func resultRow(_ row: ChannelRow, preferred: Bool) -> some View {
        let locked = vpnLockedSlugs.contains(row.playlistSlug)
        let programmes = windowStore.programmes(for: row.tvgKey)
        let nowNext = TVNowNextLogic.nowNext(programmes: programmes, now: now)
        return Button {
            if !locked { presenter.play(channelKey: row.key) }
        } label: {
            HStack(spacing: 20) {
                CachedPosterImage(
                    urlString: row.logoURL,
                    width: 84, height: 63,
                    placeholderSystemImage: "tv")
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Text(row.name)
                            .font(.system(size: 27, weight: .semibold))
                            .lineLimit(1)
                        if favoriteKeys.contains(row.key) {
                            Image(systemName: "star.fill")
                                .foregroundStyle(.yellow)
                        }
                        if locked {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.red)
                        }
                        Text(preferred && results.origin.favoritesFirst
                            ? "Favorite"
                            : IngestProjection.keys(in: row.categoryKeys).first
                                ?? "Uncategorized")
                            .font(.system(size: 21))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if locked {
                        Text(VpnMonitor.vpnRestrictedMessage)
                            .font(.system(size: 21))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else if let current = nowNext.current {
                        Text("Now: \(current.title) · until \(TVTimeFormat.time.string(from: current.end))")
                            .font(.system(size: 21))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let next = nowNext.next {
                        Text("Next: \(next.title) · \(TVTimeFormat.time.string(from: next.start))")
                            .font(.system(size: 21))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(epgLoadingSlugs.contains(row.playlistSlug)
                            ? "Loading…" : "Unknown")
                            .font(.system(size: 21))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            // Reserved, clipped: two explicit lines and a
            // logo, the same row whatever is on.
            .frame(height: 84)
            .clipped()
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
            // The Guide row's kids block, which search
            // never had (Eric, Dec 11, 2026 01:01 EST).
            ChannelKidsMenuItemsV2(
                key: row.key, categoryKeys: row.categoryKeys,
                kids: KidsApprovalV2.menuKids(
                    profiles: profiles, activeIsKids: isKidsProfile),
                onOpenApprovals: { kidsSheetRow = row })
        }
    }
}
#endif // os(tvOS)
