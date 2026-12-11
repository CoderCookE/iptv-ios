// IngestServiceTests.swift
//
// Milestone 2 of the rebuild (docs/REBUILD.md B.7): the
// diff identity of the v2 refresh —
//
//   - a first load inserts everything, as records;
//   - an identical re-refresh changes NOTHING (no row is
//     deleted and re-created, no fetchedAt moves), so
//     favourites / resume rows pointing at a key survive;
//   - a changed refresh diffs exactly: renamed in place,
//     dropped rows (and their origin records) deleted,
//     new rows added;
//   - a film that keeps a source from another playlist
//     survives losing this playlist's source, and is only
//     deleted when its last source goes.
//
// The executor law has its own suite (IngestProbeTests).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct IngestServiceTests {

    // MARK: - Fixtures

    private static let liveText = """
    #EXTM3U
    #EXTINF:-1 tvg-id="ABC.us" tvg-logo="https://img.example/abc.png" group-title="News",ABC News (1080p)
    https://edge.example/abc.m3u8
    #EXTINF:-1 tvg-id="ABC.us" group-title="News",ABC News
    https://edge2.example/abc.m3u8
    #EXTINF:-1 tvg-id="ESPN.us" group-title="Sports",ESPN
    https://edge.example/espn.m3u8
    """

    private static let liveTextChanged = """
    #EXTM3U
    #EXTINF:-1 tvg-id="ESPN.us" group-title="Sports",ESPN 2
    https://edge.example/espn.m3u8
    #EXTINF:-1 tvg-id="CNN.us" group-title="News",CNN
    https://edge.example/cnn.m3u8
    """

    private static let vodText = """
    #EXTM3U
    #EXTINF:7200 tvg-logo="https://img.example/dune.jpg" group-title="Sci-Fi",Dune (2021)
    https://cdn.example/dune.mp4
    #EXTINF:-1 group-title="Adventure",A Pillow Case of Mystery S01 E01
    https://panel.example/series/user/pass/101.mp4
    #EXTINF:-1 group-title="Adventure",A Pillow Case of Mystery S01 E02
    https://panel.example/series/user/pass/102.mp4
    #EXTINF:-1 group-title="Movies",Some Film (1999)
    https://panel.example/movie/user/pass/55.mkv
    """

    private func makeService() throws -> (IngestService, ModelContainer) {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        return (IngestService(container: container), container)
    }

    private func liveInput() -> IngestPlaylistInput {
        IngestPlaylistInput(slug: "guide-src", kind: .live)
    }

    private func vodInput(slug: String = "vod-src") -> IngestPlaylistInput {
        IngestPlaylistInput(slug: slug, kind: .vod)
    }

    // MARK: - First load

    @Test func firstChannelLoadInsertsRecords() async throws {
        let (service, container) = try makeService()
        let report = try await service.refresh(input: liveInput(), text: Self.liveText)
        #expect(report.channels.added == 2)
        #expect(report.channels.updated == 0)
        #expect(report.channels.removed == 0)
        #expect(report.channels.wasIncremental == false)
        #expect(report.totalParsed == 2)

        let context = ModelContext(container)
        let channels = try context.fetch(FetchDescriptor<ChannelV2>())
        #expect(channels.count == 2)
        let abc = try #require(channels.first { $0.tvgId == "ABC.us" })
        #expect(abc.name == "ABC News")
        #expect(abc.quality == "1080p")
        #expect(abc.country == "us")
        #expect(abc.primaryStreamURL == "https://edge.example/abc.m3u8")
        #expect(abc.categoryKeys == ";News;")
        #expect(abc.tvgKey == "ABC.us")
        #expect(abc.isPlayable)
        // Origins are records: two rows, rank order.
        let abcKey = abc.key
        let origins = try context.fetch(FetchDescriptor<ChannelOriginV2>(
            predicate: #Predicate { $0.channelKey == abcKey },
            sortBy: [SortDescriptor(\.rank)]))
        #expect(origins.map(\.url) == [
            "https://edge.example/abc.m3u8",
            "https://edge2.example/abc.m3u8",
        ])
    }

    @Test func firstFilmLoadStampsKindAndStoresSourcesAsRecords() async throws {
        let (service, container) = try makeService()
        let report = try await service.refresh(input: vodInput(), text: Self.vodText)
        #expect(report.films.added == 4)
        #expect(report.films.wasIncremental == false)

        let context = ModelContext(container)
        let films = try context.fetch(FetchDescriptor<FilmV2>())
        #expect(films.count == 4)
        let dune = try #require(films.first { $0.title == "Dune" })
        #expect(dune.kind == "movies")
        #expect(dune.year == 2021)
        #expect(dune.genreKeys == ";Sci-Fi;")
        #expect(dune.primaryURL == "https://cdn.example/dune.mp4")
        #expect(dune.primaryFormat == "mp4")
        #expect(dune.isPlayable)
        // The /series/ episodes are TV, stamped at ingest —
        // no unstamped state, no read-time fallback.
        let episodes = films.filter { $0.title.hasPrefix("A Pillow Case") }
        #expect(episodes.count == 2)
        #expect(episodes.allSatisfy { $0.kind == "tv" })
        // Sources are records with the routing verdict
        // stored: the MKV film's source routes to VLC.
        let someFilm = try #require(films.first { $0.title == "Some Film" })
        #expect(someFilm.year == 1999)
        let someKey = someFilm.key
        let sources = try context.fetch(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.filmKey == someKey }))
        #expect(sources.count == 1)
        #expect(sources[0].engineRaw == "vlc")
        #expect(sources[0].format == "mkv")
        #expect(someFilm.isPlayable)
    }

    // MARK: - Diff identity

    @Test func identicalRefreshChangesNothingAndUserDataSurvives() async throws {
        let (service, container) = try makeService()
        _ = try await service.refresh(input: liveInput(), text: Self.liveText)
        _ = try await service.refresh(input: vodInput(), text: Self.vodText)

        // User data pointing at catalog keys, as favourites
        // and Continue Watching do.
        let context = ModelContext(container)
        let channel = try #require(try context.fetch(FetchDescriptor<ChannelV2>()).first)
        let film = try #require(try context.fetch(FetchDescriptor<FilmV2>()).first)
        context.insert(FavoriteV2(key: channel.key, name: channel.name))
        context.insert(RecentlyWatchedV2(key: channel.key, name: channel.name))
        context.insert(ResumePositionV2(key: film.key, positionSeconds: 42, title: film.title))
        try context.save()
        let channelFetchedAt = channel.fetchedAt
        let filmFetchedAt = film.fetchedAt

        let second = try await service.refresh(input: liveInput(), text: Self.liveText)
        #expect(second.channels.added == 0)
        #expect(second.channels.updated == 0)
        #expect(second.channels.removed == 0)
        #expect(second.channels.wasIncremental == true)
        let secondFilms = try await service.refresh(input: vodInput(), text: Self.vodText)
        #expect(secondFilms.films.added == 0)
        #expect(secondFilms.films.updated == 0)
        #expect(secondFilms.films.removed == 0)
        #expect(secondFilms.films.wasIncremental == true)

        // Nothing moved: same rows (fetchedAt is written
        // only on a real change), and the user data that
        // points at their keys is intact.
        let context2 = ModelContext(container)
        let channelKey = channel.key
        let channel2 = try #require(try context2.fetch(FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.key == channelKey })).first)
        #expect(channel2.fetchedAt == channelFetchedAt)
        let filmKey = film.key
        let film2 = try #require(try context2.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.key == filmKey })).first)
        #expect(film2.fetchedAt == filmFetchedAt)
        #expect(try context2.fetchCount(FetchDescriptor<FavoriteV2>()) == 1)
        #expect(try context2.fetchCount(FetchDescriptor<RecentlyWatchedV2>()) == 1)
        #expect(try context2.fetchCount(FetchDescriptor<ResumePositionV2>()) == 1)
    }

    @Test func changedRefreshDiffsExactly() async throws {
        let (service, container) = try makeService()
        _ = try await service.refresh(input: liveInput(), text: Self.liveText)

        // ESPN renamed (same tvg-id → same key → in-place
        // update), ABC dropped (row + origins deleted), CNN
        // new (added).
        let report = try await service.refresh(input: liveInput(), text: Self.liveTextChanged)
        #expect(report.channels.added == 1)
        #expect(report.channels.updated == 1)
        #expect(report.channels.removed == 1)
        #expect(report.channels.wasIncremental == true)

        let context = ModelContext(container)
        let channels = try context.fetch(FetchDescriptor<ChannelV2>())
        #expect(Set(channels.map(\.name)) == ["ESPN 2", "CNN"])
        // No orphan origin records survive a deletion.
        let espnKey = try #require(channels.first { $0.name == "ESPN 2" }).key
        let origins = try context.fetch(FetchDescriptor<ChannelOriginV2>())
        #expect(origins.allSatisfy { $0.channelKey == espnKey || $0.url.contains("cnn") })
        #expect(origins.count == 2)
    }

    @Test func filmSurvivesLosingOnePlaylistsSource() async throws {
        let (service, container) = try makeService()
        let duneA = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://a.example/dune.mp4
        """
        let duneB = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://b.example/dune.mkv
        """
        _ = try await service.refresh(input: vodInput(slug: "a-src"), text: duneA)
        _ = try await service.refresh(input: vodInput(slug: "b-src"), text: duneB)

        let context = ModelContext(container)
        var films = try context.fetch(FetchDescriptor<FilmV2>())
        #expect(films.count == 1)
        #expect(try context.fetchCount(FetchDescriptor<FilmSourceV2>()) == 2)
        // Primary is the MP4 (rank beats the MKV).
        #expect(films[0].primaryURL == "https://a.example/dune.mp4")

        // Playlist A drops Dune (a playlist holding
        // something else — an EMPTY answer is refused
        // outright now, see emptyRefreshRefusesAndKeeps):
        // the film survives on B's source alone.
        let otherA = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Arrival (2016)
        https://a.example/arrival.mp4
        """
        let dropped = try await service.refresh(
            input: vodInput(slug: "a-src"), text: otherA)
        #expect(dropped.films.removed == 0)
        films = try context.fetch(FetchDescriptor<FilmV2>())
        #expect(films.count == 2)
        let dune = try #require(films.first { $0.title.contains("Dune") })
        #expect(dune.primaryURL == "https://b.example/dune.mkv")

        // Playlist B drops it too: now the film is deleted.
        let otherB = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Contact (1997)
        https://b.example/contact.mp4
        """
        let gone = try await service.refresh(
            input: vodInput(slug: "b-src"), text: otherB)
        #expect(gone.films.removed == 1)
        #expect(try context.fetch(FetchDescriptor<FilmV2>())
            .allSatisfy { !$0.title.contains("Dune") })
    }

    @Test func gainingASourceUpdatesInPlace() async throws {
        let (service, container) = try makeService()
        let one = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://cdn.example/dune.mkv
        """
        let two = """
        #EXTM3U
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://cdn.example/dune.mkv
        #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
        https://cdn.example/dune.mp4
        """
        _ = try await service.refresh(input: vodInput(), text: one)
        let report = try await service.refresh(input: vodInput(), text: two)
        #expect(report.films.added == 0)
        #expect(report.films.updated == 1)
        #expect(report.films.removed == 0)

        let context = ModelContext(container)
        let film = try #require(try context.fetch(FetchDescriptor<FilmV2>()).first)
        #expect(try context.fetchCount(FetchDescriptor<FilmSourceV2>()) == 2)
        // The better-ranked new source becomes the primary.
        #expect(film.primaryURL == "https://cdn.example/dune.mp4")
    }

    @Test func bothPlaylistSplitsEntriesByURL() async throws {
        let (service, container) = try makeService()
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-id="L1" group-title="News",Live One
        https://edge.example/live.m3u8
        #EXTINF:-1 group-title="Movies",Panel Film
        https://panel.example/movie/user/pass/9.mp4
        #EXTINF:-1 group-title="Movies",File Film
        https://cdn.example/file.mp4
        """
        let report = try await service.refresh(
            input: IngestPlaylistInput(slug: "both-src", kind: .both), text: text)
        #expect(report.channels.added == 1)
        #expect(report.films.added == 2)
        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<ChannelV2>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<FilmV2>()) == 2)
    }
    @Test func emptyRefreshRefusesAndKeepsStoredRows() async throws {
        // Eric, Dec 10: "Loaded, but nothing shows up".
        // An empty answer must neither wipe (finish()
        // deletes unseen keys) nor return success.
        let (service, container) = try makeService()
        let one = """
        #EXTM3U
        #EXTINF:-1 group-title="News",Alpha
        https://example.com/alpha.m3u8
        """
        _ = try await service.refresh(input: liveInput(), text: one)
        await #expect(throws: IngestEmptyError.self) {
            _ = try await service.refresh(
                input: liveInput(), text: "#EXTM3U\n")
        }
        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<ChannelV2>()) == 1)
    }
}
