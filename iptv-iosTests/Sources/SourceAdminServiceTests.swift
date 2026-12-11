// SourceAdminServiceTests.swift
//
// Milestone 6 of the rebuild (docs/REBUILD.md B.7): the
// delete cascade's survival rules —
//
//   - purging a playlist removes its channels AND their
//     origins, and no other playlist's channels;
//   - a film sourced only from the purged playlist is
//     deleted with its source record;
//   - a film that keeps a source from another playlist
//     survives, with only the purged source's record
//     dropped;
//   - purging an Archive source id does the film half
//     only — channels are untouched;
//   - purging an unknown slug removes nothing.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct SourceAdminServiceTests {

    private func seed() throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(slug: "panel", name: "Panel", url: "https://panel.example/get.php", kind: .both))
        context.insert(PlaylistV2(slug: "other", name: "Other", url: "https://other.example/list.m3u", kind: .live))
        context.insert(ChannelV2(key: "ch-1", playlistSlug: "panel", name: "Panel One", primaryStreamURL: "https://edge.example/1.m3u8"))
        context.insert(ChannelV2(key: "ch-2", playlistSlug: "panel", name: "Panel Two", primaryStreamURL: "https://edge.example/2.m3u8"))
        context.insert(ChannelV2(key: "ch-3", playlistSlug: "other", name: "Other One", primaryStreamURL: "https://edge.example/3.m3u8"))
        context.insert(ChannelOriginV2(channelKey: "ch-1", url: "https://edge.example/1.m3u8", rank: 0))
        context.insert(ChannelOriginV2(channelKey: "ch-1", url: "https://edge.example/1b.m3u8", rank: 1))
        context.insert(ChannelOriginV2(channelKey: "ch-2", url: "https://edge.example/2.m3u8", rank: 0))
        context.insert(ChannelOriginV2(channelKey: "ch-3", url: "https://edge.example/3.m3u8", rank: 0))
        // A film only the panel carries.
        context.insert(FilmV2(key: "vod|solo|2001", title: "Solo", year: 2001, kind: "movies"))
        context.insert(FilmSourceV2(filmKey: "vod|solo|2001", url: "https://cdn.example/solo.mp4", format: "mp4", sourceSlug: "panel", rank: 0, engineRaw: "avPlayer"))
        // A film both the panel and an Archive source carry.
        context.insert(FilmV2(key: "vod|shared|2002", title: "Shared", year: 2002, kind: "movies"))
        context.insert(FilmSourceV2(filmKey: "vod|shared|2002", url: "https://cdn.example/shared.mp4", format: "mp4", sourceSlug: "panel", rank: 0, engineRaw: "avPlayer"))
        context.insert(FilmSourceV2(filmKey: "vod|shared|2002", url: "https://archive.org/shared.mp4", format: "mp4", sourceSlug: "ia-feature", rank: 0, engineRaw: "avPlayer"))
        try context.save()
        return container
    }

    private func counts(_ container: ModelContainer) throws -> (channels: Int, origins: Int, films: Int, sources: Int) {
        let context = ModelContext(container)
        return (
            try context.fetchCount(FetchDescriptor<ChannelV2>()),
            try context.fetchCount(FetchDescriptor<ChannelOriginV2>()),
            try context.fetchCount(FetchDescriptor<FilmV2>()),
            try context.fetchCount(FetchDescriptor<FilmSourceV2>())
        )
    }

    @Test func purgePlaylistRemovesItsChannelsOriginsAndSoleFilms() async throws {
        let container = try seed()
        let service = SourceAdminService(container: container)

        let report = await service.purgePlaylist(slug: "panel")

        #expect(report.channelsRemoved == 2)
        #expect(report.originsRemoved == 3)
        #expect(report.filmSourcesRemoved == 2)
        #expect(report.filmsRemoved == 1)
        let after = try counts(container)
        #expect(after.channels == 1)
        #expect(after.origins == 1)
        #expect(after.films == 1)
        #expect(after.sources == 1)
        // The survivor is the shared film, still carrying
        // the Archive source's record.
        let context = ModelContext(container)
        let films = try context.fetch(FetchDescriptor<FilmV2>())
        #expect(films.first?.key == "vod|shared|2002")
        let sources = try context.fetch(FetchDescriptor<FilmSourceV2>())
        #expect(sources.first?.sourceSlug == "ia-feature")
    }

    @Test func purgeFilmSourcesLeavesChannelsAndOtherSourcesAlone() async throws {
        let container = try seed()
        let service = SourceAdminService(container: container)

        let report = await service.purgeFilmSources(slug: "ia-feature")

        #expect(report.channelsRemoved == 0)
        #expect(report.filmSourcesRemoved == 1)
        #expect(report.filmsRemoved == 0)
        let after = try counts(container)
        #expect(after.channels == 3)
        #expect(after.films == 2)
        #expect(after.sources == 2)
    }

    @Test func purgeUnknownSlugRemovesNothing() async throws {
        let container = try seed()
        let service = SourceAdminService(container: container)

        let report = await service.purgePlaylist(slug: "nope")

        #expect(report == SourcePurgeReport(ranOnMainThread: report.ranOnMainThread))
        #expect(report.channelsRemoved == 0)
        #expect(report.filmsRemoved == 0)
        let after = try counts(container)
        #expect(after.channels == 3)
        #expect(after.films == 2)
    }

    /// M11a: the sources list's per-playlist counts are
    /// counted fetches, not a whole-catalog `@Query`
    /// tallied in a view body. Every asked-for slug is
    /// present (unknown counts 0, duplicates collapse),
    /// so a row can tell "no channels" from "not counted
    /// yet" (no result at all).
    @Test func channelCountsArePerSlugWithUnknownAtZero() async throws {
        let container = try seed()
        let service = SourceAdminService(container: container)

        let result = await service.channelCounts(
            slugs: ["panel", "other", "nope", "panel"])
        #expect(result.countsBySlug == ["panel": 2, "other": 1, "nope": 0])

        let none = await service.channelCounts(slugs: [])
        #expect(none.countsBySlug.isEmpty)
    }
}

// MARK: - Guide data in the cascade (M11d)

@Suite(.serialized)
struct SourceAdminProgrammeTests {
    @Test("Programmes go with their source, unless another channel shares the guide id")
    func programmeSurvival() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(ChannelV2(key: "a1", playlistSlug: "panel", name: "One",
                                 primaryStreamURL: "https://e.example/1.m3u8",
                                 tvgKey: "news.example"))
        context.insert(ChannelV2(key: "a2", playlistSlug: "panel", name: "Two",
                                 primaryStreamURL: "https://e.example/2.m3u8",
                                 tvgKey: "solo.example"))
        context.insert(ChannelV2(key: "b1", playlistSlug: "other", name: "One again",
                                 primaryStreamURL: "https://e.example/3.m3u8",
                                 tvgKey: "news.example"))
        let now = Date()
        context.insert(ProgrammeV2(channelId: "news.example", title: "Shared",
                                   start: now, end: now.addingTimeInterval(3600)))
        context.insert(ProgrammeV2(channelId: "solo.example", title: "Solo",
                                   start: now, end: now.addingTimeInterval(3600)))
        try context.save()

        let report = await SourceAdminService(container: container)
            .purgePlaylist(slug: "panel")
        #expect(report.channelsRemoved == 2)
        #expect(report.programmesRemoved == 1)
        let left = try ModelContext(container).fetch(FetchDescriptor<ProgrammeV2>())
        #expect(left.map(\.channelId) == ["news.example"])
    }
}
