// PlaybackRoutingTests.swift
//
// Tests for the ONE format → player routing decision (see
// PlaybackRouting in Models.swift) and for the agreement of
// every "playable in the app" answer that reads it:
//
//  - The routing matrix: AVPlayer for mp4 / m3u8 / mov / m4v
//    and extensionless Xtream /movie/ URLs; the VLC player
//    for mkv / ts / avi / mpg / mpeg / webm; no player for
//    ogv, unknown formats, and extensionless non-Xtream URLs.
//  - The session engine: the first routable source in try
//    order (the tapped source first) decides — a film with a
//    native source plays through AVPlayer even when it also
//    has VLC sources; a film playable only through VLC
//    formats routes to VLC.
//  - Definition consistency: for the same source lists, the
//    stored projection (FilmProjection.isPlayable), the live
//    film check (VodFilm.isPlayableInApp), the load filter's
//    Hide-no-playable-source / Local only decisions, the
//    detail's Play rows (LibrarySources) and the
//    not-playable note (FilmPlayabilityNote) all agree.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

struct PlaybackRoutingTests {

    private func source(_ format: String, url: String? = nil, slug: String = "v1") -> VodFilmSource {
        VodFilmSource(url: url ?? "https://files.example/f.\(format)", format: format, playlistSlug: slug)
    }

    // MARK: - The routing matrix

    @Test func avPlayerFormats() {
        for format in ["mp4", "m3u8", "mov", "m4v"] {
            #expect(PlaybackRouting.engine(format: format, url: "https://files.example/f.\(format)") == .avPlayer)
        }
    }

    @Test func vlcFormats() {
        for format in ["mkv", "ts", "avi", "mpg", "mpeg", "webm"] {
            #expect(PlaybackRouting.engine(format: format, url: "https://files.example/f.\(format)") == .vlc)
        }
    }

    @Test func unroutedFormats() {
        #expect(PlaybackRouting.engine(format: "ogv", url: "https://files.example/f.ogv") == nil)
        #expect(PlaybackRouting.engine(format: "", url: "https://files.example/f") == nil)
        #expect(PlaybackRouting.engine(format: "other", url: "https://files.example/download?id=3") == nil)
    }

    @Test func extensionlessXtreamMovieRoutesToAvPlayer() {
        // The panel serves a file AVPlayer resolves by
        // content type at a /movie/ URL with no extension.
        let url = "https://panel.example/movie/user/pass/12345"
        #expect(PlaybackRouting.engine(format: "other", url: url) == .avPlayer)
        // The same shape WITHOUT /movie/ is a live-style URL,
        // not a film source — no route.
        #expect(PlaybackRouting.engine(format: "other", url: "https://panel.example/user/pass/12345") == nil)
    }

    @Test func playableFormatsAreTheUnion() {
        #expect(PlaybackRouting.playableFormats
            == Set(["mp4", "m3u8", "mov", "m4v", "mkv", "ts", "avi", "mpg", "mpeg", "webm"]))
    }

    // MARK: - The session engine

    @Test func sessionEnginePicksTheFirstRoutableSource() {
        // Stored order is ranked (native formats first), so a
        // film with an mp4 keeps AVPlayer — AirPlay and the
        // mini-player — even with an mkv alongside.
        #expect(PlaybackRouting.sessionEngine(sources: [source("mp4"), source("mkv")]) == .avPlayer)
        #expect(PlaybackRouting.sessionEngine(sources: [source("ogv"), source("mkv")]) == .vlc)
        #expect(PlaybackRouting.sessionEngine(sources: [source("webm")]) == .vlc)
        #expect(PlaybackRouting.sessionEngine(sources: [source("ogv")]) == nil)
        #expect(PlaybackRouting.sessionEngine(sources: []) == nil)
    }

    @Test func sessionEngineHonoursTheTappedSource() {
        // A per-source Play on the mkv row routes the session
        // to VLC even though an mp4 exists; a tap on the mp4
        // row keeps AVPlayer.
        let sources = [source("mp4"), source("mkv")]
        #expect(PlaybackRouting.sessionEngine(
            sources: sources, preferredSourceURL: "https://files.example/f.mkv") == .vlc)
        #expect(PlaybackRouting.sessionEngine(
            sources: sources, preferredSourceURL: "https://files.example/f.mp4") == .avPlayer)
        // An unknown preferred URL changes nothing.
        #expect(PlaybackRouting.sessionEngine(
            sources: sources, preferredSourceURL: "https://elsewhere.example/x") == .avPlayer)
    }

    // MARK: - One definition, everywhere

    /// Source lists covering the interesting shapes: native,
    /// VLC-only, mixed, unrouted-only, mixed unrouted + VLC,
    /// and the extensionless Xtream film.
    private var consistencyCases: [(name: String, sources: [VodFilmSource], playable: Bool)] {
        [
            ("mp4 only", [source("mp4")], true),
            ("mkv only", [source("mkv")], true),
            ("webm only", [source("webm")], true),
            ("ts only", [source("ts")], true),
            ("webm + mkv", [source("webm"), source("mkv")], true),
            ("ogv only", [source("ogv")], false),
            ("ogv + unknown", [source("ogv"), source("other")], false),
            ("ogv + mkv", [source("ogv"), source("mkv")], true),
            ("xtream extensionless",
             [source("other", url: "https://panel.example/movie/u/p/9")], true),
            ("no sources", [], false),
        ]
    }

    @Test func everyPlayableAnswerAgrees() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: VodFilm.self, configurations: config)
        let context = ModelContext(container)

        for (index, testCase) in consistencyCases.enumerated() {
            let sources = testCase.sources
            let playable = testCase.playable

            // The stored projection and the live film check.
            #expect(FilmProjection.isPlayable(sources: sources) == playable,
                    "projection disagrees for \(testCase.name)")
            let film = VodFilm(
                key: "case-\(index)", title: "Case \(index)",
                fileURL: sources.first?.url ?? "", format: sources.first?.format ?? "",
                sources: sources)
            #expect(film.isPlayableInApp == playable, "film check disagrees for \(testCase.name)")
            #expect(film.isPlayableStored == playable, "stored flag disagrees for \(testCase.name)")
            context.insert(film)
            try context.save()

            // The note: present exactly when nothing is playable.
            #expect((FilmPlayabilityNote.text(sources: sources) != nil) == (!playable && !sources.isEmpty),
                    "note disagrees for \(testCase.name)")

            // The detail's rows: a source's row is actionable
            // exactly when that source routes somewhere.
            let rows = LibrarySources.rows(
                sources: sources, enabledSourceIds: ["v1"], vpnLockedSlugs: [])
            for row in rows {
                let expected = sources.first { $0.url == row.url }?.isPlayableInApp ?? false
                #expect(row.isPlayable == expected, "row disagrees for \(testCase.name)")
            }

            // The load filter: Hide-no-playable-source and
            // Local only both keep exactly the playable films.
            // (The no-sources case is excluded by source
            // membership before the toggles are consulted, so
            // it has no toggle verdict to agree with.)
            if !sources.isEmpty {
                var filter = FilmLoadFilter(
                    sourceIds: ["v1"], mode: "movies", localOnly: false,
                    hideWebmOnly: false, hideUnplayable: true, adultVisible: true)
                #expect(filter.isToggleHidden(film) == !playable,
                        "hide-unplayable disagrees for \(testCase.name)")
                filter.hideUnplayable = false
                filter.localOnly = true
                #expect(filter.isToggleHidden(film) == !playable,
                        "local-only disagrees for \(testCase.name)")
            }

            context.delete(film)
            try context.save()
        }
    }
}
