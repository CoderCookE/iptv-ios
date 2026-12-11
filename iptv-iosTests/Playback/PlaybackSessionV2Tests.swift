// PlaybackSessionV2Tests.swift
//
// Milestone 7 of the rebuild (docs/REBUILD.md B.5,
// A.7): the session walk over play-ready sources —
// v1's PlaybackRouting.sessionEngine rule, pinned
// over v2 values. The routing table itself is v1's
// and keeps its own tests; these pin the ORDER the
// table is consulted in, which is what decides
// AVPlayer (AirPlay, mini-player) versus VLC for a
// whole film.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct PlaybackSessionV2Tests {

    private func source(_ url: String, _ engine: PlaybackEngine?) -> FilmPlaySourceV2 {
        FilmPlaySourceV2(
            url: url, format: "", sourceSlug: "panel",
            referer: "", userAgent: "", authorization: "", engine: engine)
    }

    @Test func preferredSourceJumpsTheQueue() {
        let sources = [
            source("https://cdn.example/a.mp4", .avPlayer),
            source("https://cdn.example/b.mkv", .vlc),
        ]
        let ordered = PlaybackSessionV2.ordered(
            sources, preferredSourceURL: "https://cdn.example/b.mkv")
        #expect(ordered.map(\.url) == [
            "https://cdn.example/b.mkv",
            "https://cdn.example/a.mp4",
        ])
    }

    @Test func unknownOrAbsentPreferenceChangesNothing() {
        let sources = [
            source("https://cdn.example/a.mp4", .avPlayer),
            source("https://cdn.example/b.mkv", .vlc),
        ]
        #expect(PlaybackSessionV2.ordered(sources, preferredSourceURL: nil) == sources)
        #expect(PlaybackSessionV2.ordered(
            sources, preferredSourceURL: "https://cdn.example/zzz.mp4") == sources)
    }

    @Test func firstPlayableInTryOrderDecidesTheEngine() {
        let mixed = [
            source("https://cdn.example/a.ogv", nil),
            source("https://cdn.example/b.mp4", .avPlayer),
            source("https://cdn.example/c.mkv", .vlc),
        ]
        #expect(PlaybackSessionV2.engine(sources: mixed, preferredSourceURL: nil) == .avPlayer)
        // The tapped VLC source goes first, so the
        // session is VLC even though an AVPlayer source
        // exists further down.
        #expect(PlaybackSessionV2.engine(
            sources: mixed, preferredSourceURL: "https://cdn.example/c.mkv") == .vlc)
        // Native first (Dec 11, 2026): an unnamed film
        // whose best-ranked source is VLC still opens the
        // native player when any source routes there -
        // hardware decode beats rank. Naming the MKV in
        // Play from still decides for VLC.
        let vlcFirst = [
            source("https://cdn.example/a.mkv", .vlc),
            source("https://cdn.example/b.mp4", .avPlayer),
        ]
        #expect(PlaybackSessionV2.engine(
            sources: vlcFirst, preferredSourceURL: nil) == .avPlayer)
        #expect(PlaybackSessionV2.engine(
            sources: vlcFirst,
            preferredSourceURL: "https://cdn.example/a.mkv") == .vlc)
    }

    @Test func vlcOnlyAndUnplayableFilms() {
        let vlcOnly = [
            source("https://cdn.example/a.mkv", .vlc),
            source("https://cdn.example/b.webm", .vlc),
        ]
        #expect(PlaybackSessionV2.engine(sources: vlcOnly, preferredSourceURL: nil) == .vlc)
        let unplayable = [source("https://cdn.example/a.ogv", nil)]
        #expect(PlaybackSessionV2.engine(sources: unplayable, preferredSourceURL: nil) == nil)
        #expect(PlaybackSessionV2.engine(sources: [], preferredSourceURL: nil) == nil)
    }
}
