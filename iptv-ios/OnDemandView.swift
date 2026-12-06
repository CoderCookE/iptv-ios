// OnDemandView.swift
//
// On Demand — Checkpoint 4: the unified catalog.
//
// Films are parsed from the user's own VOD playlists (see
// VodParser) and stored locally, so the tab loads without
// re-downloading. The same title in several sources is one card,
// MP4 preferred. The view is rails plus a full alphabetical list:
// Continue Watching from the stored VodResume rows, one rail per
// genre (the playlist's group label), then All titles. Search
// collapses the rails into one flat grid of matches.
//
// Toggles, all persisted in Settings and honoured here:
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
    @Query(sort: \VodFilm.title) private var films: [VodFilm]
    @Query(sort: \VodResume.updatedAt, order: .reverse) private var resumes: [VodResume]

    @AppStorage(AppSettingsKey.moviesOrTV) private var moviesOrTV: String = "movies"
    @AppStorage(AppSettingsKey.localOnly) private var localOnly: Bool = false
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false

    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var loadError: String?
    @State private var selectedFilm: VodFilm?

    private var enabledVodPlaylists: [UserPlaylist] {
        playlists.filter { $0.isEnabled && $0.kind == .vod }
    }

    private var filmByKey: [String: VodFilm] {
        Dictionary(uniqueKeysWithValues: films.map { ($0.key, $0) })
    }

    /// Films that survive the mode and the toggles, before search.
    private var visibleFilms: [VodFilm] {
        films.filter { film in
            guard film.mediaKind == moviesOrTV else { return false }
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

    /// Genre rails: the visible films grouped by their playlist
    /// group label, rails sorted by name, films alphabetical inside.
    private var genreRails: [GenreRail] {
        let grouped = Dictionary(grouping: searchedFilms, by: \.group)
        return grouped
            .map { GenreRail(group: $0.key, films: $0.value.sorted { $0.title < $1.title }) }
            .sorted { $0.group < $1.group }
    }

    /// One genre rail. A struct (not a tuple) so the catalog's
    /// ForEach has a stable, simple identity.
    private struct GenreRail: Identifiable {
        var id: String { group }
        let group: String
        let films: [VodFilm]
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

                if enabledVodPlaylists.isEmpty {
                    ContentUnavailableView {
                        Label("No films yet", systemImage: "film")
                    } description: {
                        Text("This app ships with no films. Add an On Demand playlist in Settings to see its titles here.")
                    }
                } else if isLoading, films.isEmpty, loadError == nil {
                    ProgressView("Loading films…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if searchedFilms.isEmpty {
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
            .task { await loadMissingFilms() }
            .onChange(of: enabledVodPlaylists.map(\.slug)) { _, _ in
                Task { await loadMissingFilms() }
            }
            .sheet(item: $selectedFilm) { film in
                FilmDetailView(film: film)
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
                if isSearching {
                    Text("Results (\(searchedFilms.count))")
                        .font(.headline)
                        .padding(.horizontal)
                    filmGrid(searchedFilms)
                } else {
                    ForEach(genreRails) { rail in
                        genreRail(rail.group, films: rail.films)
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
            Text("Continue Watching")
                .font(.headline)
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

    private func genreRail(_ group: String, films: [VodFilm]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(group)
                .font(.headline)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(films) { film in
                        FilmCard(film: film) { selectedFilm = film }
                    }
                }
                .padding(.horizontal)
            }
        }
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

    // MARK: - Loading

    /// Fetch any enabled VOD playlist that has no stored films yet.
    private func loadMissingFilms() async {
        let missing = enabledVodPlaylists.filter { playlist in
            !films.contains { film in
                film.sources.contains { $0.playlistSlug == playlist.slug }
            } && playlist.lastFetchedAt == nil
        }
        guard !missing.isEmpty else { return }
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
    }

    private func refreshAll() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        await PlaylistLoader.refreshAllVod(enabledVodPlaylists, context: modelContext)
        if let failed = enabledVodPlaylists.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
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

/// A film's details, with Play in-app. When a resume row exists the
/// viewer picks Resume (from the saved position) or From start.
struct FilmDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query private var resumes: [VodResume]

    let film: VodFilm

    @State private var showPlayer = false
    @State private var playFrom: Double? = nil

    private var resume: VodResume? {
        let key = film.key
        return resumes.first { $0.key == key }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        FilmPoster(film: film, width: 90, height: 135)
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
                        }
                    }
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
                    if film.sources.count > 1 {
                        Text("\(film.sources.count) sources — the player tries them in order if one fails.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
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
            .navigationTitle(film.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $showPlayer) {
                VodPlayerView(film: film, resumeFrom: playFrom)
            }
        }
    }
}

#Preview {
    OnDemandView()
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self], inMemory: true)
}
