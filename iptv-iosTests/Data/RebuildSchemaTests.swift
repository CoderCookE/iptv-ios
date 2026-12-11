// RebuildSchemaTests.swift
//
// Milestone 1 of the rebuild (docs/REBUILD.md B.7): the v2
// schema's storage contract, pinned before any ingest or
// service code exists to depend on it —
//
//   - sources and origins are RECORDS, fetched by indexed
//     key (a film's sources by filmKey, per-source queries
//     by sourceSlug, a channel's origins by channelKey);
//   - identity is a namespaced unique key: re-inserting a
//     key replaces, never duplicates, and TMDB cache keys
//     are namespaced by kind from day one (lesson L4 — the
//     v1 collision that silently wedged saves);
//   - kind is a stored field, fetched and sorted as stored
//     (no read-time classification, B.8.11);
//   - the resume display record round-trips as scalars
//     (no itemJSON blob, B.8.9).
//
// Predicates here follow the house rule (A.1/L2):
// single-condition, compared only against hoisted local
// constants; anything richer is filtered in Swift over the
// fetched page.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct RebuildSchemaTests {

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: PlaylistV2.self, OnDemandSourceV2.self, ChannelV2.self,
            ChannelOriginV2.self, FilmV2.self, FilmSourceV2.self,
            ProgrammeV2.self, TmdbCacheEntryV2.self, WatchProviderPrefV2.self,
            FavoriteV2.self, RecentlyWatchedV2.self, ResumePositionV2.self,
            ViewingProfileV2.self, ImportedVideoV2.self,
            configurations: config)
    }

    // MARK: - Sources as records

    /// A film's sources are one fetch by filmKey, in rank
    /// order — the read that replaces decoding sourcesJSON
    /// and substring-matching it.
    @Test func filmSourcesFetchByFilmKeyInRankOrder() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(FilmV2(key: "vod|dune|2021", title: "Dune", year: 2021, kind: "movies"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://cdn.example/dune.mkv",
            format: "mkv", sourceSlug: "panel", rank: 5, engineRaw: "vlc"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://cdn.example/dune.mp4",
            format: "mp4", sourceSlug: "panel", rank: 0, engineRaw: "avPlayer"))
        context.insert(FilmSourceV2(
            filmKey: "vod|other|2000", url: "https://cdn.example/other.mp4",
            format: "mp4", sourceSlug: "panel", rank: 0, engineRaw: "avPlayer"))
        try context.save()

        let filmKey = "vod|dune|2021"
        let descriptor = FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.filmKey == filmKey },
            sortBy: [SortDescriptor(\.rank)])
        let sources = try context.fetch(descriptor)
        #expect(sources.map(\.url) == [
            "https://cdn.example/dune.mp4",
            "https://cdn.example/dune.mkv",
        ])
        #expect(sources.map(\.engineRaw) == ["avPlayer", "vlc"])
    }

    /// The per-source query shape behind counts and
    /// per-playlist deletion: sources by sourceSlug.
    @Test func filmSourcesFetchBySourceSlug() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(FilmSourceV2(
            filmKey: "vod|a|2001", url: "https://a.example/a.mp4",
            format: "mp4", sourceSlug: "panel", rank: 0))
        context.insert(FilmSourceV2(
            filmKey: "vod|b|2002", url: "https://b.example/b.mp4",
            format: "mp4", sourceSlug: "archive-films", rank: 0))
        context.insert(FilmSourceV2(
            filmKey: "vod|c|2003", url: "https://c.example/c.mp4",
            format: "mp4", sourceSlug: "panel", rank: 0))
        try context.save()

        let slug = "panel"
        let descriptor = FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.sourceSlug == slug })
        let sources = try context.fetch(descriptor)
        #expect(Set(sources.map(\.filmKey)) == ["vod|a|2001", "vod|c|2003"])
    }

    /// A channel's origins are one fetch by channelKey, in
    /// rank order — bounded by construction (one channel),
    /// where v1 decoded originsJSON per access.
    @Test func channelOriginsFetchByChannelKeyInRankOrder() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(ChannelOriginV2(
            channelKey: "ch-1", url: "https://edge2.example/ch1.m3u8", rank: 1))
        context.insert(ChannelOriginV2(
            channelKey: "ch-1", url: "https://edge1.example/ch1.m3u8", rank: 0))
        context.insert(ChannelOriginV2(
            channelKey: "ch-2", url: "https://edge1.example/ch2.m3u8", rank: 0))
        try context.save()

        let channelKey = "ch-1"
        let descriptor = FetchDescriptor<ChannelOriginV2>(
            predicate: #Predicate { $0.channelKey == channelKey },
            sortBy: [SortDescriptor(\.rank)])
        let origins = try context.fetch(descriptor)
        #expect(origins.map(\.url) == [
            "https://edge1.example/ch1.m3u8",
            "https://edge2.example/ch1.m3u8",
        ])
        // The unique id carries the rank: identity is
        // namespaced by construction (L4).
        #expect(origins.map(\.id) == ["ch-1#0", "ch-1#1"])
    }

    // MARK: - Programmes

    /// The window fetch's shape: one channel's programmes by
    /// the single-condition predicate, sorted by start via
    /// the (channelId, start) index; the time window itself
    /// is applied in Swift over the fetched rows (the house
    /// predicate rule, L2).
    @Test func programmeFetchByChannelSortedByStart() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        context.insert(ProgrammeV2(
            channelId: "ch1", title: "Later", start: t0.addingTimeInterval(3600),
            end: t0.addingTimeInterval(7200)))
        context.insert(ProgrammeV2(
            channelId: "ch1", title: "Earlier", start: t0,
            end: t0.addingTimeInterval(3600)))
        context.insert(ProgrammeV2(
            channelId: "ch2", title: "Other channel", start: t0,
            end: t0.addingTimeInterval(3600)))
        try context.save()

        let channelId = "ch1"
        let descriptor = FetchDescriptor<ProgrammeV2>(
            predicate: #Predicate { $0.channelId == channelId },
            sortBy: [SortDescriptor(\.start)])
        let programmes = try context.fetch(descriptor)
        #expect(programmes.map(\.title) == ["Earlier", "Later"])
    }

    // MARK: - Identity

    /// Re-inserting a film key replaces the row; it never
    /// duplicates it. Refresh and dedupe both stand on this.
    @Test func duplicateFilmKeyReplacesRatherThanDuplicates() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(FilmV2(key: "vod|dune|2021", title: "Dune", year: 2021, kind: "movies"))
        try context.save()
        context.insert(FilmV2(key: "vod|dune|2021", title: "Dune", year: 2021, kind: "movies"))
        try context.save()

        let count = try context.fetchCount(FetchDescriptor<FilmV2>())
        #expect(count == 1)
    }

    /// THE L4 test: the same bare key under two kinds is two
    /// entries (v1's collision made it one, silently); the
    /// same kind + key re-inserted is still one.
    @Test func tmdbCacheKeysAreNamespacedByKind() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(TmdbCacheEntryV2(kind: "meta", key: "Dune", json: "{}"))
        context.insert(TmdbCacheEntryV2(kind: "providers", key: "Dune", json: "{}"))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<TmdbCacheEntryV2>()) == 2)

        context.insert(TmdbCacheEntryV2(kind: "meta", key: "Dune", json: "{\"x\":1}"))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<TmdbCacheEntryV2>()) == 2)
        #expect(TmdbCacheEntryV2.storeKey(kind: "meta", key: "Dune") == "meta|Dune")
    }

    // MARK: - Stored kind

    /// Kind is fetched as stored — the mode filter's read
    /// shape (equality on kind, title order from the
    /// compound index) with no classification at read time.
    @Test func filmsFetchByStoredKindInTitleOrder() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(FilmV2(key: "vod|zulu|2010", title: "Zulu", year: 2010, kind: "tv"))
        context.insert(FilmV2(key: "vod|alpha|2011", title: "Alpha", year: 2011, kind: "tv"))
        context.insert(FilmV2(key: "vod|beta|2012", title: "Beta", year: 2012, kind: "movies"))
        try context.save()

        let kind = "tv"
        let descriptor = FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.kind == kind },
            sortBy: [SortDescriptor(\.title)])
        let films = try context.fetch(descriptor)
        #expect(films.map(\.title) == ["Alpha", "Zulu"])
    }

    // MARK: - Resume scalars

    /// The Continue Watching display record round-trips as
    /// scalar fields — the row renders with no JSON decode
    /// and no catalog lookup (B.8.9).
    @Test func resumeDisplayRecordRoundTripsAsScalars() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(ResumePositionV2(
            key: "vod|dune|2021", positionSeconds: 612, durationSeconds: 9_360,
            title: "Dune", year: 2021, posterURL: "https://img.example/dune.jpg",
            // Named, not the active id in shared
            // UserDefaults: a parallel profile suite
            // holding one there re-keys this row under it
            // (Dec 11, 2026 CI, 774/776).
            group: "Movies", profileId: ""))
        try context.save()

        let key = "vod|dune|2021"
        let descriptor = FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.key == key })
        let rows = try context.fetch(descriptor)
        #expect(rows.count == 1)
        #expect(rows.first?.title == "Dune")
        #expect(rows.first?.positionSeconds == 612)
        #expect(rows.first?.posterURL == "https://img.example/dune.jpg")
    }
}
