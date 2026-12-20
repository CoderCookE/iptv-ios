// TVApp.swift
//
// Apple TV entry point — Checkpoint 8 (Apple TV);
// moved onto the v2 layer at M10 (docs/REBUILD.md B.7).
//
// The tvOS target shares the iptv-ios/ sources (the "iptv-tv"
// target includes the same filesystem-synchronised "iptv-ios"
// group — see project.pbxproj), so this file is the only @main
// on tvOS: iptv_iosApp.swift's @main is compiled out there
// (os(iOS) guard), and this one is compiled out on iOS
// (os(tvOS) guard) — two entry points, one per platform, never both.
//
// The data layer is the v2 schema (RebuildSchema) — the same
// shape of rows as the iPhone app — but each device keeps its
// own store: tvOS and iOS apps have separate sandboxes, and
// the catalog itself never syncs. Setup, profiles and the
// rest of the settings-scale data sync via iCloud Key-Value
// Storage under ONE shared store id (see iptv-tv.entitlements),
// and since Dec 19, 2026 this target carries the SAME bundle
// ID as the iPhone app (codercooke.iptv-ios), so Keychain
// secrets (playlist logins, the TMDB key) finally cross
// between the phone and the TV too.
//
// M11a: the scene is TVRootView (the tab shell, launch
// sequence and player presentation), and the load centre
// and load signals are injected beside the runner — the
// centre was owned here since M10 but never handed to a
// view, which is why the old Guide could only say
// "loading" in general terms.
//
// Not compiled here (no Xcode); Swift verified by inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

@main
struct IPTVTVApp: App {
    /// No store here (Dec 10, 2026 launch blocker, same
    /// fix as the iPhone): the container used to open -
    /// and migrate - synchronously in App init, with a
    /// fatalError on failure. The TV had paid that
    /// night's migration earlier in the evening, so it
    /// was slow where the iPhone was a bouncing icon,
    /// but the wall was the same wall and the next
    /// schema change would have found it. Marker first,
    /// store-free first frame, container off the main
    /// actor, recovery screen on failure
    /// (LaunchSafetyV2.swift). The TV's own v2 store is
    /// still its sandbox's "iptv-v2" file, never shared
    /// with the iPhone's.
    init() {
        LaunchSafetyCenterV2.shared.beginIfNeeded()
        MemoryPressureV2.shared.install()
    }

    var body: some Scene {
        WindowGroup {
            LaunchLibraryGateV2 { container in
                TVAppShell(container: container)
            }
        }
    }
}

/// Everything that needs the open container: the four
/// players, the load centre and runner, the signals -
/// built once, when the library is ready, exactly as
/// TVApp's init built them before.
struct TVAppShell: View {
    let container: ModelContainer

    /// The one AVPlayer live-channel player for the whole TV
    /// app (same shape as the v1 TVApp): TVGuideView and
    /// TVPlayerView are two views of this one model and its
    /// proxy session, never two players.
    @StateObject private var livePlayer: LivePlayerModelV2

    /// The VLC live player, for the channels
    /// LivePlaybackRouting sends to VLC (first origin a .ts
    /// stream): TVVlcPlayerView is its screen. The two player
    /// views stop each other's model when they start, so only
    /// one ever plays.
    @StateObject private var vlcLivePlayer: VlcLivePlayerModelV2

    /// The film players (M11c): native and VLC, owned
    /// here beside the live pair for the same reason —
    /// one model per engine for the whole app, each
    /// player view stopping the other three when it
    /// starts, so nothing ever plays over anything.
    @StateObject private var filmPlayer: FilmPlayerModelV2
    @StateObject private var vlcFilmPlayer: VlcFilmPlayerModelV2

    /// The Guide's load centre + runner on the TV store:
    /// the one load path (missing loads, refresh, the M8
    /// guide phase) for the whole TV app, owned here so
    /// the Guide observes the same pair for its lifetime.
    @StateObject private var loadCenter: GuideLoadCenter
    @StateObject private var loadRunner: GuideLoadRunner

    /// The runner's callbacks as published counters
    /// (M11a, see TVRootView): value-based tabs rebuild
    /// when a load finishes or a playlist lands. Owned
    /// here because it wires the runner's callbacks, and
    /// there is exactly one runner.
    @StateObject private var loadSignals: TVLoadSignals

    init(container: ModelContainer) {
        self.container = container
        let service = PlaybackService(container: container)
        _livePlayer = StateObject(wrappedValue: LivePlayerModelV2(service: service))
        _vlcLivePlayer = StateObject(wrappedValue: VlcLivePlayerModelV2(service: service))
        _filmPlayer = StateObject(wrappedValue: FilmPlayerModelV2(service: service))
        _vlcFilmPlayer = StateObject(wrappedValue: VlcFilmPlayerModelV2(service: service))
        let center = GuideLoadCenter()
        _loadCenter = StateObject(wrappedValue: center)
        let runner = GuideLoadRunner(container: container, center: center)
        _loadRunner = StateObject(wrappedValue: runner)
        _loadSignals = StateObject(wrappedValue: TVLoadSignals(runner: runner))
    }

    var body: some View {
            TVRootView(container: container)
                .environmentObject(livePlayer)
                .environmentObject(vlcLivePlayer)
                .environmentObject(filmPlayer)
                .environmentObject(vlcFilmPlayer)
                .environmentObject(loadCenter)
                .environmentObject(loadRunner)
                .environmentObject(loadSignals)
                .task {
                    // Start the local proxy at launch so the player
                    // never waits on it for a first play — same as
                    // the iPhone app.
                    _ = await LocalProxyServer.shared.start()
                }
                .modelContainer(container)
    }
}
#endif // os(tvOS)
