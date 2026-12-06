// OnDemandView.swift
//
// On Demand — Checkpoint 4: the unified catalog, genre rails
// fixed in the rails checkpoint.
//
// Films are parsed from the user's own VOD playlists (see
// VodParser) and stored locally, so the tab loads without
// re-downloading. The same title in several sources is one card,
// MP4 preferred. The view is rails plus a full alphabetical list:
// Continue Watching from the stored VodResume rows, one rail per
// genre, then All titles. Search collapses the rails into one flat
// grid of matches.
//
// Genre rails are the web app's twelve — Action, Adventure,
// Animation, Comedy, Crime, Documentary, Drama, Family, Horror,
// Romance, Sci-Fi, Thriller — in that order. A film lands in a
// rail from its own genre data: TMDB genres when the film has been
// enriched (see enrichGenres), else its playlist group label when
// the label literally names a genre. A generic group like "Movies"
// maps to no genre, so no genre is ever invented; a film with no
// known genre appears in All titles, just in no rail. Each rail
// has a View all opening the full alphabetical list for that genre.
// When no film has a genre yet, the rails section says so plainly
// instead of silently showing nothing.
//
// Toggles, all persisted in Settings and honoured here:
// - On Demand sources (Settings → On Demand sources): a film
//   counts only while at least one of its sources belongs to a
//   switched-on source — a VOD playlist or an Archive / API
//   source (its id is the source id on the film's sources). A
//   source switched off drops its titles from the grid, rails,
//   search, Continue Watching, and counts, and the player no
//   longer tries its files; switching it back on restores them,
//   because the stored films are kept while it is off.
// - Local only: only titles the native player can decode (MP4 /
//   HLS / MOV) — WEBM/OGV need a transcode this build doesn't do.
// - Hide WEBM-only: hide titles whose only source is WEBM/OGV.
// - Hide titles with no playable source: hide titles with no
//   video file at all (ingest already excludes those, so this is a
//   safety net).
// - Show adult playlists (Settings → Guide): hides the Adult group
//   when off, as in the Guide.
//
// Nothing is faked: a title with no poster shows a film icon, a
// WEBM-only title is badged "WEBM · MAY NOT PLAY ON iPHONE" before
// anyone taps Play, and a title with no playable source is badged
// "No playable source" instead of getting a Play button.

import SwiftUI
import SwiftData

struct OnDemandView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \OnDemandSource.createdAt) private var archiveSources: [OnDemandSource]
    @Query(sort: \VodFilm.title) private var films: [VodFilm]
    @Query(sort: \VodResume.updatedAt, order: .reverse) private var resumes: [VodResume]
    @Query(sort: \ImportedVideo.importedAt) private var importedVideos: [ImportedVideo]

    @AppStorage(AppSettingsKey.moviesOrTV) private var moviesOrTV: String = "movies"
    @AppStorage(AppSettingsKey.localOnly) private var localOnly: Bool = false
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false

    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var loadError: String?
    @State private var selectedFilm: VodFilm?
    @State private var selectedImportedVideo: ImportedVideo?
    @State private var playingImportedVideo: ImportedVideo?
    /// The genre rail whose View all sheet is open, if any.
    @State private var selectedGenreRail: GenreRail?
    /// Whether the Continue Watching View all sheet is open.
    @State private var showAllContinueWatching = false
    /// Genre enrichment (TMDB) in progress, and the film keys
    /// already attempted this session, so a no-match film is not
    /// re-fetched on every appearance.
    @State private var isEnrichingGenres = false
    @State private var genreAttempts: Set<String> = []

    private var enabledVodPlaylists: [UserPlaylist] {
        playlists.filter { $0.isEnabled && $0.kind == .vod }
    }

    /// Archive / API On Demand sources switched on.
    private var enabledArchiveSources: [OnDemandSource] {
        archiveSources.filter(\.isEnabled)
    }

    /// Every VOD playlist added, on or off — for telling "none
    /// added yet" apart from "all switched off".
    private var vodPlaylists: [UserPlaylist] {
        playlists.filter { $0.kind == .vod }
    }

    /// Whether any On Demand source exists at all, M3U playlist
    /// or Archive / API source.
    private var hasAnySource: Bool {
        !vodPlaylists.isEmpty || !archiveSources.isEmpty
    }

    /// Whether any On Demand source is switched on.
    private var hasEnabledSource: Bool {
        !enabledVodPlaylists.isEmpty || !enabledArchiveSources.isEmpty
    }

    /// Ids of the On Demand sources switched on: VOD playlist
    /// slugs plus Archive / API source ids. A film counts only
    /// while at least one of its sources belongs to one of these.
    /// Sources with no slug are rows stored before per-source
    /// slugs existed; there is no source to check them against, so
    /// they stay visible.
    private var enabledSourceIds: Set<String> {
        Set(enabledVodPlaylists.map(\.slug)).union(enabledArchiveSources.map(\.id))
    }

    private var filmByKey: [String: VodFilm] {
        Dictionary(uniqueKeysWithValues: films.map { ($0.key, $0) })
    }

    /// Films that survive the mode and the toggles, before search.
    private var visibleFilms: [VodFilm] {
        let slugs = enabledSourceIds
        return films.filter { film in
            guard film.mediaKind == moviesOrTV else { return false }
            guard film.sources.contains(where: { slugs.contains($0.playlistSlug) || $0.playlistSlug.isEmpty }) else { return false }
            if !adultVisible, film.group == "Adult" { return false }
            if hideUnplayable, !film.isPlayable { return false }
            if hideWebmOnly, film.isWebmOnly { return false }
            if localOnly, !film.isPlayableInApp { return false }
            return true
        }
    }

    /// The search filter, applied on top of the toggles.
    private var searchedFilms: [VodFilm] {
        guard !searchText.isEmpty else { return visibleFilms }
        return visibleFilms.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
        }
    }

    /// Continue Watching: resume rows whose film still exists and
    /// still passes the toggles, newest first.
    private var continueWatching: [ContinueWatchingEntry] {
        resumes.compactMap { resume in
            guard let film = filmByKey[resume.key],
                  visibleFilms.contains(where: { $0.key == film.key })
            else { return nil }
            return ContinueWatchingEntry(film: film, resume: resume)
        }
    }

    /// One Continue Watching row. A struct (not a tuple) so the
    /// rail's ForEach has a stable, simple identity.
    private struct ContinueWatchingEntry: Identifiable {
        var id: String { film.key }
        let film: VodFilm
        let resume: VodResume
    }

    /// A film's genres: TMDB genres stored on the film when it has
    /// been enriched, else its playlist group label when the label
    /// literally names a genre. Films stored before genres existed
    /// fall back to the group label the same way, so no re-import
    /// is needed for old rows.
    private func filmGenres(_ film: VodFilm) -> [String] {
        if !film.genres.isEmpty { return film.genres }
        return VodFilmGenres.genres(forGroup: film.group)
    }

    /// Genre rails: the web app's twelve genres in fixed order,
    /// each holding the visible films whose own genre data includes
    /// it. A film with several genres appears in several rails, as
    /// in the web app. Built from visibleFilms (mode + toggles
    /// applied, search not applied) so the rails show the full set.
    private var genreRails: [GenreRail] {
        VodFilmGenres.canonical.compactMap { genre in
            let films = visibleFilms
                .filter { filmGenres($0).contains(genre) }
                .sorted { $0.title < $1.title }
            guard !films.isEmpty else { return nil }
            return GenreRail(group: genre, films: films)
        }
    }

    /// Whether a TMDB key is saved — genre enrichment needs one.
    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    /// One genre rail. A struct (not a tuple) so the catalog's
    /// ForEach has a stable, simple identity.
    private struct GenreRail: Identifiable {
        var id: String { group }
        let group: String
        let films: [VodFilm]
    }

    /// Imported videos matching the search, if any.
    private var searchedImportedVideos: [ImportedVideo] {
        guard !searchText.isEmpty else { return importedVideos }
        return importedVideos.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var isSearching: Bool { !searchText.isEmpty }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Movies or TV", selection: $moviesOrTV) {
                    Text("Movies").tag("movies")
                    Text("TV").tag("tv")
                }
                .pickerStyle(.segmented)
                .padding()

                Toggle("Local only", isOn: $localOnly)
                    .padding(.horizontal)
                    .padding(.bottom, 8)

                if !hasAnySource {
                    ContentUnavailableView {
                        Label("No films yet", systemImage: "film")
                    } description: {
                        Text("This app ships with no films. Add an On Demand source in Settings → On Demand sources to see its titles here.")
                    }
                } else if !hasEnabledSource {
                    ContentUnavailableView {
                        Label("On Demand sources are off", systemImage: "film.slash")
                    } description: {
                        Text("Every On Demand source is switched off. Turn one back on in Settings → On Demand sources to see its titles again.")
                    }
                } else if isLoading, films.isEmpty, loadError == nil {
                    ProgressView("Loading films…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if searchedFilms.isEmpty, searchedImportedVideos.isEmpty {
                    ContentUnavailableView {
                        Label("No titles to show", systemImage: "film.slash")
                    } description: {
                        Text(emptyReason)
                    } actions: {
                        if loadError != nil {
                            Button("Try again") { Task { await refreshAll() } }
                        }
                    }
                } else {
                    catalogScroll
                }
            }
            .navigationTitle("On Demand")
            .searchable(text: $searchText, prompt: "Search films and shows")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                }
            }
            .task {
                await loadMissingFilms()
                await enrichGenres()
            }
            .onChange(of: enabledVodPlaylists.map(\.slug)) { _, _ in
                Task { await loadMissingFilms() }
            }
            .onChange(of: enabledArchiveSources.map(\.id)) { _, _ in
                Task { await loadMissingFilms() }
            }
            .sheet(item: $selectedFilm) { film in
                FilmDetailView(film: film)
            }
            .sheet(item: $selectedGenreRail) { rail in
                FilmGridSheet(title: rail.group, films: rail.films)
            }
            .sheet(isPresented: $showAllContinueWatching) {
                FilmGridSheet(title: "Continue Watching", films: continueWatching.map(\.film))
            }
            .sheet(item: $selectedImportedVideo) { video in
                ImportedVideoDetailView(video: video) { playingImportedVideo = $0 }
            }
            .fullScreenCover(item: $playingImportedVideo) { video in
                ImportedVideoPlayerView(video: video)
            }
        }
    }

    private var emptyReason: String {
        if let loadError {
            return loadError
        }
        if isSearching {
            return "No title matches “\(searchText)”."
        }
        if localOnly {
            return "Local only is on, and no title in these playlists is playable in the app (MP4 / HLS / MOV). Turn it off to see WEBM-only titles too."
        }
        if hideWebmOnly {
            return "Hide WEBM-only is on, and every title here is WEBM-only. Turn it off to see them, badged."
        }
        return "These playlists loaded but have no titles stored yet. Pull to refresh to try again."
    }

    // MARK: - Catalog

    private var catalogScroll: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 20) {
                if !isSearching, !continueWatching.isEmpty {
                    continueWatchingRail
                }
                if !isSearching, !importedVideos.isEmpty {
                    importedVideosRail
                }
                if isSearching {
                    Text("Results (\(searchedFilms.count))")
                        .font(.headline)
                        .padding(.horizontal)
                    filmGrid(searchedFilms)
                    if !searchedImportedVideos.isEmpty {
                        Text("YouTube & Vimeo (\(searchedImportedVideos.count))")
                            .font(.headline)
                            .padding(.horizontal)
                        importedVideosGrid(searchedImportedVideos)
                    }
                } else {
                    if genreRails.isEmpty {
                        genreRailsEmptyNote
                    } else {
                        ForEach(genreRails) { rail in
                            genreRail(rail)
                        }
                    }
                    Text("All titles (\(searchedFilms.count))")
                        .font(.headline)
                        .padding(.horizontal)
                    filmGrid(searchedFilms)
                }
            }
            .padding(.vertical, 8)
        }
        .refreshable { await refreshAll() }
    }

    private var continueWatchingRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Continue Watching")
                    .font(.headline)
                Spacer()
                Button("View all") { showAllContinueWatching = true }
                    .font(.subheadline)
            }
            .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(continueWatching) { entry in
                        Button { selectedFilm = entry.film } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                FilmPoster(film: entry.film, width: 120, height: 180)
                                Text(entry.film.title)
                                    .font(.subheadline)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text(resumeLabel(for: entry.resume))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                ProgressView(value: resumeProgress(for: entry.resume))
                                    .progressViewStyle(.linear)
                            }
                            .frame(width: 120, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    /// One genre rail, with a View all opening the full
    /// alphabetical list for that genre.
    private func genreRail(_ rail: GenreRail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(rail.group)
                    .font(.headline)
                Text("(\(rail.films.count))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("View all") { selectedGenreRail = rail }
                    .font(.subheadline)
            }
            .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(rail.films) { film in
                        FilmCard(film: film) { selectedFilm = film }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    /// Shown in place of the genre rails when no visible film has
    /// a known genre yet. Says plainly why, and what fixes it —
    /// the rails are never silently missing.
    private var genreRailsEmptyNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No genre rails yet")
                .font(.headline)
            if !hasTmdbKey {
                Text("Genre rails are built from each title's genres. These titles have no genre stored — their playlists group them only as “Movies” or similar. Add a TMDB API key in Settings → TMDB API key and pull to refresh, and the rails will fill in from TMDB.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if isEnrichingGenres {
                Text("Loading genres from TMDB…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("TMDB has no genre for these titles yet. Try pulling to refresh to load genres, or add a TMDB API key in Settings → TMDB API key if you haven't.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Load genres") {
                    Task { await enrichGenres() }
                }
                .font(.subheadline)
            }
        }
        .padding(.horizontal)
    }

    private func filmGrid(_ films: [VodFilm]) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 16
        ) {
            ForEach(films) { film in
                FilmCard(film: film) { selectedFilm = film }
            }
        }
        .padding(.horizontal)
    }

    // MARK: - YouTube & Vimeo (Checkpoint 7)

    /// The imported-videos rail: videos the user pasted in from
    /// YouTube or Vimeo, in import order. Tapping one opens its
    /// details, with Play in the native player.
    private var importedVideosRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("YouTube & Vimeo")
                .font(.headline)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(importedVideos) { video in
                        ImportedVideoCard(video: video) { selectedImportedVideo = video }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func importedVideosGrid(_ videos: [ImportedVideo]) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 16
        ) {
            ForEach(videos) { video in
                ImportedVideoCard(video: video) { selectedImportedVideo = video }
            }
        }
        .padding(.horizontal)
    }

    // MARK: - Loading

    /// Fetch any enabled VOD playlist or Archive / API source
    /// that has no stored films yet.
    private func loadMissingFilms() async {
        let missing = enabledVodPlaylists.filter { playlist in
            !films.contains { film in
                film.sources.contains { $0.playlistSlug == playlist.slug }
            } && playlist.lastFetchedAt == nil
        }
        let missingSources = enabledArchiveSources.filter { source in
            !films.contains { film in
                film.sources.contains { $0.playlistSlug == source.id }
            } && source.lastFetchedAt == nil
        }
        guard !missing.isEmpty || !missingSources.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        for playlist in missing {
            do {
                _ = try await PlaylistLoader.refreshVod(playlist, context: modelContext)
            } catch {
                playlist.lastFetchError = error.localizedDescription
                loadError = error.localizedDescription
                try? modelContext.save()
            }
        }
        for source in missingSources {
            do {
                _ = try await OnDemandSourceLoader.refresh(source, context: modelContext)
            } catch {
                source.lastFetchError = error.localizedDescription
                loadError = error.localizedDescription
                try? modelContext.save()
            }
        }
    }

    private func refreshAll() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        await PlaylistLoader.refreshAllVod(enabledVodPlaylists, context: modelContext)
        await OnDemandSourceLoader.refreshAll(enabledArchiveSources, context: modelContext)
        if let failed = enabledVodPlaylists.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        } else if let failed = enabledArchiveSources.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        }
        await enrichGenres()
    }

    /// Fill in genre rails from TMDB. First applies genres already
    /// in the TMDB cache (free, no network — e.g. from a film the
    /// user opened), then fetches details for up to 30 films that
    /// still have no genre, throttled by TmdbService. A film with
    /// no TMDB match keeps no genre and stays in All titles only.
    /// Runs in the background; the rails populate as genres arrive.
    private func enrichGenres() async {
        guard !isEnrichingGenres else { return }
        guard hasTmdbKey else { return }
        var changed = false
        for film in films where film.genres.isEmpty {
            let cached = await TmdbService.cachedGenres(for: film, context: modelContext)
            if !cached.isEmpty {
                film.setGenres(cached)
                changed = true
            }
        }
        if changed { try? modelContext.save() }
        isEnrichingGenres = true
        defer { isEnrichingGenres = false }
        var fetched = 0
        for film in films where film.genres.isEmpty {
            guard fetched < 30 else { break }
            if Task.isCancelled { break }
            guard !genreAttempts.contains(film.key) else { continue }
            genreAttempts.insert(film.key)
            guard let details = await TmdbService.details(for: film, context: modelContext) else { continue }
            let genres = VodFilmGenres.canonicalNames(details.genresList)
            guard !genres.isEmpty else { continue }
            film.setGenres(genres)
            fetched += 1
            try? modelContext.save()
        }
    }

    // MARK: - Resume helpers

    private func resumeProgress(for resume: VodResume) -> Double {
        guard resume.durationSeconds > 0 else { return 0 }
        return min(1, max(0, resume.positionSeconds / resume.durationSeconds))
    }

    private func resumeLabel(for resume: VodResume) -> String {
        let remaining = resume.durationSeconds - resume.positionSeconds
        if remaining > 0 {
            return "\(formatDuration(Int(remaining))) left"
        }
        return "Started"
    }
}

// MARK: - Shared bits

/// "1h 23m", "45 min", or "—" when the runtime is unknown.
func formatDuration(_ seconds: Int) -> String {
    guard seconds > 0 else { return "—" }
    if seconds < 3600 {
        return "\(seconds / 60) min"
    }
    let hours = seconds / 3600
    let minutes = (seconds % 3600) / 60
    return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
}

struct FilmPoster: View {
    let film: VodFilm
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Group {
            if let url = URL(string: film.posterURL), !film.posterURL.isEmpty {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    posterFallback
                }
            } else {
                posterFallback
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var posterFallback: some View {
        ZStack {
            Color.secondary.opacity(0.2)
            Image(systemName: "film")
                .font(.title)
                .foregroundStyle(.secondary)
        }
    }
}

/// The full alphabetical list for one rail, opened by its
/// "View all". Tapping a film opens its details from inside the
/// sheet, so the rail never needs to leave the list to browse.
struct FilmGridSheet: View {
    let title: String
    let films: [VodFilm]

    @State private var selectedFilm: VodFilm?

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(
                    columns: [GridItem(.flexible()), GridItem(.flexible())],
                    spacing: 16
                ) {
                    ForEach(films) { film in
                        FilmCard(film: film) { selectedFilm = film }
                    }
                }
                .padding()
            }
            .navigationTitle("\(title) (\(films.count))")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selectedFilm) { film in
                FilmDetailView(film: film)
            }
        }
    }
}

struct FilmCard: View {
    let film: VodFilm
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                FilmPoster(film: film, width: 120, height: 180)
                Text(film.title)
                    .font(.subheadline)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(filmMetaLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if film.isWebmOnly {
                    Text("WEBM · MAY NOT PLAY ON iPHONE")
                        .font(.caption2)
                        .bold()
                        .foregroundStyle(.orange)
                } else if !film.isPlayable {
                    Text("No playable source")
                        .font(.caption2)
                        .bold()
                        .foregroundStyle(.red)
                }
            }
            .frame(width: 120, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private var filmMetaLine: String {
        var parts: [String] = []
        if film.year > 0 { parts.append(String(film.year)) }
        if film.durationSec > 0 { parts.append(formatDuration(film.durationSec)) }
        if film.sources.count > 1 { parts.append("\(film.sources.count) sources") }
        return parts.isEmpty ? film.group : parts.joined(separator: " · ")
    }
}

/// A film's details, with Play in-app first. When a resume row exists
/// the viewer picks Resume (from the saved position) or From start.
///
/// Checkpoint 5: TMDB details (synopsis, cast, director, genres,
/// rating, poster) load cache-first when a key is saved in Settings;
/// Where to watch lists every enabled provider, grouped by category,
/// linking to the service itself; "You might also like" mixes TMDB
/// recommendations with library titles sharing genres/decade and is
/// hidden entirely when there is nothing related. Nothing is faked:
/// with no key, the view says so and shows the playlist data alone.
struct FilmDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query private var resumes: [VodResume]
    @Query private var libraryFilms: [VodFilm]
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \OnDemandSource.createdAt) private var archiveSources: [OnDemandSource]

    let film: VodFilm

    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails: Bool = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch: Bool = true

    @State private var showPlayer = false
    @State private var playFrom: Double? = nil
    @State private var tmdbDetails: TmdbDetails?
    @State private var watchProviders: [WatchProviderEntry] = []
    @State private var relatedTitles: [TmdbTitle] = []
    @State private var tmdbLoaded = false
    /// Last 4 of the key the TMDB load above ran with. The load
    /// re-runs when the key changes, so saving a key after opening
    /// a film still takes effect without reopening the film.
    @State private var tmdbLoadedForKey: String?
    /// Why TMDB gave nothing back, when a key is saved — e.g. the
    /// saved key is rejected (401). Shown plainly; nil means no
    /// failure was found. Never contains the key itself.
    @State private var tmdbError: String?
    @State private var selectedRelatedFilm: VodFilm?

    private var resume: VodResume? {
        let key = film.key
        return resumes.first { $0.key == key }
    }

    /// TMDB poster wins when one is cached; otherwise the playlist poster.
    private var posterURL: String {
        if let tmdb = tmdbDetails?.posterURL, !tmdb.isEmpty { return tmdb }
        return film.posterURL
    }

    /// Ids of the On Demand sources switched on — VOD playlist
    /// slugs plus Archive / API source ids — the same rule as the
    /// catalog: a related title whose only sources are switched
    /// off is not offered here, and the player never tries those
    /// files.
    private var enabledSourceIds: Set<String> {
        Set(playlists.filter { $0.isEnabled && $0.kind == .vod }.map(\.slug))
            .union(archiveSources.filter(\.isEnabled).map(\.id))
    }

    /// Library titles from a switched-on source.
    private var visibleLibraryFilms: [VodFilm] {
        let slugs = enabledSourceIds
        return libraryFilms.filter { $0.sources.contains { slugs.contains($0.playlistSlug) || $0.playlistSlug.isEmpty } }
    }

    /// Library titles related to this one: same genre group, or a
    /// neighbouring decade, excluding this film itself.
    private var relatedLibraryFilms: [VodFilm] {
        visibleLibraryFilms.filter { other in
            guard other.key != film.key, other.mediaKind == film.mediaKind else { return false }
            if other.group == film.group { return true }
            if film.year > 0, other.year > 0, abs(other.year - film.year) <= 10 { return true }
            return false
        }
    }

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    var body: some View {
        NavigationStack {
            List {
                detailSection
                if showWhereToWatch {
                    whereToWatchSection
                }
                if !relatedItems.isEmpty {
                    relatedSection
                }
                sourcesSection
            }
            .navigationTitle(film.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task { await loadTmdb() }
            .sheet(item: $selectedRelatedFilm) { related in
                FilmDetailView(film: related)
            }
            .fullScreenCover(isPresented: $showPlayer) {
                VodPlayerView(film: film, resumeFrom: playFrom)
            }
        }
    }

    /// The first section — header, TMDB details, warnings, and
    /// Play. Split out of `body` so the type checker sees each
    /// piece on its own (Xcode: "unable to type-check this
    /// expression in reasonable time" at the old single body).
    /// No layout or behaviour change.
    private var detailSection: some View {
        Section {
            filmHeaderView
            tmdbDetailsView
            playActionsView
        }
    }

    private var filmHeaderView: some View {
        HStack(spacing: 12) {
            FilmPosterURL(urlString: posterURL, width: 90, height: 135)
            VStack(alignment: .leading, spacing: 4) {
                Text(film.title).font(.headline)
                if film.year > 0 {
                    Text(String(film.year))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text(film.group)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if film.durationSec > 0 {
                    Text(formatDuration(film.durationSec))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let rating = tmdbDetails?.voteAverage, rating > 0 {
                    Text(String(format: "★ %.1f on TMDB", rating))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var tmdbDetailsView: some View {
        if showTmdbDetails, let details = tmdbDetails {
            if let overview = details.overview, !overview.isEmpty {
                Text(overview).font(.subheadline)
            }
            if !details.genresList.isEmpty {
                Text(details.genresList.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let director = details.director {
                Text("Directed by \(director)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !details.topCast.isEmpty {
                Text("Cast: \(details.topCast.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if showTmdbDetails, tmdbLoaded, !hasTmdbKey {
            Text("Add a TMDB API key in Settings → TMDB API key for a synopsis, cast, and where to watch.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if showTmdbDetails, let tmdbError {
            Text(tmdbError)
                .font(.caption)
                .foregroundStyle(.red)
            Button("Try again") {
                Task {
                    tmdbLoaded = false
                    await loadTmdb()
                }
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private var playActionsView: some View {
        if film.isWebmOnly {
            Label("WEBM · MAY NOT PLAY ON iPHONE — this title is only available as WEBM, which the iPhone can't play natively, and this app doesn't convert it on-device.", systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(.orange)
        }
        if !film.isPlayable {
            Label("No playable source — this title has no video file saved.", systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(.red)
        }
        if film.isPlayableInApp {
            if let resume {
                Button {
                    playFrom = resume.positionSeconds
                    showPlayer = true
                } label: {
                    Label("Resume — \(formatDuration(Int(resume.durationSeconds - resume.positionSeconds))) left", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    playFrom = nil
                    showPlayer = true
                } label: {
                    Label("From start", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    playFrom = nil
                    showPlayer = true
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        } else if film.isPlayable {
            Text("This title isn't playable in the app (WEBM only) — see Where to watch below for other services.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if film.sources.count > 1 {
            Text("\(film.sources.count) sources — the player tries them in order if one fails.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var relatedSection: some View {
        Section("You might also like") {
            ForEach(relatedItems) { item in
                relatedRow(item)
            }
        }
    }

    @ViewBuilder
    private func relatedRow(_ item: RelatedItem) -> some View {
        Button {
            if let film = item.libraryFilm {
                selectedRelatedFilm = film
            }
        } label: {
            HStack(spacing: 12) {
                FilmPosterURL(urlString: item.posterURL, width: 45, height: 68)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.subheadline)
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if item.libraryFilm != nil {
                    Text("In library")
                        .font(.caption2)
                        .bold()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(item.libraryFilm == nil)
    }

    private var sourcesSection: some View {
        Section("Sources") {
            ForEach(film.sources, id: \.url) { source in
                HStack {
                    Text(source.format.uppercased())
                        .font(.caption)
                        .bold()
                    Text(source.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    // MARK: - Where to watch

    /// Always expanded: every provider group and enabled provider
    /// visible on open, no expander, no "+N more". No provider data
    /// means an honest line in the open section. In-app Play is
    /// first (above); this is secondary, labelled "Also available on…".
    @ViewBuilder
    private var whereToWatchSection: some View {
        Section("Where to watch") {
            if !hasTmdbKey {
                Text("Add a TMDB API key in Settings → TMDB API key to see where this title streams, rents, or is free.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let tmdbError {
                Text(tmdbError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if tmdbLoaded, watchProviders.isEmpty {
                Text("TMDB has no streaming, rental, or purchase listing for this title.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Also available on… — each link opens the service itself (its title search).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(groupedProviders, id: \.category) { group in
                    Text(group.category)
                        .font(.subheadline)
                        .bold()
                    ForEach(group.entries) { entry in
                        providerRow(entry)
                    }
                }
            }
        }
    }

    private var groupedProviders: [(category: String, entries: [WatchProviderEntry])] {
        let grouped = Dictionary(grouping: watchProviders, by: \.category)
        return grouped
            .map { (category: $0.key, entries: $0.value.sorted { ($0.provider.displayPriority ?? 99) < ($1.provider.displayPriority ?? 99) }) }
            .sorted { $0.entries.first?.categoryRank ?? 99 < $1.entries.first?.categoryRank ?? 99 }
    }

    @ViewBuilder
    private func providerRow(_ entry: WatchProviderEntry) -> some View {
        let serviceURL = WatchProviders.serviceURL(for: entry.provider, title: film.title)
        let fallbackURL = tmdbDetails.map { WatchProviders.tmdbWatchURL(tmdbId: $0.id, mediaKind: film.mediaKind) } ?? nil
        HStack(spacing: 10) {
            if let logo = URL(string: entry.provider.logoURL), !entry.provider.logoURL.isEmpty {
                AsyncImage(url: logo) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Color.secondary.opacity(0.2)
                }
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            Text(entry.provider.providerName)
                .font(.subheadline)
            Spacer()
            if let url = serviceURL {
                Link("Open", destination: url)
            } else if let url = fallbackURL {
                Link("Open via TMDB", destination: url)
            }
        }
    }

    // MARK: - You might also like

    private struct RelatedItem: Identifiable {
        var id: String { title + String(year) }
        let title: String
        let year: Int
        let posterURL: String
        let subtitle: String
        let libraryFilm: VodFilm?
    }

    /// TMDB recommendations first, then library titles sharing the
    /// genre group or decade. A TMDB title already in the library is
    /// shown once, as the library film (so it can be played in-app).
    private var relatedItems: [RelatedItem] {
        var out: [RelatedItem] = []
        var seenKeys: Set<String> = [film.key]
        for title in relatedTitles.prefix(8) {
            let key = VodParser.mergeKey(title: title.displayTitle, year: title.year)
            if let library = visibleLibraryFilms.first(where: { $0.key == key }) {
                guard !seenKeys.contains(library.key) else { continue }
                seenKeys.insert(library.key)
                out.append(RelatedItem(title: library.title, year: library.year, posterURL: library.posterURL, subtitle: library.group, libraryFilm: library))
            } else {
                let subtitle = title.year > 0 ? String(title.year) : "TMDB"
                out.append(RelatedItem(title: title.displayTitle, year: title.year, posterURL: title.posterURL, subtitle: subtitle, libraryFilm: nil))
            }
        }
        for library in relatedLibraryFilms.prefix(8) where !seenKeys.contains(library.key) {
            seenKeys.insert(library.key)
            let subtitle = library.year > 0 ? "\(library.year) · \(library.group)" : library.group
            out.append(RelatedItem(title: library.title, year: library.year, posterURL: library.posterURL, subtitle: subtitle, libraryFilm: library))
            if out.count >= 10 { break }
        }
        return out
    }

    // MARK: - Loading

    private func loadTmdb() async {
        // Reload when the saved key changes: a film opened before
        // the key was saved must not stay empty for this view's
        // lifetime, and a failed attempt must not poison a later
        // attempt with a different key.
        let keyNow = KeychainHelper.tmdbAPIKeyLastFour
        guard !(tmdbLoaded && tmdbLoadedForKey == keyNow) else { return }
        tmdbLoaded = true
        tmdbLoadedForKey = keyNow
        tmdbError = nil
        async let details = TmdbService.details(for: film, context: modelContext)
        async let providers = TmdbService.watchProviders(for: film, context: modelContext)
        async let recommendations = TmdbService.recommendations(for: film, context: modelContext)
        tmdbDetails = await details
        watchProviders = await providers
        relatedTitles = await recommendations
        // A key is saved but nothing came back at all: find out why
        // instead of silently showing playlist data alone. The
        // usual cause is a rejected key (401) — e.g. the v4 read
        // token pasted instead of the v3 API key.
        if hasTmdbKey, tmdbDetails == nil, watchProviders.isEmpty, relatedTitles.isEmpty,
           let error = await TmdbService.checkKey() {
            tmdbError = error.localizedDescription
        }
    }
}

private extension TmdbDetails {
    var genresList: [String] { (genres ?? []).map(\.name) }
}

// MARK: - YouTube & Vimeo cards (Checkpoint 7)

struct ImportedVideoCard: View {
    let video: ImportedVideo
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                FilmPosterURL(urlString: video.posterURL, width: 120, height: 68)
                Text(video.title)
                    .font(.subheadline)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(videoMetaLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 120, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private var videoMetaLine: String {
        var parts = [video.platform.label]
        if video.durationSec > 0 { parts.append(formatDuration(video.durationSec)) }
        if !video.playlistTitle.isEmpty { parts.append(video.playlistTitle) }
        return parts.joined(separator: " · ")
    }
}

/// An imported video's details: Play in the native player (the
/// stream is resolved fresh at play time), or Remove it from the
/// library. The stream itself is never stored — only the video's
/// metadata — because direct stream links expire.
struct ImportedVideoDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let video: ImportedVideo
    /// Called with the video when the viewer taps Play.
    let onPlay: (ImportedVideo) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        FilmPosterURL(urlString: video.posterURL, width: 90, height: 68)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(video.title).font(.headline)
                            Text(video.platform.label)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if video.durationSec > 0 {
                                Text(formatDuration(video.durationSec))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if !video.playlistTitle.isEmpty {
                                Text("From \(video.playlistTitle)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button {
                        dismiss()
                        onPlay(video)
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Plays in the native player, through the local proxy on this device. The stream is resolved fresh each time you press Play. If YouTube won't give the native player a stream, a YouTube video falls back to YouTube's privacy-enhanced embed instead.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let url = URL(string: video.watchURL) {
                        Link("Open on \(video.platform.label)", destination: url)
                            .font(.subheadline)
                    }
                }
                Section {
                    Button(role: .destructive) {
                        modelContext.delete(video)
                        try? modelContext.save()
                        dismiss()
                    } label: {
                        Label("Remove this video", systemImage: "trash")
                    }
                }
            }
            .navigationTitle(video.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

/// A poster from an arbitrary URL (TMDB or playlist), for detail rows
/// that need a poster without a VodFilm.
struct FilmPosterURL: View {
    let urlString: String
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Group {
            if let url = URL(string: urlString), !urlString.isEmpty {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.secondary.opacity(0.2)
                        .overlay(Image(systemName: "film").foregroundStyle(.secondary))
                }
            } else {
                Color.secondary.opacity(0.2)
                    .overlay(Image(systemName: "film").foregroundStyle(.secondary))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

#Preview {
    OnDemandView()
        .modelContainer(for: [UserPlaylist.self, OnDemandSource.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self], inMemory: true)
}
