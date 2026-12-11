// EpisodeDetailsTests.swift
//
// Episode details (Eric, Dec 11, 2026 07:36 EST): the
// season call's cache rules and the conservative match -
// shown numbers only (the kids rule), another season's
// rows refused, TMDB's placeholder name never beating a
// real title. Written, not run - no Xcode here.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct EpisodeDetailsTests {

    private final class FetchScript: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var paths: [String] = []
        var handler: (TmdbFetchRequestV2) throws -> Data
        init(handler: @escaping (TmdbFetchRequestV2) throws -> Data) {
            self.handler = handler
        }
        func fetch(_ request: TmdbFetchRequestV2) async throws -> Data {
            lock.lock()
            paths.append(request.path)
            lock.unlock()
            return try handler(request)
        }
    }

    private var seasonJSON: Data {
        Data("""
        {"id":9,"season_number":1,"name":"Season 1","episodes":[
        {"id":1,"name":"Pilot","overview":"It begins.","air_date":"2021-03-05","episode_number":1,"season_number":1,"runtime":42,"still_path":"/a.jpg","vote_average":8.14},
        {"id":2,"name":"Episode 2","overview":"","air_date":"2021-03-12","episode_number":2,"season_number":1,"runtime":65},
        {"id":3,"name":"Not Shown","episode_number":3,"season_number":1},
        {"id":4,"name":"Wrong Season","episode_number":4,"season_number":2}]}
        """.utf8)
    }

    @Test func seasonIsOneCallCachedAndMatchedConservatively() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in self.seasonJSON }
        let service = TmdbServiceV2(
            container: container,
            fetcher: { request in try await script.fetch(request) },
            keyProvider: { "test-key" })
        let season = try #require(await service.tvSeason(
            tmdbId: 55, seasonNumber: 1))
        #expect(script.paths == ["/tv/55/season/1"])
        // Fresh cache: the second opening is free.
        _ = await service.tvSeason(tmdbId: 55, seasonNumber: 1)
        #expect(script.paths.count == 1)

        // Shown numbers only: 3 is not on screen (a kids
        // profile's unapproved episode, say), 4 names
        // another season. Neither enters the state.
        let matched = EpisodeDetailsLogicV2.matched(
            season, requestedSeason: 1, shownEpisodes: [1, 2, 4])
        #expect(Set(matched.keys) == [1, 2])
        #expect(matched[1]?.stillURL
            == "https://image.tmdb.org/t/p/w300/a.jpg")
        #expect(EpisodeDetailsLogicV2.metaLine(try #require(matched[1]))
            == "Mar 5, 2021 · 42 min · ★ 8.1")
        #expect(EpisodeDetailsLogicV2.metaLine(try #require(matched[2]))
            == "Mar 12, 2021 · 1h 5m")
    }

    @Test func titlesPlaceholdersAndMissingSeasons() async throws {
        let detail = TmdbEpisodeV2(
            name: "The Reckoning", episodeNumber: 4, seasonNumber: 1)
        #expect(EpisodeDetailsLogicV2.title(
            label: "S01 E04", panelTitle: "1080p HEVC", episode: 4,
            detail: detail) == "S01 E04 · The Reckoning")
        // TMDB's placeholder loses to a real panel title,
        // and to nothing at all.
        let placeholder = TmdbEpisodeV2(
            name: "Episode 4", episodeNumber: 4, seasonNumber: 1)
        #expect(EpisodeDetailsLogicV2.title(
            label: "S01 E04", panelTitle: "The Reckoning", episode: 4,
            detail: placeholder) == "S01 E04 · The Reckoning")
        #expect(EpisodeDetailsLogicV2.title(
            label: "S01 E04", panelTitle: "", episode: 4,
            detail: placeholder) == "S01 E04")
        #expect(EpisodeDetailsLogicV2.title(
            label: "S00 E01", panelTitle: "Christmas Special", episode: 1,
            detail: nil) == "S00 E01 · Christmas Special")
        #expect(EpisodeDetailsLogicV2.airDateLabel("2021-13-40") == nil)
        #expect(EpisodeDetailsLogicV2.airDateLabel(nil) == nil)
        #expect(EpisodeDetailsLogicV2.overview(placeholder) == nil)

        // A movie-fallback match is not TV details; a
        // season TMDB does not have is nil, not a shell.
        #expect(!TmdbDetailsV2(id: 7, title: "A Film").isTVDetails)
        #expect(TmdbDetailsV2(id: 7, name: "A Show").isTVDetails)
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in throw TmdbErrorV2.notFound }
        let service = TmdbServiceV2(
            container: container,
            fetcher: { request in try await script.fetch(request) },
            keyProvider: { "test-key" })
        #expect(await service.tvSeason(tmdbId: 55, seasonNumber: 0) == nil)
        #expect(await service.tvSeason(tmdbId: 0, seasonNumber: 1) == nil)
    }
}
