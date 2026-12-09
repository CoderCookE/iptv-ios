// iptv_iosApp.swift
//
//  iptv-ios
//
//  Created by Eric Cook on 12/6/26.
//

import SwiftUI
import SwiftData

// tvOS: the iPhone / iPad entry point. The Apple TV entry point
// lives in iptv-tv/TVApp.swift — one @main per platform, never
// both, since the tvOS target shares this folder's sources.
#if os(iOS)
@main
struct iptv_iosApp: App {
    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            UserPlaylist.self,
            Favorite.self,
            RecentlyWatched.self,
            VodResume.self,
            GuideChannel.self,
            VodFilm.self,
            OnDemandSource.self,
            TmdbCacheEntry.self,
            WatchProviderPref.self,
            EpgProgramme.self,
            ImportedVideo.self,
            ViewingProfile.self,
        ])

        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    /// The v2 store (Rebuild/RebuildStore.swift), created
    /// alongside the v1 store. From M5 the gate warms the
    /// v2 preload behind the picker and ContentView hosts
    /// the v2 Guide / On Demand against this container;
    /// the v1 store remains the app's root container
    /// (Settings and the management surface stay v1 until
    /// M6, and the one-time setup copy that populates the
    /// v2 store from v1's is M10 — until then the v2 tabs
    /// show their empty states in the production app).
    var rebuildModelContainer: ModelContainer = {
        do {
            return try RebuildSchema.makeContainer()
        } catch {
            fatalError("Could not create v2 ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ProfileGateView(rebuildContainer: rebuildModelContainer)
                .task {
                    // Start the local proxy at launch so the player
                    // never waits on it for a first play.
                    _ = await LocalProxyServer.shared.start()
                }
        }
        .modelContainer(sharedModelContainer)
    }
}

#endif // os(iOS)
