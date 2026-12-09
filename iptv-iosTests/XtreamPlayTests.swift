// XtreamPlayTests.swift
//
// Milestone 4 (Xtream Play): the chain from an Xtream
// playlist entry to a Play button in the film detail —
// classification (does a VOD entry become a film, in vod and
// in both playlists), playability (which formats AVPlayer
// counts), and the detail's play-eligibility decision for a
// film whose only source is an Xtream HLS URL.
//
// URLs below are invented fixtures on a reserved domain; no
// real panel, no credentials.

import Testing
@testable import iptv_ios

struct XtreamPlayTests {

    // MARK: - Format classification

    @Test func formatDetection() {
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1.m3u8") == "m3u8")
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1.mp4") == "mp4")
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1.m4v") == "m4v")
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1.mov") == "mov")
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1.ts") == "ts")
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1.mkv") == "mkv")
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1.webm") == "webm")
        #expect(VodFilmCoding.format(of: "http://panel.example/movie/u/p/1") == "other")
    }

    // MARK: - Native playability per format

    private func source(_ url: String) -> VodFilmSource {
        VodFilmSource(url: url, format: VodFilmCoding.format(of: url), playlistSlug: "xtream")
    }

    @Test func nativelyPlayableFormats() {
        #expect(source("http://panel.example/movie/u/p/1.m3u8").isNativelyPlayable)
        #expect(source("http://panel.example/movie/u/p/1.mp4").isNativelyPlayable)
        #expect(source("http://panel.example/movie/u/p/1.m4v").isNativelyPlayable)
        #expect(source("http://panel.example/movie/u/p/1.mov").isNativelyPlayable)
        // Extensionless Xtream VOD: served by content type.
        #expect(source("http://panel.example/movie/u/p/1").isNativelyPlayable)
    }

    @Test func notNativelyPlayableFormats() {
        // A bare .ts file: AVPlayer cannot play it, even under /movie/.
        #expect(!source("http://panel.example/movie/u/p/1.ts").isNativelyPlayable)
        #expect(!source("http://panel.example/movie/u/p/1.mkv").isNativelyPlayable)
        #expect(!source("http://panel.example/movie/u/p/1.webm").isNativelyPlayable)
        // Extensionless but NOT an Xtream movie path: not counted.
        #expect(!source("http://panel.example/u/p/1").isNativelyPlayable)
    }

    // MARK: - Xtream movie-path detection

    @Test func xtreamMoviePathDetection() {
        #expect(PlaylistEntryClassifier.isXtreamMovie(urlString: "http://panel.example/movie/u/p/1.mp4"))
        #expect(PlaylistEntryClassifier.isXtreamMovie(urlString: "http://panel.example:8080/movie/u/p/1"))
        #expect(!PlaylistEntryClassifier.isXtreamMovie(urlString: "http://panel.example/u/p/1"))
        #expect(!PlaylistEntryClassifier.isXtreamMovie(urlString: "http://panel.example/live/u/p/1.m3u8"))
        // "movie" inside a filename is not a path component.
        #expect(!PlaylistEntryClassifier.isXtreamMovie(urlString: "http://panel.example/u/p/movie-night.m3u8"))
    }

    // MARK: - Classifier: Xtream shapes (the both-playlist rule)

    @Test func classifierXtreamShapes() {
        // /movie/ is a film whatever the extension — including
        // the .m3u8 and extensionless shapes that the plain
        // both-playlist rule would call live channels.
        #expect(PlaylistEntryClassifier.isFilm(urlString: "http://panel.example/movie/u/p/1.m3u8"))
        #expect(PlaylistEntryClassifier.isFilm(urlString: "http://panel.example/movie/u/p/1.ts"))
        #expect(PlaylistEntryClassifier.isFilm(urlString: "http://panel.example/movie/u/p/1"))
        #expect(PlaylistEntryClassifier.isFilm(urlString: "http://panel.example/movie/u/p/1.mp4"))
        // Non-Xtream shapes keep the old rule: .m3u8 is live,
        // direct files are films, extensionless is live.
        #expect(!PlaylistEntryClassifier.isFilm(urlString: "http://panel.example/u/p/1.m3u8"))
        #expect(PlaylistEntryClassifier.isFilm(urlString: "http://cdn.example/films/1.mp4"))
        #expect(!PlaylistEntryClassifier.isFilm(urlString: "http://panel.example/u/p/1"))
    }

    // MARK: - VodParser: vod vs both for Xtream entries

    private func parse(_ text: String, excludeHls: Bool) -> [VodParser.ParsedFilm] {
        let playlist = UserPlaylist(slug: "xtream", name: "Xtream", url: "http://panel.example/get.php", kind: .vod)
        return VodParser.parse(text: text, playlist: playlist, excludeHls: excludeHls)
    }

    private let xtreamText = """
    #EXTM3U
    #EXTINF:-1 tvg-logo="",HLS Film
    http://panel.example/movie/u/p/101.m3u8
    #EXTINF:-1 tvg-logo="",TS Film
    http://panel.example/movie/u/p/102.ts
    #EXTINF:-1 tvg-logo="",Bare Film
    http://panel.example/movie/u/p/103
    #EXTINF:-1 tvg-logo="",Plain HLS
    http://panel.example/u/p/104.m3u8
    #EXTINF:-1 tvg-logo="",Plain Bare
    http://panel.example/u/p/105
    """

    @Test func parserBothPlaylistXtreamEntriesBecomeFilms() {
        // both playlist (excludeHls): the three /movie/ entries
        // become films; the plain .m3u8 stays a channel and the
        // plain extensionless entry stays a channel too.
        let films = parse(xtreamText, excludeHls: true)
        #expect(films.map(\.title).sorted() == ["Bare Film", "HLS Film", "TS Film"])
    }

    @Test func parserVodPlaylistAcceptsExtensionless() {
        // vod playlist (no excludeHls): every entry is VOD —
        // /movie/ shapes, the plain .m3u8, and the plain
        // extensionless entry all become films.
        let films = parse(xtreamText, excludeHls: false)
        #expect(films.count == 5)
    }

    // MARK: - Detail play eligibility

    @Test func filmWithOnlyXtreamHlsSourceIsPlayableInApp() {
        // The milestone's core case: a film whose ONLY source
        // is an Xtream HLS URL must be play-eligible in the
        // detail (Play button + the sources section both key
        // off isPlayableInApp / isNativelyPlayable).
        let film = VodFilm(title: "HLS Only", sources: [
            VodFilmSource(url: "http://panel.example/movie/u/p/101.m3u8", format: "m3u8", playlistSlug: "xtream"),
        ])
        #expect(film.isPlayableInApp)
        #expect(film.sources[0].isNativelyPlayable)
    }

    @Test func filmWithOnlyExtensionlessXtreamSourceIsPlayableInApp() {
        let film = VodFilm(title: "Bare Only", sources: [
            VodFilmSource(url: "http://panel.example/movie/u/p/103", format: "other", playlistSlug: "xtream"),
        ])
        #expect(film.isPlayableInApp)
    }

    @Test func filmWithOnlyTsSourceIsPlayableInAppThroughVlc() {
        // .ts under /movie/ classifies as a film. AVPlayer
        // cannot play it, but the VLC player can — since the
        // VLC milestone the detail DOES offer Play, and the
        // session routes to VLC (see PlaybackRouting).
        let film = VodFilm(title: "TS Only", sources: [
            VodFilmSource(url: "http://panel.example/movie/u/p/102.ts", format: "ts", playlistSlug: "xtream"),
        ])
        #expect(film.isPlayableInApp)
        #expect(!film.sources[0].isNativelyPlayable)
        #expect(PlaybackRouting.sessionEngine(sources: film.sources) == .vlc)
    }
}
