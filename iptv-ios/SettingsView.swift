// SettingsView.swift
//
// Settings — Checkpoint 1: playlist management (list, enable/disable,
// delete, Add Playlist with #EXTM3U validation, config-file import),
// the On Demand and Guide toggles, and the TMDB key field.
// Checkpoint 8: Guide defaults — the default country/category the
// Guide opens with, picked from the loaded channels.
// The TMDB key is typed in by the user and stored in the Keychain;
// the app only ever shows that a key is present and its last 4 characters.

import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \GuideChannel.name) private var channels: [GuideChannel]
    @Query(sort: \WatchProviderPref.providerId) private var providerPrefs: [WatchProviderPref]
    @Query(sort: \ImportedVideo.importedAt) private var importedVideos: [ImportedVideo]
    @State private var showingAddPlaylist = false
    @State private var showingImporter = false
    @State private var importMessage: String?

    @State private var videoImportURL: String = ""
    @State private var isImportingVideo: Bool = false
    @State private var videoImportMessage: String?

    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails: Bool = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch: Bool = true
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry: String = ""
    @AppStorage(AppSettingsKey.defaultGuideCategory) private var defaultGuideCategory: String = ""

    @State private var directoryProviders: [TmdbProvider] = []
    @State private var directoryLoaded = false
    @State private var directoryError: String?

    /// Providers grouped by the category each was last seen in
    /// ("Free", "Subscription", "Rent", "Buy", "Free with ads", or
    /// "Other providers" when it has not been seen in a title yet).
    /// A provider turned off never appears in details or filters.
    private var groupedProviders: [(category: String, prefs: [WatchProviderPref])] {
        let grouped = Dictionary(grouping: providerPrefs, by: { $0.lastSeenCategory.isEmpty ? "Other providers" : $0.lastSeenCategory })
        let order = ["Free", "Free with ads", "Subscription", "Rent", "Buy", "Other providers"]
        return grouped
            .map { (category: $0.key, prefs: $0.value.sorted { $0.name < $1.name }) }
            .sorted { (order.firstIndex(of: $0.category) ?? 99) < (order.firstIndex(of: $1.category) ?? 99) }
    }

    /// Countries and categories for the Guide-default pickers,
    /// derived from the loaded live channels (never hard-coded).
    /// "xx" is channels with no country stored, the web app's
    /// convention for unknown country.
    private var defaultCountryOptions: [String] {
        let slugs = Set(playlists.filter { $0.isEnabled && $0.kind == .live }.map(\.slug))
        var codes = Set<String>()
        for channel in channels where slugs.contains(channel.playlistSlug) {
            codes.insert(channel.country.isEmpty ? "xx" : channel.country)
        }
        return codes.sorted { a, b in
            if a == "xx" { return false }
            if b == "xx" { return true }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
    }

    private var defaultCategoryOptions: [String] {
        let slugs = Set(playlists.filter { $0.isEnabled && $0.kind == .live }.map(\.slug))
        var cats = Set<String>()
        for channel in channels where slugs.contains(channel.playlistSlug) {
            for category in channel.categories { cats.insert(category) }
        }
        return cats.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    @State private var tmdbKeyInput: String = ""
    @State private var tmdbSavedLastFour: String? = KeychainHelper.tmdbAPIKeyLastFour

    var body: some View {
        NavigationStack {
            List {
                Section("Playlists") {
                    if playlists.isEmpty {
                        Text("No playlists yet. This app ships with none — add your own below.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(playlists) { playlist in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(playlist.name)
                                Text(playlist.kind.label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { playlist.isEnabled },
                                set: { playlist.isEnabled = $0 }
                            ))
                            .labelsHidden()
                        }
                    }
                    .onDelete(perform: deletePlaylists)
                    Button("Add Playlist") { showingAddPlaylist = true }
                    Button("Import config file…") { showingImporter = true }
                    if let importMessage {
                        Text(importMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("YouTube & Vimeo") {
                    Text("Paste a YouTube or Vimeo link — a single video, a YouTube playlist, or a channel — and it joins On Demand in the YouTube & Vimeo rail. It plays in the native player, through the local proxy on this device — no embed, no browser. No sign-in.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    TextField("https://www.youtube.com/watch?v=…", text: $videoImportURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button(isImportingVideo ? "Importing…" : "Import") { importVideo() }
                        .disabled(videoImportURL.trimmingCharacters(in: .whitespaces).isEmpty || isImportingVideo)
                    if let videoImportMessage {
                        Text(videoImportMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if importedVideos.isEmpty {
                        Text("No videos imported yet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(groupedImportedVideos, id: \.group) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(group.group)
                                        .font(.subheadline)
                                        .bold()
                                    Spacer()
                                    if group.playlistKey != nil {
                                        Button("Remove playlist") {
                                            removeImportedPlaylist(key: group.playlistKey!)
                                        }
                                        .font(.subheadline)
                                        .foregroundStyle(.red)
                                    }
                                }
                                ForEach(group.videos) { video in
                                    HStack(spacing: 8) {
                                        Text(video.platform.label)
                                            .font(.caption2)
                                            .bold()
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.secondary.opacity(0.2))
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(video.title)
                                                .font(.subheadline)
                                                .lineLimit(2)
                                            if video.durationSec > 0 {
                                                Text(formatDuration(video.durationSec))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Button(role: .destructive) {
                                            modelContext.delete(video)
                                            try? modelContext.save()
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("On Demand") {
                    Toggle("Hide titles with no playable source", isOn: $hideUnplayable)
                    Toggle("Hide WEBM-only titles", isOn: $hideWebmOnly)
                }

                Section("Film details") {
                    Toggle("Show TMDB details (synopsis, cast, rating)", isOn: $showTmdbDetails)
                    Toggle("Show Where to watch", isOn: $showWhereToWatch)
                }

                Section("Watch providers") {
                    if !hasTmdbKey {
                        Text("Add a TMDB API key above to load the provider list. Providers you turn off never appear in film details.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if !directoryLoaded {
                        ProgressView("Loading providers…")
                    } else if providerPrefs.isEmpty {
                        Text(directoryError ?? "TMDB returned no providers.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(groupedProviders, id: \.category) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(group.category)
                                        .font(.subheadline)
                                        .bold()
                                    Spacer()
                                    Button(group.prefs.allSatisfy(\.isEnabled) ? "All off" : "All on") {
                                        let turnOn = !group.prefs.allSatisfy(\.isEnabled)
                                        for pref in group.prefs { pref.isEnabled = turnOn }
                                        try? modelContext.save()
                                    }
                                    .font(.subheadline)
                                }
                                ForEach(group.prefs) { pref in
                                    Toggle(pref.name, isOn: Binding(
                                        get: { pref.isEnabled },
                                        set: { pref.isEnabled = $0; try? modelContext.save() }
                                    ))
                                }
                            }
                        }
                    }
                }

                Section("Guide") {
                    Toggle("Favorites only", isOn: $favoritesOnly)
                    Toggle("Only guide data", isOn: $onlyGuideData)
                    Toggle("Show adult playlists", isOn: $adultVisible)
                    Toggle("Hide channels with no playable source", isOn: $hideUnplayable)
                }

                Section("Guide defaults") {
                    Picker("Default country", selection: $defaultGuideCountry) {
                        Text("All countries").tag("")
                        if defaultCountryOptions.contains("xx") {
                            Text("Unknown").tag("xx")
                        }
                        if !defaultGuideCountry.isEmpty,
                           defaultGuideCountry != "xx",
                           !defaultCountryOptions.contains(defaultGuideCountry) {
                            Text("\(defaultGuideCountry.uppercased()) (no longer loaded)").tag(defaultGuideCountry)
                        }
                        ForEach(defaultCountryOptions.filter { $0 != "xx" }, id: \.self) { code in
                            Text(code.uppercased()).tag(code)
                        }
                    }
                    Picker("Default category", selection: $defaultGuideCategory) {
                        Text("All categories").tag("")
                        if !defaultGuideCategory.isEmpty,
                           !defaultCategoryOptions.contains(defaultGuideCategory) {
                            Text("\(defaultGuideCategory) (no longer loaded)").tag(defaultGuideCategory)
                        }
                        ForEach(defaultCategoryOptions, id: \.self) { category in
                            Text(category).tag(category)
                        }
                    }
                    Text("The Guide opens with these filters. Change them any time from the Guide itself; the country and category lists come from your loaded channels. Favorites only, Only guide data, and Show adult playlists in the Guide section above are also the defaults the Guide opens with — they stay as you leave them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Film metadata (TMDB)") {
                    SecureField("TMDB API key", text: $tmdbKeyInput)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    HStack {
                        Button("Save key") {
                            KeychainHelper.tmdbAPIKey = tmdbKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            tmdbSavedLastFour = KeychainHelper.tmdbAPIKeyLastFour
                            tmdbKeyInput = ""
                        }
                        .disabled(tmdbKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let lastFour = tmdbSavedLastFour {
                            Text("Key saved ····\(lastFour)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if tmdbSavedLastFour != nil {
                        Button("Remove key", role: .destructive) {
                            KeychainHelper.tmdbAPIKey = nil
                            tmdbSavedLastFour = nil
                        }
                    }
                    Text("Get a free key at themoviedb.org → Settings → API. The key is stored in the Keychain on this device and is never put in the code.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("About") {
                    Text("A private TV guide and player. It ships with no channels or films — you add your own playlists. Your playlists, favorites, and watch history stay on this device.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .task { await loadProviders() }
            .sheet(isPresented: $showingAddPlaylist) {
                AddPlaylistView()
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [UTType.json],
                allowsMultipleSelection: false
            ) { result in
                importConfig(result: result)
            }
        }
    }

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    /// Load the TMDB provider directory (cached 7 days) and make sure
    /// every provider has a preference row, defaulting to on.
    private func loadProviders() async {
        guard hasTmdbKey, !directoryLoaded else { return }
        directoryLoaded = true
        let providers = await TmdbService.providerDirectory(context: modelContext)
        directoryProviders = providers
        if providers.isEmpty {
            directoryError = "Couldn't load providers from TMDB — check the key and try again later."
            return
        }
        for provider in providers where !providerPrefs.contains(where: { $0.providerId == provider.providerId }) {
            modelContext.insert(WatchProviderPref(providerId: provider.providerId, name: provider.providerName))
        }
        try? modelContext.save()
    }

    /// Imported videos grouped for the manager: one group per
    /// playlist (with its playlistKey, so the whole playlist can be
    /// removed at once), plus one group for single videos.
    private var groupedImportedVideos: [(group: String, playlistKey: String?, videos: [ImportedVideo])] {
        let grouped = Dictionary(grouping: importedVideos, by: \.groupTitle)
        return grouped
            .map { (group: $0.key, playlistKey: $0.value.first?.playlistKey.isEmpty == true ? nil : $0.value.first?.playlistKey, videos: $0.value.sorted { $0.importedAt < $1.importedAt }) }
            .sorted { $0.group < $1.group }
    }

    /// Import the pasted YouTube / Vimeo URL. Metadata comes from
    /// the platforms' public oEmbed endpoints and playlist pages —
    /// no API key, no sign-in. A failure is reported plainly.
    private func importVideo() {
        let pasted = videoImportURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pasted.isEmpty else { return }
        isImportingVideo = true
        videoImportMessage = nil
        Task {
            do {
                let result = try await ImportedVideoService.importURL(pasted, context: modelContext)
                isImportingVideo = false
                if result.added == 0 {
                    videoImportMessage = result.found == 0
                        ? "Nothing to import."
                        : "Already imported — nothing new was added."
                } else if !result.playlistTitle.isEmpty {
                    videoImportMessage = "Imported \(result.added) video\(result.added == 1 ? "" : "s") from “\(result.playlistTitle)”."
                } else {
                    videoImportMessage = "Imported \(result.added) video\(result.added == 1 ? "" : "s")."
                }
                videoImportURL = ""
            } catch {
                isImportingVideo = false
                videoImportMessage = error.localizedDescription
            }
        }
    }

    /// Remove every video imported from one YouTube playlist at once.
    private func removeImportedPlaylist(key: String) {
        for video in importedVideos where video.playlistKey == key {
            modelContext.delete(video)
        }
        try? modelContext.save()
    }

    private func deletePlaylists(at offsets: IndexSet) {
        for index in offsets {
            let playlist = playlists[index]
            // Checkpoint 2: drop the playlist's stored channels with it.
            PlaylistLoader.deleteChannels(for: playlist.slug, context: modelContext)
            // Checkpoint 4: drop the playlist's film sources with it.
            // A film that keeps a source from another playlist survives.
            PlaylistLoader.deleteFilms(for: playlist.slug, context: modelContext)
            modelContext.delete(playlist)
        }
        try? modelContext.save()
    }

    private func importConfig(result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard let url = urls.first else { return }
            guard url.startAccessingSecurityScopedResource() else {
                importMessage = "Couldn't open that file."
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(WebConfigFile.self, from: data)
            var added = 0
            for entry in config.playlists {
                let slug = entry.id.isEmpty ? UUID().uuidString : entry.id
                guard !playlists.contains(where: { $0.slug == slug }) else { continue }
                let playlist = UserPlaylist(
                    slug: slug,
                    name: entry.name,
                    url: entry.url,
                    kind: PlaylistKind(rawValue: entry.kind ?? "live") ?? .live,
                    isEnabled: entry.enabled ?? true,
                    country: entry.country ?? "",
                    category: entry.category ?? "",
                    epgURL: entry.epgUrl ?? "",
                    epgLabel: entry.epgLabel ?? ""
                )
                modelContext.insert(playlist)
                added += 1
            }
            importMessage = added == 0
                ? "Nothing new to import — those playlists are already added."
                : "Imported \(added) playlist\(added == 1 ? "" : "s")."
        } catch {
            importMessage = "Couldn't import that file: \(error.localizedDescription)"
        }
    }
}

/// Add Playlist sheet: paste a name and a URL. The URL is validated —
/// it must answer HTTP 200 with a real #EXTM3U playlist — before the
/// playlist is saved, the same rule the web app's Add Playlist uses.
struct AddPlaylistView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var urlString: String = ""
    @State private var kind: PlaylistKind = .live
    @State private var isValidating: Bool = false
    @State private var errorMessage: String?
    @State private var successMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Playlist URL (.m3u or .m3u8)", text: $urlString)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Picker("Type", selection: $kind) {
                    ForEach(PlaylistKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
                if let successMessage {
                    Text(successMessage).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Add Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { addPlaylist() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || urlString.trimmingCharacters(in: .whitespaces).isEmpty
                                  || isValidating)
                }
            }
        }
    }

    private func addPlaylist() {
        isValidating = true
        errorMessage = nil
        successMessage = nil
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let entries = try await M3UValidator.validate(urlString: trimmedURL)
                let playlist = UserPlaylist(
                    slug: "user-\(UUID().uuidString)",
                    name: trimmedName,
                    url: trimmedURL,
                    kind: kind
                )
                modelContext.insert(playlist)
                try modelContext.save()
                isValidating = false
                successMessage = "Added “\(trimmedName)” — \(entries) entries."
                // Close shortly after success so the user sees the confirmation.
                try? await Task.sleep(nanoseconds: 700_000_000)
                dismiss()
            } catch {
                isValidating = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

#Preview {
    SettingsView()
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self, GuideChannel.self], inMemory: true)
}
