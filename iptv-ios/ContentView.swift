// ContentView.swift
//
// App shell — Checkpoint 1.
// TabView with Guide / On Demand / Settings, matching the web app's
// navigation. The last-used tab is remembered, as in the web app.

import SwiftUI
import SwiftData

enum AppTab: String, CaseIterable {
    case guide
    case vod
    case settings

    var title: String {
        switch self {
        case .guide: return "Guide"
        case .vod: return "On Demand"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .guide: return "list.bullet.rectangle"
        case .vod: return "film"
        case .settings: return "gear"
        }
    }
}

struct ContentView: View {
    @AppStorage(AppSettingsKey.lastTab) private var selectedTabRaw: String = AppTab.guide.rawValue

    var body: some View {
        TabView(selection: Binding(
            get: { AppTab(rawValue: selectedTabRaw) ?? .guide },
            set: { selectedTabRaw = $0.rawValue }
        )) {
            GuideView()
                .tabItem { Label(AppTab.guide.title, systemImage: AppTab.guide.systemImage) }
                .tag(AppTab.guide)
            OnDemandView()
                .tabItem { Label(AppTab.vod.title, systemImage: AppTab.vod.systemImage) }
                .tag(AppTab.vod)
            SettingsView()
                .tabItem { Label(AppTab.settings.title, systemImage: AppTab.settings.systemImage) }
                .tag(AppTab.settings)
        }
    }
}

#Preview {
    ContentView()
        .modelContainer(for: [UserPlaylist.self, OnDemandSource.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self], inMemory: true)
}
