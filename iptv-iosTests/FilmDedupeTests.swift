// FilmDedupeTests.swift
//
// Tests for the film dedupe rule and pass (FilmDedupe.swift):
// duplicate VodFilm rows — the same title keyed apart by a
// year one listing carries and another doesn't, or by title
// whitespace — merge into one entry with all sources, and
// resume rows follow the survivor. The pure rule is tested
// over identity values; the store pass is tested end-to-end
// on an in-memory container, including its executor.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct FilmDedupeTests {

    // MARK: - The pure rule

    private func identity(_ key: String, _ title: String, _ year: Int,
                          kind: String = "movies", sources: Int = 1) -> FilmDedupe.FilmIdentity {
        FilmDedupe.FilmIdentity(key: key, title: title, year: year, kind: kind, sourceCount: sources)
    }

    /// The screenshot's shape: one title, listed with a year,
    /// without a year, and with sloppy whitespace — one entry,
    /// the known year canonical, the year-carrying row the
    /// survivor.
    @Test func yearAndWhitespaceVariantsMergeToOneEntry() {
        let entries = FilmDedupe.canonicalEntries(for: [
            identity("vod|american gladiators|0", "American Gladiators", 0),
            identity("vod|american gladiators|2008", "American Gladiators", 2008),
            identity("vod|american  gladiators|2008", "American  Gladiators", 2008),
        ])
        #expect(entries.count == 1)
        #expect(entries[0].canonicalYear == 2008)
        #expect(entries[0].survivorKey == "vod|american gladiators|2008")
        #expect(entries[0].finalKey == "vod|american gladiators|2008")
        #expect(entries[0].memberKeys.count == 3)
    }

    /// Two genuinely different years stay distinct, and a
    /// year-0 row between them stays its own entry rather
    /// than guessing a year.
    @Test func twoKnownYearsStayDistinctAndYearZeroStaysSeparate() {
        let entries = FilmDedupe.canonicalEntries(for: [
            identity("vod|some show|1989", "Some Show", 1989, kind: "tv"),
            identity("vod|some show|2008", "Some Show", 2008, kind: "tv"),
            identity("vod|some show|0", "Some Show", 0, kind: "tv"),
        ])
        #expect(entries.isEmpty)
    }

    /// Kind is part of the identity: a film and a series of
    /// the same name and year do not merge.
    @Test func kindKeepsEntriesApart() {
        let entries = FilmDedupe.canonicalEntries(for: [
            identity("vod|name|2008", "Name", 2008, kind: "movies"),
            identity("vod|name|0", "Name", 0, kind: "tv"),
        ])
        #expect(entries.isEmpty)
    }

    /// Episodes are distinct entries: same show, different
    /// SxxExx markers never merge, even with a year-0 twin.
    @Test func episodeMarkersStayDistinct() {
        let entries = FilmDedupe.canonicalEntries(for: [
            identity("vod|show s01e01|0", "Show S01E01", 0, kind: "tv"),
            identity("vod|show s01e02|0", "Show S01E02", 0, kind: "tv"),
        ])
        #expect(entries.isEmpty)
    }

    /// A lone film with a clean key needs no work.
    @Test func cleanCatalogueProducesNoEntries() {
        let entries = FilmDedupe.canonicalEntries(for: [
            identity("vod|alpha|2001", "Alpha", 2001),
            identity("vod|beta|2002", "Beta", 2002),
        ])
        #expect(entries.isEmpty)
    }

    // MARK: - The store pass

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: VodFilm.self, VodResume.self, configurations: config)
    }

    private func film(_ key: String, _ title: String, year: Int, url: String) -> VodFilm {
        VodFilm(
            key: key, title: title, year: year, group: "Action",
            fileURL: url, format: "mp4",
            sources: [VodFilmSource(url: url, format: "mp4", playlistSlug: "v1")])
    }

    @Test func storePassMergesDuplicatesAndMigratesResumes() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(film("vod|american gladiators|0", "American Gladiators", year: 0, url: "https://x/1.mp4"))
        context.insert(film("vod|american gladiators|2008", "American Gladiators", year: 2008, url: "https://x/2.mp4"))
        context.insert(film(
            VodParser.mergeKey(title: "American  Gladiators", year: 2008),
            "American  Gladiators", year: 2008, url: "https://x/3.mp4"))
        context.insert(film("vod|solo|1999", "Solo", year: 1999, url: "https://x/9.mp4"))
        context.insert(VodResume(key: "vod|american gladiators|0", positionSeconds: 42, updatedAt: Date()))
        try context.save()

        let outcome = await FilmDedupeStores.store(for: container).dedupe()
        #expect(outcome.ranOnMainThread == false)
        #expect(outcome.entriesMerged == 1)
        #expect(outcome.rowsDeleted == 2)
        #expect(outcome.resumesRekeyed == 1)
        // Batched saves: one merge entry is far below the
        // batch size, so the whole pass is ONE final save —
        // not a save per entry.
        #expect(outcome.saves == 1)

        let films = try context.fetch(FetchDescriptor<VodFilm>())
        #expect(films.count == 2)
        let merged = films.first { $0.key == "vod|american gladiators|2008" }
        #expect(merged != nil)
        #expect(merged?.year == 2008)
        #expect(Set(merged?.sources.map(\.url) ?? []) == ["https://x/1.mp4", "https://x/2.mp4", "https://x/3.mp4"])
        let resumes = try context.fetch(FetchDescriptor<VodResume>())
        #expect(resumes.map(\.key) == ["vod|american gladiators|2008"])
        #expect(resumes.first?.positionSeconds == 42)
    }

    /// Idempotent: a second pass over the merged catalog
    /// finds nothing to do and writes nothing.
    @Test func storePassIsIdempotent() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(film("vod|dup|0", "Dup", year: 0, url: "https://x/1.mp4"))
        context.insert(film("vod|dup|2010", "Dup", year: 2010, url: "https://x/2.mp4"))
        try context.save()

        let store = FilmDedupeStores.store(for: container)
        _ = await store.dedupe()
        let second = await store.dedupe()
        #expect(second.entriesMerged == 0)
        #expect(second.rowsDeleted == 0)
        #expect(second.saves == 0)
        let films = try context.fetch(FetchDescriptor<VodFilm>())
        #expect(films.count == 1)
        #expect(Set(films[0].sources.map(\.url)) == ["https://x/1.mp4", "https://x/2.mp4"])
    }

    /// The kind-twin collision: mergeKey carries no kind, so
    /// a film and a series of the same name and year share a
    /// canonical key. The movie below (sloppy double-space
    /// title, so its stored key is the un-normalised one)
    /// can never take the canonical key — the series already
    /// holds it — so its re-key is blocked. The pass must
    /// TERMINATE on this shape and, once blocked, do no work
    /// for the entry at all: no merge counted, no writes, no
    /// save — on the first pass and on every later one. (It
    /// used to re-process the entry fully, save included,
    /// on every pass forever.)
    @Test func kindTwinBlockedRekeyIsSkippedWithoutWrites() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // The movie: kind "movies" (group "Action"), stored
        // under the key a parse of its sloppy title produced.
        context.insert(VodFilm(
            key: VodParser.mergeKey(title: "Name  X", year: 2008),
            title: "Name  X", year: 2008, group: "Action",
            fileURL: "https://x/m.mp4", format: "mp4",
            sources: [VodFilmSource(url: "https://x/m.mp4", format: "mp4", playlistSlug: "v1")]))
        // The series twin: kind "tv" (group "TV"), clean
        // title — it legitimately holds the canonical key.
        context.insert(VodFilm(
            key: VodParser.mergeKey(title: "Name X", year: 2008),
            title: "Name X", year: 2008, group: "TV",
            fileURL: "https://x/t.mp4", format: "mp4",
            sources: [VodFilmSource(url: "https://x/t.mp4", format: "mp4", playlistSlug: "v1")]))
        try context.save()

        let store = FilmDedupeStores.store(for: container)
        for _ in 0..<2 {
            let outcome = await store.dedupe()
            #expect(outcome.entriesMerged == 0)
            #expect(outcome.rowsDeleted == 0)
            #expect(outcome.saves == 0)
            let films = try context.fetch(FetchDescriptor<VodFilm>())
            #expect(films.count == 2)
            // Neither row moved: the movie keeps its sloppy
            // key and its one source; the series is untouched.
            let movie = films.first { $0.group == "Action" }
            #expect(movie?.key == VodParser.mergeKey(title: "Name  X", year: 2008))
            #expect(movie?.sources.map(\.url) == ["https://x/m.mp4"])
            let series = films.first { $0.group == "TV" }
            #expect(series?.key == VodParser.mergeKey(title: "Name X", year: 2008))
        }
    }
}

/// The completion signal (PlaylistLoader.swift): only a
/// pass that changed the store bumps the count On Demand
/// observes — a no-op pass owes no catalog reload.
@MainActor
struct FilmDedupeCompletionTests {

    @Test func changedPassBumpsTheCount() {
        let completion = FilmDedupeCompletion()
        completion.record(outcome: FilmDedupeOutcome(entriesMerged: 3, rowsDeleted: 2, resumesRekeyed: 0, saves: 1))
        #expect(completion.changedPasses == 1)
        completion.record(outcome: FilmDedupeOutcome(entriesMerged: 1, rowsDeleted: 0, resumesRekeyed: 0, saves: 1))
        #expect(completion.changedPasses == 2)
    }

    @Test func noOpPassDoesNotBumpTheCount() {
        let completion = FilmDedupeCompletion()
        completion.record(outcome: FilmDedupeOutcome())
        #expect(completion.changedPasses == 0)
    }
}
