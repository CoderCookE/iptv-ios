// ColdLaunchOnDemandTests.swift
//
// Dec 10, 2026, Eric 16:25-16:41: On Demand empty on
// cold launch and appearing later, the list looking
// like it excludes the Xtream data, slow Movies/TV
// swaps, a diagnostics log carrying a panel sign-in,
// and a QuickTime logo over a playing channel. The
// shapes pinned here are the ones that failed on the
// device, over the real ingest path where the catalog
// is concerned: a committed Xtream both playlist
// (movie + series, unenriched, no posters) beside an
// Archive source, read by fresh services with no
// reload and no dedupe run. Fixture sign-ins are
// invented, never a real panel's.
//
// Written, not run - no Xcode on the build machine.
// Eric's test run is the proof; the CRLF regression
// happened because written tests were not run.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct ColdLaunchOnDemandTests {

    private static let xtreamText = """
    #EXTM3U
    #EXTINF:-1 group-title="USA | News",News One
    http://panel.example:8080/live/invented-user/invented-pass/1001.ts
    #EXTINF:-1 group-title="Movies | Action",Big Film (2024)
    http://panel.example:8080/movie/invented-user/invented-pass/2001.mkv
    #EXTINF:-1 group-title="Movies",Quiet Film (2023)
    http://panel.example:8080/movie/invented-user/invented-pass/2002
    #EXTINF:-1 group-title="Series",Great Show S01 E04
    http://panel.example:8080/series/invented-user/invented-pass/3001.txt
    """

    /// A committed store: the Xtream playlist ingested
    /// for real, one Archive film beside it, the
    /// playlist and profile rows a cold launch reads.
    private func committedStore() async throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "river", name: "River",
            url: "http://panel.example:8080/get.php", kind: .both))
        context.insert(ViewingProfileV2(id: "p1", name: "P1"))
        context.insert(FilmV2(
            key: "vod|old reel|1932", title: "Old Reel", year: 1932,
            group: "Feature Films", kind: "movies",
            nameSearch: "old reel", isPlayable: true,
            primaryURL: "https://archive.example/old.mp4",
            primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: "vod|old reel|1932",
            url: "https://archive.example/old.mp4", format: "mp4",
            sourceSlug: "archive-films", rank: 0, engineRaw: "avPlayer"))
        try context.save()
        _ = try await IngestService(container: container).refresh(
            input: IngestPlaylistInput(slug: "river", kind: .both),
            text: Self.xtreamText)
        return container
    }

    private func filter(mode: String) -> FilmLoadFilterV2 {
        FilmLoadFilterV2(
            sourceIds: ["river", "archive-films"], mode: mode,
            localOnly: false, hideWebmOnly: false,
            hideUnplayable: true, adultVisible: false)
    }

    @Test func coldLaunchFirstSliceHoldsXtreamAndArchive() async throws {
        let container = try await committedStore()
        // Fresh service, no reload, no dedupe, no
        // enrichment: exactly a cold launch's read.
        let service = FilmCatalogService(container: container)
        let slice = await service.page(
            filter: filter(mode: "movies"), offset: 0,
            limit: FilmCatalogConstants.firstSliceSize)
        let rows = await service.byKeys(slice.keys).rows
        // Unenriched, posterless Xtream movies beside
        // the Archive film, in the FIRST slice.
        #expect(Set(rows.map(\.title)) == ["Big Film", "Quiet Film", "Old Reel"])
        #expect(rows.allSatisfy { $0.posterURL.isEmpty || $0.title == "Old Reel" })
        #expect(!slice.ranOnMainThread)

        let tv = await service.page(
            filter: filter(mode: "tv"), offset: 0,
            limit: FilmCatalogConstants.firstSliceSize)
        let tvRows = await service.byKeys(tv.keys).rows
        #expect(tvRows.map(\.title) == ["Great Show S01 E04"])

        // Search and the rail scan agree with the grid:
        // no surface has its own Xtream gate.
        let found = await service.search(filter: filter(mode: "movies"), query: "big")
        #expect(found.keys.count == 1)
        let scan = await service.railScan(filter: filter(mode: "movies"))
        #expect(scan.totalCount == 3)
        let counts = await service.storedSourceCounts(slugs: ["river", "archive-films", "nope"])
        #expect(counts["river"] == 3)
        #expect(counts["archive-films"] == 1)
        #expect(counts["nope"] == 0)
    }

    @Test func firstSliceIsBoundedAndPagingStaysComplete() async throws {
        #expect(FilmCatalogConstants.firstSliceSize < FilmCatalogConstants.pageSize)
        let container = try await committedStore()
        let service = FilmCatalogService(container: container)
        // A slice smaller than the catalog, then the
        // rest: no row skipped or repeated at the seam
        // the bounded first slice introduces.
        let first = await service.page(filter: filter(mode: "movies"), offset: 0, limit: 2)
        #expect(first.keys.count == 2)
        #expect(!first.isExhausted)
        let rest = await service.page(
            filter: filter(mode: "movies"), offset: first.nextOffset, limit: 100)
        #expect(Set(first.keys + rest.keys).count == 3)
        #expect(rest.isExhausted)
    }

    @Test func emptyStateNeverCallsALoadingCatalogEmpty() {
        func decide(
            rows: Int = 0, searching: Bool = false, searchDone: Bool = false,
            exist: Bool = true, enabled: Int = 2, missing: Int = 0,
            finished: Bool = false
        ) -> OnDemandCatalogStateV2 {
            OnDemandCatalogStateV2.decide(
                rowCount: rows, isSearching: searching,
                searchFinished: searchDone, sourcesExist: exist,
                enabledFilmSourceCount: enabled,
                missingSourceCount: missing, finishedCurrentKey: finished)
        }
        // The Dec 10 screenshot shape: stored catalog,
        // rebuild not finished.
        #expect(decide() == .loading)
        #expect(decide(missing: 1) == .loading)
        #expect(decide(rows: 5) == .rows)
        #expect(decide(finished: true) == .noMatches)
        #expect(decide(missing: 1, finished: true) == .notLoadedYet)
        #expect(decide(enabled: 0) == .sourcesOff)
        #expect(decide(exist: false, enabled: 0) == .noSources)
        #expect(decide(searching: true) == .loading)
        #expect(decide(searching: true, searchDone: true) == .searchNoMatches)
    }

    @Test func hiddenSourceNamesOnlyStoredExclusions() {
        let live = OnDemandHiddenSourceV2.decide(
            slug: "river", name: "River",
            isVodKind: false, isEnabled: true, storedCount: 1_169_375)
        #expect(live?.reason == .liveOnly)
        #expect(live?.message.contains("River") == true)
        #expect(OnDemandHiddenSourceV2.decide(
            slug: "r", name: "R", isVodKind: true,
            isEnabled: false, storedCount: 9)?.reason == .switchedOff)
        #expect(OnDemandHiddenSourceV2.decide(
            slug: "r", name: "R", isVodKind: false,
            isEnabled: false, storedCount: 9)?.reason == .switchedOffAndLiveOnly)
        // In the filter, or holding nothing: no banner.
        #expect(OnDemandHiddenSourceV2.decide(
            slug: "r", name: "R", isVodKind: true,
            isEnabled: true, storedCount: 9) == nil)
        #expect(OnDemandHiddenSourceV2.decide(
            slug: "r", name: "R", isVodKind: false,
            isEnabled: true, storedCount: 0) == nil)
    }

    @Test func firstPaintCacheIsBoundedAndKeyed() {
        var cache = OnDemandFirstPaintCacheV2()
        let row = FilmRow(FilmV2(
            key: "k", title: "T", kind: "movies", isPlayable: true))
        func paint() -> OnDemandFirstPaintV2 {
            OnDemandFirstPaintV2(
                rows: [row], nextOffset: 7, toggleHiddenCount: 1,
                isComplete: false, rails: nil)
        }
        for index in 0..<6 { cache.store(paint(), forKey: "key-\(index)") }
        #expect(cache.entries.count == OnDemandFirstPaintCacheV2.capacity)
        #expect(cache.paint(forKey: "key-0") == nil)
        #expect(cache.paint(forKey: "key-5")?.nextOffset == 7)
        // An empty paint is never cached: a swap back
        // must re-read, not repaint nothing.
        cache.store(
            OnDemandFirstPaintV2(
                rows: [], nextOffset: 0, toggleHiddenCount: 0,
                isComplete: true, rails: nil),
            forKey: "empty")
        #expect(cache.paint(forKey: "empty") == nil)
    }

    @Test func diagnosticsRedactEveryCredentialShape() {
        let log = """
        16:36:55 GET panel.example/live/invented-user/invented-pass/10352635.m3u8 → 200 (550 bytes)
        GET panel.example/movie/invented-user/invented-pass/2001.mkv → 200
        GET panel.example/series/invented-user/invented-pass/3001.txt → 200
        GET http://panel.example/get.php?username=invented-user&password=invented-pass&type=m3u_plus
        GET http://panel.example/xmltv.php?username=invented-user&password=invented-pass
        GET http://panel.example/player_api.php?username=invented-user&password=invented-pass&action=get_live_streams
        GET https://cdn.example/x.m3u8?token=invented-token&key=invented-key
        GET http://invented-user:invented-pass@panel.example/live/1.ts
        Authorization: Bearer invented
        session abc12345 segment /hls/hash/10352635_1741.txt 200
        """
        let redacted = DiagnosticsRedaction.redact(log)
        #expect(!redacted.contains("invented-user"))
        #expect(!redacted.contains("invented-pass"))
        #expect(!redacted.contains("invented-token"))
        #expect(!redacted.contains("invented-key"))
        #expect(!redacted.contains("Bearer invented"))
        // Still diagnosable: host, shape, id, status,
        // bytes, session, action.
        #expect(redacted.contains("panel.example/live/•••/•••/10352635.m3u8 → 200 (550 bytes)"))
        #expect(redacted.contains("type=m3u_plus"))
        #expect(redacted.contains("action=get_live_streams"))
        #expect(redacted.contains("session abc12345"))
        #expect(redacted.contains("10352635_1741.txt"))

        // The boundary itself: hostAndPath never hands
        // the sign-in to a caller.
        let url = URL(string: "http://panel.example:8080/live/invented-user/invented-pass/9.m3u8")
        let parts = url.map { ProxyLogEntry.hostAndPath(of: $0) }
        #expect(parts?.path == "/live/•••/•••/9.m3u8")
    }

    @Test func disguisedSegmentsAreServedAsTS() {
        #expect(ProxySegmentContentType.served(
            pathExtension: "txt", upstream: "text/plain") == "video/MP2T")
        #expect(ProxySegmentContentType.served(
            pathExtension: "ts", upstream: "text/plain") == "video/MP2T")
        #expect(ProxySegmentContentType.served(
            pathExtension: "", upstream: "text/html") == "video/MP2T")
        #expect(ProxySegmentContentType.served(
            pathExtension: "key", upstream: "video/MP2T") == "application/octet-stream")
        #expect(ProxySegmentContentType.served(
            pathExtension: "m4s", upstream: "") == "video/iso.segment")
        #expect(ProxySegmentContentType.served(
            pathExtension: "vtt", upstream: "text/plain") == "text/vtt")
        #expect(ProxySegmentContentType.served(
            pathExtension: "mp4", upstream: "text/plain") == "video/mp4")
        // A real media type on an unknown extension rides.
        #expect(ProxySegmentContentType.served(
            pathExtension: "bin", upstream: "video/mp4") == "video/mp4")
    }

    @Test func audioOnlyNeedsGraceAndEvidence() {
        #expect(AudioOnlyDetectionV2.isAudioOnly(
            hasPlayableVideoTrack: false, presentationWidth: 0,
            presentationHeight: 0, secondsSinceReady: 3))
        #expect(!AudioOnlyDetectionV2.isAudioOnly(
            hasPlayableVideoTrack: false, presentationWidth: 0,
            presentationHeight: 0, secondsSinceReady: 1))
        #expect(!AudioOnlyDetectionV2.isAudioOnly(
            hasPlayableVideoTrack: true, presentationWidth: 0,
            presentationHeight: 0, secondsSinceReady: 30))
        #expect(!AudioOnlyDetectionV2.isAudioOnly(
            hasPlayableVideoTrack: false, presentationWidth: 1920,
            presentationHeight: 1080, secondsSinceReady: 30))
    }
}
