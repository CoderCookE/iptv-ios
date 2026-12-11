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

    static let twoChannelText = """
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

// MARK: - The guide phase (M8c)

/// The runner's guide phase, driven by a stub channel
/// fetcher and a stub EPG fetcher (no network): after
/// the channel phase, the guide of a never-loaded source
/// is ingested (programmes stored, coverage marked, the
/// row stamped by the service); a guidePending source
/// resolves WITHOUT a channel refetch; a full refresh
/// forces a re-ingest and prunes stale programmes once;
/// a guide failure lands on the playlist row and leaves
/// the channels — and the runner's loadError — alone.
@Suite(.serialized)
@MainActor
struct GuideLoadRunnerGuidePhaseTests {

    private enum StubError: LocalizedError {
        case boom
        var errorDescription: String? { "boom went the stub" }
    }

    /// The EPG fetcher stub: an actor, so the @Sendable
    /// fetcher closure can record through it.
    private actor EpgStub {
        var data: Data
        var error: Error?
        private(set) var requestedURLs: [String] = []

        init(data: Data) { self.data = data }

        func setError(_ error: Error?) { self.error = error }

        func fetch(_ urlString: String, authorization: String?) async throws -> Data {
            requestedURLs.append(urlString)
            if let error { throw error }
            return data
        }
    }

    @MainActor
    private final class ChannelStub {
        private(set) var fetchedSlugs: [String] = []

        func fetch(_ playlist: PlaylistV2) async throws -> String {
            fetchedSlugs.append(playlist.slug)
            return GuideLoadRunnerTests.twoChannelText
        }
    }

    private static let epgURL = "https://guides.example/alpha.xml"

    /// XMLTV covering alpha.us with one programme
    /// straddling now — inside the parser's useful
    /// window at any run time.
    private func xmltv(now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss ' +0000'"
        let start = formatter.string(from: now.addingTimeInterval(-30 * 60))
        let end = formatter.string(from: now.addingTimeInterval(30 * 60))
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <tv>
            <channel id="alpha.us"><display-name>Alpha News</display-name></channel>
            <programme start="\(start)" stop="\(end)" channel="alpha.us"><title>Alpha Live</title><desc>Live from Alpha.</desc></programme>
            </tv>
            """
    }

    private func makeStore() throws -> (ModelContainer, ModelContext) {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        return (container, ModelContext(container))
    }

    private func insertPlaylist(
        _ context: ModelContext, slug: String,
        fetchedAt: Date? = nil, guideFetchedAt: Date? = nil
    ) -> PlaylistV2 {
        let playlist = PlaylistV2(
            slug: slug, name: "Alpha",
            url: "https://example.com/\(slug).m3u", kind: .live,
            epgURL: Self.epgURL)
        playlist.lastFetchedAt = fetchedAt
        playlist.epgLastFetchedAt = guideFetchedAt
        context.insert(playlist)
        return playlist
    }

    private func insertChannel(
        _ context: ModelContext, key: String, slug: String, tvgId: String
    ) {
        context.insert(ChannelV2(
            key: key, playlistSlug: slug, name: key, tvgId: tvgId,
            primaryStreamURL: "https://example.com/\(key).m3u8",
            tvgKey: IngestProjection.tvgKey(tvgId: tvgId)))
    }

    private func storedPlaylist(
        _ container: ModelContainer, slug: String
    ) throws -> PlaylistV2? {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })).first
    }

    private func coverageByTvgKey(_ container: ModelContainer) throws -> [String: Bool] {
        let context = ModelContext(container)
        let channels = try context.fetch(FetchDescriptor<ChannelV2>())
        return Dictionary(uniqueKeysWithValues: channels.map { ($0.tvgKey, $0.hasGuideData) })
    }

    private func storedProgrammes(_ container: ModelContainer) throws -> [ProgrammeV2] {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<ProgrammeV2>(
            sortBy: [SortDescriptor(\.start)]))
    }

    @Test func missingLoadRunsGuidePhaseAfterChannels() async throws {
        let (container, context) = try makeStore()
        let alpha = insertPlaylist(context, slug: "alpha")
        try context.save()

        let channelStub = ChannelStub()
        let epgStub = EpgStub(data: Data(xmltv(now: Date()).utf8))
        let center = GuideLoadCenter()
        let runner = GuideLoadRunner(
            container: container, center: center,
            fetchText: channelStub.fetch,
            epgFetchData: { url, authorization, _ in
                try await epgStub.fetch(url, authorization: authorization)
            })

        runner.startLoad(for: [alpha], guideIsEmpty: true)
        await runner.waitForCurrentJob()

        // The guide was fetched once, after the channels
        // landed (the programme could only be stored
        // against the channel the channel phase ingested).
        #expect(channelStub.fetchedSlugs == ["alpha"])
        let requested = await epgStub.requestedURLs
        #expect(requested == [Self.epgURL])
        let programmes = try storedProgrammes(container)
        #expect(programmes.count == 1)
        #expect(programmes.first?.title == "Alpha Live")
        let coverage = try coverageByTvgKey(container)
        #expect(coverage["alpha.us"] == true)
        #expect(coverage["beta"] == false)
        // The service stamped the row itself.
        let stored = try storedPlaylist(container, slug: "alpha")
        #expect(stored?.epgLastFetchedAt != nil)
        #expect(stored?.epgLastFetchError == nil)
        #expect(center.progress(for: "alpha") == nil)
    }

    @Test func guidePendingSourceResolvesWithoutChannelRefetch() async throws {
        let (container, context) = try makeStore()
        let alpha = insertPlaylist(
            context, slug: "alpha", fetchedAt: Date())
        insertChannel(context, key: "alpha|alpha.us", slug: "alpha", tvgId: "alpha.us")
        insertChannel(context, key: "alpha|beta", slug: "alpha", tvgId: "beta")
        try context.save()

        let channelStub = ChannelStub()
        let epgStub = EpgStub(data: Data(xmltv(now: Date()).utf8))
        let runner = GuideLoadRunner(
            container: container, center: GuideLoadCenter(),
            fetchText: channelStub.fetch,
            epgFetchData: { url, authorization, _ in
                try await epgStub.fetch(url, authorization: authorization)
            })

        runner.startLoad(for: [alpha], guideIsEmpty: false)
        await runner.waitForCurrentJob()

        // No channel refetch — the guide phase alone ran.
        #expect(channelStub.fetchedSlugs.isEmpty)
        #expect(try storedProgrammes(container).count == 1)
        #expect(try storedPlaylist(container, slug: "alpha")?.epgLastFetchedAt != nil)
    }

    @Test func refreshAllForcesGuideReingestAndPrunesOnce() async throws {
        let now = Date()
        let (container, context) = try makeStore()
        let alpha = insertPlaylist(
            context, slug: "alpha", fetchedAt: now,
            guideFetchedAt: now.addingTimeInterval(-3600))
        insertChannel(context, key: "alpha|alpha.us", slug: "alpha", tvgId: "alpha.us")
        // A stale programme on a channel this playlist
        // does not carry: only the phase's prune can
        // remove it (the ingest's delete is scoped to
        // the playlist's own channel ids).
        context.insert(ProgrammeV2(
            channelId: "other.us", title: "Long Gone", desc: "",
            start: now.addingTimeInterval(-3 * 3600),
            end: now.addingTimeInterval(-2 * 3600),
            fetchedAt: now.addingTimeInterval(-3600)))
        try context.save()

        let epgStub = EpgStub(data: Data(xmltv(now: now).utf8))
        let runner = GuideLoadRunner(
            container: container, center: GuideLoadCenter(),
            fetchText: ChannelStub().fetch,
            epgFetchData: { url, authorization, _ in
                try await epgStub.fetch(url, authorization: authorization)
            })

        runner.refreshAll(targets: [alpha])
        await runner.waitForCurrentJob()

        // Forced: the guide was re-fetched even though it
        // was stamped an hour ago (inside no throttle's
        // reach when forced), the stale programme was
        // pruned, and only the fresh programme remains.
        let requested = await epgStub.requestedURLs
        #expect(requested == [Self.epgURL])
        let programmes = try storedProgrammes(container)
        #expect(programmes.count == 1)
        #expect(programmes.first?.title == "Alpha Live")
    }

    @Test func guideFailureStampsRowAndLeavesChannelsAlone() async throws {
        let (container, context) = try makeStore()
        let alpha = insertPlaylist(
            context, slug: "alpha", fetchedAt: Date())
        insertChannel(context, key: "alpha|alpha.us", slug: "alpha", tvgId: "alpha.us")
        insertChannel(context, key: "alpha|beta", slug: "alpha", tvgId: "beta")
        try context.save()

        let epgStub = EpgStub(data: Data())
        await epgStub.setError(StubError.boom)
        let runner = GuideLoadRunner(
            container: container, center: GuideLoadCenter(),
            fetchText: ChannelStub().fetch,
            epgFetchData: { url, authorization, _ in
                try await epgStub.fetch(url, authorization: authorization)
            })

        runner.startLoad(for: [alpha], guideIsEmpty: false)
        await runner.waitForCurrentJob()

        // The failure is the row's, in the service's
        // words; the channels stand; the guide is still
        // never-loaded; and the runner's loadError (a
        // channel-stage surface) is untouched.
        let stored = try storedPlaylist(container, slug: "alpha")
        #expect(stored?.epgLastFetchError == "boom went the stub")
        #expect(stored?.epgLastFetchedAt == nil)
        #expect(stored?.lastFetchError == nil)
        let coverage = try coverageByTvgKey(container)
        #expect(coverage.count == 2)
        #expect(runner.loadError == nil)
    }
}
