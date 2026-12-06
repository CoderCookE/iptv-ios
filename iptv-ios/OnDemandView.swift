// OnDemandView.swift
//
// On Demand — Checkpoint 1: the Movies/TV switch, the Local only toggle,
// and the empty state. Rails, search, and playback arrive in Checkpoint 4.

import SwiftUI
import SwiftData

struct OnDemandView: View {
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @AppStorage(AppSettingsKey.moviesOrTV) private var moviesOrTV: String = "movies"
    @AppStorage(AppSettingsKey.localOnly) private var localOnly: Bool = false
    @State private var searchText: String = ""

    private var enabledVodPlaylists: [UserPlaylist] {
        playlists.filter { $0.isEnabled && $0.kind == .vod }
    }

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
                } else {
                    List(enabledVodPlaylists) { playlist in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name)
                                .font(.headline)
                            Text("Titles and rails arrive in Checkpoint 4.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("On Demand")
            .searchable(text: $searchText, prompt: "Search films and shows")
        }
    }
}

#Preview {
    OnDemandView()
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self], inMemory: true)
}
