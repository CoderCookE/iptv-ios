// FilmDedupe.swift
//
// One card per film: merging the duplicate VodFilm rows a
// large catalog accumulates.
//
// Diagnosis (Dec 8, from Eric's screenshot — the Action rail
// showing "A Certain Scientific Railgun" twice and "American
// Gladiators" three times): a film's identity is
// VodParser.mergeKey — "vod|<lowercased title>|<year>" plus
// an episode marker. The year comes from a `year=` attribute
// or a trailing "(YYYY)", else 0. Xtream panels list the
// same title in several variants — one entry carrying a
// year, another the same display title with NO year metadata
// (year 0), sometimes with different title whitespace — and
// each variant keys apart, so the store holds two or three
// rows for one film, each with a subset of the sources, and
// every rail (which derives from the stored rows) shows
// them all. The cards are indistinguishable from the user's
// seat: same title, and the year line is absent or truncated
// identically.
//
// The rule implemented here (the catalog's dedupe rule):
// one entry per normalised title + year + media kind, with
// all sources merged onto the survivor. A year-0 row ("year
// unknown") is not a different film from the same title's
// known-year row: it joins that entry WHEN the title has
// exactly one known year; with two known years (a 1989 and
// a 2008 series of the same name) the year-0 row stays its
// own entry rather than guessing. Episode markers stay part
// of the identity (per-episode rows are distinct entries in
// this catalog, as in mergeKey). Kind keeps a film and a
// series of the same name and year apart.
//
// The pass runs on a background actor (FilmDedupeStore)
// after playlist refreshes and once after entry at launch
// (see ProfileGateView.beginEntry) — deliberately NOT
// inside the launch preload: a first pass over a large
// catalog is minutes of store work, and entry must never
// wait on hygiene. It rewrites the STORE, so the rails,
// the A–Z list and their counts all read the deduped
// catalog — nothing is hidden at display time. Resume
// rows pointing at a merged-away key are re-keyed to the
// survivor (the newest row wins when both have one), so
// Continue Watching survives the merge.

import Foundation
import SwiftData

#if os(iOS)

enum FilmDedupe {

    /// Title as the dedupe sees it: lowercased, every
    /// whitespace run collapsed to one space, trimmed. Two
    /// listings whose titles differ only in whitespace are
    /// the same film.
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

    /// The pre-year grouping key: normalised title + kind +
    /// episode marker — everything about a film's identity
    /// except the year, which the entry rule below resolves.
    static func groupKey(title: String, kind: String) -> String {
        let normalized = normalizedTitle(title)
        let episode = VodParser.episodeMarker(in: normalized).map { "|" + $0 } ?? ""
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
        /// that stays; its key may be rewritten to finalKey).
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
    /// only the entries that need work (more than one member,
    /// or a single member whose year/key the pass must
    /// rewrite — a lone year-0 row in a one-known-year group
    /// is already canonical, so singles come back only when
    /// their key differs from the final key).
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
                // clean title (its display title is the one
                // that survives), then most sources, then the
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
                let finalKey = VodParser.mergeKey(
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

/// What one dedupe pass did.
struct FilmDedupeOutcome: Equatable {
    var entriesMerged: Int = 0
    var rowsDeleted: Int = 0
    var resumesRekeyed: Int = 0
    /// Saves performed — batched (see
    /// FilmDedupeStore.saveBatchSize): a pass that changed
    /// nothing saves zero times, however large the catalog.
    var saves: Int = 0
    /// Executor probe (see FilmSliceValues.ranOnMainThread).
    var ranOnMainThread: Bool = false
}

/// The dedupe pass itself: an actor with its own background
/// ModelContext (the established store pattern). Scans the
/// catalog in light pages, applies FilmDedupe's pure rule,
/// and for each entry that needs work: unions the members'
/// sources onto the survivor (by URL, best rank first),
/// unions genres, sets the canonical year and key, migrates
/// resume rows, deletes the merged rows — saving in batches
/// (see saveBatchSize), not per entry: on a first pass over
/// an Xtream-variant catalog the entry count runs to the
/// thousands, and a save per entry (each one an SQLite
/// commit against the whole store) dominated the pass's
/// cost. A catalog with no duplicates costs one light scan
/// and no writes.
actor FilmDedupeStore {

    private let modelContext: ModelContext
    private static let scanPageSize = 5000
    /// Entries merged between saves. One save per batch and
    /// one at the end (only when something changed) bounds
    /// the pass's commit count at entries/batch + 1.
    private static let saveBatchSize = 50

    init(container: ModelContainer) {
        modelContext = ModelContext(container)
    }

    func dedupe() async -> FilmDedupeOutcome {
        var outcome = FilmDedupeOutcome(ranOnMainThread: Thread.isMainThread)
        // Light scan: identity fields only.
        var identities: [FilmDedupe.FilmIdentity] = []
        var offset = 0
        while true {
            if Task.isCancelled { return outcome }
            var descriptor = FetchDescriptor<VodFilm>(
                sortBy: [SortDescriptor(\.key)])
            descriptor.propertiesToFetch = [\.key, \.title, \.year, \.group]
            descriptor.fetchLimit = Self.scanPageSize
            descriptor.fetchOffset = offset
            let rows = (try? modelContext.fetch(descriptor)) ?? []
            if rows.isEmpty { break }
            for row in rows {
                identities.append(FilmDedupe.FilmIdentity(
                    key: row.key, title: row.title, year: row.year,
                    kind: row.mediaKind, sourceCount: 0))
            }
            offset += rows.count
            if rows.count < Self.scanPageSize { break }
        }
        // Source counts decide survivors; only groups with
        // more than one member can merge, so count sources
        // only for grouped rows (a decode per grouped row,
        // not per catalog row).
        var groupSizes: [String: Int] = [:]
        for identity in identities {
            groupSizes[FilmDedupe.groupKey(title: identity.title, kind: identity.kind), default: 0] += 1
        }
        let groupedKeys = Set(identities
            .filter { (groupSizes[FilmDedupe.groupKey(title: $0.title, kind: $0.kind)] ?? 0) > 1 }
            .map(\.key))
        if !groupedKeys.isEmpty {
            let grouped = (try? modelContext.fetch(FetchDescriptor<VodFilm>(
                predicate: #Predicate { groupedKeys.contains($0.key) }))) ?? []
            let counts = Dictionary(uniqueKeysWithValues: grouped.map { ($0.key, $0.sources.count) })
            identities = identities.map { identity in
                var identity = identity
                identity.sourceCount = counts[identity.key] ?? 0
                return identity
            }
        }

        let entries = FilmDedupe.canonicalEntries(for: identities)

        // BULK READS (trace fix, Dec 8): this pass used to
        // fetch PER ENTRY — the member rows, a holder row,
        // two resume fetches — thousands of small fetches on
        // a first pass, and Eric's Time Profiler export showed
        // the cost was exactly that pattern: the background
        // thread's 34,395ms had no dominant stack, just
        // diffuse per-fetch SQLite/CoreData churn spread
        // everywhere (dedupe()'s own inclusive time was only
        // 4,435ms of it). Now every read the apply phase
        // needs happens ONCE, up front, in key chunks: all
        // member rows, all rows holding a canonical key, and
        // all resume rows the migration can touch. The apply
        // phase below is then pure in-memory work over those
        // results, with the holder set maintained as entries
        // are applied (deletes remove keys, re-keys move
        // them), so sequential visibility between entries of
        // one pass matches the per-entry fetches it replaces.
        func fetchFilmsByKeys(_ keys: [String]) -> [VodFilm] {
            var out: [VodFilm] = []
            var index = 0
            while index < keys.count {
                let end = min(index + 5000, keys.count)
                let chunk = Set(keys[index..<end])
                let rows = (try? modelContext.fetch(FetchDescriptor<VodFilm>(
                    predicate: #Predicate { chunk.contains($0.key) }))) ?? []
                out.append(contentsOf: rows)
                index = end
            }
            return out
        }
        func fetchResumesByKeys(_ keys: [String]) -> [VodResume] {
            var out: [VodResume] = []
            var index = 0
            while index < keys.count {
                let end = min(index + 5000, keys.count)
                let chunk = Set(keys[index..<end])
                let rows = (try? modelContext.fetch(FetchDescriptor<VodResume>(
                    predicate: #Predicate { chunk.contains($0.key) }))) ?? []
                out.append(contentsOf: rows)
                index = end
            }
            return out
        }
        let allMemberKeys = Array(Set(entries.flatMap(\.memberKeys)))
        let memberRows = fetchFilmsByKeys(allMemberKeys)
        let rowsByKey = Dictionary(uniqueKeysWithValues: memberRows.map { ($0.key, $0) })
        // Keys currently held by ANY row — the re-key holder
        // check. Only final keys are fetched, not the table.
        let allFinalKeys = Array(Set(entries.map(\.finalKey)))
        var holderKeys = Set(fetchFilmsByKeys(allFinalKeys).map(\.key))
        // Resume rows the migration can touch: rows on any
        // away key (a member key that will stop existing) and
        // rows already on a final key (the kept-row contest).
        var resumeKeys = Set(allMemberKeys)
        resumeKeys.formUnion(allFinalKeys)
        var resumesByKey: [String: [VodResume]] = [:]
        for resume in fetchResumesByKeys(Array(resumeKeys)) {
            resumesByKey[resume.key, default: []].append(resume)
        }

        // Batched-save bookkeeping: `dirty` is set by every
        // entry that changed anything; saves happen every
        // saveBatchSize entries and once at the end (see the
        // actor's doc comment).
        var dirty = false
        var entriesSinceSave = 0
        for entry in entries {
            if Task.isCancelled { break }
            let rows = entry.memberKeys.compactMap { rowsByKey[$0] }
            guard let survivor = rowsByKey[entry.survivorKey] else { continue }
            // A single-member entry exists ONLY for its
            // re-key (see canonicalEntries: singles come back
            // when their key differs from the final key) —
            // the merge work below is all no-ops for one row.
            // When the canonical key is already held by a row
            // outside the entry (the kind-twin case: mergeKey
            // carries no kind, so a film and a series of the
            // same name and year share one), the re-key will
            // be skipped — so skip the whole entry, before
            // any write. Without this, such an entry was
            // fully re-processed (member fetch, source/genre
            // unions, projection refresh, a save) on EVERY
            // pass, forever: idempotent in result, never in
            // cost. With it, a blocked entry costs the pass
            // nothing at all — the holder set is already in
            // memory.
            if entry.memberKeys.count == 1, survivor.key != entry.finalKey,
               holderKeys.contains(entry.finalKey) {
                continue
            }
            // Union the sources by URL, best rank first.
            var seenURLs = Set<String>()
            var merged: [VodFilmSource] = []
            let ordered = [survivor] + rows
                .filter { $0.key != entry.survivorKey }
                .sorted { $0.key < $1.key }
            for row in ordered {
                for source in row.sources where !seenURLs.contains(source.url) {
                    seenURLs.insert(source.url)
                    merged.append(source)
                }
            }
            merged.sort { $0.rank < $1.rank }
            // Union the genres.
            var genres: [String] = []
            for row in ordered {
                for genre in row.genres where !genres.contains(genre) {
                    genres.append(genre)
                }
            }
            let mergedJSON = VodFilmCoding.encode(merged)
            if survivor.sourcesJSON != mergedJSON {
                survivor.sourcesJSON = mergedJSON
            }
            survivor.setGenres(genres)
            if survivor.year != entry.canonicalYear {
                survivor.year = entry.canonicalYear
            }
            survivor.repickPrimary()
            if survivor.key != entry.finalKey {
                // Re-key to the canonical key — unless a row
                // outside this entry already holds it (a kind
                // twin: mergeKey carries no kind, so a film and
                // a series of the same name and year share a
                // mergeKey while staying separate entries).
                // The merge above still stands; only the
                // canonicalisation of the key is skipped. The
                // holder test reads the bulk-fetched set,
                // maintained as this pass applies entries.
                if !holderKeys.contains(entry.finalKey) {
                    holderKeys.remove(survivor.key)
                    survivor.key = entry.finalKey
                    holderKeys.insert(entry.finalKey)
                }
            }
            survivor.refreshProjection()
            // The key the survivor actually carries out of
            // this pass (the re-key above is skipped on a
            // kind-twin collision).
            let survivorFinalKey = survivor.key
            // Migrate resume rows from every key that will no
            // longer exist — the merged-away members' keys,
            // and the survivor's own old key when it was
            // re-keyed.
            let awayKeys = Set(entry.memberKeys.filter { $0 != survivorFinalKey })
            if !awayKeys.isEmpty {
                // From the bulk fetch: every resume on an away
                // key, and the row already on the final key.
                let resumes = awayKeys.flatMap { resumesByKey[$0] ?? [] }
                var kept = resumesByKey[survivorFinalKey]?.first
                for resume in resumes {
                    if let keptResume = kept {
                        // Both have a row: the newer wins.
                        if resume.updatedAt > keptResume.updatedAt {
                            modelContext.delete(keptResume)
                            resume.key = survivorFinalKey
                            kept = resume
                        } else {
                            modelContext.delete(resume)
                        }
                    } else {
                        resume.key = survivorFinalKey
                        kept = resume
                    }
                    outcome.resumesRekeyed += 1
                }
                // Object identity, not keys: the survivor's
                // key may have just been rewritten.
                for row in rows where row !== survivor {
                    modelContext.delete(row)
                    holderKeys.remove(row.key)
                    outcome.rowsDeleted += 1
                }
            }
            outcome.entriesMerged += 1
            dirty = true
            entriesSinceSave += 1
            if entriesSinceSave >= Self.saveBatchSize {
                do {
                    try modelContext.save()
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
                    break
                }
            }
        }
        if dirty {
            do {
                try modelContext.save()
                outcome.saves += 1
            } catch {
                // As above: uncommitted merges are
                // re-derived by the next pass.
            }
        }
        return outcome
    }
}

/// One FilmDedupeStore per container (the established
/// registry pattern).
enum FilmDedupeStores {

    private static let lock = NSLock()
    private static var stores: [ObjectIdentifier: FilmDedupeStore] = [:]

    static func store(for container: ModelContainer) -> FilmDedupeStore {
        lock.lock()
        defer { lock.unlock() }
        let id = ObjectIdentifier(container)
        if let existing = stores[id] { return existing }
        let created = FilmDedupeStore(container: container)
        stores[id] = created
        return created
    }
}

#endif // os(iOS)
