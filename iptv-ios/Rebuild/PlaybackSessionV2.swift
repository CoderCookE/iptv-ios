// PlaybackSessionV2.swift
//
// The session-level playback decisions over v2
// values — Milestone 7 of the rebuild (docs/REBUILD.md
// B.5, A.7). The routing TABLE is v1's PlaybackRouting
// and is not re-decided here; what this file holds is
// the walk over a film's play-ready sources that v1's
// PlaybackRouting.sessionEngine performed over
// VodFilmSource values, ported to FilmPlaySourceV2 so
// the v2 layer never has to build v1 model values to
// make the decision:
//
//   - sources are tried in the order PlaybackService
//     returned them (stored rank order), except a
//     source the user tapped by name goes first;
//   - the session's engine is the FIRST source in try
//     order that routes anywhere — a film whose best
//     playable source is native plays through AVPlayer
//     (keeping AirPlay and the mini-player); a film
//     playable only through VLC formats plays through
//     the VLC player; nil when nothing routes.
//
// Pure functions over Sendable values, isolation-free
// (the BridgeTrackDescriptor pattern), so the player
// models, the centre and the tests all call them
// without an actor hop.

import Foundation

enum PlaybackSessionV2 {

    /// The try order for a film's sources: the tapped
    /// source (preferredSourceURL) first when it names
    /// one of them, then the stored order. An unknown
    /// or filtered-out URL changes nothing (v1's rule).
    nonisolated static func ordered(
        _ sources: [FilmPlaySourceV2], preferredSourceURL: String?
    ) -> [FilmPlaySourceV2] {
        guard let preferredSourceURL,
              let index = sources.firstIndex(where: { $0.url == preferredSourceURL })
        else { return sources }
        var ordered = sources
        let preferred = ordered.remove(at: index)
        ordered.insert(preferred, at: 0)
        return ordered
    }

    /// The engine for a whole film session: the first
    /// playable source in try order decides.
    nonisolated static func engine(
        sources: [FilmPlaySourceV2], preferredSourceURL: String?
    ) -> PlaybackEngine? {
        let tryOrder = ordered(sources, preferredSourceURL: preferredSourceURL)
        // A named source decides; otherwise native first
        // whenever any source routes there (Dec 11, 2026):
        // hardware decode beats rank, especially on an A8
        // where VLC software decode is a slideshow.
        if preferredSourceURL == nil,
           tryOrder.contains(where: { $0.engine == .avPlayer }) {
            return .avPlayer
        }
        for source in tryOrder {
            if let engine = source.engine { return engine }
        }
        return nil
    }
}
