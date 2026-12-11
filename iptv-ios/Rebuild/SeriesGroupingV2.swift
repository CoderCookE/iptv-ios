// SeriesGroupingV2.swift
//
// Series grouping, slices two and three's engine (Eric,
// Dec 10, 2026: "Can movies group together, so that each
// episode is in the same card?"; design in
// docs/REBUILD.md, identity in ShowIdentityV2.swift).
//
// The shape, and why it is not a second catalog: episodes
// stay FilmV2 rows, so resume, history, sources, kids
// approvals and sync tombstones keep the keys they already
// have. Exactly one episode per show is stamped
// isCatalogCard and carries the show through the paging,
// rails and caches that already exist on both platforms;
// ShowV2 is bookkeeping only (counts, card row, poster,
// slugs). A TV row with no SxxExx marker is its own card.
//
// The backfill predicates on seriesStamped == false and
// always reads the FIRST page of what remains, never an
// offset: a kill, a crash, or a playlist loading beside
// it resumes by construction, and rows a concurrent load
// inserts simply join the remaining set. TV mode ignores
// isCatalogCard until the first pass completes
// (SeriesGroupingStateV2.isReady, captured into
// FilmLoadFilterV2), so it flips whole, never half-grouped.
// The same pass is the load-boundary reconcile: new rows
// arrive unstamped, deletions name their shows as affected,
// and affected shows are recounted whole by indexed showKey
// - no chunk increments to drift (the category-bookkeeping
// lesson).
//
// Honest limits: identity is normalised title + year
// (yearless same-title shows collide); ShowV2.tmdbId is
// stored for the slice where enrichment can prove a match,
// but nothing stamps it yet, so TMDB does not outrank the
// title key in this build. The card row is the first
// episode in title order, so a show whose card episode's
// only source is switched off can hide while another
// episode's source is on; detail and search still resolve
// the show from any episode.

import Combine
import Foundation
import SwiftData
import SwiftUI

nonisolated struct SeriesGroupingStatusV2: Equatable, Sendable {
    var ready = false
    var processed = 0
    var total = 0
    var showCount = 0
    var episodeCount = 0
    var errorMessage: String?

    /// The one line browse shows, or nil when there is
    /// nothing to say. Counts are the backfill's own,
    /// never estimated.
    func line(isRunning: Bool) -> String? {
        if let errorMessage {
            return "Grouping episodes paused: \(errorMessage) It picks up where it stopped next launch."
        }
        if ready {
            guard showCount > 0 else { return nil }
            return "Grouped: \(showCount.formatted()) shows from \(episodeCount.formatted()) episodes. Titles without a season and episode stay their own card."
        }
        guard isRunning || total > 0 else { return nil }
        guard total > 0 else { return "Grouping episodes into shows…" }
        return "Grouping episodes into shows: \(processed.formatted()) of \(total.formatted()). TV stays as episodes until this finishes, then flips all at once. You can keep using the app."
    }
}

/// The persisted state: per device, because the catalog is
/// per device. Nothing here syncs.
nonisolated enum SeriesGroupingStateV2 {
    private static let prefix = "seriesGrouping.v1."

    static func isReady(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: prefix + "ready")
    }

    static func status(defaults: UserDefaults = .standard) -> SeriesGroupingStatusV2 {
        SeriesGroupingStatusV2(
            ready: defaults.bool(forKey: prefix + "ready"),
            processed: defaults.integer(forKey: prefix + "processed"),
            total: defaults.integer(forKey: prefix + "total"),
            showCount: defaults.integer(forKey: prefix + "shows"),
            episodeCount: defaults.integer(forKey: prefix + "episodes"),
            errorMessage: defaults.string(forKey: prefix + "error"))
    }

    static func save(_ status: SeriesGroupingStatusV2,
                     defaults: UserDefaults = .standard) {
        defaults.set(status.ready, forKey: prefix + "ready")
        defaults.set(status.processed, forKey: prefix + "processed")
        defaults.set(status.total, forKey: prefix + "total")
        defaults.set(status.showCount, forKey: prefix + "shows")
        defaults.set(status.episodeCount, forKey: prefix + "episodes")
        if let error = status.errorMessage {
            defaults.set(error, forKey: prefix + "error")
        } else {
            defaults.removeObject(forKey: prefix + "error")
        }
    }

    /// Shows a deletion or reclassification touched, for
    /// the next reconcile to recount whole.
    static func noteAffectedShows(_ keys: [String],
                                  defaults: UserDefaults = .standard) {
        let wanted = keys.filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return }
        // A load can delete thousands of episodes of the
        // same shows; the cache makes repeat names free
        // and only a genuinely new show touches defaults.
        let fresh = SeriesAffectedCacheV2.shared.insert(
            wanted, defaults: defaults, key: prefix + "affected")
        if let fresh {
            defaults.set(fresh.sorted(), forKey: prefix + "affected")
        }
    }

    static func takeAffectedShows(defaults: UserDefaults = .standard) -> [String] {
        let held = defaults.stringArray(forKey: prefix + "affected") ?? []
        defaults.removeObject(forKey: prefix + "affected")
        SeriesAffectedCacheV2.shared.clear()
        return held
    }
}

nonisolated final class SeriesAffectedCacheV2: @unchecked Sendable {
    static let shared = SeriesAffectedCacheV2()
    private let lock = NSLock()
    private var held: Set<String>?
    func insert(_ keys: [String], defaults: UserDefaults,
                key: String) -> Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        if held == nil { held = Set(defaults.stringArray(forKey: key) ?? []) }
        let before = held?.count ?? 0
        held?.formUnion(keys)
        return held?.count == before ? nil : held
    }
    func clear() {
        lock.lock()
        held = []
        lock.unlock()
    }
}

// MARK: - Pure episode logic

/// One distinct episode: quality variants are choices
/// inside it, not episodes of their own.
nonisolated struct ShowEpisodeV2: Equatable, Sendable, Identifiable {
    var season: Int
    var episode: Int
    var variants: [FilmRow]
    var id: String { "\(season)-\(episode)" }
    var label: String { String(format: "S%02d E%02d", season, episode) }
    var title: String {
        variants.map(\.episodeTitle).first { !$0.isEmpty } ?? ""
    }
}

nonisolated struct ShowSeasonV2: Equatable, Sendable, Identifiable {
    var season: Int
    var episodes: [ShowEpisodeV2]
    var id: Int { season }
}

nonisolated enum SeriesGroupingLogicV2 {

    /// Stamp identity onto a row from its stored title,
    /// kind and year. Movies and markerless TV clear every
    /// show field and stay their own card.
    static func applyIdentity(to film: FilmV2) {
        let identity = film.kind == "tv"
            ? ShowIdentityV2.episode(title: film.title, storedYear: film.year)
            : nil
        guard let identity else {
            film.showKey = ""
            film.showTitle = ""
            film.showNameSearch = ""
            film.season = 0
            film.episode = 0
            film.episodeTitle = ""
            film.isCatalogCard = true
            film.showEpisodeCount = 0
            film.showSeasonCount = 0
            return
        }
        film.showKey = identity.showKey
        film.showTitle = identity.showTitle
        film.showNameSearch = identity.showTitle.lowercased()
        film.season = identity.season
        film.episode = identity.episode
        film.episodeTitle = identity.episodeTitle
    }

    static func code(season: Int, episode: Int) -> Int {
        season * 1000 + episode
    }

    /// Seasons in order, episodes in order, variants of
    /// one episode together (playable first, then title,
    /// so the default choice is deterministic).
    static func seasons(_ rows: [FilmRow]) -> [ShowSeasonV2] {
        var byCode: [Int: [FilmRow]] = [:]
        for row in rows where row.isEpisode {
            byCode[code(season: row.season, episode: row.episode), default: []]
                .append(row)
        }
        var bySeason: [Int: [ShowEpisodeV2]] = [:]
        for (code, variants) in byCode {
            let ordered = variants.sorted {
                if $0.isPlayable != $1.isPlayable { return $0.isPlayable }
                return ($0.title, $0.key) < ($1.title, $1.key)
            }
            bySeason[code / 1000, default: []].append(ShowEpisodeV2(
                season: code / 1000, episode: code % 1000, variants: ordered))
        }
        return bySeason.keys.sorted().map { season in
            ShowSeasonV2(
                season: season,
                episodes: (bySeason[season] ?? []).sorted { $0.episode < $1.episode })
        }
    }

    /// The next distinct episode after one finishes, in
    /// season/episode order across season boundaries, or
    /// nil at the end of what the library holds.
    static func nextEpisode(
        afterSeason season: Int, episode: Int, in rows: [FilmRow]
    ) -> FilmRow? {
        let mine = code(season: season, episode: episode)
        return seasons(rows)
            .flatMap(\.episodes)
            .first { code(season: $0.season, episode: $0.episode) > mine }?
            .variants.first
    }

    /// Search's grouping: one hit per show, and the hit
    /// kept is the FIRST matching episode - so an
    /// episode-title search still finds the show and the
    /// detail opens at that episode, instead of the
    /// episode being swallowed by its card.
    static func groupingSearchHits(_ rows: [FilmRow]) -> [FilmRow] {
        var seenShows: Set<String> = []
        return rows.filter { row in
            guard row.isEpisode else { return true }
            return seenShows.insert(row.showKey).inserted
        }
    }
}

// MARK: - The service

nonisolated struct ShowEpisodesResultV2: Equatable, Sendable {
    var rows: [FilmRow] = []
    /// Resume seconds by episode film key.
    var resumes: [String: Double] = [:]
    var ranOnMainThread = false
}

actor SeriesGroupingService {
    private let container: ModelContainer
    let probe = ExecutorProbe()
    nonisolated static let pageSize = 8000

    init(container: ModelContainer) {
        self.container = container
    }

    private struct Accumulator {
        var key: String
        var title: String
        var year: Int
        var posterURL = ""
        var group = ""
        var genreKeys = ""
        var representativeFilmKey: String
        var codes: Set<Int> = []
        var rowCount = 0
        var slugs: Set<String> = []
        var seasonCount: Int { Set(codes.map { $0 / 1000 }).count }
    }

    /// The backfill, and every reconcile after it. Bounded
    /// pages on this actor, a save and a checkpoint per
    /// page, progress after each; a save failure stops the
    /// pass with the reason kept, never silent.
    func run(
        pageSize: Int = SeriesGroupingService.pageSize,
        progress: @MainActor @Sendable (SeriesGroupingStatusV2) -> Void = { _ in }
    ) async -> SeriesGroupingStatusV2 {
        probe.record()
        var status = SeriesGroupingStateV2.status()
        status.errorMessage = nil
        var shows = loadShows()
        var changedShows: Set<String> = []
        let remaining = unstampedCount()
        if !status.ready {
            status.total = max(status.total, status.processed + remaining)
            SeriesGroupingStateV2.save(status)
        }
        await progress(status)

        while !Task.isCancelled {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            var descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate { $0.kind == "tv" && $0.seriesStamped == false },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
            descriptor.fetchLimit = pageSize
            let page = (try? context.fetch(descriptor)) ?? []
            if page.isEmpty { break }
            let slugs = sourceSlugs(forKeys: page.map(\.key), in: context)
            var pageShows: Set<String> = []
            for film in page {
                SeriesGroupingLogicV2.applyIdentity(to: film)
                film.seriesStamped = true
                if !status.ready { status.processed += 1 }
                guard film.isEpisodeRow else { continue }
                var show = shows[film.showKey] ?? Accumulator(
                    key: film.showKey, title: film.showTitle, year: film.year,
                    posterURL: film.posterURL, group: film.group,
                    genreKeys: film.genreKeys,
                    representativeFilmKey: film.key)
                film.isCatalogCard = show.representativeFilmKey == film.key
                show.codes.insert(SeriesGroupingLogicV2.code(
                    season: film.season, episode: film.episode))
                show.rowCount += 1
                if show.posterURL.isEmpty { show.posterURL = film.posterURL }
                show.slugs.formUnion(slugs[film.key] ?? [])
                shows[film.showKey] = show
                pageShows.insert(film.showKey)
            }
            writeShows(pageShows, from: shows, in: context)
            do {
                try context.save()
            } catch {
                status.errorMessage = error.localizedDescription
                SeriesGroupingStateV2.save(status)
                await progress(status)
                return status
            }
            changedShows.formUnion(pageShows)
            status.showCount = shows.count
            SeriesGroupingStateV2.save(status)
            await progress(status)
            await Task.yield()
        }
        if Task.isCancelled { return status }

        // Deletions and reclassifications: recount each
        // named show whole, repair a missing card row.
        let affected = SeriesGroupingStateV2.takeAffectedShows()
        for key in affected {
            recount(showKey: key, shows: &shows)
            changedShows.insert(key)
        }

        // Cards carry the counts. The first pass stamps
        // every show; a reconcile only what changed.
        finalizeCards(
            keys: status.ready ? changedShows : Set(shows.keys), shows: shows)
        status.ready = true
        status.showCount = shows.count
        status.episodeCount = shows.values.reduce(0) { $0 + $1.codes.count }
        status.processed = max(status.processed, status.total)
        SeriesGroupingStateV2.save(status)
        await progress(status)
        return status
    }

    /// One show's episodes, visible-source and kids
    /// checked here so no detail can leak: kids approval
    /// is per title (no show-level approval), so a kids
    /// episode list is exactly the approved episodes, and
    /// adult groups never reach a kids profile.
    /// Playback toggles do not hide episodes - an unplayable
    /// episode is badged in the list, not missing from it.
    func episodes(
        showKey: String, enabledSourceIds: Set<String>
    ) async -> ShowEpisodesResultV2 {
        probe.record()
        var result = ShowEpisodesResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard !showKey.isEmpty else { return result }
        let context = ModelContext(container)
        let wanted = showKey
        let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.showKey == wanted },
            sortBy: [SortDescriptor(\.season), SortDescriptor(\.episode),
                     SortDescriptor(\.title)]))) ?? []
        let slugs = sourceSlugs(forKeys: rows.map(\.key), in: context)
        let restriction = KidsRestrictionV2.current()
        result.rows = rows.filter { film in
            guard restriction.allowsFilm(film.key, showKey: film.showKey)
            else { return false }
            if restriction.isKids, AdultCategoryV2.isAdult(film.group) {
                return false
            }
            let held = slugs[film.key] ?? []
            return held.contains { enabledSourceIds.contains($0) || $0.isEmpty }
        }.map(FilmRow.init)
        let keys = Set(result.rows.map(\.key))
        if !keys.isEmpty {
            let mine = HistoryProfileV2.currentId()
            let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
                predicate: #Predicate {
                    $0.profileId == mine && keys.contains($0.contentKey)
                }))) ?? []
            for row in resumes where row.positionSeconds > 5 {
                result.resumes[row.contentKey] = row.positionSeconds
            }
        }
        return result
    }

    /// The next episode after a finished one, unfiltered
    /// by profile: Continue Watching applies the kids
    /// rule when it renders, as it always has.
    func nextEpisode(afterFilmKey key: String) async -> FilmRow? {
        probe.record()
        let context = ModelContext(container)
        guard let film = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.key == key })))?.first,
              film.isEpisodeRow else { return nil }
        let wanted = film.showKey
        let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.showKey == wanted }))) ?? []
        return SeriesGroupingLogicV2.nextEpisode(
            afterSeason: film.season, episode: film.episode,
            in: rows.map(FilmRow.init))
    }

    // MARK: Bookkeeping pieces

    private func unstampedCount() -> Int {
        let context = ModelContext(container)
        return (try? context.fetchCount(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.kind == "tv" && $0.seriesStamped == false }))) ?? 0
    }

    private func loadShows() -> [String: Accumulator] {
        let context = ModelContext(container)
        var shows: [String: Accumulator] = [:]
        var offset = 0
        while true {
            var descriptor = FetchDescriptor<ShowV2>(
                sortBy: [SortDescriptor(\.key)])
            descriptor.fetchLimit = 10000
            descriptor.fetchOffset = offset
            let page = (try? context.fetch(descriptor)) ?? []
            if page.isEmpty { break }
            for show in page {
                shows[show.key] = Accumulator(
                    key: show.key, title: show.title, year: show.year,
                    posterURL: show.posterURL, group: show.group,
                    genreKeys: show.genreKeys,
                    representativeFilmKey: show.representativeFilmKey,
                    codes: Set(show.episodeCodes.split(separator: ",")
                        .compactMap { Int($0) }),
                    rowCount: show.episodeRowCount,
                    slugs: Set(show.sourceSlugs.split(separator: ";")
                        .map(String.init).filter { !$0.isEmpty }))
            }
            offset += page.count
            if page.count < 10000 { break }
        }
        return shows
    }

    private func sourceSlugs(
        forKeys keys: [String], in context: ModelContext
    ) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        var index = 0
        while index < keys.count {
            let chunk = Set(keys[index..<min(index + 5000, keys.count)])
            var descriptor = FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { chunk.contains($0.filmKey) })
            descriptor.propertiesToFetch = [\.filmKey, \.sourceSlug]
            for row in (try? context.fetch(descriptor)) ?? [] {
                out[row.filmKey, default: []].insert(row.sourceSlug)
            }
            index += chunk.count
        }
        return out
    }

    private func writeShows(
        _ keys: Set<String>, from shows: [String: Accumulator],
        in context: ModelContext
    ) {
        guard !keys.isEmpty else { return }
        var stored: [String: ShowV2] = [:]
        let keyList = Array(keys)
        var index = 0
        while index < keyList.count {
            let chunk = Set(keyList[index..<min(index + 5000, keyList.count)])
            for row in (try? context.fetch(FetchDescriptor<ShowV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? [] {
                stored[row.key] = row
            }
            index += chunk.count
        }
        for key in keys {
            guard let show = shows[key] else {
                if let row = stored[key] { context.delete(row) }
                continue
            }
            let row = stored[key] ?? {
                let made = ShowV2(
                    key: show.key, title: show.title, year: show.year,
                    representativeFilmKey: show.representativeFilmKey)
                context.insert(made)
                return made
            }()
            row.title = show.title
            row.year = show.year
            row.posterURL = show.posterURL
            row.group = show.group
            row.genreKeys = show.genreKeys
            row.representativeFilmKey = show.representativeFilmKey
            row.episodeCount = show.codes.count
            row.seasonCount = show.seasonCount
            row.episodeRowCount = show.rowCount
            row.episodeCodes = show.codes.sorted().map(String.init)
                .joined(separator: ",")
            row.sourceSlugs = show.slugs.isEmpty ? ""
                : ";" + show.slugs.sorted().joined(separator: ";") + ";"
            row.updatedAt = Date()
        }
    }

    /// One show recounted from its episodes alone: the
    /// card survives while its row does, else the first
    /// episode in title order takes the card.
    private func recount(showKey: String, shows: inout [String: Accumulator]) {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let wanted = showKey
        let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.showKey == wanted },
            sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)]))) ?? []
        guard let first = rows.first else {
            shows[showKey] = nil
            writeShows([showKey], from: shows, in: context)
            try? context.save()
            return
        }
        let held = shows[showKey]
        let representative = rows.contains { $0.key == held?.representativeFilmKey }
            ? (held?.representativeFilmKey ?? first.key) : first.key
        let slugs = sourceSlugs(forKeys: rows.map(\.key), in: context)
        var show = Accumulator(
            key: showKey, title: first.showTitle, year: first.year,
            group: first.group, genreKeys: first.genreKeys,
            representativeFilmKey: representative)
        for film in rows {
            film.isCatalogCard = film.key == representative
            if film.key != representative {
                film.showEpisodeCount = 0
                film.showSeasonCount = 0
            }
            show.codes.insert(SeriesGroupingLogicV2.code(
                season: film.season, episode: film.episode))
            show.rowCount += 1
            if show.posterURL.isEmpty { show.posterURL = film.posterURL }
            show.slugs.formUnion(slugs[film.key] ?? [])
        }
        shows[showKey] = show
        writeShows([showKey], from: shows, in: context)
        try? context.save()
    }

    private func finalizeCards(keys: Set<String>, shows: [String: Accumulator]) {
        let wanted = keys.compactMap { shows[$0] }
        var index = 0
        while index < wanted.count {
            let slice = Array(wanted[index..<min(index + 5000, wanted.count)])
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let filmKeys = Set(slice.map(\.representativeFilmKey))
            let byRep = Dictionary(
                slice.map { ($0.representativeFilmKey, $0) },
                uniquingKeysWith: { first, _ in first })
            for film in (try? context.fetch(FetchDescriptor<FilmV2>(
                predicate: #Predicate { filmKeys.contains($0.key) }))) ?? [] {
                guard let show = byRep[film.key] else { continue }
                film.isCatalogCard = true
                film.showEpisodeCount = show.codes.count
                film.showSeasonCount = show.seasonCount
                if film.posterURL.isEmpty { film.posterURL = show.posterURL }
            }
            try? context.save()
            index += slice.count
        }
    }
}

extension FilmV2 {
    nonisolated var isEpisodeRow: Bool { !showKey.isEmpty }
}

/// The one grouping pass for the app, and the status the
/// screens render. Started at launch and after load flows;
/// single-flight, background, never a gate on entry.
@MainActor
final class SeriesGroupingCenterV2: ObservableObject {
    static let shared = SeriesGroupingCenterV2()
    @Published private(set) var status = SeriesGroupingStateV2.status()
    @Published private(set) var isRunning = false
    private var task: Task<Void, Never>?
    private var rerunRequested = false

    func start(container: ModelContainer) {
        if task != nil {
            // A load landed beside the pass: one follow-up,
            // so its tail rows are never left unstamped.
            rerunRequested = true
            return
        }
        isRunning = true
        // The shared centre outlives the pass by design.
        task = Task {
            let service = SeriesGroupingService(container: container)
            repeat {
                self.rerunRequested = false
                self.status = await service.run { update in
                    self.status = update
                }
            } while self.rerunRequested
            self.isRunning = false
            self.task = nil
        }
    }
}
