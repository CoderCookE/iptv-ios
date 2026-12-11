// SampleSeedServiceTests.swift
//
// The demo seed (docs/REBUILD.md, Dec 9, 2026 decision):
//
//   - an empty v2 store gets exactly the two samples —
//     the Free-TV live playlist and the Internet
//     Archive feature_films source — as ordinary,
//     enabled, kind-stamped rows with "Sample" in
//     their names and no auth;
//   - a store with ANY playlist or ANY On Demand
//     source of the user's own is never seeded;
//   - seeding twice is a no-op the second time;
//   - the seeded rows delete through the normal admin
//     paths (the Settings playlist delete: row delete
//     + purgePlaylist; the archive-source delete: row
//     delete + purgeFilmSources) and are gone.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct SampleSeedServiceTests {

    @Test func seedsBothSamplesOnAnEmptyStore() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)

        let result = await service.seedIfEmpty()
        #expect(result.seeded)
        #expect(!result.ranOnMainThread)

        let context = ModelContext(container)
        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(playlists.count == 1)
        let playlist = try #require(playlists.first)
        #expect(playlist.slug == SampleSeedV2.livePlaylistSlug)
        #expect(playlist.name == SampleSeedV2.livePlaylistName)
        #expect(playlist.name.contains("Sample"))
        #expect(playlist.url == SampleSeedV2.livePlaylistURL)
        #expect(playlist.kind == .live)
        #expect(playlist.isEnabled)
        #expect(playlist.authKind == .none)

        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        #expect(sources.count == 1)
        let source = try #require(sources.first)
        #expect(source.id == SampleSeedV2.archiveSourceId)
        #expect(source.name == SampleSeedV2.archiveSourceName)
        #expect(source.name.contains("Sample"))
        #expect(source.type == .archive_collection)
        #expect(source.collection == "feature_films")
        #expect(source.kind == "feature")
        #expect(source.mediaType == "movies")
        #expect(source.isEnabled)
    }

    @Test func secondSeedIsANoOp() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)

        let first = await service.seedIfEmpty()
        #expect(first.seeded)
        let second = await service.seedIfEmpty()
        #expect(!second.seeded)

        let context = ModelContext(container)
        let playlistCount = try context.fetchCount(FetchDescriptor<PlaylistV2>())
        let sourceCount = try context.fetchCount(FetchDescriptor<OnDemandSourceV2>())
        #expect(playlistCount == 1)
        #expect(sourceCount == 1)
    }

    @Test func noSeedWhenAPlaylistAlreadyExists() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "mine", name: "Mine", url: "https://mine.example/list.m3u", kind: .live))
        try context.save()

        let service = SampleSeedService(container: container)
        let result = await service.seedIfEmpty()
        #expect(!result.seeded)

        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(playlists.count == 1)
        #expect(playlists.first?.slug == "mine")
        let sourceCount = try context.fetchCount(FetchDescriptor<OnDemandSourceV2>())
        #expect(sourceCount == 0)
    }

    @Test func noSeedWhenAnOnDemandSourceAlreadyExists() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(OnDemandSourceV2(
            id: "ia-feature", type: .archive_collection, name: "IA Feature",
            collection: "feature_films", kind: "feature"))
        try context.save()

        let service = SampleSeedService(container: container)
        let result = await service.seedIfEmpty()
        #expect(!result.seeded)

        let playlistCount = try context.fetchCount(FetchDescriptor<PlaylistV2>())
        #expect(playlistCount == 0)
        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        #expect(sources.count == 1)
        #expect(sources.first?.id == "ia-feature")
    }

    @Test func seededRowsDeleteThroughTheNormalAdminPaths() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let seed = SampleSeedService(container: container)
        let seeded = await seed.seedIfEmpty()
        #expect(seeded.seeded)

        // The Settings playlist delete (SettingsViewV2
        // .deletePlaylists): row delete + the admin
        // purge for its stored data.
        let context = ModelContext(container)
        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        let playlist = try #require(playlists.first)
        context.delete(playlist)
        try context.save()
        let admin = SourceAdminService(container: container)
        _ = await admin.purgePlaylist(slug: SampleSeedV2.livePlaylistSlug)

        // The Settings archive-source delete
        // (.deleteArchiveSources): row delete + the
        // admin film-source purge under the source id.
        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        let source = try #require(sources.first)
        context.delete(source)
        try context.save()
        _ = await admin.purgeFilmSources(slug: SampleSeedV2.archiveSourceId)

        let playlistCount = try context.fetchCount(FetchDescriptor<PlaylistV2>())
        let sourceCount = try context.fetchCount(FetchDescriptor<OnDemandSourceV2>())
        #expect(playlistCount == 0)
        #expect(sourceCount == 0)
    }

    // MARK: - loadSamples: the button's per-sample core

    @Test func loadSamplesInsertsBothWhenOnlyAUserPlaylistExists() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "mine", name: "Mine", url: "https://mine.example/list.m3u", kind: .live))
        try context.save()

        // The launch guard can never fire on this store
        // (a playlist exists); the button's pass must
        // still add both samples — and leave the user's
        // own row exactly as it was.
        let service = SampleSeedService(container: container)
        let result = await service.loadSamples()
        #expect(result.livePlaylist == .inserted)
        #expect(result.archiveSource == .inserted)
        #expect(result.insertedAny)
        #expect(!result.ranOnMainThread)

        let playlists = try context.fetch(
            FetchDescriptor<PlaylistV2>(sortBy: [SortDescriptor(\.slug)]))
        #expect(playlists.map(\.slug) == ["mine", SampleSeedV2.livePlaylistSlug])
        let mine = try #require(playlists.first)
        #expect(mine.name == "Mine")
        #expect(mine.url == "https://mine.example/list.m3u")
        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        #expect(sources.count == 1)
        #expect(sources.first?.id == SampleSeedV2.archiveSourceId)
    }

    @Test func loadSamplesInsertsBothWhenOnlyAUserArchiveSourceExists() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(OnDemandSourceV2(
            id: "ia-feature", type: .archive_collection, name: "IA Feature",
            collection: "feature_films", kind: "feature"))
        try context.save()

        let service = SampleSeedService(container: container)
        let result = await service.loadSamples()
        #expect(result.livePlaylist == .inserted)
        #expect(result.archiveSource == .inserted)

        let playlistCount = try context.fetchCount(FetchDescriptor<PlaylistV2>())
        #expect(playlistCount == 1)
        let sources = try context.fetch(
            FetchDescriptor<OnDemandSourceV2>(sortBy: [SortDescriptor(\.id)]))
        #expect(sources.map(\.id) == ["ia-feature", SampleSeedV2.archiveSourceId])
    }

    @Test func loadSamplesInsertsOnlyTheArchiveSampleWhenTheLiveSampleIsPresent() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: SampleSeedV2.livePlaylistSlug,
            name: SampleSeedV2.livePlaylistName,
            url: SampleSeedV2.livePlaylistURL,
            kind: .live, isEnabled: true))
        try context.save()

        let service = SampleSeedService(container: container)
        let result = await service.loadSamples()
        #expect(result.livePlaylist == .alreadyPresent)
        #expect(result.archiveSource == .inserted)

        let playlistCount = try context.fetchCount(FetchDescriptor<PlaylistV2>())
        #expect(playlistCount == 1)
        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        #expect(sources.count == 1)
        #expect(sources.first?.id == SampleSeedV2.archiveSourceId)
        #expect(sources.first?.collection == "feature_films")
    }

    @Test func loadSamplesInsertsOnlyTheLiveSampleWhenTheArchiveSampleIsPresent() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(OnDemandSourceV2(
            id: SampleSeedV2.archiveSourceId,
            type: .archive_collection,
            name: SampleSeedV2.archiveSourceName,
            collection: SampleSeedV2.archiveCollection, kind: "feature"))
        try context.save()

        let service = SampleSeedService(container: container)
        let result = await service.loadSamples()
        #expect(result.livePlaylist == .inserted)
        #expect(result.archiveSource == .alreadyPresent)

        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(playlists.count == 1)
        #expect(playlists.first?.slug == SampleSeedV2.livePlaylistSlug)
        let sourceCount = try context.fetchCount(FetchDescriptor<OnDemandSourceV2>())
        #expect(sourceCount == 1)
    }

    @Test func loadSamplesIsAStrictNoOpWhenBothSamplesArePresent() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)

        let first = await service.loadSamples()
        #expect(first.livePlaylist == .inserted)
        #expect(first.archiveSource == .inserted)

        let second = await service.loadSamples()
        #expect(second.livePlaylist == .alreadyPresent)
        #expect(second.archiveSource == .alreadyPresent)
        #expect(!second.insertedAny)
        #expect(second.message == "Samples already loaded.")

        let context = ModelContext(container)
        let playlistCount = try context.fetchCount(FetchDescriptor<PlaylistV2>())
        let sourceCount = try context.fetchCount(FetchDescriptor<OnDemandSourceV2>())
        #expect(playlistCount == 1)
        #expect(sourceCount == 1)
    }

    // MARK: - The sample list (Pluto, Dec 10, 2026)

    @Test func loadSamplePlutoInsertsOrdinaryLiveRowWithGuide() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)

        let outcome = await service.loadSample(.pluto)
        #expect(outcome == .inserted)

        let context = ModelContext(container)
        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(playlists.count == 1)
        let pluto = try #require(playlists.first)
        #expect(pluto.slug == "sample-pluto")
        #expect(pluto.name.contains("Sample"))
        #expect(pluto.url == SampleSeedV2.plutoPlaylistURL)
        #expect(pluto.kind == .live)
        #expect(pluto.isEnabled)
        #expect(pluto.country == "us")
        #expect(pluto.epgURL == SampleSeedV2.plutoEpgURL)
        #expect(pluto.epgLabel == SampleSeedV2.plutoEpgLabel)
        #expect(pluto.authKind == .none)
        // No preset header overrides: the playlist supplies
        // none and these addresses played with no manual
        // pair on Eric's web proxy (Dec 6, 2026).
        #expect(pluto.headerOverrides.isEmpty)
        // Nothing else was touched.
        let sourceCount = try context.fetchCount(FetchDescriptor<OnDemandSourceV2>())
        #expect(sourceCount == 0)
    }

    @Test func loadSampleIsPerSampleIdempotent() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)

        let first = await service.loadSample(.pluto)
        #expect(first == .inserted)
        let second = await service.loadSample(.pluto)
        #expect(second == .alreadyPresent)
        // The other samples are still independently missing.
        let freeTV = await service.loadSample(.freeTV)
        #expect(freeTV == .inserted)
        let archive = await service.loadSample(.archiveFilms)
        #expect(archive == .inserted)
        let archiveAgain = await service.loadSample(.archiveFilms)
        #expect(archiveAgain == .alreadyPresent)

        let context = ModelContext(container)
        let playlists = try context.fetch(
            FetchDescriptor<PlaylistV2>(sortBy: [SortDescriptor(\.slug)]))
        #expect(playlists.map(\.slug) == [
            SampleSeedV2.livePlaylistSlug, SampleSeedV2.plutoPlaylistSlug])
    }

    @Test func plutoIsNeverLaunchSeededOrInTheAllSamplesButton() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SampleSeedService(container: container)

        let seeded = await service.seedIfEmpty()
        #expect(seeded.seeded)
        let loaded = await service.loadSamples()
        #expect(loaded.livePlaylist == .alreadyPresent)

        let context = ModelContext(container)
        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(playlists.map(\.slug) == [SampleSeedV2.livePlaylistSlug])
    }

    @Test func sampleListShape() {
        #expect(SampleSourceV2.allCases == [.freeTV, .pluto, .archiveFilms])
        #expect(SampleSourceV2.liveSamples == [.freeTV, .pluto])
        #expect(SampleSourceV2.pluto.playlistSlug == "sample-pluto")
        #expect(SampleSourceV2.archiveFilms.playlistSlug == nil)
        #expect(SampleSourceV2.pluto.message(for: .inserted) == "Pluto TV US added.")
        #expect(SampleSourceV2.pluto.message(for: .alreadyPresent)
                == "Pluto TV US is already loaded.")
    }
}
