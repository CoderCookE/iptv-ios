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
    /// The app's one store: the v2 schema (Rebuild/
    /// RebuildStore.swift), root container since the M10
    /// cutover. Through M9 the v1 store sat here and the
    /// v2 store alongside it; at M10 the v1 layer was
    /// deleted, the gate runs the one-time B.6 setup copy
    /// out of the legacy store file on first launch (see
    /// SetupCopyService), and this container is the only
    /// one the app creates.
    var sharedModelContainer: ModelContainer = {
        do {
            return try RebuildSchema.makeContainer()
        } catch {
            fatalError("Could not create v2 ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ProfileGateView(rebuildContainer: sharedModelContainer)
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
