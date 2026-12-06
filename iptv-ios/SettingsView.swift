// SettingsView.swift
//
// Settings — Checkpoint 1: playlist management (list, enable/disable,
// delete, Add Playlist with #EXTM3U validation, config-file import),
// the On Demand and Guide toggles, and the TMDB key field.
// The TMDB key is typed in by the user and stored in the Keychain;
// the app only ever shows that a key is present and its last 4 characters.

import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \WatchProviderPref.providerId) private var providerPrefs: [WatchProviderPref]
    @State private var showingAddPlaylist = false
    @State private var showingImporter = false
    @State private var importMessage: String?

    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails: Bool = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch: Bool = true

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

    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false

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
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self], inMemory: true)
}
