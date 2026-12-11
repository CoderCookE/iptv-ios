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
    /// No store here (Dec 10, 2026 launch blocker). This
    /// used to create the SwiftData container in a
    /// stored-property initializer - main thread, App
    /// init, before any frame - and fatalError if it
    /// threw, so the first launch after the series and
    /// history schema changes sat in init migrating a
    /// 1.17M-row table until the watchdog killed it:
    /// Eric's bouncing icon, every launch, because the
    /// migration was still owed. Now App init writes the
    /// launch marker and nothing else; the first frame
    /// is LaunchLibraryGateV2's store-free loading
    /// surface, the container opens off the main actor
    /// behind it, and a failed open is a recovery
    /// screen, never a crash (LaunchSafetyV2.swift).
    init() {
        LaunchSafetyCenterV2.shared.beginIfNeeded()
        MemoryPressureV2.shared.install()
    }

    var body: some Scene {
        WindowGroup {
            LaunchLibraryGateV2 { container in
                ProfileGateView(rebuildContainer: container)
                    .modelContainer(container)
                    .task {
                        // Start the local proxy once the
                        // library is open, so the player
                        // never waits on it for a first play.
                        _ = await LocalProxyServer.shared.start()
                    }
            }
        }
    }
}

#endif // os(iOS)
