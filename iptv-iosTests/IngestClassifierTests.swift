// IngestClassifierTests.swift
//
// Milestone 2 of the rebuild (docs/REBUILD.md B.7): the
// ingest classification matrix — the entry split for a
// `both` playlist, the Movies/TV kind precedence (A.6),
// the merge keys, and the format / rank / routing tables
// the stored fields are computed from. These are the
// pure functions of IngestParsing.swift; the diff-session
// behaviour they feed is pinned in IngestServiceTests, and
// the executor law in IngestProbeTests.

import Foundation
import Testing
@testable import iptv_ios

struct IngestClassifierTests {

    // MARK: - Entry split (EntryClassifierV2.isFilm)

    @Test func directVideoFilesAreFilms() {
        #expect(EntryClassifierV2.isFilm(urlString: "https://cdn.example/movie.mp4"))
        #expect(EntryClassifierV2.isFilm(urlString: "https://cdn.example/movie.mkv"))
        #expect(EntryClassifierV2.isFilm(urlString: "https://cdn.example/movie.webm"))
        #expect(EntryClassifierV2.isFilm(urlString: "https://cdn.example/movie.m4v"))
    }

    @Test func nonXtreamHlsIsALiveChannel() {
        // A non-Xtream .m3u8 in a `both` playlist is ALWAYS
        // a live channel, even if it points at a VOD HLS
        // file — that file belongs in a pure `vod` playlist.
        #expect(!EntryClassifierV2.isFilm(urlString: "https://cdn.example/vod/playlist.m3u8"))
        #expect(!EntryClassifierV2.isFilm(urlString: "https://edge.example/live/channel.m3u8"))
    }

    @Test func xtreamMovieURLsAreFilmsWhateverTheExtension() {
        #expect(EntryClassifierV2.isFilm(urlString: "https://panel.example/movie/user/pass/123.mp4"))
        #expect(EntryClassifierV2.isFilm(urlString: "https://panel.example/movie/user/pass/123.ts"))
        #expect(EntryClassifierV2.isFilm(urlString: "https://panel.example/movie/user/pass/123.m3u8"))
        // Extensionless: the panel serves the file by
        // content type; /movie/ is unambiguously VOD.
        #expect(EntryClassifierV2.isFilm(urlString: "https://panel.example/movie/user/pass/123"))
    }

    @Test func liveAndExtensionlessNonXtreamURLsAreChannels() {
        #expect(!EntryClassifierV2.isFilm(urlString: "https://panel.example/live/user/pass/123.ts"))
        #expect(!EntryClassifierV2.isFilm(urlString: "https://panel.example/user/pass/123"))
        #expect(!EntryClassifierV2.isFilm(urlString: "https://edge.example/stream/abc"))
    }

    // MARK: - Kind precedence (FilmKindV2)

    @Test func seriesURLIsTheStrongestKindSignal() {
        let kind = FilmKindV2.kind(
            title: "A Pillow Case of Mystery S01 E01", group: "Adventure",
            sourceURLs: ["https://panel.example/series/user/pass/101.mp4"])
        #expect(kind == "tv")
    }

    @Test func movieURLMeansMovies() {
        let kind = FilmKindV2.kind(
            title: "Some Film", group: "Movies",
            sourceURLs: ["https://panel.example/movie/user/pass/55.mkv"])
        #expect(kind == "movies")
    }

    @Test func seriesWinsWhenSourcesDisagree() {
        // A row whose sources disagree is a series with a
        // stray film URL far more often than the reverse.
        let kind = FilmKindV2.kind(
            title: "Some Show", group: "Drama",
            sourceURLs: ["https://panel.example/movie/user/pass/55.mp4",
                         "https://panel.example/series/user/pass/56.mp4"])
        #expect(kind == "tv")
    }

    @Test func groupMetadataNamesTV() {
        let kind = FilmKindV2.kind(
            title: "Some Show", group: "TV Shows",
            sourceURLs: ["https://cdn.example/show.mp4"])
        #expect(kind == "tv")
    }

    @Test func spacedEpisodeMarkerMeansTV() {
        // The regression case: the old mediaKind heuristic
        // recognised only the contiguous form, and this
        // series — spaced markers, a genre-named group —
        // landed in Movies.
        let kind = FilmKindV2.kind(
            title: "A Pillow Case of Mystery S01 E04", group: "Adventure",
            sourceURLs: ["https://cdn.example/ep4.mp4"])
        #expect(kind == "tv")
    }

    @Test func contiguousEpisodeMarkerMeansTV() {
        let kind = FilmKindV2.kind(
            title: "Some Show S02E11", group: "Drama",
            sourceURLs: ["https://cdn.example/ep.mp4"])
        #expect(kind == "tv")
    }

    @Test func plainFilmFallsBackToMovies() {
        // The named error direction: a signalless series is
        // shelved as a film rather than films leaking into
        // TV on a guessed marker.
        let kind = FilmKindV2.kind(
            title: "Dune", group: "Sci-Fi",
            sourceURLs: ["https://cdn.example/dune.mp4"])
        #expect(kind == "movies")
    }

    // MARK: - Merge keys

    @Test func filmMergeKeyIsTitleAndYear() {
        #expect(FilmParserV2.mergeKey(title: "Dune", year: 2021) == "vod|dune|2021")
        #expect(FilmParserV2.mergeKey(title: "Dune", year: 1984) != FilmParserV2.mergeKey(title: "Dune", year: 2021))
    }

    @Test func episodesOfOneShowHaveDistinctKeys() {
        // The titles differ, and the contiguous marker is
        // also part of the key — either way, episodes are
        // never merged into one card.
        let e1 = FilmParserV2.mergeKey(title: "Show S01E01", year: 2020)
        let e2 = FilmParserV2.mergeKey(title: "Show S01E02", year: 2020)
        #expect(e1 != e2)
        #expect(e1.hasSuffix("|s01e01"))
    }

    @Test func channelMergeKeyPrefersTvgId() {
        #expect(ChannelParserV2.ChannelMergeKey.key(playlistSlug: "p", tvgId: "ABC.us", name: "ABC")
            == "p|ABC.us")
        #expect(ChannelParserV2.ChannelMergeKey.key(playlistSlug: "p", tvgId: "", name: "ABC News")
            == "p|abc news")
    }

    // MARK: - Format / rank / routing tables

    @Test func formatComesFromTheExtension() {
        #expect(FilmFormatV2.format(of: "https://h/a/b.MP4?token=1") == "mp4")
        #expect(FilmFormatV2.format(of: "https://h/a/b") == "other")
        #expect(FilmFormatV2.format(of: "https://h/a/b.mkv") == "mkv")
    }

    @Test func rankOrdersMp4First() {
        let order = ["mp4", "m3u8", "mov", "webm", "ogv", "mkv", "other"]
        let ranks = order.map { FilmFormatV2.rank(ofFormat: $0) }
        #expect(ranks == ranks.sorted())
        #expect(Set(ranks).count == ranks.count)
        #expect(FilmFormatV2.rank(ofFormat: "m4v") == FilmFormatV2.rank(ofFormat: "mov"))
    }

    @Test func routingVerdictsAreStoredAtIngest() {
        #expect(IngestRouting.engineRaw(format: "mp4", url: "https://h/a.mp4") == "avPlayer")
        #expect(IngestRouting.engineRaw(format: "m3u8", url: "https://h/a.m3u8") == "avPlayer")
        #expect(IngestRouting.engineRaw(format: "mkv", url: "https://h/a.mkv") == "vlc")
        #expect(IngestRouting.engineRaw(format: "webm", url: "https://h/a.webm") == "vlc")
        #expect(IngestRouting.engineRaw(format: "ts", url: "https://h/a.ts") == "vlc")
        #expect(IngestRouting.engineRaw(format: "ogv", url: "https://h/a.ogv") == "")
        // Extensionless Xtream /movie/ → AVPlayer; the same
        // shape anywhere else → no player.
        #expect(IngestRouting.engineRaw(format: "other", url: "https://panel.example/movie/u/p/9") == "avPlayer")
        #expect(IngestRouting.engineRaw(format: "other", url: "https://h/stream/9") == "")
    }

    // MARK: - Channel parser behaviour

    private var liveInput: IngestPlaylistInput {
        IngestPlaylistInput(slug: "guide-src", kind: .live)
    }

    @Test func channelParserMergesDuplicateListingsIntoOrigins() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="ABC.us" group-title="News",ABC News
        https://edge.example/abc.m3u8
        #EXTINF:-1 tvg-id="ABC.us" group-title="News",ABC News
        https://edge2.example/abc.m3u8
        """
        let channels = ChannelParserV2.parse(text: text, input: liveInput)
        #expect(channels.count == 1)
        #expect(channels[0].origins.map(\.url) == [
            "https://edge.example/abc.m3u8",
            "https://edge2.example/abc.m3u8",
        ])
    }

    @Test func channelParserCleansQualitySuffixFromName() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="ABC.us" group-title="News",ABC News (1080p)
        https://edge.example/abc.m3u8
        """
        let channels = ChannelParserV2.parse(text: text, input: liveInput)
        #expect(channels[0].name == "ABC News")
        #expect(channels[0].quality == "1080p")
        #expect(channels[0].rawName == "ABC News (1080p)")
    }

    @Test func playlistCountryWinsOverTvgIdSuffix() {
        // TDTChannels' tvg-ids end in ".TV" — a brand
        // suffix, not Tuvalu. The playlist's own country
        // wins; with none set, a ".tv" suffix yields no
        // country at all.
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="La1.TV" group-title="General",La 1
        https://edge.example/la1.m3u8
        """
        let withCountry = ChannelParserV2.parse(
            text: text,
            input: IngestPlaylistInput(slug: "tdt", kind: .live, country: "es"))
        #expect(withCountry[0].country == "es")
        let without = ChannelParserV2.parse(
            text: text, input: IngestPlaylistInput(slug: "tdt", kind: .live))
        #expect(without[0].country == "")
    }

    @Test func groupLabelCountryResolves() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="12345" group-title="United States",Some Channel
        https://edge.example/sc.m3u8
        """
        let channels = ChannelParserV2.parse(text: text, input: liveInput)
        #expect(channels[0].country == "us")
    }

    @Test func adultLabelsNormalise() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="X1" group-title="XXX",After Dark
        https://edge.example/ad.m3u8
        """
        let channels = ChannelParserV2.parse(text: text, input: liveInput)
        #expect(channels[0].categories == ["Adult"])
    }

    @Test func vlcOptHeadersAreKeptPerChannel() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="G1" group-title="News",Gated
        #EXTVLCOPT:http-referrer=https://tvnow.example/
        #EXTVLCOPT:http-user-agent=Agent/1.0
        https://edge.example/gated.m3u8
        """
        let channels = ChannelParserV2.parse(text: text, input: liveInput)
        #expect(channels[0].origins[0].referer == "https://tvnow.example/")
        #expect(channels[0].origins[0].userAgent == "Agent/1.0")
    }

    @Test func pipeSuffixHeadersAreParsedOffTheURL() {
        // The third header form playlists use (iptv-org
        // style), found unparsed Dec 10, 2026: the whole
        // line used to be stored as the URL.
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="P1" group-title="News",Piped
        https://edge.example/piped.m3u8|Referer=https://tvnow.example/watch?a=1&b=2&User-Agent=Agent/2.0
        #EXTINF:-1 tvg-id="P2" group-title="News",Encoded
        https://edge.example/enc.m3u8|http-referrer=https%3A%2F%2Fsite.example%2F
        #EXTINF:-1 tvg-id="P3" group-title="News",Not Headers
        https://edge.example/plain.m3u8?token=a|b
        """
        let channels = ChannelParserV2.parse(text: text, input: liveInput)
        #expect(channels[0].origins[0].url == "https://edge.example/piped.m3u8")
        // The Referer's own query `&` stays in the value;
        // only a known header key starts a new header.
        #expect(channels[0].origins[0].referer == "https://tvnow.example/watch?a=1&b=2")
        #expect(channels[0].origins[0].userAgent == "Agent/2.0")
        #expect(channels[1].origins[0].url == "https://edge.example/enc.m3u8")
        #expect(channels[1].origins[0].referer == "https://site.example/")
        // A `|` naming no known header is part of the URL.
        #expect(channels[2].origins[0].url == "https://edge.example/plain.m3u8?token=a|b")
        #expect(channels[2].origins[0].referer.isEmpty)
    }

    @Test func pipeHeadersWinOverVlcOptAndReachFilmSources() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="P4" group-title="News",Both
        #EXTVLCOPT:http-referrer=https://opt.example/
        https://edge.example/both.m3u8|Referer=https://pipe.example/
        """
        let channels = ChannelParserV2.parse(text: text, input: liveInput)
        #expect(channels[0].origins[0].referer == "https://pipe.example/")
        // Films too — and the tail must not hide the .mp4.
        let vod = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://cdn.example/dune.mp4|Referer=https://site.example/&User-Agent=Agent/3.0
        """
        let films = FilmParserV2.parse(
            text: vod, input: IngestPlaylistInput(slug: "vod-src", kind: .vod))
        #expect(films[0].sources[0].url == "https://cdn.example/dune.mp4")
        #expect(films[0].sources[0].referer == "https://site.example/")
        #expect(films[0].sources[0].userAgent == "Agent/3.0")
    }

    // MARK: - Film parser behaviour

    @Test func filmParserMergesSameTitleIntoOneFilmWithRankedSources() {
        let text = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://cdn.example/dune.mkv
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://cdn.example/dune.mp4
        """
        let films = FilmParserV2.parse(
            text: text, input: IngestPlaylistInput(slug: "vod-src", kind: .vod))
        #expect(films.count == 1)
        #expect(films[0].title == "Dune")
        #expect(films[0].year == 2021)
        // Best first: the MP4 outranks the MKV.
        #expect(films[0].sources.map(\.url) == [
            "https://cdn.example/dune.mp4",
            "https://cdn.example/dune.mkv",
        ])
        #expect(films[0].genres == ["Sci-Fi"])
    }

    @Test func filmParserExcludesNonVideoEntries() {
        let text = """
        #EXTM3U
        #EXTINF:-1 group-title="Movies",Not A Film
        https://edge.example/live/channel.m3u8
        """
        // In a pure `vod` playlist an .m3u8 IS a film
        // source (VOD HLS); a non-video URL is not. The
        // entry above is an HLS stream, which the vod
        // parser accepts as a film — use a text/HTML URL
        // for the exclusion case.
        let films = FilmParserV2.parse(
            text: text, input: IngestPlaylistInput(slug: "vod-src", kind: .vod))
        #expect(films.count == 1)
        let junk = """
        #EXTM3U
        #EXTINF:-1 group-title="Movies",Readme
        https://cdn.example/readme.txt
        """
        #expect(FilmParserV2.parse(
            text: junk, input: IngestPlaylistInput(slug: "vod-src", kind: .vod)).isEmpty)
    }

    @Test func bothPlaylistFilmParseRejectsNonXtreamHls() {
        let text = """
        #EXTM3U
        #EXTINF:-1 group-title="Movies",VOD HLS
        https://cdn.example/vod/playlist.m3u8
        #EXTINF:-1 group-title="Movies",Xtream TS
        https://panel.example/movie/user/pass/77.ts
        """
        let films = FilmParserV2.parse(
            text: text,
            input: IngestPlaylistInput(slug: "both-src", kind: .both),
            excludeHls: true)
        #expect(films.map(\.title) == ["Xtream TS"])
        // And the channel side of the same `both` playlist
        // keeps the HLS entry as a channel, never a film.
        let channels = ChannelParserV2.parse(
            text: text,
            input: IngestPlaylistInput(slug: "both-src", kind: .both),
            liveOnly: true)
        #expect(channels.map(\.name) == ["VOD HLS"])
    }

    @Test func extensionlessXtreamMovieCountsInPureVodPlaylist() {
        let text = """
        #EXTM3U
        #EXTINF:-1 group-title="Movies",Panel Film
        https://panel.example/movie/user/pass/88
        """
        let films = FilmParserV2.parse(
            text: text, input: IngestPlaylistInput(slug: "vod-src", kind: .vod))
        #expect(films.count == 1)
        #expect(films[0].sources[0].format == "other")
        #expect(films[0].sources[0].engineRaw == "avPlayer")
    }

    // MARK: - Chunker

    @Test func chunkerCutsOnlyAtEntryBoundaries() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="A",A
        https://e/a.m3u8
        #EXTINF:-1 tvg-id="B",B
        https://e/b.m3u8
        #EXTINF:-1 tvg-id="C",C
        https://e/c.m3u8
        """
        var chunker = PlaylistChunkerV2(text: text, maxEntries: 2)
        var chunks: [String] = []
        while let chunk = chunker.next() { chunks.append(chunk) }
        #expect(chunks.count == 2)
        // Every chunk parses whole — no entry is split.
        let first = ChannelParserV2.parse(text: chunks[0], input: liveInput)
        let second = ChannelParserV2.parse(text: chunks[1], input: liveInput)
        #expect(first.count + second.count == 3)
    }
}
