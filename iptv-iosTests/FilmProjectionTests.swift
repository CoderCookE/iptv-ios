// FilmProjectionTests.swift
//
// Tests for the stored film projection (see FilmProjection in
// CatalogProjection.swift): playability from a film's sources,
// WEBM-only detection, padded genre keys, and that the paths
// which rewrite a film (init, setGenres from enrichment,
// repickPrimary from the diff merges) keep the projection in
// step with the row.

import Testing
@testable import iptv_ios

struct FilmProjectionTests {

    private func source(_ url: String, _ format: String, slug: String = "p1") -> VodFilmSource {
        VodFilmSource(url: url, format: format, playlistSlug: slug)
    }

    @Test func isPlayableFromSources() {
        #expect(!FilmProjection.isPlayable(sources: []))
        #expect(FilmProjection.isPlayable(sources: [source("https://x/a.mp4", "mp4")]))
        #expect(FilmProjection.isPlayable(sources: [source("https://x/a.m3u8", "m3u8")]))
        // VLC-routed formats are playable in the app (see
        // PlaybackRouting) — the stored projection says so,
        // so Hide-no-playable-source keeps these titles.
        #expect(FilmProjection.isPlayable(sources: [source("https://x/a.mkv", "mkv")]))
        #expect(FilmProjection.isPlayable(sources: [source("https://x/a.webm", "webm")]))
        // Formats no player routes to are not playable,
        // however many sources the film has.
        #expect(!FilmProjection.isPlayable(sources: [source("https://x/a.ogv", "ogv")]))
        #expect(!FilmProjection.isPlayable(sources: [
            source("https://x/a.ogv", "ogv"), source("https://x/b", "other")]))
        #expect(FilmProjection.isPlayable(sources: [
            source("https://x/a.ogv", "ogv"), source("https://x/b.mkv", "mkv")]))
    }

    @Test func isWebmOnlyFromSources() {
        #expect(!FilmProjection.isWebmOnly(sources: []))
        #expect(FilmProjection.isWebmOnly(sources: [source("https://x/a.webm", "webm")]))
        #expect(FilmProjection.isWebmOnly(sources: [
            source("https://x/a.webm", "webm"), source("https://x/b.ogv", "ogv")]))
        #expect(!FilmProjection.isWebmOnly(sources: [
            source("https://x/a.webm", "webm"), source("https://x/b.mp4", "mp4")]))
    }

    @Test func genreKeysArePaddedAndExact() {
        let keys = FilmProjection.genreKeys(genres: ["Drama", "Sci-Fi"])
        #expect(keys == ";Drama;Sci-Fi;")
        #expect(CatalogProjection.containsKey(keys, "Drama"))
        #expect(!CatalogProjection.containsKey(keys, "Dram"))
        #expect(FilmProjection.genreKeys(genres: []) == "")
    }

    @Test func nameSearchLowercasesTitle() {
        #expect(FilmProjection.nameSearch(title: "The Big Film") == "the big film")
    }

    @Test func vodFilmInitStoresProjection() {
        let film = VodFilm(
            key: "k1", title: "The Big Film", year: 2001,
            fileURL: "https://x/a.webm", format: "webm",
            sources: [source("https://x/a.webm", "webm")],
            genres: ["Drama"]
        )
        #expect(film.isPlayableStored)
        #expect(film.isWebmOnlyStored)
        #expect(film.genreKeys == ";Drama;")
        #expect(film.nameSearch == "the big film")
    }

    @Test func setGenresRefreshesGenreKeys() {
        // The enrichment path: genres arriving from TMDB must be
        // what the projection carries.
        let film = VodFilm(
            key: "k2", title: "Other Film",
            fileURL: "https://x/a.mp4", format: "mp4",
            sources: [source("https://x/a.mp4", "mp4")],
            genres: []
        )
        #expect(film.genreKeys == "")
        film.setGenres(["Comedy", "Family"])
        #expect(film.genreKeys == ";Comedy;Family;")
    }

    @Test func repickPrimaryRefreshesProjection() {
        // The diff-merge path: sources replaced wholesale, the
        // projection must follow in the same write.
        let film = VodFilm(
            key: "k3", title: "Third Film",
            fileURL: "https://x/a.mp4", format: "mp4",
            sources: [source("https://x/a.mp4", "mp4")],
            genres: []
        )
        film.sourcesJSON = VodFilmCoding.encode([source("https://x/a.webm", "webm")])
        film.repickPrimary()
        #expect(film.isPlayableStored)
        #expect(film.isWebmOnlyStored)
    }
}
