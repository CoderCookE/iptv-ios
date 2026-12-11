// IngestTraceFixTests.swift
//
// M11e, Eric's Dec 10 Riverman Instruments trace
// (14:33 EST, the build before the scale fix — the
// symbols say so: the old prepare's origins predicate
// at IngestService.swift line 195). What it proved,
// beyond the prepare the scale fix already replaced:
//
//   - MAIN thread, 90.2 s severe hang, 100% of main:
//     ChannelParserV2.parseThrowing, after 6.2 s in
//     PlaylistChunkerV2.next(). Under the targets'
//     default MainActor isolation the unannotated
//     parsing types were MainActor-isolated, so the
//     IngestService actor hopped to main for every
//     chunk and the first chunk never committed —
//     "0 of 1,215,434 entries". The executor probes
//     recorded at the actor's entry and in the
//     sessions, never inside a parse, so they passed.
//   - The parse itself, in Debug: bridged NSString
//     lines (characterAtIndex leaves), Character-
//     generic chunking, and URL parsing three times
//     per entry (isFilm 28.6 s of the 90).
//   - DedupeService.perform, 140 s of background CPU
//     for the whole recording, never out of its scan:
//     sorted by key in 5,000-row offset pages, the
//     store re-sorted the catalog per page.
//
// These pin the fixes' behaviour: the probe inside
// the parse, byte chunking at real entry boundaries
// (CRLF, CR-only, #EXTGRP, a marker inside a name),
// and classification without URL parsing answering
// what URL.path / pathExtension answered.

import Foundation
import Testing
@testable import iptv_ios

struct IngestTraceFixTests {

    private var live: IngestPlaylistInput {
        IngestPlaylistInput(slug: "s", kind: .live)
    }

    @Test func parseProbeRecordsTheThreadItRanOn() async throws {
        // The regression the old probes could not see: a
        // parse requested off main must RUN off main. If
        // the parsing types ever lose `nonisolated`, the
        // default MainActor isolation hops this detached
        // task to main and the probe says so.
        let ranOnMain = await Task.detached { () -> Bool? in
            let probe = ExecutorProbe()
            _ = try? ChannelParserV2.parseThrowing(
                text: "#EXTM3U\n#EXTINF:-1,A\nhttps://e.example/a.m3u8\n",
                input: IngestPlaylistInput(slug: "s", kind: .live),
                probe: probe)
            return probe.lastRunOnMainThread
        }.value
        #expect(ranOnMain == false)
    }

    @Test func chunkerHandlesCRLFAndCROnly() {
        for ending in ["\r\n", "\r", "\n"] {
            let text = ["#EXTM3U",
                        "#EXTINF:-1 tvg-id=\"A\",A", "https://e.example/a.m3u8",
                        "#EXTINF:-1 tvg-id=\"B\",B", "https://e.example/b.m3u8",
                        "#EXTINF:-1 tvg-id=\"C\",C", "https://e.example/c.m3u8"]
                .joined(separator: ending) + ending
            var chunker = PlaylistChunkerV2(text: text, maxEntries: 2)
            var chunks: [String] = []
            while let chunk = chunker.next() { chunks.append(chunk) }
            #expect(chunks.count == 2)
            let parsed = chunks.flatMap {
                ChannelParserV2.parse(text: $0, input: live)
            }
            #expect(parsed.map(\.name) == ["A", "B", "C"])
        }
    }

    @Test func chunkerMarkerInsideANameIsNotAnEntry() {
        let text = """
        #EXTM3U
        #EXTINF:-1,Weird #EXTINF: name
        https://e.example/a.m3u8
        #EXTINF:-1,B
        https://e.example/b.m3u8
        """
        var chunker = PlaylistChunkerV2(text: text, maxEntries: 1)
        var chunks: [String] = []
        while let chunk = chunker.next() { chunks.append(chunk) }
        #expect(chunks.count == 2)
        #expect(ChannelParserV2.parse(text: chunks[0], input: live).count == 1)
    }

    @Test func chunkerGroupTravelsWithItsEntry() {
        let text = """
        #EXTM3U
        #EXTINF:-1,A
        https://e.example/a.m3u8
        #EXTGRP:News
        #EXTINF:-1,B
        https://e.example/b.m3u8
        """
        var chunker = PlaylistChunkerV2(text: text, maxEntries: 1)
        let first = chunker.next() ?? ""
        let second = chunker.next() ?? ""
        #expect(!first.contains("#EXTGRP"))
        #expect(second.contains("#EXTGRP:News"))
        #expect(ChannelParserV2.parse(text: second, input: live)
            .first?.categories == ["News"])
    }

    @Test func chunkerCountsEveryEntryExactlyOnce() {
        var text = "#EXTM3U\n"
        for i in 0..<1_234 {
            text += "#EXTINF:-1 tvg-id=\"C\(i)\",Channel \(i)\nhttps://e.example/\(i).m3u8\n"
        }
        var chunker = PlaylistChunkerV2(text: text, maxEntries: 500)
        var sizes: [Int] = []
        while let chunk = chunker.next() {
            sizes.append(IngestProgressLogicV2.entryCount(in: chunk))
        }
        #expect(sizes == [500, 500, 234])
    }

    @Test func classificationWithoutURLParsing() {
        // A host named like a path component is not one.
        #expect(!EntryClassifierV2.isXtreamMovie(
            urlString: "https://movie.example/live/1.ts"))
        #expect(!EntryClassifierV2.isXtreamMovie(
            urlString: "https://movie/1.ts"))
        // Query and fragment are not path.
        #expect(!EntryClassifierV2.isXtreamMovie(
            urlString: "https://h.example/live/1.ts?next=/movie/2"))
        #expect(EntryClassifierV2.isXtreamMovie(
            urlString: "https://h.example/MOVIE/u/p/1"))
        #expect(EntryClassifierV2.isXtreamSeries(
            urlString: "http://h.example:8080/series/u/p/1.mp4?x=1"))
        #expect(FilmFormatV2.format(
            of: "https://h.example/a/b.MKV?token=abc#frag") == "mkv")
        #expect(FilmFormatV2.format(of: "https://h.example/a.b/c") == "other")
        #expect(FilmFormatV2.format(of: "https://h.example/a/c.") == "other")
        #expect(FilmFormatV2.format(of: "https://h.example/a/c.m3u8") == "m3u8")
        #expect(!EntryClassifierV2.isFilm(
            urlString: "https://h.example/live/1.m3u8"))
        #expect(EntryClassifierV2.isFilm(
            urlString: "https://h.example/vod/1.mp4"))
    }

    @Test func nativeLinesTrimAndKeepContent() {
        var lines: [String] = []
        IngestTextV2.enumerateLines("  #EXTINF:-1,A \r\n\thttps://e.example/a.m3u8\r\n") { line, _ in
            lines.append(line)
        }
        #expect(lines == ["#EXTINF:-1,A", "https://e.example/a.m3u8", ""])
    }
}
