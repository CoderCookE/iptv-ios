// ArchiveSourceServiceTests.swift
//
// Milestone 6 of the rebuild (docs/REBUILD.md B.7): the
// Archive / API loader's rules, pinned without a network
// — the pure halves of v1's OnDemandSourceLoader port:
//
//   - pickIaFile: MP4 > M4V > WEBM > OGV; a full-quality
//     derivative beats a 512kb one and an original; then
//     longest, then largest; no playable file → nil;
//   - the publicdomain-or-unlicensed merge: dedupe by
//     identifier, most-downloaded first, capped;
//   - the parsed-film mapping: merge key from the shared
//     rule, genres from the group label, the one source
//     attached under the source's id;
//   - the NASA pick: ~medium > ~small > ~mobile > ~orig
//     > first MP4, http upgraded to https, non-MP4 out;
//   - refresh() behaviour that needs no network: an m3u
//     spec is a no-op (playlists load through the
//     runner), and a collection-less Archive spec fails
//     with the missing-field error AND stamps it on the
//     source row.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct ArchiveSourceServiceTests {

    private func iaFile(_ name: String, format: String = "", size: Any = 1000, length: Any = "100", source: String = "derivative") -> [String: Any] {
        ["name": name, "format": format, "size": size, "length": length, "source": source]
    }

    @Test func pickIaFilePrefersMp4Derivative() {
        let picked = ArchiveSourceService.pickIaFile([
            iaFile("movie.webm", length: "9000"),
            iaFile("movie_512kb.mp4", length: "9000"),
            iaFile("movie.mp4", length: "60", source: "original"),
            iaFile("movie.mp4", length: "60"),
        ])
        #expect(picked?.name == "movie.mp4")
        #expect(picked?.ext == "mp4")
        #expect(picked?.isOriginal == false)
    }

    @Test func pickIaFileFallsBackAndRejects() {
        let webm = ArchiveSourceService.pickIaFile([
            iaFile("notes.txt"),
            iaFile("movie.webm"),
        ])
        #expect(webm?.ext == "webm")
        let none = ArchiveSourceService.pickIaFile([iaFile("notes.txt"), iaFile("cover.jpg")])
        #expect(none == nil)
    }

    @Test func mergePDOrUnlicensedDedupesSortsAndCaps() {
        let pd = [
            IaSearchItemV2(identifier: "a", title: "A", year: 1950, downloads: 10),
            IaSearchItemV2(identifier: "b", title: "B", year: 1951, downloads: 90),
        ]
        let unlicensed = [
            IaSearchItemV2(identifier: "b", title: "B", year: 1951, downloads: 90),
            IaSearchItemV2(identifier: "c", title: "C", year: 1952, downloads: 50),
        ]
        let merged = ArchiveSourceService.mergePDOrUnlicensed(pd: pd, unlicensed: unlicensed, rows: 2)
        #expect(merged.map(\.identifier) == ["b", "c"])
    }

    @Test func parsedFilmMappingUsesSharedKeyAndGroupGenres() {
        let film = ArchiveSourceService.parsedFilm(
            title: "The Cartoon Hour", year: 1960,
            group: "Internet Archive · Cartoons & Animation",
            durationSec: 120, posterURL: "https://archive.org/services/img/x",
            source: ParsedFilmSourceV2(
                url: "https://archive.org/download/x/x.mp4", format: "mp4",
                sourceSlug: "ia-cartoons", posterURL: "https://archive.org/services/img/x",
                durationSec: 120, userAgent: "", referer: ""))
        #expect(film.key == FilmParserV2.mergeKey(title: "The Cartoon Hour", year: 1960))
        #expect(film.genres.contains("Animation"))
        #expect(film.sources.count == 1)
        #expect(film.sources.first?.sourceSlug == "ia-cartoons")
        #expect(film.sources.first?.engineRaw == "avPlayer")
    }

    @Test func pickNasaFileOrderAndUpgrade() {
        let picked = ArchiveSourceService.pickNasaFile([
            "http://images-assets.nasa.gov/video/x/x~orig.mp4",
            "http://images-assets.nasa.gov/video/x/x~small.mp4",
            "http://images-assets.nasa.gov/video/x/x~medium.mp4",
            "http://images-assets.nasa.gov/video/x/x.jpg",
        ])
        #expect(picked == "https://images-assets.nasa.gov/video/x/x~medium.mp4")
        #expect(ArchiveSourceService.pickNasaFile(["https://x.example/a.mov"]) == nil)
    }

    @Test func playableFormatRule() {
        #expect(ArchiveSourceService.playableIAFormat(["MPEG4"]) == true)
        #expect(ArchiveSourceService.playableIAFormat(["h.264 IA"]) == true)
        #expect(ArchiveSourceService.playableIAFormat(["WebM"]) == true)
        #expect(ArchiveSourceService.playableIAFormat(["Text PDF"]) == false)
        #expect(ArchiveSourceService.playableIAFormat(nil) == false)
    }

    /// An m3u spec is not this service's to load: refresh
    /// returns zero, touches nothing, stamps nothing.
    @Test func refreshM3uSpecIsNoOp() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = ArchiveSourceService(container: container)
        let spec = ArchiveSourceSpecV2(id: "vod-panel", type: .m3u, name: "Panel")
        let result = try await service.refresh(spec: spec)
        #expect(result.resolvedCount == 0)
        #expect(result.ranOnMainThread == false)
    }

    /// A collection-less Archive spec fails before any
    /// network work, and the failure lands on the source
    /// row — the row's subtitle is how Settings says why
    /// a source has no titles.
    @Test func refreshMissingCollectionStampsError() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(OnDemandSourceV2(id: "ia-broken", type: .archive_collection, name: "Broken"))
        try context.save()

        let service = ArchiveSourceService(container: container)
        let spec = ArchiveSourceSpecV2(id: "ia-broken", type: .archive_collection, name: "Broken")
        await #expect(throws: OnDemandSourceError.self) {
            try await service.refresh(spec: spec)
        }
        let row = try context.fetch(FetchDescriptor<OnDemandSourceV2>()).first
        #expect(row?.lastFetchError != nil)
        #expect(row?.lastFetchedAt == nil)
    }
}
