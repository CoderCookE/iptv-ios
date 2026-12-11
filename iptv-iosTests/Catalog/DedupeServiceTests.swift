// DedupeServiceTests.swift
//
// Milestone 5 of the rebuild (docs/REBUILD.md B.7): the
// v2 dedupe pass — v1's FilmDedupeTests ported to
// records. Duplicate FilmV2 rows (the same title keyed
// apart by a year one listing carries and another
// doesn't, or by title whitespace) merge into one entry
// with all sources as FilmSourceV2 records, and resume
// rows follow the survivor.
//
// The pure rule is tested over identity values; the
// store pass is tested end-to-end on an in-memory v2
// container. The executor law has its own suite
// (DedupeProbeTests).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct DedupeRuleV2Tests {

    private func identity(
        _ key: String, _ title: String, _ year: Int,
        kind: String = "movies", sources: Int = 1
    ) -> FilmDedupeV2.FilmIdentity {
        FilmDedupeV2.FilmIdentity(
            key: key, title: title, year: year, kind: kind, sourceCount: sources)
    }

    /// The screenshot's shape: one title, listed with a
    /// year, without a year, and with sloppy whitespace —
    /// one entry, the known year canonical, the
    /// year-carrying row the survivor.
    @Test func yearAndWhitespaceVariantsMergeToOneEntry() {
        let entries = FilmDedupeV2.canonicalEntries(for: [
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

    // Dec 10, 2026, deferred #1: candidates found by
    // hash must produce EXACTLY the whole-catalog
    // entries. Written, not run.

    private func candidates(
        _ films: [FilmDedupeV2.FilmIdentity], pageSize: Int
    ) -> [FilmDedupeV2.FilmIdentity] {
        // The pass's own shape, pages and all: hashes
        // page by page, then identities page by page, so
        // a group straddling a boundary is the test, not
        // an accident.
        var hashes: [UInt64] = []
        for start in stride(from: 0, to: films.count, by: pageSize) {
            for film in films[start..<min(start + pageSize, films.count)] {
                hashes.append(FilmDedupeV2.groupHash(
                    title: film.title, kind: film.kind))
            }
        }
        let multi = FilmDedupeV2.multiGroupHashes(
            sortedHashes: hashes.sorted())
        var seen: Set<String> = []
        var out: [FilmDedupeV2.FilmIdentity] = []
        for start in stride(from: 0, to: films.count, by: pageSize) {
            for film in films[start..<min(start + pageSize, films.count)]
            where FilmDedupeV2.isCandidate(film, multiHashes: multi)
                && seen.insert(film.key).inserted {
                out.append(film)
            }
        }
        return out
    }

    @Test func candidatesEqualTheWholeCatalogPass() {
        var films: [FilmDedupeV2.FilmIdentity] = [
            // A duplicate group whose members sit pages apart.
            identity("vod|american gladiators|0", "American Gladiators", 0),
            // A lone canonical film: never a candidate.
            identity("vod|lone film|2001", "Lone Film", 2001),
            // A lone re-key: sloppy whitespace in the key.
            identity("vod|sloppy  title|1999", "Sloppy  Title", 1999),
            // Kind twins share a merge key, not a group.
            identity("vod|twin|2010", "Twin", 2010),
            identity("vod|twin|2010|tv-row", "Twin", 2010, kind: "tv"),
            // Episodes stay distinct entries.
            identity("vod|show s01e01|2020|s01e01", "Show S01E01", 2020, kind: "tv"),
            identity("vod|show s01e02|2020|s01e02", "Show S01E02", 2020, kind: "tv"),
            identity("vod|american gladiators|2008", "American Gladiators", 2008),
            identity("vod|american  gladiators|2008", "American  Gladiators", 2008),
            // Two known years plus year 0: candidates, no entry.
            identity("vod|some show|1989", "Some Show", 1989, kind: "tv"),
            identity("vod|some show|2008", "Some Show", 2008, kind: "tv"),
            identity("vod|some show|0", "Some Show", 0, kind: "tv"),
        ]
        // Canonical filler, so boundaries fall everywhere.
        for index in 0..<40 {
            films.insert(identity(
                "vod|filler \(index)|2000", "Filler \(index)", 2000),
                at: min(index * 2, films.count))
        }
        let whole = FilmDedupeV2.canonicalEntries(for: films)
        for pageSize in [1, 2, 3, 7, 1000] {
            let found = candidates(films, pageSize: pageSize)
            #expect(FilmDedupeV2.canonicalEntries(for: found) == whole)
            // Bounded shape: filler never held.
            #expect(found.count < films.count / 2)
            #expect(!found.contains { $0.title.hasPrefix("Filler") })
        }
    }

    @Test func hashAndMultiLogic() {
        #expect(FilmDedupeV2.groupHash(title: "A  Film", kind: "movies")
            == FilmDedupeV2.groupHash(title: "a film", kind: "movies"))
        #expect(FilmDedupeV2.groupHash(title: "A Film", kind: "movies")
            != FilmDedupeV2.groupHash(title: "A Film", kind: "tv"))
        #expect(FilmDedupeV2.multiGroupHashes(
            sortedHashes: [1, 2, 2, 3, 4, 4, 4]) == [2, 4])
        #expect(FilmDedupeV2.multiGroupHashes(sortedHashes: []).isEmpty)
        #expect(FilmDedupeV2.singleFinalKey(title: "Lone  Film", year: 0)
            == "vod|lone film|0")
    }

    /// Two genuinely different years stay distinct, and a
    /// year-0 row between them stays its own entry rather
    /// than guessing a year.
    @Test func twoKnownYearsStayDistinctAndYearZeroStaysSeparate() {
        let entries = FilmDedupeV2.canonicalEntries(for: [
            identity("vod|some show|1989", "Some Show", 1989, kind: "tv"),
            identity("vod|some show|2008", "Some Show", 2008, kind: "tv"),
            identity("vod|some show|0", "Some Show", 0, kind: "tv"),
        ])
        #expect(entries.isEmpty)
    }

    /// Kind is part of the identity: a film and a series
    /// of the same name and year do not merge.
    @Test func kindKeepsEntriesApart() {
        let entries = FilmDedupeV2.canonicalEntries(for: [
            identity("vod|name|2008", "Name", 2008, kind: "movies"),
            identity("vod|name|0", "Name", 0, kind: "tv"),
        ])
        #expect(entries.isEmpty)
    }

    /// Episodes are distinct entries: same show, different
    /// SxxExx markers never merge, even with a year-0 twin.
    /// The keys are the ones ingest actually stamps -
    /// mergeKey carries the marker as its own component
    /// ("vod|show s01e01|0|s01e01") - because a key
    /// without it is a row no load can produce, and the
    /// pass quite rightly re-keys such a row to the
    /// canonical key a fresh parse matches (Dec 11, 2026,
    /// first CI run: the hand-written keys here omitted
    /// the marker, and the two single-member re-keys were
    /// the rule working, not episodes merging).
    @Test func episodeMarkersStayDistinct() {
        let entries = FilmDedupeV2.canonicalEntries(for: [
            identity(FilmParserV2.mergeKey(title: "Show S01E01", year: 0),
                     "Show S01E01", 0, kind: "tv"),
            identity(FilmParserV2.mergeKey(title: "Show S01E02", year: 0),
                     "Show S01E02", 0, kind: "tv"),
        ])
        #expect(entries.isEmpty)
        // And a marker-less key really is re-keyed, alone,
        // to its own episode's canonical key - never into
        // the other episode.
        let rekeyed = FilmDedupeV2.canonicalEntries(for: [
            identity("vod|show s01e01|0", "Show S01E01", 0, kind: "tv"),
            identity("vod|show s01e02|0", "Show S01E02", 0, kind: "tv"),
        ])
        #expect(rekeyed.map(\.finalKey) == [
            FilmParserV2.mergeKey(title: "Show S01E01", year: 0),
            FilmParserV2.mergeKey(title: "Show S01E02", year: 0),
        ])
        #expect(rekeyed.allSatisfy { $0.memberKeys.count == 1 })
    }

    /// A lone film with a clean key needs no work.
    @Test func cleanCatalogueProducesNoEntries() {
        let entries = FilmDedupeV2.canonicalEntries(for: [
            identity("vod|alpha|2001", "Alpha", 2001),
            identity("vod|beta|2002", "Beta", 2002),
        ])
        #expect(entries.isEmpty)
    }

    /// Survivor preference after the canonical year: a
    /// whitespace-clean title beats a sloppy one, then
    /// most sources, then the smallest key.
    @Test func survivorPreferenceOrder() {
        let clean = FilmDedupeV2.canonicalEntries(for: [
            identity("vod|dup  film|2010", "Dup  Film", 2010, sources: 9),
            identity("vod|dup film|2010", "Dup Film", 2010, sources: 1),
        ])
        #expect(clean.first?.survivorKey == "vod|dup film|2010")

        let mostSources = FilmDedupeV2.canonicalEntries(for: [
            identity("vod|dup film|0", "Dup Film", 0, sources: 1),
            identity("vod|dup film|2010", "Dup Film", 2010, sources: 3),
        ])
        #expect(mostSources.first?.survivorKey == "vod|dup film|2010")
    }
}

@Suite(.serialized)
struct DedupeServiceTests {

    private func makeContainer() throws -> ModelContainer {
        try RebuildSchema.makeContainer(inMemory: true)
    }

    /// This store's own bookkeeping: the completion
    /// fingerprint describes one store, and the standard
    /// defaults would let another test's same-sized
    /// catalog stamp this one done (Dec 11, 2026, first
    /// CI run).
    private func freshDefaults() -> UserDefaults {
        let name = "catalog.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeService(_ container: ModelContainer) -> DedupeService {
        DedupeService(container: container, defaults: freshDefaults())
    }

    private func insertFilm(
        _ context: ModelContext, key: String, title: String, year: Int,
        group: String = "Action", kind: String = "movies",
        genres: String = "", url: String, slug: String = "v1"
    ) {
        context.insert(FilmV2(
            key: key, title: title, year: year, group: group, kind: kind,
            genreKeys: genres, nameSearch: title.lowercased(),
            isPlayable: true, primaryURL: url, primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: key, url: url, format: "mp4", sourceSlug: slug,
            rank: 0, engineRaw: "avPlayer"))
    }

    @Test func storePassMergesDuplicatesAndMigratesResumes() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertFilm(context, key: "vod|american gladiators|0",
                   title: "American Gladiators", year: 0,
                   genres: ";Drama;", url: "https://x/1.mp4")
        insertFilm(context, key: "vod|american gladiators|2008",
                   title: "American Gladiators", year: 2008,
                   genres: ";Action;", url: "https://x/2.mp4")
        insertFilm(context, key: FilmParserV2.mergeKey(title: "American  Gladiators", year: 2008),
                   title: "American  Gladiators", year: 2008,
                   url: "https://x/3.mp4")
        insertFilm(context, key: "vod|solo|1999", title: "Solo", year: 1999,
                   url: "https://x/9.mp4")
        // The resume sits on the year-0 key; an OLDER row
        // already sits on the survivor's key — the newer
        // (migrating) row wins the contest.
        context.insert(ResumePositionV2(
            key: "vod|american gladiators|0", positionSeconds: 42,
            updatedAt: Date(timeIntervalSince1970: 2000), title: "American Gladiators",
            // Named: the active id is shared UserDefaults
            // a parallel suite may be holding (Dec 11 CI).
            profileId: ""))
        context.insert(ResumePositionV2(
            key: "vod|american gladiators|2008", positionSeconds: 7,
            updatedAt: Date(timeIntervalSince1970: 1000), title: "American Gladiators",
            profileId: ""))
        try context.save()

        let outcome = await makeService(container).run()
        #expect(outcome.ranOnMainThread == false)
        #expect(outcome.entriesMerged == 1)
        #expect(outcome.rowsDeleted == 2)
        #expect(outcome.resumesRekeyed == 1)
        // Batched saves: one merge entry is far below the
        // batch size, so the whole pass is ONE final save —
        // not a save per entry.
        #expect(outcome.saves == 1)

        let check = ModelContext(container)
        let films = try check.fetch(FetchDescriptor<FilmV2>())
        #expect(films.count == 2)
        let merged = try #require(films.first { $0.key == "vod|american gladiators|2008" })
        #expect(merged.year == 2008)
        // Genres unioned, canonical order.
        #expect(merged.genreKeys == ";Action;Drama;")
        // Sources are records under the survivor's final
        // key, unioned by URL.
        let mergedKey = merged.key
        let sources = try check.fetch(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.filmKey == mergedKey }))
        #expect(Set(sources.map(\.url)) == ["https://x/1.mp4", "https://x/2.mp4", "https://x/3.mp4"])
        #expect(sources.allSatisfy { $0.id == "\($0.filmKey)#\($0.url)" })
        // No orphan source records survive for merged-away
        // film keys.
        #expect(try check.fetchCount(FetchDescriptor<FilmSourceV2>()) == 4)
        let resumes = try check.fetch(FetchDescriptor<ResumePositionV2>())
        #expect(resumes.map(\.key) == ["vod|american gladiators|2008"])
        #expect(resumes.first?.positionSeconds == 42)
    }

    /// Idempotent: a second pass over the merged catalog
    /// finds nothing to do and writes nothing.
    @Test func storePassIsIdempotent() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertFilm(context, key: "vod|dup|0", title: "Dup", year: 0, url: "https://x/1.mp4")
        insertFilm(context, key: "vod|dup|2010", title: "Dup", year: 2010, url: "https://x/2.mp4")
        try context.save()

        let service = makeService(container)
        _ = await service.run()
        let second = await service.run()
        #expect(second.entriesMerged == 0)
        #expect(second.rowsDeleted == 0)
        #expect(second.saves == 0)
        // The second run above may be the completion
        // fingerprint answering, so idempotence is also
        // pinned the hard way: a service with no
        // bookkeeping at all walks the merged catalog and
        // still finds nothing to do.
        let unbookkept = await makeService(container).run()
        #expect(unbookkept.entriesMerged == 0)
        #expect(unbookkept.rowsDeleted == 0)
        #expect(unbookkept.saves == 0)
        let check = ModelContext(container)
        let films = try check.fetch(FetchDescriptor<FilmV2>())
        #expect(films.count == 1)
        #expect(try check.fetchCount(FetchDescriptor<FilmSourceV2>()) == 2)
    }

    /// Single-flight (B.3.4): two callers racing the same
    /// pass share ONE run — the merges happen once, not
    /// twice, and both callers see the same outcome.
    @Test func concurrentCallersJoinOneRun() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertFilm(context, key: "vod|dup|0", title: "Dup", year: 0, url: "https://x/1.mp4")
        insertFilm(context, key: "vod|dup|2010", title: "Dup", year: 2010, url: "https://x/2.mp4")
        try context.save()

        let service = makeService(container)
        async let first = service.run()
        async let second = service.run()
        let outcomes = await (first, second)
        #expect(outcomes.0 == outcomes.1)
        #expect(outcomes.0.entriesMerged == 1)
        let check = ModelContext(container)
        #expect(try check.fetchCount(FetchDescriptor<FilmV2>()) == 1)
    }

    /// The kind-twin collision: mergeKey carries no kind,
    /// so a film and a series of the same name and year
    /// share a canonical key. The movie below (sloppy
    /// double-space title, so its stored key is the
    /// un-normalised one) can never take the canonical
    /// key — the series already holds it — so its re-key
    /// is blocked. The pass must do no work for the entry
    /// at all: no merge counted, no writes, no save — on
    /// the first pass and on every later one.
    @Test func kindTwinBlockedRekeyIsSkippedWithoutWrites() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertFilm(context, key: FilmParserV2.mergeKey(title: "Name  X", year: 2008),
                   title: "Name  X", year: 2008, group: "Action",
                   kind: "movies", url: "https://x/m.mp4")
        insertFilm(context, key: FilmParserV2.mergeKey(title: "Name X", year: 2008),
                   title: "Name X", year: 2008, group: "TV",
                   kind: "tv", url: "https://x/t.mp4")
        try context.save()

        let service = makeService(container)
        for _ in 0..<2 {
            let outcome = await service.run()
            #expect(outcome.entriesMerged == 0)
            #expect(outcome.rowsDeleted == 0)
            #expect(outcome.saves == 0)
            let check = ModelContext(container)
            let films = try check.fetch(FetchDescriptor<FilmV2>())
            #expect(films.count == 2)
            let movie = films.first { $0.group == "Action" }
            #expect(movie?.key == FilmParserV2.mergeKey(title: "Name  X", year: 2008))
            let series = films.first { $0.group == "TV" }
            #expect(series?.key == FilmParserV2.mergeKey(title: "Name X", year: 2008))
        }
    }
}

/// The completion signal: only a pass that changed the
/// store bumps the count On Demand observes — a no-op
/// pass owes no catalog reload.
@Suite(.serialized)
@MainActor
struct DedupeCompletionV2Tests {

    @Test func changedPassBumpsTheCount() {
        let completion = FilmDedupeCompletionV2()
        completion.record(outcome: FilmDedupeOutcomeV2(entriesMerged: 3, rowsDeleted: 2))
        #expect(completion.changedPasses == 1)
        completion.record(outcome: FilmDedupeOutcomeV2(entriesMerged: 1))
        #expect(completion.changedPasses == 2)
    }

    @Test func noOpPassDoesNotBumpTheCount() {
        let completion = FilmDedupeCompletionV2()
        completion.record(outcome: FilmDedupeOutcomeV2())
        #expect(completion.changedPasses == 0)
    }
}
