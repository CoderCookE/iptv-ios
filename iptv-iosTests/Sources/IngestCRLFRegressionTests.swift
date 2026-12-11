// IngestCRLFRegressionTests.swift
//
// Dec 10, 2026, Eric, 15:50 EST: "The playlist held
// 1,215,512 entries but none could be read as channels
// or titles — nothing was changed", and "the guide
// isn't adding the channels either". Culprit b84e2f2c,
// the M11e trace fix: its native line splitter split on
// the Character "\n", and in Swift a CRLF pair is ONE
// Character (a single extended grapheme cluster) equal
// to neither "\n" nor "\r" — so a CRLF playlist never
// split, each 5,000-entry chunk was one giant line, and
// both parsers yielded zero while the byte counter
// counted 1,215,512. The CRLF tests written alongside
// that commit (IngestTraceFixTests) would have failed
// it; they had never been run. These go further: the
// realistic Xtream `both` shape end to end, in every
// line ending, across chunk boundaries, with the keys
// pinned so a refresh over a stored catalog is provably
// the same keys, not a delete-and-reinsert.
//
// Fixture sign-ins are invented ("invented-user" /
// "invented-pass") — never a real panel's.

import Foundation
import Testing
@testable import iptv_ios

struct IngestCRLFRegressionTests {

    private var both: IngestPlaylistInput {
        IngestPlaylistInput(slug: "river", kind: .both)
    }

    /// One Xtream `both` playlist's lines, in the shapes a
    /// panel actually emits: http with a port, sign-in in
    /// the path, live .ts and extensionless, a pipe-header
    /// HLS channel, /movie/ .mkv, .ts and extensionless,
    /// /series/ .mp4, .ts and extensionless, tvg-id
    /// present and absent, tvg-name, logos, a comma inside
    /// a group label, #EXTVLCOPT headers.
    private var xtreamLines: [String] {
        let host = "http://panel.example:8080"
        let signIn = "invented-user/invented-pass"
        return [
            "#EXTM3U",
            "#EXTINF:-1 tvg-id=\"ABC.us\" tvg-name=\"ABC News\" tvg-logo=\"https://logo.example/abc.png\" group-title=\"USA | News\",ABC News (1080p)",
            "\(host)/live/\(signIn)/1001.ts",
            "#EXTINF:-1 group-title=\"Sports\",Sports One",
            "\(host)/live/\(signIn)/1002",
            "#EXTINF:-1 tvg-id=\"Pipe.us\" group-title=\"News\",Pipe Channel",
            "#EXTVLCOPT:http-user-agent=OptAgent/2.0",
            "https://cdn.example/news.m3u8|Referer=https://site.example/&User-Agent=Agent/1.0",
            "#EXTINF:-1 tvg-name=\"Big Film (2024)\" tvg-logo=\"https://logo.example/big.jpg\" group-title=\"Action, Adventure\",Big Film (2024)",
            "\(host)/movie/\(signIn)/2001.mkv",
            "#EXTINF:-1 group-title=\"Drama\",Quiet Film (2023)",
            "\(host)/movie/\(signIn)/2002",
            "#EXTINF:-1 group-title=\"Comedy\",Transport Film (2022)",
            "\(host)/movie/\(signIn)/2003.ts",
            "#EXTINF:-1 group-title=\"Adventure\",Great Show S01 E04",
            "\(host)/series/\(signIn)/3001.mp4",
            "#EXTINF:-1 group-title=\"Adventure\",Great Show S01 E05",
            "\(host)/series/\(signIn)/3002",
            "#EXTINF:-1 group-title=\"Drama\",Other Show S02E01",
            "\(host)/series/\(signIn)/3003.ts",
        ]
    }

    private func playlist(ending: String) -> String {
        xtreamLines.joined(separator: ending) + ending
    }

    @Test func crlfIsOneCharacterAndEqualsNeitherHalf() {
        // The fact the regression was built on, pinned so
        // nobody "simplifies" the splitter back.
        #expect("\r\n".count == 1)
        let crlf: Character = "\r\n"
        #expect(crlf != "\n")
        #expect(crlf != "\r")
    }

    @Test func crlfXtreamBothPlaylistParsesChannelsAndTitles() {
        // THE failing fixture: before the fix this was one
        // line, zero channels, zero titles, 9 markers.
        let text = playlist(ending: "\r\n")
        #expect(IngestProgressLogicV2.entryCount(in: text) == 9)

        let channels = ChannelParserV2.parse(
            text: text, input: both, liveOnly: true)
        #expect(channels.map(\.name) == ["ABC News", "Sports One", "Pipe Channel"])
        // No CR rides on any address, name or key.
        #expect(channels.allSatisfy { !$0.key.contains("\r") && !$0.name.contains("\r") })
        #expect(channels.first?.origins.first?.url
            == "http://panel.example:8080/live/invented-user/invented-pass/1001.ts")
        // Pipe headers still split off the address and win
        // over the #EXTVLCOPT ones (a3903818, not regressed).
        let pipe = channels.last?.origins.first
        #expect(pipe?.url == "https://cdn.example/news.m3u8")
        #expect(pipe?.referer == "https://site.example/")
        #expect(pipe?.userAgent == "Agent/1.0")

        let films = FilmParserV2.parse(
            text: text, input: both, excludeHls: true)
        #expect(films.map(\.title) == [
            "Big Film", "Quiet Film", "Transport Film",
            "Great Show S01 E04", "Great Show S01 E05", "Other Show S02E01",
        ])
        #expect(films.allSatisfy { film in
            film.sources.allSatisfy { !$0.url.contains("\r") }
        })
        // Kind precedence reads the panel's own structure:
        // /movie/ is Movies, /series/ is TV, whatever the
        // extension — extensionless and .ts included.
        let kinds = films.map {
            FilmKindV2.kind(title: $0.title, group: $0.group,
                            sourceURLs: $0.sources.map(\.url))
        }
        #expect(kinds == ["movies", "movies", "movies", "tv", "tv", "tv"])
        // Extensionless Xtream VOD routes to a player.
        #expect(films[1].sources.first?.engineRaw == "avPlayer")
        #expect(films[4].sources.first?.engineRaw == "avPlayer")
    }

    @Test func keysAreTheStoredShapesSoARefreshDiffsAsNoOp() {
        // The rewrite never changed a merge key; pinned
        // here against the CRLF fixture so a refresh over
        // Eric's stored 26,624 + 1.17M meets its own keys.
        let text = playlist(ending: "\r\n")
        let channels = ChannelParserV2.parse(
            text: text, input: both, liveOnly: true)
        #expect(channels.map(\.key) == ["river|ABC.us", "river|sports one", "river|Pipe.us"])
        let films = FilmParserV2.parse(
            text: text, input: both, excludeHls: true)
        #expect(films.first?.key == "vod|big film|2024")
        #expect(films[1].key == "vod|quiet film|2023")
    }

    @Test func everyLineEndingAndMixedEndingsAgree() {
        let crlf = playlist(ending: "\r\n")
        var mixed = ""
        for (index, line) in xtreamLines.enumerated() {
            mixed += line + (index % 3 == 0 ? "\r\n" : index % 3 == 1 ? "\n" : "\r")
        }
        for text in [playlist(ending: "\n"), playlist(ending: "\r"), mixed] {
            #expect(ChannelParserV2.parse(text: text, input: both, liveOnly: true).map(\.key)
                == ChannelParserV2.parse(text: crlf, input: both, liveOnly: true).map(\.key))
            #expect(FilmParserV2.parse(text: text, input: both, excludeHls: true).map(\.key)
                == FilmParserV2.parse(text: crlf, input: both, excludeHls: true).map(\.key))
        }
        // A byte-order mark on the first line is not content.
        #expect(ChannelParserV2.parse(
            text: "\u{FEFF}" + crlf, input: both, liveOnly: true).count == 3)
    }

    @Test func chunkBoundariesLoseNoEntryInCRLF() {
        // Entries sitting exactly on chunk cuts, both
        // parsers: the byte chunker and the line splitter
        // must agree about where entries are.
        let text = playlist(ending: "\r\n")
        var chunker = PlaylistChunkerV2(text: text, maxEntries: 2)
        var chunks: [String] = []
        while let chunk = chunker.next() { chunks.append(chunk) }
        #expect(chunks.map { IngestProgressLogicV2.entryCount(in: $0) }
            == [2, 2, 2, 2, 1])
        let channelKeys = chunks.flatMap {
            ChannelParserV2.parse(text: $0, input: both, liveOnly: true).map(\.key)
        }
        let filmKeys = chunks.flatMap {
            FilmParserV2.parse(text: $0, input: both, excludeHls: true).map(\.key)
        }
        #expect(Set(channelKeys).count == 3)
        #expect(Set(filmKeys).count == 6)
        #expect(channelKeys.count + filmKeys.count == 9)
    }

    @Test func largeCRLFPlaylistChunksAndParsesEveryEntry() {
        var lines = ["#EXTM3U"]
        for i in 0..<1_234 {
            lines.append("#EXTINF:-1 tvg-id=\"C\(i).us\" group-title=\"News\",Channel \(i)")
            lines.append("http://panel.example:8080/live/invented-user/invented-pass/\(i).ts")
        }
        let text = lines.joined(separator: "\r\n") + "\r\n"
        var chunker = PlaylistChunkerV2(text: text, maxEntries: 500)
        var parsed = 0
        while let chunk = chunker.next() {
            parsed += ChannelParserV2.parse(
                text: chunk, input: both, liveOnly: true).count
        }
        #expect(parsed == 1_234)
    }

    @Test func sampleShapesStillParse() {
        // Free-TV / Pluto shape: LF, tvg-id + logo + group,
        // HLS with a query string. Pure-VOD shape (the
        // Archive-style catalogue is JSON, but a vod
        // playlist's .mp4/.webm/extensionless entries ride
        // the same splitter).
        let live = IngestPlaylistInput(slug: "sample", kind: .live)
        let sample = "#EXTM3U\n"
            + "#EXTINF:-1 tvg-id=\"News.us\" tvg-logo=\"https://logo.example/n.png\" group-title=\"News\",Sample News\n"
            + "https://cdn.example/news/playlist.m3u8?sid=invented\n"
            + "#EXTGRP:Movies\n"
            + "#EXTINF:-1,Sample Movies\n"
            + "https://cdn.example/movies/playlist.m3u8\n"
        let channels = ChannelParserV2.parse(text: sample, input: live)
        #expect(channels.map(\.name) == ["Sample News", "Sample Movies"])
        #expect(channels.last?.categories == ["Movies"])

        let vod = IngestPlaylistInput(slug: "films", kind: .vod)
        let titles = "#EXTM3U\r\n"
            + "#EXTINF:5400 group-title=\"Feature Films\",Old Film (1939)\r\n"
            + "https://archive.example/download/old/old.mp4\r\n"
            + "#EXTINF:-1 group-title=\"Feature Films\",Web Film (2001)\r\n"
            + "https://archive.example/download/web/web.webm\r\n"
        #expect(FilmParserV2.parse(text: titles, input: vod).map(\.title)
            == ["Old Film", "Web Film"])
    }

    @Test func emptyParseDiagnosticsNameTheShape() {
        // Markers in the bytes, no line starting an entry:
        // today's bug, named. Counts only — no file content,
        // because address lines carry the sign-in.
        let unsplit = "#EXTM3U #EXTINF:-1,A http://panel.example/live/u/p/1.ts"
        let summary = IngestParseDiagnosticsV2.summary(text: unsplit, entryMarkers: 1)
        #expect(summary.contains("line splitting"))
        #expect(!summary.contains("panel.example"))

        let noAddresses = "#EXTM3U\r\n#EXTINF:-1,A\r\n#EXTINF:-1,B\r\n"
        #expect(IngestParseDiagnosticsV2.summary(text: noAddresses, entryMarkers: 2)
            .contains("no addresses"))

        let rejected = playlist(ending: "\r\n")
        #expect(IngestParseDiagnosticsV2.summary(text: rejected, entryMarkers: 9)
            .contains("were rejected"))
        #expect(IngestParseDiagnosticsV2.counts(in: rejected).entryLines == 9)
        #expect(IngestParseDiagnosticsV2.counts(in: rejected).addressLines == 9)
    }
}
