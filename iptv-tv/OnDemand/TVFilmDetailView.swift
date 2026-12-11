// TVFilmDetailView.swift
//
// The Apple TV film detail — M11c of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan). The
// iPhone detail's contents at ten feet, over the same
// values and services: backdrop and poster, badges,
// Play / Resume, the per-source play list, TMDB
// details, where-to-watch, related films. Sources,
// resume, TMDB and related are computed in
// .task(id:) into @State — body renders values only
// (A.3.1 designed out, as on iPhone).
//
// What ten feet changes, and why:
//   - Play and Resume are the first focus stops, big,
//     above everything except the title: the common
//     case is "watch this", and a remote should reach
//     it without walking a cast list. Playback goes
//     through the root presenter (one seam), so the
//     player covers the tab bar and Menu returns here.
//   - Source rows are whole-row buttons naming the
//     SOURCE (not its slug) and the player it opens.
//     A source no player can play is a line of text,
//     not a dead focus stop.
//   - Where to watch is DISPLAY-ONLY: tvOS has no web
//     browser to open a provider search in and no
//     WebKit to embed, and a link that cannot open is
//     a lie with a focus ring. The providers and their
//     categories are still worth knowing from the
//     couch — "it is on the service we already pay
//     for" is the decision — so they are listed, and
//     the copy says opening them is an iPhone thing.
//   - No favourite button: films have no favourites on
//     iPhone either (FavoriteV2 is channels), and M11c
//     does not invent a data model one platform has.
//   - No TMDB key on this TV degrades honestly: the
//     library detail is complete without it, and the
//     where-to-watch line says what would unlock it.
//     Key entry is a Settings surface (M11d), not a
//     text field smuggled into a detail.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVFilmDetailView: View {
    @EnvironmentObject private var presenter: TVPlaybackPresenter

    /// The film on screen. State, not a let: a related
    /// film replaces it in place (the iPhone sheet's
    /// behaviour), and .task(id:) reloads every section
    /// for the new key.
    @State private var film: FilmRow
    let catalog: FilmCatalogService
    let services: TVOnDemandServices
    let enabledSourceIds: Set<String>
    let namesBySlug: [String: String]
    var hiddenCategories: [String: Set<String>] = [:]

    @State private var sources: [FilmSourceRow] = []
    @State private var alsoLike: [YouMayAlsoLikeItemV2] = []
    @State private var alsoLikeTmdb: TmdbTitleV2?
    @State private var seasons: [ShowSeasonV2] = []
    @State private var episodesTruncated = false
    @State private var didLoad = false
    @State private var resumePosition: Double?
    @State private var tmdbDetails: TmdbDetailsV2?
    @State private var watchProviders: [WatchProviderEntryV2] = []
    @State private var tmdbLoaded = false
    @State private var tmdbError: String?
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch = true
    @State private var showingShow = true
    @State private var episodeRows: [FilmRow] = []
    @State private var episodeResumes: [String: Double] = [:]
    @State private var episodesLoaded = false
    @State private var selectedSeason: Int?
    /// TMDB episode details for the season on screen
    /// only, tagged with its show and season so a season
    /// switch or a replaced film can never render the
    /// last one's overviews (EpisodeDetailsV2.swift).
    @State private var episodeDetails: [Int: TmdbEpisodeV2] = [:]
    @State private var episodeDetailsSeason: Int?
    @State private var episodeDetailsShowKey = ""

    private var isShow: Bool {
        showingShow && SeriesGroupingStateV2.opensAsShow(isEpisode: film.isEpisode)
    }
    private var detailTitle: String { isShow ? film.showTitle : film.title }

    init(
        film: FilmRow,
        catalog: FilmCatalogService,
        services: TVOnDemandServices,
        enabledSourceIds: Set<String>,
        namesBySlug: [String: String],
        hiddenCategories: [String: Set<String>] = [:]
    ) {
        _film = State(initialValue: film)
        self.catalog = catalog
        self.services = services
        self.enabledSourceIds = enabledSourceIds
        self.namesBySlug = namesBySlug
        self.hiddenCategories = hiddenCategories
    }

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }
    private var mediaKind: String { film.kind == "tv" ? "tv" : "movie" }

    /// TMDB's poster wins when the details loaded one
    /// (the iPhone rule); the library's is the fallback.
    private var heroPosterURL: String {
        if let poster = tmdbDetails?.posterURL, !poster.isEmpty { return poster }
        return film.posterURL
    }

    private var playableSources: [FilmSourceRow] {
        sources.filter { !$0.engineRaw.isEmpty }
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 36) {
                header
                if isShow {
                    Text(KidsApprovalLogicV2.showHint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    episodesSection
                } else if SeriesGroupingStateV2.opensAsShow(isEpisode: film.isEpisode) {
                    Button { showingShow = true } label: {
                        Label("All episodes of \(film.showTitle)",
                              systemImage: "list.bullet")
                    }
                    if didLoad && !playableSources.isEmpty {
                        playRow
                    } else if didLoad {
                        Button { } label: {
                            Text("No source for this title can play in this app.")
                                .font(.title3)
                        }
                    } else {
                        Button { } label: {
                            HStack(spacing: 14) {
                                ProgressView()
                                Text("Loading sources…")
                            }
                        }
                    }
                } else if didLoad && !playableSources.isEmpty {
                    playRow
                } else if didLoad {
                    // A focus stop: a detail with nothing to
                    // press must still hold focus, or Menu
                    // exits the app instead of popping.
                    Button {
                    } label: {
                        Text("No source for this title can play in this app.")
                            .font(.title3)
                    }
                } else {
                    Button {
                    } label: {
                        HStack(spacing: 14) {
                            ProgressView()
                            Text("Loading sources…")
                        }
                    }
                }
                // Approval directly under Play, not below
                // the cast list where nobody found it
                // (Eric, Dec 10, 2026 21:32).
                if !isShow {
                    TVApproveForKidsView(key: film.key, isFilm: true)
                }
                if !isShow, film.isEpisode,
                   let detail = episodeDetail(
                    season: film.season, episode: film.episode) {
                    // The episode's own screen, reached by
                    // Sources: the still and the whole
                    // overview, no second call.
                    EpisodeHeadingV2(
                        label: String(
                            format: "S%02d E%02d",
                            film.season, film.episode),
                        panelTitle: film.episodeTitle,
                        episode: film.episode,
                        detail: detail, fullOverview: true)
                }
                if showTmdbDetails, let details = tmdbDetails {
                    tmdbDetailsSection(details)
                }
                if !isShow, !sources.isEmpty {
                    sourcesSection
                }
                if showWhereToWatch {
                    whereToWatchSection
                }
                if !alsoLike.isEmpty {
                    alsoLikeSection
                }
            }
            .padding(.horizontal, 64)
            .padding(.vertical, 32)
        }
        .task(id: film.key + (showingShow ? "|show" : "|film")) { await load() }
        .task(id: episodeDetailsTaskId) { await loadEpisodeDetails() }
        .navigationDestination(item: $alsoLikeTmdb) { title in
            TVTmdbDetailView(
                title: title, mode: film.kind, services: services,
                enabledSourceIds: enabledSourceIds,
                hiddenCategories: hiddenCategories,
                namesBySlug: namesBySlug)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 28) {
            // The backdrop, when TMDB has one: hero-wide,
            // behind nothing — text over a backdrop at ten
            // feet is a contrast gamble, so the picture
            // gets its own band and the words keep theirs.
            if let backdrop = tmdbDetails?.backdropURL, !backdrop.isEmpty {
                CachedPosterImage(
                    urlString: backdrop,
                    width: 1720, height: 420,
                    cornerRadius: 20,
                    placeholderSystemImage: "film")
            }
            HStack(alignment: .top, spacing: 40) {
                CachedPosterImage(
                    urlString: heroPosterURL,
                    width: 260, height: 390,
                    cornerRadius: 14,
                    placeholderSystemImage: "film")
                VStack(alignment: .leading, spacing: 14) {
                    Text(detailTitle)
                        .font(.largeTitle)
                        .bold()
                    if !film.group.isEmpty {
                        Text(film.group)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        ForEach(FilmDetailLogicV2.badges(for: film), id: \.self) { badge in
                            Text(badge)
                                .font(.callout)
                                .bold()
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color.secondary.opacity(0.18)))
                        }
                        if let vote = tmdbDetails?.voteAverage, vote > 0 {
                            Text("★ \(String(format: "%.1f", vote)) TMDB")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let genres = tmdbDetails?.genresList, !genres.isEmpty {
                        Text(genres.joined(separator: " · "))
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    } else if !OnDemandRailBuilderV2.genres(of: film).isEmpty {
                        Text(OnDemandRailBuilderV2.genres(of: film)
                            .joined(separator: " · "))
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    if !didLoad {
                        HStack(spacing: 14) {
                            ProgressView()
                            Text("Loading sources…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Play

    /// Play / Resume through the root presenter, which
    /// fetches the play data fresh (auth and header
    /// overrides at play time) and routes it. Resume
    /// appears only for a position the resume rules
    /// would actually seek to, and says where it lands.
    private var playRow: some View {
        HStack(spacing: 24) {
            if let resumeLabel = TVFilmDetailLogic.resumeLabel(
                positionSeconds: resumePosition) {
                Button {
                    presenter.playFilm(
                        filmKey: film.key,
                        enabledSourceIds: enabledSourceIds,
                        resumeFrom: resumePosition, title: film.title)
                } label: {
                    Label(resumeLabel, systemImage: "play.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    presenter.playFilm(
                        filmKey: film.key,
                        enabledSourceIds: enabledSourceIds,
                        resumeFrom: nil, title: film.title)
                } label: {
                    Label("Play from the beginning", systemImage: "play.fill")
                }
            } else {
                Button {
                    presenter.playFilm(
                        filmKey: film.key,
                        enabledSourceIds: enabledSourceIds,
                        resumeFrom: nil, title: film.title)
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .focusSection()
    }


    // MARK: - Episodes

    /// Seasons, then episodes; every state focusable
    /// (the navigation law), quality variants are rows
    /// inside their episode, resume said on the row.
    @ViewBuilder
    private var episodesSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(film.cardDetail.map { "Episodes · \($0)" } ?? "Episodes")
                .font(.title2).bold()
            if !SeriesGroupingStateV2.isReady() {
                Text("Grouping episodes has not finished on this device yet, so this list may still be missing some. Settings, Data, Series grouping has where it has got to.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if episodesTruncated {
                Text("This show has more episode rows than one screen loads; showing the first \(SeriesGroupingService.episodeRowCap.formatted()) in season order.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !episodesLoaded {
                Button { } label: {
                    HStack(spacing: 14) {
                        ProgressView()
                        Text("Loading episodes…")
                    }
                }
            } else if seasons.isEmpty {
                Button { } label: {
                    Text("No episodes from the sources switched on for this profile.")
                        .font(.title3)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        ForEach(seasons) { season in
                            Button {
                                selectedSeason = season.season
                            } label: {
                                Label(SeriesGroupingLogicV2.seasonLabel(season.season),
                                      systemImage: selectedSeason == season.season
                                          ? "checkmark.circle.fill" : "tv")
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }
                .focusSection()
                ForEach(seasons.first { $0.season == selectedSeason }?.episodes
                        ?? seasons[0].episodes) { episode in
                    VStack(alignment: .leading, spacing: 8) {
                        EpisodeHeadingV2(
                            label: episode.label,
                            panelTitle: episode.title,
                            episode: episode.episode,
                            detail: episodeDetail(
                                season: episode.season,
                                episode: episode.episode))
                        ForEach(episode.variants) { variant in
                            episodeRow(episode, variant)
                        }
                    }
                }
                .focusSection()
            }
        }
    }

    // MARK: - Sources

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(sources.count > 1 ? "Play from" : "Source")
                .font(.title2)
                .bold()
            ForEach(sources) { source in
                if source.engineRaw.isEmpty {
                    sourceLine(source)
                        .padding(18)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        presenter.playFilm(
                            filmKey: film.key,
                            enabledSourceIds: enabledSourceIds,
                            resumeFrom: nil,
                            preferredSourceURL: source.url, title: film.title)
                    } label: {
                        HStack(spacing: 20) {
                            Image(systemName: "play.circle.fill")
                                .font(.title2)
                            sourceLine(source)
                            Spacer(minLength: 0)
                        }
                        .padding(18)
                    }
                    .buttonStyle(TVRowButtonStyle())
                }
            }
        }
        .focusSection()
    }

    private func sourceLine(_ source: FilmSourceRow) -> some View {
        HStack(spacing: 20) {
            Text(FilmDetailLogicV2.sourceBadge(for: source))
                .font(.callout)
                .bold()
                .frame(width: 110, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(TVFilmDetailLogic.sourceName(
                    slug: source.sourceSlug, namesBySlug: namesBySlug))
                    .font(.title3)
                    .lineLimit(1)
                Text(sourceDetail(source))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func sourceDetail(_ source: FilmSourceRow) -> String {
        var parts = [TVFilmDetailLogic.engineLabel(engineRaw: source.engineRaw)]
        if source.durationSec > 0,
           let label = OnDemandFormatV2.durationLabel(seconds: source.durationSec) {
            parts.append(label)
        }
        return parts.joined(separator: " · ")
    }

    /// Play or Resume on the row itself (Dec 11, 2026,
    /// one detail); Sources is the episode's own detail
    /// in place, where Play from and kids approval live,
    /// and All episodes brings the show back. Both are
    /// real focus stops in every state; Menu still pops
    /// the detail whole.
    private func episodeRow(
        _ episode: ShowEpisodeV2, _ variant: FilmRow
    ) -> some View {
        HStack(spacing: 18) {
            Button {
                if variant.isPlayable {
                    presenter.playFilm(
                        filmKey: variant.key,
                        enabledSourceIds: enabledSourceIds,
                        resumeFrom: episodeResumes[variant.key], title: variant.title)
                } else {
                    film = variant
                    showingShow = false
                }
            } label: {
                HStack(spacing: 18) {
                    Image(systemName: variant.isPlayable
                          ? "play.circle.fill" : "exclamationmark.circle")
                    Text(episodeRowLabel(episode, variant))
                        .font(.title3).lineLimit(2)
                    Spacer()
                    if variant.key == film.key, !film.isCatalogCard {
                        Text("Your search").font(.callout).bold()
                    }
                }
                .padding(18)
            }
            .buttonStyle(TVRowButtonStyle())
            Button("Sources") {
                film = variant
                showingShow = false
            }
        }
    }

    private func episodeRowLabel(
        _ episode: ShowEpisodeV2, _ variant: FilmRow
    ) -> String {
        if !variant.isPlayable { return "No playable source" }
        var verb = "Play"
        if let resume = episodeResumes[variant.key] {
            verb = OnDemandFormatV2.durationLabel(seconds: resume)
                .map { "Resume at \($0)" } ?? "Resume"
        }
        return episode.variants.count > 1
            ? "\(verb) · \(variant.title)" : verb
    }

    // MARK: - TMDB details

    @ViewBuilder
    private func tmdbDetailsSection(_ details: TmdbDetailsV2) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let overview = details.overview, !overview.isEmpty {
                Text(overview)
                    .font(.title3)
                    .frame(maxWidth: 1400, alignment: .leading)
            }
            HStack(spacing: 28) {
                if let runtime = details.runtime, runtime > 0 {
                    Text("\(runtime / 60)h \(runtime % 60)m")
                }
                if let seasons = details.numberOfSeasons, seasons > 0 {
                    Text(seasons == 1 ? "1 season" : "\(seasons) seasons")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            if let director = details.director {
                labelledLine("Director", director)
            }
            if !details.topCast.isEmpty {
                labelledLine("Cast", details.topCast.joined(separator: ", "))
            }
        }
    }

    private func labelledLine(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .bold()
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3)
        }
    }

    // MARK: - Where to watch (display-only, see header)

    @ViewBuilder
    private var whereToWatchSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Where to watch")
                .font(.title2)
                .bold()
            if !hasTmdbKey {
                Text("No TMDB API key on this Apple TV yet, so streaming and rental listings are off. Add one in Settings → Data → TMDB; the library above needs none of it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let tmdbError {
                Text(tmdbError)
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if tmdbLoaded && watchProviders.isEmpty {
                Text("TMDB has no streaming, rental, or purchase listing for this title.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if !watchProviders.isEmpty {
                Text("Also available on these services. Opening one is an iPhone thing — this TV has no browser to send you to.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                ForEach(WatchProviderLinksV2.grouped(watchProviders)) { group in
                    HStack(alignment: .top, spacing: 20) {
                        Text(group.category.rawValue)
                            .font(.callout)
                            .bold()
                            .foregroundStyle(.secondary)
                            .frame(width: 180, alignment: .leading)
                        Text(group.entries
                            .map(\.provider.providerName)
                            .joined(separator: " · "))
                            .font(.title3)
                    }
                }
            }
        }
    }

    // MARK: - Related

    private var alsoLikeSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("You may also like")
                .font(.title2)
                .bold()
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 32) {
                    ForEach(alsoLike) { item in
                        Button {
                            if let next = item.libraryFilm {
                                film = next
                                showingShow = true
                            } else {
                                alsoLikeTmdb = item.title
                            }
                        } label: {
                            TVFilmCard(
                                title: item.title.displayTitle,
                                year: item.title.year,
                                posterURL: item.title.posterURL.isEmpty
                                    ? (item.libraryFilm?.posterURL ?? "")
                                    : item.title.posterURL,
                                detail: item.libraryFilm != nil
                                    ? "In your library" : "Not in your library")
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

    // MARK: - Loading (never in body)

    /// The iPhone detail's load, service for service:
    /// sources, the resume read, TMDB details +
    /// providers + recommendation keys when a key
    /// exists, then related with TMDB's picks first
    /// (RelatedFilmsV2.mergedKeys). State resets first,
    /// so a related film never renders the previous
    /// film's sources under its own title.
    private func load() async {
        didLoad = false
        sources = []
        alsoLike = []
        resumePosition = nil
        tmdbDetails = nil
        watchProviders = []
        tmdbLoaded = false
        tmdbError = nil

        if isShow {
            let result = await services.series.episodes(
                showKey: film.showKey, enabledSourceIds: enabledSourceIds,
                hiddenCategories: hiddenCategories)
            guard !Task.isCancelled else { return }
            episodeRows = result.rows
            episodeResumes = result.resumes
            episodesTruncated = result.truncated
            seasons = SeriesGroupingLogicV2.seasons(result.rows)
            episodesLoaded = true
            if result.rows.contains(where: { $0.key == film.key }),
               !film.isCatalogCard {
                selectedSeason = film.season
            } else if let resumed = result.rows.first(where: {
                result.resumes[$0.key] != nil
            }) {
                selectedSeason = resumed.season
            } else {
                selectedSeason = seasons.first { $0.season > 0 }?.season
                    ?? seasons.first?.season
            }
            didLoad = true
        }
        let sourceResult = await catalog.sources(forFilmKey: film.key)
        guard !Task.isCancelled else { return }
        sources = sourceResult.sources
        let resume = await services.playback.resumePosition(forKey: film.key)
        guard !Task.isCancelled else { return }
        resumePosition = resume.positionSeconds
        didLoad = true

        guard hasTmdbKey else { return }
        await loadTmdb()
        guard !Task.isCancelled else { return }
        alsoLike = await YouMayAlsoLikeV2.load(
            tmdb: services.tmdb, catalog: catalog,
            title: detailTitle, year: film.year, kind: film.kind,
            enabledSourceIds: enabledSourceIds,
            hiddenCategories: hiddenCategories,
            excludingKey: film.key, excludingShowKey: film.showKey)
    }

    private var episodeDetailsTaskId: String {
        "\(film.showKey)|\(isShow)|\(selectedSeason ?? -1)|\(tmdbDetails?.id ?? 0)|\(showTmdbDetails)"
    }

    private func episodeDetail(
        season: Int, episode: Int
    ) -> TmdbEpisodeV2? {
        guard episodeDetailsShowKey == film.showKey,
              episodeDetailsSeason == season else { return nil }
        return episodeDetails[episode]
    }

    /// The season on screen, when the header's TMDB
    /// match is in and is actually a show. One call,
    /// cached; episodes were focusable and playable long
    /// before this returns, and the heading it fills in
    /// is not a focus stop, so focus never moves because
    /// details arrived.
    private func loadEpisodeDetails() async {
        guard isShow, showTmdbDetails, mediaKind == "tv",
              let season = selectedSeason,
              let tmdb = tmdbDetails, tmdb.isTVDetails,
              let shown = seasons.first(where: { $0.season == season }),
              !(episodeDetailsShowKey == film.showKey
                && episodeDetailsSeason == season)
        else { return }
        let showKey = film.showKey
        let fetched = await services.tmdb.tvSeason(
            tmdbId: tmdb.id, seasonNumber: season)
        guard !Task.isCancelled, film.showKey == showKey,
              selectedSeason == season else { return }
        episodeDetails = fetched.map {
            EpisodeDetailsLogicV2.matched(
                $0, requestedSeason: season,
                shownEpisodes: Set(shown.episodes.map(\.episode)))
        } ?? [:]
        episodeDetailsSeason = season
        episodeDetailsShowKey = showKey
    }

    private func loadTmdb() async {
        async let detailsFetch = services.tmdb.details(
            title: detailTitle, year: film.year, mediaKind: mediaKind)
        async let providersFetch = services.tmdb.watchProviders(
            title: detailTitle, year: film.year, mediaKind: mediaKind)
        let details = await detailsFetch
        let providers = await providersFetch
        guard !Task.isCancelled else { return }
        tmdbDetails = details
        watchProviders = providers
        if details == nil && providers.isEmpty,
           let error = await services.tmdb.checkKey() {
            tmdbError = error.localizedDescription
        }
        tmdbLoaded = true
    }

}
#endif // os(tvOS)
