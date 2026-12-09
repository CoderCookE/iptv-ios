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
}
