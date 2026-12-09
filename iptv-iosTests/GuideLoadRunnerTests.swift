// GuideLoadRunnerTests.swift
//
// Milestone 4 of the rebuild (docs/REBUILD.md B.7): the
// Guide's load coordination, driven end-to-end with a
// stub fetcher (no network in the test target) over an
// in-memory v2 store and the real M2 IngestService:
//   - the missing load fetches ONLY never-loaded
//     playlists, stamps their rows, lands their channels,
//     and clears the load centre when it ends;
//   - a failed load stamps the error on the row, leaves
//     lastFetchedAt alone (a failed refresh must not make
//     a source look loaded, nor a loaded one look
//     never-loaded), and mirrors the message in loadError;
//   - a full refresh reports the ingest summary lines,
//     and a second identical refresh reports the
//     incremental "0 added, 0 updated, 0 removed";
//   - a second start while a missing load runs does not
//     fetch twice (the single-flight guard).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct GuideLoadRunnerTests {

    private enum StubError: LocalizedError {
        case boom
        var errorDescription: String? { "boom went the stub" }
    }

    /// The fetcher stub: records the slugs it was asked
    /// for, answers from a per-slug script, and can hold
    /// a fetch open so a second start overlaps it.
    @MainActor
    private final class StubFetcher {
        var textBySlug: [String: String] = [:]
        var errorBySlug: [String: Error] = [:]
        var delayNanoseconds: UInt64 = 0
        private(set) var fetchedSlugs: [String] = []

        func fetch(_ playlist: PlaylistV2) async throws -> String {
            fetchedSlugs.append(playlist.slug)
            if delayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            }
            if let error = errorBySlug[playlist.slug] { throw error }
            return textBySlug[playlist.slug] ?? "#EXTM3U\n"
        }
    }

    private static let twoChannelText = """
        #EXTM3U
        #EXTINF:-1 tvg-id="alpha.us" group-title="News",Alpha News
        https://example.com/alpha.m3u8
        #EXTINF:-1 tvg-id="beta" group-title="Sports",Beta Sports
        https://example.com/beta.m3u8
        """

    private func makeStore() throws -> (ModelContainer, ModelContext) {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        return (container, ModelContext(container))
    }

    private func insertPlaylist(
        _ context: ModelContext, slug: String, name: String,
        fetchedAt: Date? = nil
    ) -> PlaylistV2 {
        let playlist = PlaylistV2(
            slug: slug, name: name,
            url: "https://example.com/\(slug).m3u", kind: .live)
        playlist.lastFetchedAt = fetchedAt
        context.insert(playlist)
        return playlist
    }

    private func storedPlaylist(
        _ container: ModelContainer, slug: String
    ) throws -> PlaylistV2? {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })).first
    }

    private func channelCount(
        _ container: ModelContainer, slug: String
    ) throws -> Int {
        let context = ModelContext(container)
        return try context.fetchCount(FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.playlistSlug == slug }))
    }

    @Test func missingLoadFetchesOnlyNeverLoadedPlaylists() async throws {
        let (container, context) = try makeStore()
        let missing = insertPlaylist(context, slug: "alpha", name: "Alpha")
        let loaded = insertPlaylist(
            context, slug: "beta", name: "Beta", fetchedAt: Date())
        try context.save()

        let stub = StubFetcher()
        stub.textBySlug["alpha"] = Self.twoChannelText
        let center = GuideLoadCenter()
        let runner = GuideLoadRunner(
            container: container, center: center, fetchText: stub.fetch)
        var finishedCount = 0
        runner.onLoadsFinished = { finishedCount += 1 }

        runner.startLoad(for: [missing, loaded], guideIsEmpty: true)
        await runner.waitForCurrentJob()

        // Only the never-loaded playlist was fetched; its
        // channels landed and its row is stamped.
        #expect(stub.fetchedSlugs == ["alpha"])
        #expect(try channelCount(container, slug: "alpha") == 2)
        let stored = try storedPlaylist(container, slug: "alpha")
        #expect(stored?.lastFetchedAt != nil)
        #expect(stored?.lastFetchError == nil)
        // The loaded playlist was left exactly alone.
        #expect(try channelCount(container, slug: "beta") == 0)
        // The centre was reported into and then cleared;
        // the runner is back at rest.
        #expect(center.progress(for: "alpha") == nil)
        #expect(!runner.isLoading)
        #expect(!runner.isLoadingMissing)
        #expect(runner.loadError == nil)
        #expect(finishedCount == 1)
    }

    @Test func failedLoadStampsErrorAndLeavesFetchedAtAlone() async throws {
        let (container, context) = try makeStore()
        let failing = insertPlaylist(context, slug: "gamma", name: "Gamma")
        try context.save()

        let stub = StubFetcher()
        stub.errorBySlug["gamma"] = StubError.boom
        let center = GuideLoadCenter()
        let runner = GuideLoadRunner(
            container: container, center: center, fetchText: stub.fetch)

        runner.startLoad(for: [failing], guideIsEmpty: true)
        await runner.waitForCurrentJob()

        let stored = try storedPlaylist(container, slug: "gamma")
        #expect(stored?.lastFetchedAt == nil)
        #expect(stored?.lastFetchError == "boom went the stub")
        #expect(runner.loadError == "boom went the stub")
        #expect(center.progress(for: "gamma") == nil)
        #expect(!runner.isLoadingMissing)
    }

    @Test func refreshAllReportsIngestSummaries() async throws {
        let (container, context) = try makeStore()
        let alpha = insertPlaylist(context, slug: "alpha", name: "Alpha")
        try context.save()

        let stub = StubFetcher()
        stub.textBySlug["alpha"] = Self.twoChannelText
        let runner = GuideLoadRunner(
            container: container, center: GuideLoadCenter(),
            fetchText: stub.fetch)

        runner.refreshAll(targets: [alpha])
        await runner.waitForCurrentJob()
        #expect(runner.refreshMessage == "Alpha: 2 loaded")

        // The same text again: an incremental refresh
        // that changed nothing still says so.
        runner.refreshAll(targets: [alpha])
        await runner.waitForCurrentJob()
        #expect(runner.refreshMessage
            == "Alpha: 0 added, 0 updated, 0 removed")
        #expect(runner.loadError == nil)
    }

    @Test func secondStartWhileRunningDoesNotFetchTwice() async throws {
        let (container, context) = try makeStore()
        let alpha = insertPlaylist(context, slug: "alpha", name: "Alpha")
        try context.save()

        let stub = StubFetcher()
        stub.textBySlug["alpha"] = Self.twoChannelText
        stub.delayNanoseconds = 100_000_000
        let runner = GuideLoadRunner(
            container: container, center: GuideLoadCenter(),
            fetchText: stub.fetch)

        runner.startLoad(for: [alpha], guideIsEmpty: true)
        runner.startLoad(for: [alpha], guideIsEmpty: true)
        await runner.waitForCurrentJob()

        #expect(stub.fetchedSlugs == ["alpha"])
        #expect(try storedPlaylist(container, slug: "alpha")?.lastFetchedAt != nil)
    }
}
