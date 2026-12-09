// DiffSessionTests.swift
//
// Tests for the refresh diff sessions (PlaylistRefreshDiff):
// a refresh with added / renamed / removed entries must report
// the same added / updated / removed counts as before the
// projection fields existed, and the stored projection must be
// correct after both insert and update. In-memory SwiftData
// containers; the tests are @MainActor (mirroring the caller),
// the sessions are background actors — each result also
// asserts the session's work never touched the main thread
// (the executor probe in DiffResult).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@MainActor
struct DiffSessionTests {

    // MARK: - Channels

    private func parsedChannel(
        key: String, name: String, categories: [String], streamURL: String
    ) -> M3UParser.ParsedChannel {
        M3UParser.ParsedChannel(
            key: key, name: name, rawName: name, tvgId: key,
            logoURL: "", categories: categories, country: "us",
            quality: "", streamURL: streamURL, referer: "", userAgent: "",
            origins: [StreamOrigin(url: streamURL)],
            originsJSON: StreamOriginCoding.encode([StreamOrigin(url: streamURL)])
        )
    }

    @Test func channelSessionCountsAndProjection() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: GuideChannel.self, configurations: config)
        let context = ModelContext(container)
        let report: PlaylistRefreshDiff.ProgressReport = { _, _, _ in }

        // First load: two added.
        let first = PlaylistRefreshDiff.ChannelDiffSession(slug: "p1", container: container, report: report)
        await first.prepare()
        try await first.applyChunk([
            parsedChannel(key: "a", name: "Alpha", categories: ["News"], streamURL: "https://x/a"),
            parsedChannel(key: "b", name: "Beta", categories: ["Sports"], streamURL: "https://x/b"),
        ], total: 2)
        let firstResult = try await first.finish()
        #expect(firstResult.added == 2)
        #expect(firstResult.updated == 0)
        #expect(firstResult.removed == 0)
        #expect(!firstResult.wasIncremental)
        #expect(firstResult.ranOnMainThread == false)

        // Projection correct after insert.
        let storedA = try context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.key == "a" })).first
        #expect(storedA?.isPlayable == true)
        #expect(storedA?.categoryKeys == ";News;")
        #expect(storedA?.nameSearch == "alpha")

        // Second refresh: Alpha renamed (updated), Beta gone
        // (removed), Gamma new (added).
        let second = PlaylistRefreshDiff.ChannelDiffSession(slug: "p1", container: container, report: report)
        await second.prepare()
        try await second.applyChunk([
            parsedChannel(key: "a", name: "Alpha HD", categories: ["News"], streamURL: "https://x/a"),
            parsedChannel(key: "c", name: "Gamma", categories: ["Movies"], streamURL: "https://x/c"),
        ], total: 2)
        let secondResult = try await second.finish()
        #expect(secondResult.added == 1)
        #expect(secondResult.updated == 1)
        #expect(secondResult.removed == 1)
        #expect(secondResult.wasIncremental)
        #expect(secondResult.ranOnMainThread == false)

        // Projection correct after update.
        let updatedA = try context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.key == "a" })).first
        #expect(updatedA?.nameSearch == "alpha hd")
        #expect(try context.fetchCount(FetchDescriptor<GuideChannel>()) == 2)
    }

    // MARK: - Films

    private func parsedFilm(
        key: String, title: String, format: String, genres: [String]
    ) -> VodParser.ParsedFilm {
        let url = "https://x/\(key).\(format)"
        let src = VodFilmSource(url: url, format: format, playlistSlug: "p1")
        return VodParser.ParsedFilm(
            key: key, title: title, year: 2000, group: "Movies",
            genres: genres, durationSec: 0, posterURL: "",
            fileURL: url, userAgent: "", referer: "", format: format,
            sources: [src], sourcesJSON: VodFilmCoding.encode([src])
        )
    }

    @Test func filmSessionCountsAndProjection() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: VodFilm.self, configurations: config)
        let context = ModelContext(container)
        let report: PlaylistRefreshDiff.ProgressReport = { _, _, _ in }

        let first = PlaylistRefreshDiff.FilmDiffSession(slug: "p1", container: container, report: report)
        await first.prepare()
        try await first.applyChunk([
            parsedFilm(key: "f1", title: "First Film", format: "mp4", genres: ["Drama"]),
        ], total: 1)
        let firstResult = try await first.finish()
        #expect(firstResult.added == 1)
        #expect(!firstResult.wasIncremental)
        #expect(firstResult.ranOnMainThread == false)

        let stored = try context.fetch(FetchDescriptor<VodFilm>()).first
        #expect(stored?.isPlayableStored == true)
        #expect(stored?.isWebmOnlyStored == false)
        #expect(stored?.genreKeys == ";Drama;")
        #expect(stored?.nameSearch == "first film")

        // Same film, source swapped mp4 -> webm: updated, and
        // the projection follows the new source.
        let second = PlaylistRefreshDiff.FilmDiffSession(slug: "p1", container: container, report: report)
        await second.prepare()
        try await second.applyChunk([
            parsedFilm(key: "f1", title: "First Film", format: "webm", genres: ["Drama"]),
        ], total: 1)
        let secondResult = try await second.finish()
        #expect(secondResult.updated == 1)
        #expect(secondResult.removed == 0)
        #expect(secondResult.ranOnMainThread == false)

        let updated = try context.fetch(FetchDescriptor<VodFilm>()).first
        #expect(updated?.isWebmOnlyStored == true)
    }
}
