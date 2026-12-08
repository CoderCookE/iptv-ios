// FilmDetailSourceTests.swift
//
// Tests for the film detail's not-playable note and its
// library-sources section (see FilmPlayabilityNote /
// LibrarySources in Models.swift, used by FilmDetailView):
//
//  - The note derives from ALL of the film's sources, naming
//    every distinct format present. (It used to be a
//    hard-coded "(WEBM only)" string: an Xtream film with WEBM
//    and MKV sources got a note naming only WEBM, and its
//    sources section never appeared at all.)
//  - The library-sources rows list every source on a
//    switched-on, non-VPN-locked playlist — playable ones
//    actionable, unplayable ones listed — so a film with
//    sources always shows them.

import Testing
@testable import iptv_ios

struct FilmDetailSourceTests {

    private func source(_ format: String, slug: String = "xtream", url: String? = nil) -> VodFilmSource {
        VodFilmSource(url: url ?? "https://panel/\(format)/1", format: format, playlistSlug: slug)
    }

    // MARK: - The note

    // Since the VLC player landed, WEBM and MKV sources are
    // playable in the app (see PlaybackRouting): the note is
    // only for titles NO source of which routes to a player.

    @Test func noNoteForWebmAndMkv() {
        // The old screenshot case: WEBM + MKV from the Xtream
        // playlist read as unplayable with a note naming both.
        // Both route to the VLC player now — no note.
        #expect(FilmPlayabilityNote.text(sources: [source("webm"), source("mkv")]) == nil)
    }

    @Test func noNoteForMkvOnly() {
        #expect(FilmPlayabilityNote.text(sources: [source("mkv")]) == nil)
    }

    @Test func noNoteForWebmOnly() {
        #expect(FilmPlayabilityNote.text(sources: [source("webm")]) == nil)
    }

    @Test func noNoteForWebmAndOgv() {
        // The WEBM source routes to VLC, so it carries the
        // title even though the OGV source routes nowhere.
        #expect(FilmPlayabilityNote.text(sources: [source("webm"), source("ogv")]) == nil)
    }

    @Test func noteForOgvOnlyKeepsTheConversionWording() {
        let note = FilmPlayabilityNote.text(sources: [source("ogv")])
        #expect(note == "OGV only — this title can't play on iPhone, and this app doesn't convert it on-device.")
    }

    @Test func noteNamesEveryUnplayableFormatPresent() {
        let note = FilmPlayabilityNote.text(sources: [source("ogv"), source("other")])
        #expect(note == "This title's sources are OGV and Unknown format — the iPhone can't play either in the app.")
    }

    @Test func noteDeduplicatesFormats() {
        let note = FilmPlayabilityNote.text(sources: [source("ogv", url: "https://panel/ogv/1"), source("ogv", url: "https://panel/ogv/2")])
        #expect(note == "OGV only — this title can't play on iPhone, and this app doesn't convert it on-device.")
    }

    @Test func noNoteWhenAnySourceIsPlayable() {
        // Mixed playable + unplayable: the playable source
        // carries the title, so there is no not-playable note.
        #expect(FilmPlayabilityNote.text(sources: [source("mkv"), source("mp4")]) == nil)
        #expect(FilmPlayabilityNote.text(sources: [source("webm"), source("m3u8")]) == nil)
    }

    @Test func noNoteWithoutSources() {
        #expect(FilmPlayabilityNote.text(sources: []) == nil)
    }

    @Test func noteThroughTheFilm() {
        // The detail reads film.sources — the same list these
        // tests build — so the note for a merged film with a
        // WEBM and an MKV source names both.
        let film = VodFilm(
            key: "f", title: "Some Film", fileURL: "https://panel/webm/1",
            sources: [source("webm"), source("mkv")])
        #expect(FilmPlayabilityNote.text(sources: film.sources) == nil)
        #expect(film.isPlayableInApp)
        #expect(film.isPlayable)
    }

    // MARK: - The library-sources section rows

    @Test func rowsListPlayableAndUnplayableSources() {
        // mp4 routes to AVPlayer; mkv and webm route to the
        // VLC player; ogv routes nowhere. Every source is
        // listed, with its routing as the playable flag.
        let rows = LibrarySources.rows(
            sources: [source("mp4"), source("mkv"), source("webm"), source("ogv")],
            enabledSourceIds: ["xtream"], vpnLockedSlugs: [])
        #expect(rows.count == 4)
        #expect(rows.first(where: { $0.format == "mp4" })?.isPlayable == true)
        #expect(rows.first(where: { $0.format == "mkv" })?.isPlayable == true)
        #expect(rows.first(where: { $0.format == "webm" })?.isPlayable == true)
        #expect(rows.first(where: { $0.format == "ogv" })?.isPlayable == false)
    }

    @Test func rowsPresentWhenNoSourceIsPlayable() {
        // A film whose sources route nowhere (OGV + an
        // extensionless non-Xtream file) still lists them —
        // it must not present as if it had no sources.
        let rows = LibrarySources.rows(
            sources: [source("ogv"), source("other")],
            enabledSourceIds: ["xtream"], vpnLockedSlugs: [])
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { !$0.isPlayable })
    }

    @Test func rowsExcludeSwitchedOffAndVpnLockedPlaylists() {
        let rows = LibrarySources.rows(
            sources: [source("mp4", slug: "off"), source("mp4", slug: "locked"), source("mp4", slug: "xtream")],
            enabledSourceIds: ["xtream", "locked"], vpnLockedSlugs: ["locked"])
        #expect(rows.count == 1)
        #expect(rows.first?.url == "https://panel/mp4/1")
    }

    @Test func rowsIncludeSourcelessSlugSources() {
        // A source with no playlist slug (stored before
        // per-source slugs existed) stays visible.
        let rows = LibrarySources.rows(
            sources: [source("mkv", slug: "")],
            enabledSourceIds: [], vpnLockedSlugs: [])
        #expect(rows.count == 1)
        #expect(rows.first?.isPlayable == true)
    }

    @Test func noRowsWithoutSources() {
        #expect(LibrarySources.rows(sources: [], enabledSourceIds: ["xtream"], vpnLockedSlugs: []).isEmpty)
    }
}
