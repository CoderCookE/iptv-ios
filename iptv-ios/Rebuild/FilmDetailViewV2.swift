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
    @State private var episodeRows: [FilmRow] = []
    @State private var episodeResumes: [String: Double] = [:]
    @State private var episodesLoaded = false
    @State private var selectedSeason: Int?
    @State private var selectedEpisode: FilmRow?

    private var isShow: Bool {
        opensAsShow && film.isEpisode && SeriesGroupingStateV2.isReady()
    }
    private var detailTitle: String { isShow ? film.showTitle : film.title }
    private var seasons: [ShowSeasonV2] { SeriesGroupingLogicV2.seasons(episodeRows) }

    @State private var sources: [FilmSourceRow] = []
    @State private var related: [FilmRow] = []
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
                    if showTmdbDetails, let details = tmdbDetails {
                        tmdbDetailsSection(details)
                    }
                    if isShow {
                        episodesSection
                    } else if !sources.isEmpty {
                        sourcesSection
                    }
                    if showWhereToWatch {
                        whereToWatchSection
                    }
                    if !related.isEmpty {
                        relatedSection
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
        .sheet(item: $selectedEpisode) { episode in
            FilmDetailViewV2(
                film: episode, services: services,
                enabledSourceIds: enabledSourceIds,
                onSelectFilm: { selectedEpisode = $0 },
                opensAsShow: false)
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
                            Button("Season \(season.season)") {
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
                        Text(episode.title.isEmpty
                             ? episode.label
                             : "\(episode.label) · \(episode.title)")
                            .font(.subheadline.weight(.semibold))
                        ForEach(episode.variants) { variant in
                            Button { selectedEpisode = variant } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: variant.isPlayable
                                          ? "play.circle" : "exclamationmark.circle")
                                    Text(episode.variants.count > 1
                                         ? variant.title
                                         : (variant.isPlayable ? "Play" : "No playable source"))
                                        .font(.subheadline)
                                        .lineLimit(2)
                                    Spacer()
                                    if let resume = episodeResumes[variant.key] {
                                        Text("Resume \(OnDemandFormatV2.durationLabel(seconds: resume) ?? "")")
                                            .font(.caption.weight(.semibold))
                                    }
                                    if variant.key == film.key, !film.isCatalogCard {
                                        Text("Your search")
                                            .font(.caption.weight(.semibold))
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
        }
    }

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sources")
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

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Related")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(related) { relatedFilm in
                        Button { onSelectFilm(relatedFilm) } label: {
                            FilmCardV2(
                                title: relatedFilm.cardTitle, year: relatedFilm.year,
                                posterURL: relatedFilm.posterURL)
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
        if isShow {
            let result = await services.series.episodes(
                showKey: film.showKey, enabledSourceIds: enabledSourceIds)
            guard !Task.isCancelled else { return }
            episodeRows = result.rows
            episodeResumes = result.resumes
            episodesLoaded = true
            // A search hit opens at its own season.
            selectedSeason = result.rows.contains { $0.key == film.key }
                ? film.season : seasons.first?.season
        }
        let sourceResult = await services.catalog.sources(forFilmKey: film.key)
        guard !Task.isCancelled else { return }
        sources = sourceResult.sources
        if let playback = services.playback {
            let resume = await playback.service.resumePosition(forKey: film.key)
            guard !Task.isCancelled else { return }
            resumePosition = resume.positionSeconds
        }
        var tmdbKeys: [String] = []
        if hasTmdbKey {
            await loadTmdb()
            guard !Task.isCancelled else { return }
            tmdbKeys = await tmdbRelatedKeys()
            guard !Task.isCancelled else { return }
        }
        // The service takes membership (a Set); the
        // recommendation ORDER stays in tmdbKeys for the
        // merge below — TMDB's picks first, then the
        // library rule's, no film twice
        // (RelatedFilmsV2.mergedKeys). byKeys preserves
        // key order, so the rows land as merged.
        let relatedResult = await services.related.related(
            target: FilmDetailLogicV2.relatedTarget(for: film),
            enabledSourceIds: enabledSourceIds,
            tmdbKeys: Set(tmdbKeys))
        guard !Task.isCancelled else { return }
        let mergedKeys = RelatedFilmsV2.mergedKeys(
            tmdbOrder: tmdbKeys,
            matchesByKey: relatedResult.matchesByKey,
            related: relatedResult.related)
        if !mergedKeys.isEmpty {
            let rows = await services.catalog.byKeys(mergedKeys)
            guard !Task.isCancelled else { return }
            related = rows.rows
        } else {
            related = []
        }
        didLoad = true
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

    /// TMDB-aware related (M9d): the service's
    /// recommendations for this film, resolved to
    /// library keys through the catalog search and the
    /// one match rule. RelatedFilmsService puts these
    /// first; without a key or a match the related set
    /// is the library-only one, exactly as before.
    private func tmdbRelatedKeys() async -> [String] {
        let recommendations = await services.tmdb.recommendations(
            title: detailTitle, year: film.year, mediaKind: mediaKind)
        guard !recommendations.isEmpty else { return [] }
        let filter = FilmLoadFilterV2(
            sourceIds: enabledSourceIds, mode: film.kind,
            localOnly: false, hideWebmOnly: false,
            hideUnplayable: false, adultVisible: true)
        var keys: [String] = []
        for recommendation in recommendations.prefix(10) {
            let found = await services.catalog.search(
                filter: filter, query: recommendation.displayTitle)
            guard !found.keys.isEmpty else { continue }
            let rows = await services.catalog.byKeys(found.keys)
            if let match = TmdbLibraryMatchV2.match(for: recommendation, among: rows.rows),
               match.key != film.key, !keys.contains(match.key) {
                keys.append(match.key)
            }
        }
        return keys
    }
}
#endif // os(iOS)
