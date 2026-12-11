// MemoryPressureV2.swift
//
// Cache shedding under memory pressure (Dec 10, 2026,
// late; the TV jetsammed at 1.38 GB tonight). NSCache
// eviction is a hope, not a budget - the poster cache
// already learned that - so when the system actually
// says memory is tight, the app hands back what is
// cheap to rebuild, in one place, on both platforms:
//
//   - decoded posters (re-decode from disk cache),
//   - the proxy's prefetched segments (the player
//     simply fetches upstream; sessions untouched),
//   - held TMDB rails except the most recent (the one
//     likely on screen; the rest re-read cache-first).
//
// Never shed: user state, the store, playback sessions,
// or what a screen is currently showing (guide and
// browse windows are bounded already and are Eric's
// place, not a cache). Both signals are watched -
// UIKit's memory warning and the dispatch pressure
// source - because tvOS does not always send the first
// before jetsam gets interested.

import Foundation
import UIKit

@MainActor
final class MemoryPressureV2 {
    static let shared = MemoryPressureV2()
    private var installed = false
    private var source: DispatchSourceMemoryPressure?
    private(set) var sheds = 0
    private(set) var lastShedAt: Date?

    func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.shed(reason: "memory warning") }
        }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.shed(reason: "memory pressure") }
        }
        source.resume()
        self.source = source
    }

    func shed(reason: String) {
        sheds += 1
        lastShedAt = Date()
        PosterImageCache.shared.shed()
        LocalProxyServer.shared.shedPrefetchCaches()
        TmdbRailsCenterV2.shared.shedKeepingMostRecent()
        ProxyLog.shared.append(
            method: "SESSION", host: "memory", path: "/pressure",
            status: nil, bytes: 0,
            note: "\(reason): posters, prefetched segments and held rails shed (shed \(sheds) this launch); playback and user state untouched")
    }
}
