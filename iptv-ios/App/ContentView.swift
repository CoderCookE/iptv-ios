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
//
// M10 (entry cutover): the shell is v2-only — all three tabs
// are the v2 surfaces against the v2 store (Guide and On
// Demand from M5, Settings from M6), playback goes through
// the M7 PlaybackCenterV2 passed explicitly to the tabs, and
// the v1 player view models that used to live here are gone
// with the v1 layer.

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

    /// The v2 store and its preload holder, handed down
    /// from the app through the gate.
    var rebuildContainer: ModelContainer
    var rebuildPreload: AppPreloadV2? = nil

    /// The v2 playback centre (M7): built once on the
    /// v2 container in the task below, handed to the
    /// Guide and On Demand tabs (detail-sheet Play
    /// buttons, mini-player slots), and its sheet host
    /// sits behind the TabView so a player sheet stacks
    /// over whatever a tab is presenting. The centre is
    /// passed explicitly, never through the environment —
    /// v1's Guide crashed on an @EnvironmentObject no
    /// ancestor had installed (Dec 9); the explicit
    /// parameter cannot be missing silently.
    @State private var playbackCenter: PlaybackCenterV2?

    var body: some View {
        TabView(selection: Binding(
            get: { AppTab(rawValue: selectedTabRaw) ?? .guide },
            set: { selectedTabRaw = $0.rawValue }
        )) {
            // All three tab shells build their services
            // from the environment's modelContext.container
            // on first appearance, so the container arrives
            // ONLY through .modelContainer below — none of
            // them takes it as an argument. (Dec 10, 2026:
            // On Demand and Settings were still passed a
            // stale `container:` here, a red build; the
            // Guide had it right. The .modelContainer on
            // each tab is load-bearing, not decoration —
            // without it a shell would build services on
            // whatever container the scene happened to
            // carry.)
            GuideViewV2(preload: rebuildPreload, playback: playbackCenter)
                .modelContainer(rebuildContainer)
                .tabItem { Label(AppTab.guide.title, systemImage: AppTab.guide.systemImage) }
                .tag(AppTab.guide)
            OnDemandViewV2(preload: rebuildPreload, playback: playbackCenter)
                .modelContainer(rebuildContainer)
                .tabItem { Label(AppTab.vod.title, systemImage: AppTab.vod.systemImage) }
                .tag(AppTab.vod)
            SettingsViewV2(preload: rebuildPreload)
                .modelContainer(rebuildContainer)
                .tabItem { Label(AppTab.settings.title, systemImage: AppTab.settings.systemImage) }
                .tag(AppTab.settings)
        }
        .background {
            // The v2 player-sheet host (M7): a clear
            // backdrop view carrying the centre's sheet,
            // so the player presents from the shell level
            // and stacks over a tab's own detail sheet.
            if let playbackCenter {
                PlaybackSheetHostV2(center: playbackCenter)
            }
        }
        .task {
            // Profiles share the playlists; the Default profile must
            // exist before the Guide or On Demand read which sources
            // are switched on for it. The gate's prepare already
            // ensured it before entry; this is the same guarantee
            // on the ContentView path.
            ProfileStoreV2.ensureDefaultProfile(context: ModelContext(rebuildContainer))
            // The v2 playback centre (M7), once.
            if playbackCenter == nil {
                playbackCenter = PlaybackCenterV2(container: rebuildContainer)
            }
            // iCloud settings sync already started in the
            // profile gate (Dec 11, 2026: starting it here,
            // after the pick, is why a fresh install's gate
            // showed only Default while the playlists synced
            // in behind it). Kept as the backstop for any
            // path that reaches the shell without the gate;
            // start() is a no-op once running.
            ICloudSettingsSync.shared.start(context: ModelContext(rebuildContainer))
        }
    }
}

#Preview {
    ContentView(rebuildContainer: try! RebuildSchema.makeContainer(inMemory: true))
}

#endif // os(iOS)
