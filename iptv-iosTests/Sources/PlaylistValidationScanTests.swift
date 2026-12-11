// PlaylistValidationScanTests.swift
//
// Dec 11, 2026 (Eric: "The AppleTv app freezes when
// you add new source"): validation's whole-file,
// main-actor String scan became a chunked byte state
// machine. These pin that the machine answers exactly
// what the old scan answered - #EXTM3U anywhere,
// #EXTINF only at a line start - whatever size the
// chunks arrive in, markers split across chunks
// included.

import Foundation
import Testing
@testable import iptv_ios

struct PlaylistValidationScanTests {

    private func scan(_ text: String, chunkBytes: Int) -> PlaylistValidationScanV2 {
        var scan = PlaylistValidationScanV2()
        let data = Data(text.utf8)
        var start = 0
        while start < data.count {
            let end = min(start + chunkBytes, data.count)
            scan.consume(data.subdata(in: start..<end))
            start = end
        }
        return scan
    }

    @Test func countsEntriesAtEveryChunkSize() {
        let playlist = """
        #EXTM3U
        #EXTINF:-1 tvg-id="a",Alpha
        https://example.com/a.m3u8
        #EXTINF:-1 tvg-id="b",Beta
        https://example.com/b.m3u8
        #EXTINF:-1,Gamma
        https://example.com/c.m3u8
        """
        // One byte at a time is the boundary case whole:
        // every marker is split across chunks.
        for size in [1, 2, 3, 7, 64, 4096] {
            let result = scan(playlist, chunkBytes: size)
            #expect(result.sawHeader)
            #expect(result.entries == 3)
        }
    }

    @Test func onlyLineStartsCountAsEntries() {
        // The old scan split on newlines and asked
        // hasPrefix: a marker mid-line or indented was
        // never an entry, and still is not.
        let text = "#EXTM3U\nname #EXTINF:-1 not an entry\n  #EXTINF:-1 indented\n#EXTINF:-1,Real\nhttps://example.com/x.m3u8\n"
        let result = scan(text, chunkBytes: 5)
        #expect(result.sawHeader)
        #expect(result.entries == 1)
    }

    @Test func crlfAndNoFinalNewline() {
        let text = "#EXTM3U\r\n#EXTINF:-1,Alpha\r\nhttps://example.com/a.m3u8\r\n#EXTINF:-1,Beta"
        let result = scan(text, chunkBytes: 4)
        #expect(result.sawHeader)
        #expect(result.entries == 2)
    }

    @Test func notAPlaylistAndEmptyPlaylist() {
        let html = scan("<html><body>login</body></html>", chunkBytes: 3)
        #expect(!html.sawHeader)
        #expect(html.entries == 0)
        let empty = scan("#EXTM3U\n", chunkBytes: 2)
        #expect(empty.sawHeader)
        #expect(empty.entries == 0)
    }

    @Test func nearMissMarkersDoNotMatch() {
        // A mismatch restarts cleanly: "#EXTM3" then a
        // fresh marker still finds the real one.
        let text = "#EXTM3#EXTM3U\n#EXTIN\n#EXTINF:-1,Real\n"
        let result = scan(text, chunkBytes: 1)
        #expect(result.sawHeader)
        #expect(result.entries == 1)
    }
}
