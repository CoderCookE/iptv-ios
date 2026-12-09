// KindClassificationTests.swift
//
// Tests for the stored Movies/TV classification
// (FilmProjection.kind + VodFilm.kindStored / mediaKind):
// the signal matrix in precedence order, the mode filter
// reading the stored kind, and the regression case — a
// series with spaced episode markers, a genre-named group
// and Xtream /series/ URLs was classified as a film by the
// old computed heuristic and its episodes filled the
// Movies tab (the "A Pillow Case of Mystery" rows).

import Foundation
import Testing
@testable import iptv_ios

struct KindClassificationTests {

    private func source(_ url: String) -> VodFilmSource {
        VodFilmSource(url: url, format: "mp4", playlistSlug: "p")
    }

    // MARK: The signal matrix, in precedence order

    @Test func xtreamSeriesURLIsTV() {
        let kind = FilmProjection.kind(
            title: "A Pillow Case of Mystery (2006) S01 E01", group: "Adventure",
            sources: [source("https://panel.example/series/user/pass/101.mp4")])
        #expect(kind == "tv")
    }

    @Test func xtreamMovieURLIsAMovie() {
        let kind = FilmProjection.kind(
            title: "Some Film (2020)", group: "Adventure",
            sources: [source("https://panel.example/movie/user/pass/202.mp4")])
        #expect(kind == "movies")
    }

    @Test func seriesURLBeatsMovieURLWhenSourcesDisagree() {
        let kind = FilmProjection.kind(
            title: "Mixed Up (2020)", group: "Drama",
            sources: [source("https://panel.example/movie/user/pass/1.mp4"),
                      source("https://panel.example/series/user/pass/2.mp4")])
        #expect(kind == "tv")
    }

    @Test func spacedEpisodeMarkerIsTV() {
        // The regression: the old heuristic's regex matched
        // only the contiguous form.
        let kind = FilmProjection.kind(
            title: "A Pillow Case of Mystery (2006) S01 E04", group: "Adventure",
            sources: [source("https://cdn.example/ep04.mp4")])
        #expect(kind == "tv")
    }

    @Test func contiguousEpisodeMarkerIsTV() {
        let kind = FilmProjection.kind(
            title: "ABC Monsters (2015) S01E26", group: "Kids",
            sources: [source("https://cdn.example/e26.mp4")])
        #expect(kind == "tv")
    }

    @Test func seriesCategoryGroupIsTVWithoutAnyMarker() {
        let kind = FilmProjection.kind(
            title: "Plain Episode Title", group: "TV Shows",
            sources: [source("https://cdn.example/ep.mp4")])
        #expect(kind == "tv")
    }

    @Test func plainFilmFallsBackToMovies() {
        // No usable signal at all: the named fallback. Its
        // error direction is a signal-less SERIES shelved
        // here too — visible and playable, wrong tab only.
        let kind = FilmProjection.kind(
            title: "An Ordinary Film (2019)", group: "Drama",
            sources: [source("https://cdn.example/film.mp4")])
        #expect(kind == "movies")
    }

    // MARK: The stored kind on the model

    @Test func initStampsTheKindFromTheSources() {
        let episode = VodFilm(
            key: "k1", title: "A Pillow Case of Mystery (2006) S01 E01", year: 2006,
            group: "Adventure", fileURL: "https://panel.example/series/user/pass/101.mp4",
            format: "mp4",
            sources: [source("https://panel.example/series/user/pass/101.mp4")])
        #expect(episode.kindStored == "tv")
        #expect(episode.mediaKind == "tv")

        let film = VodFilm(
            key: "k2", title: "An Ordinary Film (2019)", year: 2019,
            group: "Drama", fileURL: "https://cdn.example/film.mp4", format: "mp4",
            sources: [source("https://cdn.example/film.mp4")])
        #expect(film.kindStored == "movies")
        #expect(film.mediaKind == "movies")
    }

    @Test func unstampedRowFallsBackToTheLegacyHeuristic() {
        let film = VodFilm(
            key: "k3", title: "ABC Monsters (2015) S01E26", year: 2015,
            group: "Kids", fileURL: "https://cdn.example/e26.mp4", format: "mp4",
            sources: [source("https://cdn.example/e26.mp4")])
        // Simulate a row stored before kindStored existed.
        film.kindStored = ""
        #expect(film.mediaKind == "tv")
    }

    // MARK: The mode filter reads the stored kind

    @Test func moviesModeExcludesSeriesClassifiedRows() {
        let episode = VodFilm(
            key: "k4", title: "A Pillow Case of Mystery (2006) S01 E01", year: 2006,
            group: "Adventure", fileURL: "https://panel.example/series/user/pass/101.mp4",
            format: "mp4",
            sources: [source("https://panel.example/series/user/pass/101.mp4")])
        let movies = FilmLoadFilter(
            sourceIds: ["p"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: false, adultVisible: true)
        let tv = FilmLoadFilter(
            sourceIds: ["p"], mode: "tv", localOnly: false,
            hideWebmOnly: false, hideUnplayable: false, adultVisible: true)
        #expect(!movies.passes(episode))
        #expect(tv.passes(episode))
    }
}
