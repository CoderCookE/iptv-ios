// TVApp.swift
//
// Apple TV entry point — Checkpoint 8 (Apple TV).
//
// The tvOS target shares the iptv-ios/ sources (the "iptv-tv"
// target includes the same filesystem-synchronised "iptv-ios"
// group — see project.pbxproj), so this file is the only @main
// on tvOS: iptv_iosApp.swift's @main is compiled out there
// (os(iOS) guard), and this one is compiled out on iOS
// (os(tvOS) guard) — two entry points, one per platform, never both.
//
// The data layer is the same SwiftData schema as the iPhone app,
// so a playlist is the same shape of row on both — but each
// device keeps its own store: tvOS and iOS apps have separate
// sandboxes, and nothing here syncs playlists, channels, or
// credentials between them. Settings sync via iCloud Key-Value
// Storage uses this target's own store id (see
// iptv-tv.entitlements), so TV settings do not overwrite the
// iPhone's either.
//
// Not compiled here (no Xcode); Swift verified by inspection only.

#if os(tvOS)
import SwiftUI
import SwiftData

@main
struct IPTVTVApp: App {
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

    /// The one AVPlayer live-channel player for the whole TV
    /// app (same shape as ContentView on iPhone): TVGuideView
    /// and TVPlayerView are two views of this one AVPlayer and
    /// proxy session, never two players.
    @StateObject private var livePlayer = PlayerViewModel()

    /// The VLC live player, for the channels LivePlaybackRouting
    /// sends to VLC (first origin a .ts stream): TVVlcPlayerView
    /// is its screen. The two player views stop each other's
    /// player when they start, so only one ever plays.
    @StateObject private var vlcLivePlayer = VlcLivePlayerViewModel()

    var body: some Scene {
        WindowGroup {
            TVGuideView()
                .environmentObject(livePlayer)
                .environmentObject(vlcLivePlayer)
                .task {
                    // Start the local proxy at launch so the player
                    // never waits on it for a first play — same as
                    // the iPhone app.
                    _ = await LocalProxyServer.shared.start()
                }
        }
        .modelContainer(sharedModelContainer)
    }
}
#endif // os(tvOS)
