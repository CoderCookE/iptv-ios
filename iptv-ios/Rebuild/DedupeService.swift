// DedupeService.swift
//
// The v2 film dedupe pass — Milestone 5 of the rebuild
// (docs/REBUILD.md B.7): v1's FilmDedupe rule and
// FilmDedupeStore, rebuilt over v2 records.
//
// The rule is A.6, verbatim: one entry per normalised
// title + kind + episode marker, with the year resolved
// by the one-known-year rule; survivor preference
// canonical year → whitespace-clean title → most sources
// → smallest key; sources union by URL; genres union;
// resume rows migrate to the survivor, newest wins.
//
// What changes from v1 is only the storage shape, per
// Part B:
//   - Sources are FilmSourceV2 RECORDS. Source counts are
//     an indexed group-by over those records, and a merge
//     rewrites the survivor's source records under its
//     final key (delete the members' records, insert the
//     union) — there is no sourcesJSON to re-encode.
//   - Kind is the STORED kind, stamped at ingest
//     (B.8.11); the pass groups by it and never recomputes
//     it, so a merge cannot move a film between Movies
//     and TV as a side effect.
//   - The reads are bulk from the start (B.8.6): member
//     rows, canonical-key holders, source records and
//     resume rows are fetched once, up front, in key
//     chunks; the apply phase is in-memory work over
//     those results, with the holder set maintained as
//     entries land.
//   - The pass is an actor and SINGLE-FLIGHT (B.3.4): a
//     second caller joins the in-flight run and receives
//     its outcome; no two store-writing passes ever run
//     concurrently through this service.
//   - Saves are batched exactly as v1's were (A.5): one
//     per 50 applied entries and one at the end, zero for
//     a no-op pass.

import Combine
import Foundation
import SwiftData

// MARK: - The pure rule (v1: FilmDedupe)

nonisolated enum FilmDedupeV2 {

    /// Title as the dedupe sees it: lowercased, every
    /// whitespace run collapsed to one space, trimmed.
    static func normalizedTitle(_ title: String) -> String {
        title.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Whether a title's whitespace is already canonical
    /// (single spaces, no leading/trailing) — the survivor
    /// preference for display titles.
    static func isWhitespaceClean(_ title: String) -> Bool {
        title == title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// The pre-year grouping key: normalised title + kind
    /// + episode marker — everything about a film's
    /// identity except the year, which the entry rule
    /// below resolves. The marker is the merge key's own
    /// (FilmParserV2.episodeMarker), so episodes stay
    /// distinct entries exactly as their keys do.
    static func groupKey(title: String, kind: String) -> String {
        let normalized = normalizedTitle(title)
        let episode = FilmParserV2.episodeMarker(in: normalized).map { "|" + $0 } ?? ""
        return "\(normalized)|\(kind)\(episode)"
    }

    /// One stored film, as the pure rule sees it.
    struct FilmIdentity: Equatable {
        var key: String
        var title: String
        var year: Int
        var kind: String
        var sourceCount: Int
    }

    /// One canonical entry: the survivor's identity after
    /// the merge, and every member row's key.
    struct CanonicalEntry: Equatable {
        /// The survivor row's key BEFORE the pass (the row
        /// that stays; its key may be rewritten to
        /// finalKey).
        var survivorKey: String
        /// The key the entry carries after the pass:
        /// mergeKey over the normalised title + canonical
        /// year — the key a fresh parse of the clean title
        /// produces, so later refreshes match it directly.
        var finalKey: String
        var canonicalYear: Int
        var memberKeys: [String]
    }

    /// The pure dedupe rule over identity values. Returns
    /// only the entries that need work (more than one
    /// member, or a single member whose key the pass must
    /// rewrite — a lone year-0 row in a one-known-year
    /// group is already canonical, so singles come back
    /// only when their key differs from the final key).
    static func canonicalEntries(for films: [FilmIdentity]) -> [CanonicalEntry] {
        var groups: [String: [FilmIdentity]] = [:]
        for film in films {
            groups[groupKey(title: film.title, kind: film.kind), default: []].append(film)
        }
        var entries: [CanonicalEntry] = []
        for (_, members) in groups {
            let knownYears = Set(members.map(\.year).filter { $0 != 0 })
            // Partition by the year each member belongs to:
            // its own year, or — for year-0 members — the
            // group's single known year when there is one.
            var byYear: [Int: [FilmIdentity]] = [:]
            for member in members {
                let effectiveYear: Int
                if member.year != 0 {
                    effectiveYear = member.year
                } else if knownYears.count == 1, let only = knownYears.first {
                    effectiveYear = only
                } else {
                    effectiveYear = 0
                }
                byYear[effectiveYear, default: []].append(member)
            }
            for (year, partition) in byYear {
                // Survivor: a row already carrying the
                // canonical year first, then a whitespace-
                // clean title, then most sources, then the
                // smallest key (deterministic).
                let survivor = partition.sorted {
                    ($0.year == year) != ($1.year == year)
                        ? $0.year == year
                        : isWhitespaceClean($0.title) != isWhitespaceClean($1.title)
                            ? isWhitespaceClean($0.title)
                            : $0.sourceCount != $1.sourceCount
                                ? $0.sourceCount > $1.sourceCount
                                : $0.key < $1.key
                }.first!
                let finalKey = FilmParserV2.mergeKey(
                    title: normalizedTitle(survivor.title), year: year)
                let memberKeys = partition.map(\.key).sorted()
                if partition.count > 1 || survivor.key != finalKey {
                    entries.append(CanonicalEntry(
                        survivorKey: survivor.key,
                        finalKey: finalKey,
                        canonicalYear: year,
                        memberKeys: memberKeys))
                }
            }
        }
        return entries.sorted { $0.finalKey < $1.finalKey }
    }
}

// MARK: - Outcome and completion signal

/// What one dedupe pass did.
struct FilmDedupeOutcomeV2: Equatable, Sendable {
    var entriesMerged: Int = 0
    var rowsDeleted: Int = 0
    var resumesRekeyed: Int = 0
    /// Saves performed — batched (see
    /// DedupeConstants.saveBatchSize): a pass that changed
    /// nothing saves zero times, however large the catalog.
    var saves: Int = 0
    /// Executor probe (B.3.2): whether the pass ran on the
    /// main thread. It must not; DedupeProbeTests pin it.
    var ranOnMainThread: Bool = false

    var changedStore: Bool { entriesMerged > 0 }
}

/// The dedupe-completion signal On Demand observes: only
/// a pass that changed the store bumps the count — a
/// no-op pass owes no catalog reload (v1's
/// FilmDedupeCompletion, kept). The host's post-entry
/// sequence and On Demand's own post-load runs record
/// their outcomes here; the view treats a bump as a
/// RailFreeze boundary (B.3.5 / B.4).
@MainActor
final class FilmDedupeCompletionV2: ObservableObject {
    static let shared = FilmDedupeCompletionV2()

    @Published private(set) var changedPasses = 0

    func record(outcome: FilmDedupeOutcomeV2) {
        if outcome.changedStore { changedPasses += 1 }
    }
}

// MARK: - Batching constants

enum DedupeConstants {
    /// Light rows per scan page (v1's scan shape).
    /// TV pages a fifth of the phone's (Dec 10, 2026:
    /// AppleTV5,3 is an A8 with 2 GB and the hard case
    /// for every whole-catalog pass), with a real rest
    /// between pages so the Guide's reads get the store
    /// back regularly, not eventually.
    nonisolated static var scanPageSize: Int {
        #if os(tvOS)
        10_000
        #else
        50_000
        #endif
    }
    nonisolated static var scanRestSeconds: Double {
        #if os(tvOS)
        0.5
        #else
        0
        #endif
    }
    /// Keys per IN fetch (the bulk reads).
    nonisolated static let keyChunkSize = 5000
    /// Entries merged between saves (v1's batch: one save
    /// per batch and one at the end bounds the pass's
    /// commit count at entries/batch + 1).
    nonisolated static let saveBatchSize = 50
}

// MARK: - The service

/// The dedupe pass itself: an actor with its own context
/// per run (B.3.1 / B.3.3), single-flight (B.3.4). Scans
/// the catalog in light pages, applies FilmDedupeV2's
/// pure rule, and for each entry that needs work: unions
/// the members' source records onto the survivor (by
/// URL, best rank first), unions genres, sets the
/// canonical year and key, migrates resume rows, deletes
/// the merged rows — saving in batches, not per entry.
/// A catalog with no duplicates costs one light scan and
/// no writes.
actor DedupeService {

    private let container: ModelContainer
    let probe = ExecutorProbe()
    private var inFlight: (task: Task<FilmDedupeOutcomeV2, Never>, token: UUID)?

    init(container: ModelContainer) {
        self.container = container
    }

    /// Run the pass, or join the run already in flight:
    /// the joiner awaits the owner's outcome instead of
    /// starting a parallel pass over the same store.
    func run() async -> FilmDedupeOutcomeV2 {
        if let inFlight {
            return await inFlight.task.value
        }
        let token = UUID()
        let task = Task<FilmDedupeOutcomeV2, Never> { [weak self] in
            guard let self else { return FilmDedupeOutcomeV2() }
            let outcome = await self.perform()
            await self.clearInFlight(token: token)
            return outcome
        }
        inFlight = (task: task, token: token)
        return await task.value
    }

    private func clearInFlight(token: UUID) {
        if inFlight?.token == token {
            inFlight = nil
        }
    }

    private func perform() async -> FilmDedupeOutcomeV2 {
        probe.record()
        var outcome = FilmDedupeOutcomeV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        // The whole-catalog identity scan never runs
        // beside grouping or enrichment again (the
        // Dec 10 TV log had two store threads and
        // 1.4 GB). Per-instance single-flight was not
        // enough: several instances exist.
        // Safe mode (LaunchSafetyV2): a launch that died
        // early or mid-pass pauses whole-catalog work
        // until Eric resumes it - including the post-load
        // and Settings calls into here, so no side door
        // restarts the suspect.
        guard !BulkWorkPauseV2.isPaused else { return outcome }
        // Twice-stopped hold and the small-memory guard
        // (LaunchSafetyV2): neither stamps completion,
        // both are said plainly in Settings -> Data.
        guard !BulkJobHoldV2.isHeld(BulkJobV2.dedupe),
              !BulkMemoryGuardV2.defers(BulkJobV2.dedupe)
        else { return outcome }
        guard await BulkWorkGateV2.shared.acquire("dedupe") else {
            return outcome
        }
        defer { BulkWorkGateV2.shared.release("dedupe") }
        // Finite and proven (BulkJobBookkeepingV2): an
        // unchanged catalog is not walked again, this
        // launch or any other.
        let fingerprintAtStart = BulkJobBookkeepingV2
            .fingerprint(container: container)
        guard BulkJobBookkeepingV2.shouldRun(
            job: "dedupe", fingerprint: fingerprintAtStart)
        else { return outcome }
        LaunchMarkerV2.noteBulkStarted(job: BulkJobV2.dedupe)
        defer { LaunchMarkerV2.noteBulkFinished(job: BulkJobV2.dedupe) }

        // Light scan: identity fields only, and NO SORT.
        // Eric's Dec 10 trace: this pass burned 140 s of
        // CPU on one background thread for the whole
        // recording and never left the scan — sorted by
        // key, 5,000 rows at a time with an offset, the
        // store re-sorted the whole film catalog under a
        // localised string compare (20 s of
        // CFStringCompareWithOptionsAndLocale as a leaf)
        // for every page, competing with the ingest it was
        // supposed to follow. Nothing here needs an order:
        // identities go into groups, the survivor rule is
        // deterministic on its own (smallest key breaks
        // ties), and entries come back sorted by final
        // key. Unsorted pages of 50,000 light rows.
        var identities: [FilmDedupeV2.FilmIdentity] = []
        var offset = 0
        while true {
            if Task.isCancelled { return outcome }
            let pageStarted = Date()
            var descriptor = FetchDescriptor<FilmV2>()
            descriptor.propertiesToFetch = [\.key, \.title, \.year, \.kind]
            descriptor.fetchLimit = DedupeConstants.scanPageSize
            descriptor.fetchOffset = offset
            let rows: [(key: String, title: String, year: Int, kind: String)] =
                autoreleasepool {
                    probe.record()
                    // A fresh context per page (Dec 10,
                    // 2026 launch audit): one context for
                    // the scan registered all 1.17M films
                    // and held them for the whole pass -
                    // the autoreleasepool never unregisters
                    // a model. The page's models die here;
                    // only the value tuples leave.
                    let pageContext = ModelContext(container)
                    return ((try? pageContext.fetch(descriptor)) ?? []).map {
                        (key: $0.key, title: $0.title, year: $0.year, kind: $0.kind)
                    }
                }
            if rows.isEmpty { break }
            for row in rows {
                identities.append(FilmDedupeV2.FilmIdentity(
                    key: row.key, title: row.title, year: row.year,
                    kind: row.kind, sourceCount: 0))
            }
            offset += rows.count
            if rows.count < DedupeConstants.scanPageSize { break }
            try? await Task.sleep(for: .seconds(
                BulkJobBookkeepingV2.restSeconds(
                    afterWorkSeconds: Date().timeIntervalSince(pageStarted))))
        }

        // The apply phase's own context, made only now:
        // it registers grouped rows and sources, never
        // the whole catalog the scan just walked.
        let context = ModelContext(container)

        // Source counts decide survivors; only groups with
        // more than one member can merge, so count sources
        // only for grouped rows — one indexed pass over
        // FilmSourceV2 for those keys, never a per-film
        // fetch.
        // The group key once per identity: it lowercases,
        // splits and re-scans the title, and the first cut
        // computed it three times per row over 1.17M rows.
        let groupKeys = identities.map {
            FilmDedupeV2.groupKey(title: $0.title, kind: $0.kind)
        }
        var groupSizes: [String: Int] = [:]
        for key in groupKeys { groupSizes[key, default: 0] += 1 }
        var groupedKeys: Set<String> = []
        for (identity, key) in zip(identities, groupKeys)
        where (groupSizes[key] ?? 0) > 1 {
            groupedKeys.insert(identity.key)
        }
        if !groupedKeys.isEmpty {
            var counts: [String: Int] = [:]
            for chunk in keyChunks(groupedKeys) {
                let rows = (try? context.fetch(FetchDescriptor<FilmSourceV2>(
                    predicate: #Predicate { chunk.contains($0.filmKey) }))) ?? []
                for row in rows {
                    counts[row.filmKey, default: 0] += 1
                }
            }
            identities = identities.map { identity in
                var identity = identity
                identity.sourceCount = counts[identity.key] ?? 0
                return identity
            }
        }

        let entries = FilmDedupeV2.canonicalEntries(for: identities)
        guard !entries.isEmpty else {
            BulkJobBookkeepingV2.noteCompleted(
                job: "dedupe",
                fingerprint: BulkJobBookkeepingV2.fingerprint(
                    container: container))
            return outcome
        }

        // BULK READS (B.8.6): every read the apply phase
        // needs happens ONCE, up front, in key chunks: all
        // member rows, all rows holding a canonical key,
        // all source records of member films, and all
        // resume rows the migration can touch. The apply
        // phase below is then pure in-memory work over
        // those results, with the holder set maintained as
        // entries are applied (deletes remove keys,
        // re-keys move them), so sequential visibility
        // between entries of one pass matches the per-entry
        // fetches it replaces.
        func fetchFilmsByKeys(_ keys: [String]) -> [FilmV2] {
            var out: [FilmV2] = []
            for chunk in keyChunks(keys) {
                let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
                    predicate: #Predicate { chunk.contains($0.key) }))) ?? []
                out.append(contentsOf: rows)
            }
            return out
        }
        let allMemberKeys = Array(Set(entries.flatMap(\.memberKeys)))
        let memberRows = fetchFilmsByKeys(allMemberKeys)
        let rowsByKey = Dictionary(uniqueKeysWithValues: memberRows.map { ($0.key, $0) })
        // Keys currently held by ANY row — the re-key
        // holder check. Only final keys are fetched, not
        // the table.
        let allFinalKeys = Array(Set(entries.map(\.finalKey)))
        var holderKeys = Set(fetchFilmsByKeys(allFinalKeys).map(\.key))
        // Source records for every member film, grouped by
        // film key, in (rank, url) order — the order the
        // union and the primary pick both use.
        var sourcesByFilmKey: [String: [FilmSourceV2]] = [:]
        for chunk in keyChunks(allMemberKeys) {
            let rows = (try? context.fetch(FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { chunk.contains($0.filmKey) }))) ?? []
            for row in rows {
                sourcesByFilmKey[row.filmKey, default: []].append(row)
            }
        }
        for key in Array(sourcesByFilmKey.keys) {
            sourcesByFilmKey[key]?.sort { ($0.rank, $0.url) < ($1.rank, $1.url) }
        }
        // Resume rows the migration can touch: rows on any
        // away key (a member key that will stop existing)
        // and rows already on a final key (the kept-row
        // contest).
        var resumeKeys = Set(allMemberKeys)
        resumeKeys.formUnion(allFinalKeys)
        var resumesByKey: [String: [ResumePositionV2]] = [:]
        for chunk in keyChunks(resumeKeys) {
            let rows = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
                predicate: #Predicate { chunk.contains($0.contentKey) }))) ?? []
            for row in rows {
                resumesByKey[row.contentKey, default: []].append(row)
            }
        }

        // Batched-save bookkeeping: `dirty` is set by every
        // entry that changed anything; saves happen every
        // saveBatchSize entries and once at the end.
        var dirty = false
        var saveFailed = false
        var entriesSinceSave = 0
        for entry in entries {
            if Task.isCancelled { break }
            let rows = entry.memberKeys.compactMap { rowsByKey[$0] }
            guard let survivor = rowsByKey[entry.survivorKey] else { continue }
            // A single-member entry exists ONLY for its
            // re-key (see canonicalEntries: singles come
            // back when their key differs from the final
            // key). When the canonical key is already held
            // by a row outside the entry (the kind-twin
            // case: mergeKey carries no kind, so a film and
            // a series of the same name and year share
            // one), the re-key will be skipped — so skip
            // the whole entry, before any write. Without
            // this, such an entry was fully re-processed on
            // EVERY pass, forever: idempotent in result,
            // never in cost. With it, a blocked entry costs
            // the pass nothing at all — the holder set is
            // already in memory.
            if entry.memberKeys.count == 1, survivor.key != entry.finalKey,
               holderKeys.contains(entry.finalKey) {
                continue
            }
            // The key the survivor actually carries out of
            // this pass (the re-key is skipped on a
            // kind-twin collision, exactly as above).
            let survivorFinalKey: String
            if survivor.key != entry.finalKey, !holderKeys.contains(entry.finalKey) {
                survivorFinalKey = entry.finalKey
            } else {
                survivorFinalKey = survivor.key
            }

            // Union the sources by URL, best rank first.
            // The survivor's own records lead, then the
            // other members' in key order — v1's order.
            let ordered = [survivor] + rows
                .filter { $0.key != entry.survivorKey }
                .sorted { $0.key < $1.key }
            var seenURLs = Set<String>()
            var unioned: [FilmSourceV2] = []
            for row in ordered {
                for source in sourcesByFilmKey[row.key] ?? []
                where !seenURLs.contains(source.url) {
                    seenURLs.insert(source.url)
                    unioned.append(source)
                }
            }
            unioned.sort { ($0.rank, $0.url) < ($1.rank, $1.url) }

            // Union the genres (canonical order first, as
            // ingest stores them; any non-canonical value
            // keeps its place after, sorted).
            var genreSet = Set<String>()
            for row in ordered {
                genreSet.formUnion(IngestProjection.keys(in: row.genreKeys))
            }
            let unionedGenres = FilmGenresV2.canonical.filter { genreSet.contains($0) }
                + genreSet.subtracting(FilmGenresV2.canonical).sorted()

            // Rewrite the source records under the
            // survivor's final key: delete every member
            // record, insert the union as fresh records.
            // (A source record's id embeds its film key, so
            // a re-keyed survivor's records must be rebuilt
            // under the new key — records carry no user
            // data, so rebuilding them loses nothing.)
            let unionValues = unioned.map { source in
                FilmSourceV2(
                    filmKey: survivorFinalKey, url: source.url,
                    format: source.format, sourceSlug: source.sourceSlug,
                    posterURL: source.posterURL,
                    durationSec: source.durationSec,
                    userAgent: source.userAgent, referer: source.referer,
                    rank: source.rank, engineRaw: source.engineRaw)
            }
            for row in ordered {
                for source in sourcesByFilmKey[row.key] ?? [] {
                    context.delete(source)
                }
                sourcesByFilmKey[row.key] = nil
            }
            for record in unionValues {
                context.insert(record)
            }
            sourcesByFilmKey[survivorFinalKey] = unionValues

            // The survivor's stored fields: canonical year,
            // unioned genres, and the roll-ups recomputed
            // from the union (primary, playability,
            // WEBM-only) — the same recompute ingest does.
            survivor.year = entry.canonicalYear
            survivor.genreKeys = IngestProjection.paddedKeys(unionedGenres)
            let best = unionValues.first
            survivor.primaryURL = best?.url ?? ""
            survivor.primaryFormat = best?.format ?? ""
            survivor.isPlayable = IngestProjection.filmIsPlayable(
                engineRaws: unionValues.map(\.engineRaw))
            survivor.isWebmOnly = IngestProjection.filmIsWebmOnly(
                formats: unionValues.map(\.format))
            if let best, !best.posterURL.isEmpty {
                survivor.posterURL = best.posterURL
            }
            if survivor.durationSec == 0, let best {
                survivor.durationSec = best.durationSec
            }
            survivor.fetchedAt = Date()
            if survivor.key != survivorFinalKey {
                holderKeys.remove(survivor.key)
                survivor.key = survivorFinalKey
                holderKeys.insert(survivorFinalKey)
            }

            // Migrate resume rows from every key that will
            // no longer exist — the merged-away members'
            // keys, and the survivor's own old key when it
            // was re-keyed.
            let awayKeys = Set(entry.memberKeys.filter { $0 != survivorFinalKey })
            if !awayKeys.isEmpty {
                let resumes = awayKeys.flatMap { resumesByKey[$0] ?? [] }
                // Per profile: each profile's place contests
                // only its own, and the re-key keeps the owner.
                var keptByProfile: [String: ResumePositionV2] = [:]
                for row in resumesByKey[survivorFinalKey] ?? [] {
                    keptByProfile[row.profileId] = row
                }
                for resume in resumes {
                    if let keptResume = keptByProfile[resume.profileId] {
                        if resume.updatedAt > keptResume.updatedAt {
                            context.delete(keptResume)
                            resume.contentKey = survivorFinalKey
                            resume.key = HistoryProfileV2.key(
                                profileId: resume.profileId,
                                contentKey: survivorFinalKey)
                            keptByProfile[resume.profileId] = resume
                        } else {
                            context.delete(resume)
                        }
                    } else {
                        resume.contentKey = survivorFinalKey
                        resume.key = HistoryProfileV2.key(
                            profileId: resume.profileId,
                            contentKey: survivorFinalKey)
                        keptByProfile[resume.profileId] = resume
                    }
                    outcome.resumesRekeyed += 1
                }
                resumesByKey[survivorFinalKey] = Array(keptByProfile.values)
                for key in awayKeys {
                    resumesByKey[key] = nil
                }
                // Object identity, not keys: the survivor's
                // key may have just been rewritten.
                for row in rows where row !== survivor {
                    SeriesGroupingStateV2.noteAffectedShows([row.showKey])
                    context.delete(row)
                    holderKeys.remove(row.key)
                    outcome.rowsDeleted += 1
                }
            }
            outcome.entriesMerged += 1
            dirty = true
            entriesSinceSave += 1
            if entriesSinceSave >= DedupeConstants.saveBatchSize {
                do {
                    try context.save()
                    outcome.saves += 1
                    dirty = false
                    entriesSinceSave = 0
                } catch {
                    // A failed save leaves this batch's
                    // merges uncommitted in the context; stop
                    // rather than pile more unsaved work onto
                    // a store that just refused a commit. The
                    // next pass re-derives the remaining
                    // entries from the store.
                    saveFailed = true
                    break
                }
            }
        }
        if dirty {
            do {
                try context.save()
                outcome.saves += 1
            } catch {
                // As above: uncommitted merges are
                // re-derived by the next pass.
                saveFailed = true
            }
        }
        // Stamp what the pass left behind, not what it
        // met: merges move the film count, and stamping
        // the start would re-walk the catalog next launch
        // to discover its own work.
        if !saveFailed {
            BulkJobBookkeepingV2.noteCompleted(
                job: "dedupe",
                fingerprint: BulkJobBookkeepingV2.fingerprint(
                    container: container))
        }
        outcome.ranOnMainThread = probe.lastRunOnMainThread ?? true
        return outcome
    }

    /// Chunk a key set for IN fetches (the bulk reads).
    private func keyChunks(_ keys: some Collection<String>) -> [Set<String>] {
        let sorted = keys.sorted()
        var chunks: [Set<String>] = []
        var index = 0
        while index < sorted.count {
            chunks.append(Set(sorted[index..<min(index + DedupeConstants.keyChunkSize, sorted.count)]))
            index += DedupeConstants.keyChunkSize
        }
        return chunks
    }
}
