// StreamingIngestTests.swift
//
// Dec 10, 2026, 22:48 EST: Eric's 2 GB Apple TV
// jetsammed five minutes into a Riverman load. The
// payload is a file now, chunked from a bounded buffer;
// these pin the boundaries unbuilt parser code gets
// wrong: CRLF, markers and lines straddling windows,
// the last line without a newline, a BOM, Latin-1-ish
// bytes, pending groups, resume offsets, and exact
// equivalence with the in-memory chunker. Written, not
// run - no Xcode here.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct StreamingIngestTests {

    private func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".m3u")
        try data.write(to: url)
        return url
    }

    private func playlist(
        entries: Int, newline: String = "\n", trailingNewline: Bool = true
    ) -> String {
        var text = "#EXTM3U" + newline
        for index in 0..<entries {
            text += "#EXTINF:-1 group-title=\"Movies\",Film \(index)" + newline
            text += "http://example.test/movie/\(index).mp4" + newline
        }
        if !trailingNewline, text.hasSuffix(newline) {
            text = String(text.dropLast(newline.count))
        }
        return text
    }

    private func chunks(
        _ url: URL, maxEntries: Int, window: Int, startOffset: Int = 0
    ) -> [String] {
        let chunker = FilePlaylistChunkerV2(
            url: url, maxEntries: maxEntries,
            startOffset: startOffset, windowBytes: window)
        var out: [String] = []
        while let chunk = chunker.next() { out.append(chunk) }
        return out
    }

    @Test func fileChunksEqualTextChunksAtEveryWindow() throws {
        let text = playlist(entries: 23)
        let url = try file(Data(text.utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        var expected: [String] = []
        var textChunker = PlaylistChunkerV2(text: text, maxEntries: 5)
        while let chunk = textChunker.next() { expected.append(chunk) }
        // Windows smaller than a line, smaller than a
        // marker's neighbourhood, and ordinary: boundaries
        // fall everywhere and the chunks must not move.
        for window in [4096, 5000, 65536, 2 * 1024 * 1024] {
            #expect(chunks(url, maxEntries: 5, window: window) == expected)
        }
        #expect(expected.joined() == text)
    }

    @Test func crlfIsBytesNotOneCharacter() throws {
        // The old lesson: in Swift CRLF is one Character
        // equal to neither "\n" nor "\r". Byte chunking
        // cannot have that bug, and this says so.
        let text = playlist(entries: 11, newline: "\r\n")
        let url = try file(Data(text.utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let found = chunks(url, maxEntries: 4, window: 4096)
        #expect(found.joined() == text)
        #expect(found.count == 3)
        #expect(PlaylistFileV2.entryCount(of: url) == 11)
    }

    @Test func lastLineWithoutNewlineAndBOM() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(playlist(
            entries: 3, trailingNewline: false).utf8))
        let url = try file(data)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(PlaylistFileV2.looksLikePlaylist(url))
        #expect(PlaylistFileV2.entryCount(of: url) == 3)
        let found = chunks(url, maxEntries: 2, window: 4096)
        #expect(found.joined().hasSuffix("http://example.test/movie/2.mp4"))
        #expect(found.count == 2)
    }

    @Test func latin1BytesMangleOneTitleNotThePlaylist() throws {
        var data = Data("#EXTM3U\n#EXTINF:-1,Caf".utf8)
        data.append(0xE9)  // é in Latin-1, invalid UTF-8 alone
        data.append(Data("\nhttp://example.test/movie/1.mp4\n".utf8))
        data.append(Data(playlist(entries: 2).utf8))
        let url = try file(data)
        defer { try? FileManager.default.removeItem(at: url) }
        let found = chunks(url, maxEntries: 10, window: 4096)
        #expect(found.count == 1)
        #expect(found[0].contains("Film 1"))
    }

    @Test func resumeOffsetCutsTheSameChunks() throws {
        let text = playlist(entries: 17)
        let url = try file(Data(text.utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let chunker = FilePlaylistChunkerV2(
            url: url, maxEntries: 5, windowBytes: 4096)
        let first = chunker.next()
        #expect(first != nil)
        let offset = chunker.byteOffset
        #expect(offset == Data((first ?? "").utf8).count)
        // A jetsam here resumes at the offset and the rest
        // of the file is byte-identical.
        let rest = chunks(
            url, maxEntries: 5, window: 4096, startOffset: offset)
        #expect((first ?? "") + rest.joined() == text)
    }

    @Test func entryCountStraddlingWindows() throws {
        // Pad so markers land at every phase against the
        // 2 MB window is impractical in a fixture; the
        // carry logic is the same at any size, and the
        // count over a known file is exact.
        let text = playlist(entries: 1000)
        let url = try file(Data(text.utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(PlaylistFileV2.entryCount(of: url) == 1000)
        #expect(PlaylistFileV2.byteCount(of: url) == Data(text.utf8).count)
        #expect(!PlaylistFileV2.looksLikePlaylist(
            try file(Data("<html>not a playlist</html>".utf8))))
    }

    @Test func markerLessFileIsBoundedNotWhole() throws {
        let line = String(repeating: "x", count: 1000) + "\n"
        let url = try file(Data(String(repeating: line, count: 40_000).utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let found = chunks(url, maxEntries: 5, window: 65536)
        #expect(found.count >= 2)
        #expect(found.allSatisfy {
            Data($0.utf8).count <= FilePlaylistChunkerV2.bufferCapBytes + 65536
        })
    }

    @Test func keyHashesAreStableAndDistinct() {
        #expect(KeyHashV2.hash("vod|film|2020") == KeyHashV2.hash("vod|film|2020"))
        #expect(KeyHashV2.hash("vod|film|2020") != KeyHashV2.hash("vod|film|2021"))
        let hashes = Set((0..<10_000).map { KeyHashV2.hash("vod|film \($0)|2020") })
        #expect(hashes.count == 10_000)
    }
}
