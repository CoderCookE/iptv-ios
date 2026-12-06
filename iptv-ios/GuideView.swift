// GuideView.swift
//
// The Guide — the one place to watch, as in the web app.
// Checkpoint 1: search, the Favorites only and Only guide data toggles,
// and the empty state. Channel loading and the time ruler arrive in
// Checkpoint 2; until then the Guide lists the user's enabled playlists
// as sources, so it is never a silent empty list.

import SwiftUI
import SwiftData

struct GuideView: View {
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @State private var searchText: String = ""

    private var enabledPlaylists: [UserPlaylist] {
        playlists.filter { $0.isEnabled && $0.kind == .live }
    }

    private var visiblePlaylists: [UserPlaylist] {
        guard !searchText.isEmpty else { return enabledPlaylists }
        return enabledPlaylists.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if enabledPlaylists.isEmpty {
                    ContentUnavailableView {
                        Label("No playlists yet", systemImage: "tv")
                    } description: {
                        Text("This app ships with no channels. Add a playlist in Settings to see its channels here.")
                    } actions: {
                        // Deep-linking to the Settings tab is a later checkpoint;
                        // the empty state points the user at the tab directly.
                        Text("Open the Settings tab to add one.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if visiblePlaylists.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List(visiblePlaylists) { playlist in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name)
                                .font(.headline)
                            Text("Channel loading arrives in Checkpoint 2.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Guide")
            .searchable(text: $searchText, prompt: "Search channels")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Toggle("Favorites only", isOn: $favoritesOnly)
                        Toggle("Only guide data", isOn: $onlyGuideData)
                    } label: {
                        Label("Guide options", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
            }
        }
    }
}

#Preview {
    GuideView()
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self], inMemory: true)
}
