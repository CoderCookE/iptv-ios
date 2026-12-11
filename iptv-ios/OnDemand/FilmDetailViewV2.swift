#if os(iOS)
// FilmDetailViewV2.swift
//
// The v2 film detail sheet — Milestone 5 of the rebuild
// (docs/REBUILD.md B.7): v1's FilmDetailView rebuilt
// over values, with the A.3.1 defect designed out: v1's
// detail computed its related films by walking the
// catalog INSIDE body (the first recorded instance of
// the whole-catalog-on-a-body-path class). Here the
// sheet receives one FilmRow value, and its sources and
// related films are computed by the services in
// .task(id:) into @State — body renders values only.
//
// Playback (M7, landed): the Play / Resume buttons and
// the per-source play buttons run on the host's
// PlaybackCenterV2 (via services.playback) when the
// host provided one, and appear only once the sources
// are loaded and at least one routes to a player — an
// unplayable film stays badged "No playable source"
// instead of being offered a dead control, the honesty
// rule v1's detail and M4's channel detail both follow.
//
// TMDB (M9): Where to watch landed in M9c — providers
// from TmdbServiceV2, grouped by WatchProviderLinksV2,
// linking to the service itself with the TMDB watch
// page as the labelled last resort. M9d added the
// TMDB details block (overview / rating / genres /
// director / cast, gated by showTmdbDetails), the
// TMDB-poster preference, and TMDB-aware related
// keys (recommendations resolved to library films
// through the catalog search + TmdbLibraryMatchV2).

import SwiftData
import SwiftUI

struct FilmDetailViewV2: View {
    @Environment(\.dismiss) private var dismiss

    let film: FilmRow
    let services: OnDemandServicesV2
    /// The visible source set (the parent tab's filter
    /// sources) — related films must be visible under
    /// the same set the catalog was loaded with.
    let enabledSourceIds: Set<String>
    /// Tapping a related film replaces the sheet's film
    /// (the parent owns the selection).
    var onSelectFilm: (FilmRow) -> Void
    /// A grouped episode opens its show, unless this
    /// sheet IS the episode (picked from the show).
    var opensAsShow: Bool = true
    /// The catalog's hidden categories, so episodes and
    /// recommendations obey the same rule browse does.
    var hiddenCategories: [String: Set<String>] = [:]
    @State private var episodeRows: [FilmRow] = []
    @State private var episodeResumes: [String: Double] = [:]
    @State private var episodesLoaded = false
    @State private var selectedSeason: Int?
    @State private var selectedEpisode: FilmRow?
    @State private var episodesTruncated = false
    /// Seasons computed ONCE when episodes land, never
    /// in body (the old computed property regrouped
    /// every row on every render).
    @State private var seasons: [ShowSeasonV2] = []
    @State private var alsoLike: [YouMayAlsoLikeItemV2] = []
    @State private var alsoLikeTmdb: TmdbTitleV2?
    /// TMDB episode details for the season on screen
    /// only, tagged with its show and season so a season
    /// switch or a replaced film can never render the
    /// last one's overviews (EpisodeDetailsV2.swift).
    @State private var episodeDetails: [Int: TmdbEpisodeV2] = [:]
    @State private var episodeDetailsSeason: Int?
    @State private var episodeDetailsShowKey = ""
    /// Handed down when this sheet IS one episode, so
    /// its own screen carries the still and the whole
    /// overview without a second call.
    var inheritedEpisodeDetail: TmdbEpisodeV2?

    private var isShow: Bool {
        opensAsShow && SeriesGroupingStateV2.opensAsShow(isEpisode: film.isEpisode)
    }
    private var detailTitle: String { isShow ? film.showTitle : film.title }

    @State private var sources: [FilmSourceRow] = []
    @State private var didLoad = false
    /// The saved resume position in seconds (M7), from
    /// the playback service's one read in load(). Nil
    /// when there is nothing to resume — the Resume
    /// button simply doesn't appear.
    @State private var resumePosition: Double?

    /// Where to watch's on/off (the Film details
    /// Settings toggle; v1's detail read the same key).
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch: Bool = true
    /// The TMDB details block's on/off (the other Film
    /// details Settings toggle).
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails: Bool = true
    /// TMDB state (M9c), loaded by load() alongside the
    /// sources: the matched details (its id keys the
    /// TMDB fallback link), the enabled providers, and
    /// — when a key is saved but nothing came back —
    /// the plain reason why.
    @State private var tmdbDetails: TmdbDetailsV2?
    @State private var watchProviders: [WatchProviderEntryV2] = []
    @State private var tmdbLoaded = false
    @State private var tmdbError: String?

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }
    private var mediaKind: String { film.kind == "tv" ? "tv" : "movie" }

    /// The header poster: TMDB's wins when the details
    /// loaded one (v1's rule — TMDB posters are the
    /// clean, correctly-cropped ones); the library's
    /// own poster is the fallback.
    private var heroPosterURL: String {
        if let poster = tmdbDetails?.posterURL, !poster.isEmpty { return poster }
        return film.posterURL
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    // Play and approval first, TMDB after:
                    // approval below the cast list is where
                    // nobody found it (Eric, Dec 10, 2026).
                    if isShow {
                        Text(KidsApprovalLogicV2.showHint)
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        if services.playback != nil,
                           sources.contains(where: { !$0.engineRaw.isEmpty }) {
                            playRow
                        }
                        ApproveForKidsV2(key: film.key, isFilm: true)
                    }
                    // One detail (Eric, Dec 11, 2026: no
                    // separate library card): what you can
                    // watch first - episodes, or Play from -
                    // then what it is, where else it streams,
                    // and what to watch next. Local sections
                    // load first; TMDB fills in behind them
                    // and never blocks Play.
                    if !isShow, film.isEpisode,
                       let inheritedEpisodeDetail {
                        EpisodeHeadingV2(
                            label: String(
                                format: "S%02d E%02d",
                                film.season, film.episode),
                            panelTitle: film.episodeTitle,
                            episode: film.episode,
                            detail: inheritedEpisodeDetail,
                            fullOverview: true)
                    }
                    if isShow {
                        episodesSection
                    } else if !sources.isEmpty {
                        sourcesSection
                    }
                    if showTmdbDetails, let details = tmdbDetails {
                        tmdbDetailsSection(details)
                    }
                    if showWhereToWatch {
                        whereToWatchSection
                    }
                    if !alsoLike.isEmpty {
                        alsoLikeSection
                    }
                }
                .padding()
            }
            .navigationTitle(detailTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: film.key) { await load() }
        .task(id: episodeDetailsTaskId) { await loadEpisodeDetails() }
        .sheet(item: $selectedEpisode) { episode in
            FilmDetailViewV2(
                film: episode, services: services,
                enabledSourceIds: enabledSourceIds,
                onSelectFilm: { selectedEpisode = $0 },
                opensAsShow: false,
                hiddenCategories: hiddenCategories,
                inheritedEpisodeDetail: episodeDetail(
                    season: episode.season, episode: episode.episode))
        }
        .sheet(item: $alsoLikeTmdb) { title in
            TmdbTitleSheetV2(
                title: title, services: services, libraryFilm: nil,
                enabledSourceIds: enabledSourceIds,
                hiddenCategories: hiddenCategories,
                onOpenLibraryFilm: onSelectFilm)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            CachedPosterImage(
                urlString: heroPosterURL,
                width: 110, height: 165,
                cornerRadius: 8,
                placeholderSystemImage: "film")
            VStack(alignment: .leading, spacing: 6) {
                Text(detailTitle)
                    .font(.title3.weight(.semibold))
                if isShow, let detail = film.cardDetail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !film.group.isEmpty {
                    Text(film.group)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach(FilmDetailLogicV2.badges(for: film), id: \.self) { badge in
                        Text(badge)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                }
                if !didLoad {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
    }

    /// Play / Resume (M7). Both go through the centre,
    /// which fetches the play data fresh at tap time;
    /// Resume carries the position load() read.
    private var playRow: some View {
        HStack(spacing: 12) {
            Button {
                guard let playback = services.playback else { return }
                Task {
                    await playback.playFilm(
                        filmKey: film.key,
                        enabledSourceIds: enabledSourceIds,
                        resumeFrom: nil)
                }
            } label: {
                Label("Play", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            if let resumePosition {
                Button {
                    guard let playback = services.playback else { return }
                    Task {
                        await playback.playFilm(
                            filmKey: film.key,
                            enabledSourceIds: enabledSourceIds,
                            resumeFrom: resumePosition)
                    }
                } label: {
                    Label("Resume", systemImage: "play.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }


    @ViewBuilder
    private var episodesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Episodes")
                .font(.headline)
            if !SeriesGroupingStateV2.isReady() {
                Text("Grouping episodes has not finished on this device yet, so this list may still be missing some. Settings, Data, Series grouping has where it has got to.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if episodesTruncated {
                Text("This show has more episode rows than one screen loads; showing the first \(SeriesGroupingService.episodeRowCap.formatted()) in season order.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !episodesLoaded {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading episodes…")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            } else if seasons.isEmpty {
                Text("No episodes from the sources switched on for this profile.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(seasons) { season in
                            Button(SeriesGroupingLogicV2.seasonLabel(season.season)) {
                                selectedSeason = season.season
                            }
                            .buttonStyle(.bordered)
                            .tint(selectedSeason == season.season
                                  ? Color.accentColor : Color.secondary)
                        }
                    }
                }
                ForEach(seasons.first { $0.season == selectedSeason }?.episodes
                        ?? seasons[0].episodes) { episode in
                    VStack(alignment: .leading, spacing: 4) {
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
                    .padding(.vertical, 4)
                    Divider()
                }
            }
        }
    }

    /// One playable version of an episode: Play (or
    /// Resume, when a place is saved) starts it HERE -
    /// no card further on (Eric, Dec 10-11, 2026). The
    /// info button is the episode's own detail, where
    /// Play from and kids approval live.
    private func episodeRow(
        _ episode: ShowEpisodeV2, _ variant: FilmRow
    ) -> some View {
        HStack(spacing: 8) {
            Button {
                play(variant, resumeFrom: episodeResumes[variant.key])
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: variant.isPlayable
                          ? "play.circle.fill" : "exclamationmark.circle")
                    Text(episodeRowLabel(episode, variant))
                        .font(.subheadline)
                        .lineLimit(2)
                    Spacer()
                    if variant.key == film.key, !film.isCatalogCard {
                        Text("Your search")
                            .font(.caption.weight(.semibold))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!variant.isPlayable || services.playback == nil)
            Button { selectedEpisode = variant } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Episode details and sources")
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

    private func play(_ row: FilmRow, resumeFrom: Double?) {
        guard let playback = services.playback else { return }
        let sourceIds = enabledSourceIds
        Task {
            await playback.playFilm(
                filmKey: row.key, enabledSourceIds: sourceIds,
                resumeFrom: resumeFrom)
        }
    }

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(sources.count > 1 ? "Play from" : "Source")
                .font(.headline)
            ForEach(sources) { source in
                HStack {
                    Text(FilmDetailLogicV2.sourceBadge(for: source))
                        .font(.caption.weight(.semibold))
                        .frame(width: 52, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.sourceSlug.isEmpty ? "Imported" : source.sourceSlug)
                            .font(.subheadline)
                        if source.durationSec > 0,
                           let label = OnDemandFormatV2.durationLabel(seconds: source.durationSec) {
                            Text(label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if let playback = services.playback, !source.engineRaw.isEmpty {
                        Button {
                            Task {
                                await playback.playFilm(
                                    filmKey: film.key,
                                    enabledSourceIds: enabledSourceIds,
                                    resumeFrom: nil,
                                    preferredSourceURL: source.url)
                            }
                        } label: {
                            Image(systemName: "play.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Play this source")
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    /// The TMDB details block (M9d): overview, the
    /// rating / runtime line, genres, director and
    /// cast — from the same details load() fetched for
    /// Where to watch. Gated by the Film details
    /// Settings toggle; renders only what TMDB
    /// actually returned.
    @ViewBuilder
    private func tmdbDetailsSection(_ details: TmdbDetailsV2) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let overview = details.overview, !overview.isEmpty {
                Text(overview)
                    .font(.body)
            }
            HStack(spacing: 12) {
                if let vote = details.voteAverage, vote > 0 {
                    Text("★ \(String(format: "%.1f", vote))")
                }
                if let runtime = details.runtime, runtime > 0 {
                    Text("\(runtime / 60)h \(runtime % 60)m")
                }
                if let seasons = details.numberOfSeasons, seasons > 0 {
                    Text(seasons == 1 ? "1 season" : "\(seasons) seasons")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if !details.genresList.isEmpty {
                Text(details.genresList.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let director = details.director {
                labelledLine("Director", director)
            }
            if !details.topCast.isEmpty {
                labelledLine("Cast", details.topCast.joined(separator: ", "))
            }
        }
    }

    private func labelledLine(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline)
        }
    }

    /// Where to watch (M9c): every enabled provider,
    /// grouped by category, always expanded — no
    /// expander, no "+N more" (v1's rule). In-app Play
    /// is first (above); this is secondary, labelled
    /// "Also available on…". No provider data means an
    /// honest line, and no key means the section says
    /// what would unlock it. Nothing is faked.
    @ViewBuilder
    private var whereToWatchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Where to watch")
                .font(.headline)
            if !hasTmdbKey {
                Text("Add a TMDB API key in Settings → TMDB API key to see where this title streams, rents, or is free.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let tmdbError {
                Text(tmdbError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if tmdbLoaded && watchProviders.isEmpty {
                Text("TMDB has no streaming, rental, or purchase listing for this title.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !watchProviders.isEmpty {
                Text("Also available on… — each link opens the service itself (its title search).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(WatchProviderLinksV2.grouped(watchProviders)) { group in
                    Text(group.category.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    ForEach(group.entries) { entry in
                        providerRow(entry)
                    }
                }
            }
        }
    }

    private func providerRow(_ entry: WatchProviderEntryV2) -> some View {
        HStack(spacing: 10) {
            if !entry.provider.logoURL.isEmpty {
                CachedPosterImage(
                    urlString: entry.provider.logoURL,
                    width: 32, height: 32, cornerRadius: 6)
            }
            Text(entry.provider.providerName)
                .font(.subheadline)
            Spacer()
            if let link = WatchProviderLinksV2.link(
                for: entry.provider, title: detailTitle,
                tmdbId: tmdbDetails?.id, mediaKind: mediaKind) {
                Link(link.isTmdbFallback ? "Open via TMDB" : "Open",
                     destination: link.url)
            }
        }
    }

    /// You may also like, back (Eric, Dec 11, 2026):
    /// TMDB's picks, in-library said plainly on the
    /// card, every card opening that title's one detail.
    private var alsoLikeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("You may also like")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(alsoLike) { item in
                        Button {
                            if let film = item.libraryFilm {
                                onSelectFilm(film)
                            } else {
                                alsoLikeTmdb = item.title
                            }
                        } label: {
                            FilmCardV2(
                                title: item.title.displayTitle,
                                year: item.title.year,
                                posterURL: item.title.posterURL.isEmpty
                                    ? (item.libraryFilm?.posterURL ?? "")
                                    : item.title.posterURL,
                                detail: item.libraryFilm != nil
                                    ? "In your library" : "Not in your library")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Sources + related, computed off the body path by
    /// the services (B.2/B.4): the source list from the
    /// film's indexed records, the related set from
    /// RelatedFilmsService's one paged pass, resolved to
    /// full rows through byKeys so a tap can open the
    /// same sheet for the related film.
    private func load() async {
        // Local first, whole: episodes, sources, resume.
        // TMDB details, providers and recommendations
        // fill in behind and can be slow or absent
        // without Play ever waiting on them.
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
            // A search hit opens at its own season; a card
            // opens at the season with a place saved, else
            // the first real season (specials only when
            // that is all there is).
            selectedSeason = initialSeason()
        }
        let sourceResult = await services.catalog.sources(forFilmKey: film.key)
        guard !Task.isCancelled else { return }
        sources = sourceResult.sources
        if let playback = services.playback {
            let resume = await playback.service.resumePosition(forKey: film.key)
            guard !Task.isCancelled else { return }
            resumePosition = resume.positionSeconds
        }
        didLoad = true
        guard hasTmdbKey else { return }
        await loadTmdb()
        guard !Task.isCancelled else { return }
        alsoLike = await YouMayAlsoLikeV2.load(
            tmdb: services.tmdb, catalog: services.catalog,
            title: detailTitle, year: film.year, kind: film.kind,
            enabledSourceIds: enabledSourceIds,
            hiddenCategories: hiddenCategories,
            excludingKey: film.key, excludingShowKey: film.showKey)
    }

    private func initialSeason() -> Int? {
        if episodeRows.contains(where: { $0.key == film.key }),
           !film.isCatalogCard {
            return film.season
        }
        if let resumed = episodeRows.first(where: {
            episodeResumes[$0.key] != nil
        }) {
            return resumed.season
        }
        return seasons.first { $0.season > 0 }?.season
            ?? seasons.first?.season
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
    /// cached; episodes were playable long before this
    /// returns, and a missing season changes nothing.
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

    /// The TMDB half of load() (M9c): details + providers
    /// concurrently from the service (cache-first, stale
    /// fallback — the service's own rules). When a key
    /// is saved but both come back empty, ask the
    /// service why and show its answer verbatim instead
    /// of a guessed reason (v1's diagnostic).
    private func loadTmdb() async {
        guard hasTmdbKey else { tmdbLoaded = true; return }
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
#endif // os(iOS)
