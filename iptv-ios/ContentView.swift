// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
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
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AppSettingsKey.lastTab) private var selectedTabRaw: String = AppTab.guide.rawValue

    /// The v2 store and its preload holder, handed down
    /// from the app through the gate (M5's entry wiring).
    /// When present, all three tabs are the v2 surfaces
    /// against the v2 store — Guide and On Demand from M5,
    /// Settings from M6. Nil only in previews, which keep
    /// the v1 tabs.
    var rebuildContainer: ModelContainer? = nil
    var rebuildPreload: AppPreloadV2? = nil

    /// The one live-channel player and the one film player for
    /// the whole app (mini-player checkpoint). They live here, not
    /// inside the player sheets, so the Guide / On Demand lists
    /// can show the mini-player for the same session the full
    /// player sheet is showing: one AVPlayer, one proxy session
    /// each — the sheet and the bar are two views of the same
    /// view model, never two players. Dismissing a player sheet
    /// minimizes to the mini-player instead of stopping; Stop in
    /// either place ends the session.
    @StateObject private var livePlayer = PlayerViewModel()
    @StateObject private var vodPlayer = VodPlayerViewModel()

    var body: some View {
        TabView(selection: Binding(
            get: { AppTab(rawValue: selectedTabRaw) ?? .guide },
            set: { selectedTabRaw = $0.rawValue }
        )) {
            Group {
                if let rebuildContainer {
                    GuideViewV2(preload: rebuildPreload)
                        .modelContainer(rebuildContainer)
                } else {
                    GuideView()
                }
            }
                .tabItem { Label(AppTab.guide.title, systemImage: AppTab.guide.systemImage) }
                .tag(AppTab.guide)
            Group {
                if let rebuildContainer {
                    OnDemandViewV2(preload: rebuildPreload)
                        .modelContainer(rebuildContainer)
                } else {
                    OnDemandView()
                }
            }
                .tabItem { Label(AppTab.vod.title, systemImage: AppTab.vod.systemImage) }
                .tag(AppTab.vod)
            Group {
                if let rebuildContainer {
                    SettingsViewV2(preload: rebuildPreload)
                        .modelContainer(rebuildContainer)
                } else {
                    SettingsView()
                }
            }
                .tabItem { Label(AppTab.settings.title, systemImage: AppTab.settings.systemImage) }
                .tag(AppTab.settings)
        }
        .environmentObject(livePlayer)
        .environmentObject(vodPlayer)
        .task {
            // Profiles share the playlists; the Default profile must
            // exist before the Guide or On Demand read which sources
            // are switched on for it.
            ProfileStore.ensureDefaultProfile(context: modelContext)
            // The v2 Default likewise (M6) — the gate's
            // prepare already ensured it before entry; this
            // is the same guarantee on the ContentView path
            // (previews and any future direct host).
            if let rebuildContainer {
                ProfileStoreV2.ensureDefaultProfile(context: ModelContext(rebuildContainer))
            }
            // iCloud settings sync (Key-Value Storage, Apple only,
            // no server). Start after the default profile exists
            // so the first push has a profile to send.
            ICloudSettingsSync.shared.start(context: modelContext)
        }
    }
}

#Preview {
    ContentView()
        .modelContainer(for: [UserPlaylist.self, OnDemandSource.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self, ViewingProfile.self], inMemory: true)
}

#endif // os(iOS)
