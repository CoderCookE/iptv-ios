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
//   - the session's engine: a source tapped by name
//     decides when it routes anywhere; otherwise
//     NATIVE FIRST whenever any source routes there
//     (Dec 11, 2026, superseding first-playable-in-try-
//     order — hardware decode beats rank, especially on
//     an A8), then the first source in try order that
//     routes; nil when nothing routes.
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

    /// The engine for a whole film session: the named
    /// source when it routes, else native first, else
    /// the first playable source in try order.
    nonisolated static func engine(
        sources: [FilmPlaySourceV2], preferredSourceURL: String?
    ) -> PlaybackEngine? {
        let tryOrder = ordered(sources, preferredSourceURL: preferredSourceURL)
        // A named source decides; otherwise native first
        // whenever any source routes there (Dec 11, 2026):
        // hardware decode beats rank, especially on an A8
        // where VLC software decode is a slideshow. The
        // name has to NAME something routable, though: an
        // unknown or filtered-out URL changes nothing
        // (ordered()'s rule), and a named source no player
        // can open decides nothing either — the first cut
        // keyed native-first on `preferredSourceURL == nil`
        // alone, so either one silently fell back to
        // first-playable and could open VLC on an A8 with
        // a native source sitting right there.
        if let preferredSourceURL,
           let named = tryOrder.first(where: { $0.url == preferredSourceURL }),
           let engine = named.engine {
            return engine
        }
        if tryOrder.contains(where: { $0.engine == .avPlayer }) {
            return .avPlayer
        }
        for source in tryOrder {
            if let engine = source.engine { return engine }
        }
        return nil
    }
}
