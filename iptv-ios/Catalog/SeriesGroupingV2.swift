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
// Dec 10, 2026 22:00, Eric on real hardware: "nothing
// in the guide or on demand loads", "very very slow and
// then it crashes", then "o wait it's popping in now".
// Not empty by construction - isCatalogCard defaults
// true and browse ignores it until ready, movies are
// never card-filtered - but contention, and the first
// cut had every ingredient: it started BEFORE the
// profile preload and the guide loads on both
// platforms; each page re-asked for the first 8,000
// unstamped TV rows in title order, and seriesStamped
// is in no index, so the store walked the kind+title
// index past every row already stamped (a table lookup
// each) to find the next page - the further it got,
// the longer each page held the store, quadratic over
// 1.17M rows; pages ran back to back with only a
// Task.yield, so UI reads queued behind fetch-or-save
// essentially always; and every show's accumulator
// (a Set of episode codes each) stayed in memory for
// the whole pass, beside the store's own row cache -
// slow-then-crash on a TV is jetsam until a log says
// otherwise. The pass now: waits out first paint
// before touching the store, sweeps the first pass by
// a persisted (title, key) cursor over the existing
// kind+title+key index (each row visited once, no new
// index, so no second migration wall), holds only one
// page's shows, saves small pages, and rests at least
// as long as each page took so the screen always gets
// half the store. A fetch error stops the pass with
// the reason kept - the first cut read a thrown fetch
// as an empty page and would have flipped ready over
// a half-stamped catalog. Settings -> Data carries
// the off switch; stamps are never deleted.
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
    /// The Settings -> Data switch. Off = episode browse
    /// and no pass, whatever the stamps say.
    var enabled = true
    /// The app died mid-pass twice running; the pass
    /// stays paused until Eric resumes it in Settings.
    var pausedAfterCrash = false
    /// Rows left as their own card because their title
    /// was not safe to parse (absurd length). Counted,
    /// never silent; one bad panel row must not own
    /// the pass.
    var skippedRows = 0

    /// Whether browse should actually show show cards:
    /// the pass finished AND Eric has not switched it off.
    var isGrouped: Bool { ready && enabled }

    /// The one line browse shows, or nil when there is
    /// nothing to say. Counts are the backfill's own,
    /// never estimated.
    func line(isRunning: Bool) -> String? {
        if !enabled {
            return "Series grouping is off, so TV shows episodes. Turn it on in Settings, Data, Series grouping - nothing already grouped is lost."
        }
        if pausedAfterCrash {
            return "Grouping episodes paused itself: the app stopped twice while it was running, so it will not restart on its own. TV shows episodes meanwhile. Resume it in Settings, Data, Series grouping when you are ready."
        }
        if let errorMessage {
            return "Grouping episodes paused: \(errorMessage) It picks up where it stopped next launch."
        }
        if ready {
            guard showCount > 0 else { return nil }
            return "Grouped: \(showCount.formatted()) shows from \(episodeCount.formatted()) episodes. Titles without a season and episode stay their own card."
        }
        guard isRunning || total > 0 else { return nil }
        guard total > 0 else { return "Grouping episodes into shows…" }
        let percent = total > 0 ? min(100, processed * 100 / total) : 0
        return "Grouping episodes into shows: \(percent)% (\(processed.formatted()) of \(total.formatted())), in the background at half speed so the guide and catalog keep loading. TV stays as episodes until this finishes, then flips all at once. Settings, Data can pause it."
    }
}

/// The persisted state: per device, because the catalog is
/// per device. Nothing here syncs.
nonisolated enum SeriesGroupingStateV2 {
    private static let prefix = "seriesGrouping.v1."

    /// Browse may show show cards: pass finished and the
    /// switch on. Every read path (browse filter, search,
    /// rails, detail, related, ingest's new-row card
    /// call) asks this one question, so the off switch
    /// is honored everywhere by construction.
    static func isReady(defaults: UserDefaults = .standard) -> Bool {
        isEnabled(defaults: defaults) && defaults.bool(forKey: prefix + "ready")
    }

    /// Whether a DETAIL may open as a show (Dec 11,
    /// 2026, Eric on the phone: a TV card showed only
    /// "the regular play button"). Deliberately NOT
    /// isReady: browse waits for the whole first pass so
    /// it never flips half-grouped, but a row already
    /// stamped with a showKey knows its show, and its
    /// episodes are one indexed fetch. Gating detail on
    /// ready meant a stamped card could look grouped in
    /// a rail and still open as one arbitrary episode
    /// with a Play button while the pass was pending,
    /// paused, or had errored - silently. The off
    /// switch still wins; the section says plainly when
    /// grouping has not finished, so a short episode
    /// list is never passed off as the whole show.
    static func opensAsShow(
        isEpisode: Bool, defaults: UserDefaults = .standard
    ) -> Bool {
        isEpisode && isEnabled(defaults: defaults)
    }

    /// On unless Eric switched it off; absent = on, so
    /// existing installs keep tonight's behavior.
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: prefix + "enabled") == nil
            || defaults.bool(forKey: prefix + "enabled")
    }

    static func setEnabled(_ enabled: Bool,
                           defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: prefix + "enabled")
    }

    /// The first pass's place in title order: the last
    /// (title, key) a saved page ended on. Persisted per
    /// page beside the checkpoint, so a kill resumes the
    /// sweep where it stopped instead of re-walking the
    /// stamped prefix. Nil = no sweep in progress.
    static func cursor(defaults: UserDefaults = .standard)
        -> (title: String, key: String)? {
        guard let title = defaults.string(forKey: prefix + "cursorTitle"),
              let key = defaults.string(forKey: prefix + "cursorKey")
        else { return nil }
        return (title, key)
    }

    static func saveCursor(title: String, key: String,
                           defaults: UserDefaults = .standard) {
        defaults.set(title, forKey: prefix + "cursorTitle")
        defaults.set(key, forKey: prefix + "cursorKey")
    }

    static func clearCursor(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + "cursorTitle")
        defaults.removeObject(forKey: prefix + "cursorKey")
    }

    static func hasAffectedShows(defaults: UserDefaults = .standard) -> Bool {
        !(defaults.stringArray(forKey: prefix + "affected") ?? []).isEmpty
    }

    // MARK: Crash recovery (Dec 10, 2026 22:03: "the
    // app keeps crashing after we added the grouping",
    // on the actual Apple TV)
    //
    // A marker written before the first page and cleared
    // on every clean exit (finished, cancelled, switched
    // off, error kept). Finding it at the next start
    // means the app died - or was killed - mid-pass.
    // Once: the next pass runs smaller and slower.
    // Twice: it stays paused until Eric resumes it, so
    // a poison page or a memory wall can never loop
    // silently at launch. Force-quitting mid-pass counts
    // the same as a crash here, deliberately: from the
    // store's side they are the same event, and Resume
    // is one button.

    /// Record a start; returns how many unclean stops
    /// preceded it, counting the one just discovered.
    static func notePassStarting(defaults: UserDefaults = .standard) -> Int {
        var unclean = defaults.integer(forKey: prefix + "uncleanStops")
        if defaults.bool(forKey: prefix + "passRunning") {
            unclean += 1
            defaults.set(unclean, forKey: prefix + "uncleanStops")
        }
        defaults.set(true, forKey: prefix + "passRunning")
        return unclean
    }

    static func notePassEndedCleanly(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + "passRunning")
    }

    /// Eric's Resume: forget the deaths, keep the cursor
    /// and every stamp.
    static func clearUncleanStops(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + "uncleanStops")
        defaults.removeObject(forKey: prefix + "passRunning")
    }

    static func status(defaults: UserDefaults = .standard) -> SeriesGroupingStatusV2 {
        SeriesGroupingStatusV2(
            ready: defaults.bool(forKey: prefix + "ready"),
            processed: defaults.integer(forKey: prefix + "processed"),
            total: defaults.integer(forKey: prefix + "total"),
            showCount: defaults.integer(forKey: prefix + "shows"),
            episodeCount: defaults.integer(forKey: prefix + "episodes"),
            errorMessage: defaults.string(forKey: prefix + "error"),
            enabled: isEnabled(defaults: defaults),
            pausedAfterCrash: defaults.integer(forKey: prefix + "uncleanStops") >= 2,
            skippedRows: defaults.integer(forKey: prefix + "skipped"))
    }

    static func save(_ status: SeriesGroupingStatusV2,
                     defaults: UserDefaults = .standard) {
        defaults.set(status.ready, forKey: prefix + "ready")
        defaults.set(status.processed, forKey: prefix + "processed")
        defaults.set(status.total, forKey: prefix + "total")
        defaults.set(status.showCount, forKey: prefix + "shows")
        defaults.set(status.episodeCount, forKey: prefix + "episodes")
        defaults.set(status.skippedRows, forKey: prefix + "skipped")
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

    /// Season 0 is the panels' specials, named as such
    /// instead of "Season 0" (Dec 11, 2026). Order is
    /// unchanged: specials sort first, as stored.
    static func seasonLabel(_ season: Int) -> String {
        season == 0 ? "Specials" : "Season \(season)"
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

/// How hard the pass may push the store. Pure, so the
/// tests pin the duty cycle instead of a comment
/// claiming it. The rule that matters: rest at least
/// as long as the page took, so whatever a page costs
/// on this hardware in this build, the screen's reads
/// get half the store and a window every few seconds.
nonisolated struct SeriesGroupingPaceV2: Equatable, Sendable {
    /// Rows per page. TV memory is the binding
    /// constraint (Eric's crashes are the actual Apple
    /// TV), so the TV page is the small one.
    var pageSize: Int
    var minimumRestSeconds: Double
    var maximumRestSeconds: Double
    /// Seconds the centre waits before the first page,
    /// so first paint, the profile preload and the
    /// guide's first reads own the store alone.
    var initialDelaySeconds: Double

    static var standard: SeriesGroupingPaceV2 {
        #if os(tvOS)
        SeriesGroupingPaceV2(pageSize: 1000, minimumRestSeconds: 0.4,
                             maximumRestSeconds: 5, initialDelaySeconds: 25)
        #else
        SeriesGroupingPaceV2(pageSize: 2000, minimumRestSeconds: 0.25,
                             maximumRestSeconds: 4, initialDelaySeconds: 20)
        #endif
    }

    /// Tests and explicit calls: no waiting, caller-sized
    /// pages. Never what the centre runs.
    static func unpaced(pageSize: Int) -> SeriesGroupingPaceV2 {
        SeriesGroupingPaceV2(pageSize: pageSize, minimumRestSeconds: 0,
                             maximumRestSeconds: 0, initialDelaySeconds: 0)
    }

    func restSeconds(afterWorkSeconds work: Double) -> Double {
        guard maximumRestSeconds > 0 else { return 0 }
        return min(maximumRestSeconds, max(minimumRestSeconds, work))
    }

    /// After an unclean stop: half pages, double the
    /// floor rest. After two the pass does not run at
    /// all (see the crash-recovery state above).
    func afterUncleanStops(_ unclean: Int) -> SeriesGroupingPaceV2 {
        guard unclean >= 1 else { return self }
        var slowed = self
        slowed.pageSize = max(100, pageSize / 2)
        slowed.minimumRestSeconds = minimumRestSeconds * 2
        return slowed
    }

    static func shouldRun(uncleanStops: Int, enabled: Bool) -> Bool {
        enabled && uncleanStops < 2
    }
}

// MARK: - The service

nonisolated struct ShowEpisodesResultV2: Equatable, Sendable {
    var rows: [FilmRow] = []
    /// Resume seconds by episode film key.
    var resumes: [String: Double] = [:]
    /// The bounded fetch hit its cap: the list says so
    /// instead of pretending to be the whole show.
    var truncated = false
    var ranOnMainThread = false
}

actor SeriesGroupingService {
    /// See episodes(): the detail's row cap.
    nonisolated static let episodeRowCap = 4000
    private let container: ModelContainer
    let probe = ExecutorProbe()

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

    /// The backfill, and every reconcile after it.
    ///
    /// First pass: a cursor sweep in title order over
    /// the kind+title+key index that already exists -
    /// each TV row visited once per sweep, stamped rows
    /// skipped in place, the cursor persisted after
    /// every saved page. No page ever re-walks the
    /// stamped prefix, and no new index means no second
    /// migration wall at launch. Rows a concurrent load
    /// inserts behind the cursor are caught by one more
    /// sweep; if rows are still unstamped after that,
    /// the pass says so and does NOT flip ready over a
    /// half-stamped catalog.
    ///
    /// Reconcile (already ready): the unstamped
    /// predicate directly, unsorted - the remaining set
    /// is a load's new rows, not the catalog, and an
    /// unsorted page never asks the store to order a
    /// million rows to find them. A launch with nothing
    /// unstamped and no affected shows costs one count
    /// and stops.
    ///
    /// Every page: this actor (probe recorded inside the
    /// work), a fresh context dropped with the page,
    /// only that page's shows in memory, one save, a
    /// checkpoint, then a rest at least as long as the
    /// page took. Progress publishes at most every two
    /// seconds. A thrown fetch or save stops the pass
    /// with the reason kept, never read as "done".
    func run(
        pageSize: Int? = nil,
        pace requestedPace: SeriesGroupingPaceV2? = nil,
        progress: @MainActor @Sendable (SeriesGroupingStatusV2) -> Void = { _ in }
    ) async -> SeriesGroupingStatusV2 {
        probe.record()
        var status = SeriesGroupingStateV2.status()
        guard status.enabled else { return status }
        let unclean = SeriesGroupingStateV2.notePassStarting()
        // Every exit below is a clean one; only the app
        // dying leaves the marker for the next launch.
        defer { SeriesGroupingStateV2.notePassEndedCleanly() }
        guard SeriesGroupingPaceV2.shouldRun(
            uncleanStops: unclean, enabled: status.enabled) else {
            status.pausedAfterCrash = true
            await progress(status)
            return status
        }
        let pace = (requestedPace
            ?? pageSize.map(SeriesGroupingPaceV2.unpaced(pageSize:))
            ?? .standard).afterUncleanStops(unclean)
        status.errorMessage = nil
        status.pausedAfterCrash = false
        var remaining: Int
        do {
            remaining = try unstampedCount()
        } catch {
            status.errorMessage = error.localizedDescription
            SeriesGroupingStateV2.save(status)
            await progress(status)
            return status
        }
        if status.ready, remaining == 0,
           !SeriesGroupingStateV2.hasAffectedShows() {
            return status
        }
        if !status.ready {
            status.total = max(status.total, status.processed + remaining)
            SeriesGroupingStateV2.save(status)
        }
        await progress(status)
        var lastPublished = Date()

        var sweeps = 0
        while true {
            while !Task.isCancelled, SeriesGroupingStateV2.isEnabled() {
                // Playback first (BulkWorkPauseV2): wait
                // between pages, no gate or context held,
                // and pick the cursor back up by itself.
                await BulkWorkPauseV2.waitOutPlayback()
                if Task.isCancelled || BulkWorkPauseV2.isSafeModePaused {
                    return status
                }
                // One bulk job at a time, taken per page:
                // a dedupe or enrichment pass that starts
                // beside the backfill waits at most one
                // page, then the backfill sleeps here
                // until that pass is done.
                guard await BulkWorkGateV2.shared.acquire("series grouping", yieldToLoads: true)
                else { return status }
                let started = Date()
                let outcome: PageOutcome
                do {
                    outcome = try runOnePage(
                        firstPass: !status.ready, pageSize: pace.pageSize)
                } catch {
                    BulkWorkGateV2.shared.release("series grouping")
                    status.errorMessage = error.localizedDescription
                    SeriesGroupingStateV2.save(status)
                    await progress(status)
                    return status
                }
                BulkWorkGateV2.shared.release("series grouping")
                if outcome.rows == 0 { break }
                if !status.ready { status.processed += outcome.stamped }
                status.skippedRows += outcome.skipped
                SeriesGroupingStateV2.save(status)
                if Date().timeIntervalSince(lastPublished) >= 2 {
                    lastPublished = Date()
                    await progress(status)
                }
                // The rest is the fix, not a courtesy: the
                // store is one SQLite file and the guide,
                // the catalog and this pass all queue on
                // it. Sleeping here - off the actor's work,
                // no context held, no lock held - is what
                // lets the screen's reads win.
                let rest = pace.restSeconds(
                    afterWorkSeconds: Date().timeIntervalSince(started))
                if rest > 0 {
                    try? await Task.sleep(
                        for: .milliseconds(Int(rest * 1000)))
                } else {
                    await Task.yield()
                }
            }
            if Task.isCancelled || !SeriesGroupingStateV2.isEnabled() {
                status.enabled = SeriesGroupingStateV2.isEnabled()
                await progress(status)
                return status
            }
            if status.ready { break }
            // A sweep ended. Anything a concurrent load
            // inserted behind the cursor is still
            // unstamped; one more sweep catches it.
            SeriesGroupingStateV2.clearCursor()
            sweeps += 1
            do {
                remaining = try unstampedCount()
            } catch {
                status.errorMessage = error.localizedDescription
                SeriesGroupingStateV2.save(status)
                await progress(status)
                return status
            }
            if remaining == 0 { break }
            if sweeps >= 2 {
                status.errorMessage =
                    "\(remaining.formatted()) episodes were still ungrouped after two sweeps, so TV stays as episodes rather than flipping half-grouped."
                SeriesGroupingStateV2.save(status)
                await progress(status)
                return status
            }
            status.total = max(status.total, status.processed + remaining)
            SeriesGroupingStateV2.save(status)
        }

        // Deletions and reclassifications: recount each
        // named show whole, repair a missing card row.
        // One show at a time, yielding between, so a load
        // that deleted thousands of shows still cannot
        // own the store in one stretch.
        let affected = SeriesGroupingStateV2.takeAffectedShows()
        for (index, key) in affected.enumerated() {
            if Task.isCancelled || !SeriesGroupingStateV2.isEnabled() {
                // Everything not yet recounted goes back
                // on the list whole; nothing is dropped
                // because a pass stopped early.
                SeriesGroupingStateV2.noteAffectedShows(
                    Array(affected[index...]))
                status.enabled = SeriesGroupingStateV2.isEnabled()
                await progress(status)
                return status
            }
            recount(showKey: key)
            await Task.yield()
        }

        status.ready = true
        status.showCount = showRowCount()
        status.episodeCount = summedEpisodeCount()
        status.processed = max(status.processed, status.total)
        SeriesGroupingStateV2.clearCursor()
        SeriesGroupingStateV2.save(status)
        await progress(status)
        return status
    }

    private struct PageOutcome {
        var rows = 0
        var stamped = 0
        var skipped = 0
    }

    /// One page, whole: fetch, stamp what is unstamped,
    /// that page's shows only, cards carrying their
    /// counts, one save, cursor after the save. The
    /// context and every model in it die with the call.
    private func runOnePage(firstPass: Bool, pageSize: Int) throws -> PageOutcome {
        probe.record()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var descriptor: FetchDescriptor<FilmV2>
        if firstPass, let cursor = SeriesGroupingStateV2.cursor() {
            let title = cursor.title
            let key = cursor.key
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate {
                    $0.kind == "tv"
                        && ($0.title > title
                            || ($0.title == title && $0.key > key))
                },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        } else if firstPass {
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate { $0.kind == "tv" },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        } else {
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate {
                    $0.kind == "tv" && $0.seriesStamped == false
                })
        }
        descriptor.fetchLimit = pageSize
        let page = try context.fetch(descriptor)
        guard !page.isEmpty else { return PageOutcome() }
        var outcome = PageOutcome(rows: page.count)
        let unstamped = page.filter { !$0.seriesStamped }
        if !unstamped.isEmpty {
            let slugs = sourceSlugs(forKeys: unstamped.map(\.key), in: context)
            for film in unstamped {
                // Per-row isolation: a panel title of
                // absurd length is not parsed at all - it
                // stays its own card, counted, and the
                // page moves on. (The identity scan
                // itself is bounds-safe; see
                // ShowIdentityV2's offset guard.)
                if film.title.count > 2000 {
                    film.showKey = ""
                    film.isCatalogCard = true
                    outcome.skipped += 1
                } else {
                    SeriesGroupingLogicV2.applyIdentity(to: film)
                }
                film.seriesStamped = true
            }
            let keys = Set(unstamped.map(\.showKey).filter { !$0.isEmpty })
            var shows = loadShows(keys: keys, in: context)
            for film in unstamped where film.isEpisodeRow {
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
            }
            writeShows(keys, from: shows, in: context)
            // Cards carry the counts, in the same context
            // and the same save - no end-of-pass pass over
            // every show, and a card is never stale by
            // more than the page that touched it.
            finalizeCards(keys: keys, shows: shows, in: context)
            try context.save()
            outcome.stamped = unstamped.count
        }
        if firstPass, let last = page.last {
            SeriesGroupingStateV2.saveCursor(title: last.title, key: last.key)
        }
        return outcome
    }

    /// One show's episodes, visible-source and kids
    /// checked here so no detail can leak: kids approval
    /// is per title (no show-level approval), so a kids
    /// episode list is exactly the approved episodes, and
    /// adult groups never reach a kids profile.
    /// Playback toggles do not hide episodes - an unplayable
    /// episode is badged in the list, not missing from it.
    func episodes(
        showKey: String, enabledSourceIds: Set<String>,
        hiddenCategories: [String: Set<String>] = [:]
    ) async -> ShowEpisodesResultV2 {
        probe.record()
        var result = ShowEpisodesResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard !showKey.isEmpty else { return result }
        let context = ModelContext(container)
        let wanted = showKey
        // Bounded (Dec 11, 2026): this fetch was the one
        // unbounded read in the detail - a daily show
        // with quality variants across panels can hold
        // many thousands of rows, and the A8 TV is the
        // floor. One indexed showKey fetch, capped, one
        // row past the cap so truncation is known and
        // said on screen, never silent. 4,000 rows is
        // far past any scripted series with variants;
        // season-at-a-time paging is the upgrade if a
        // real show ever hits it.
        var descriptor = FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.showKey == wanted },
            sortBy: [SortDescriptor(\.season), SortDescriptor(\.episode),
                     SortDescriptor(\.title)])
        descriptor.fetchLimit = Self.episodeRowCap + 1
        let fetched = (try? context.fetch(descriptor)) ?? []
        result.truncated = fetched.count > Self.episodeRowCap
        let rows = Array(fetched.prefix(Self.episodeRowCap))
        let slugs = sourceSlugs(forKeys: rows.map(\.key), in: context)
        let restriction = KidsRestrictionV2.current()
        // Adult as the catalog reads it (the profile's
        // setting mirrored to this key), not kids-only:
        // a variant filed under an adult group must not
        // leak into a clean show's episode list while
        // adult is off.
        let adultVisible = !restriction.isKids
            && UserDefaults.standard.bool(
                forKey: AppSettingsKey.adultVisible)
        result.rows = rows.filter { film in
            guard restriction.allowsFilm(film.key, showKey: film.showKey, kind: film.kind, certification: film.usCertification)
            else { return false }
            if !adultVisible, AdultCategoryV2.isAdult(film.group) {
                return false
            }
            let held = slugs[film.key] ?? []
            // An enabled source that does not hide this
            // row's category - the catalog's own rule.
            return held.contains { slug in
                (enabledSourceIds.contains(slug) || slug.isEmpty)
                    && !(hiddenCategories[slug]?.contains(film.group) ?? false)
            }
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

    /// TV rows with no show: markerless titles, specials
    /// panels never numbered, loose listings. One
    /// fetchCount in this actor for Settings -> Data,
    /// so "mostly a card per show" (Eric, Dec 11, 2026)
    /// has a real number beside it instead of a guess.
    func ungroupedTVCount() async -> Int {
        probe.record()
        let context = ModelContext(container)
        return (try? context.fetchCount(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.kind == "tv" && $0.showKey == "" }))) ?? 0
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

    /// One count per pass, not per page. Thrown, never
    /// read as zero: zero means "flip ready", and a
    /// store error must not be able to say that.
    private func unstampedCount() throws -> Int {
        let context = ModelContext(container)
        return try context.fetchCount(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.kind == "tv" && $0.seriesStamped == false }))
    }

    private func showRowCount() -> Int {
        let context = ModelContext(container)
        return (try? context.fetchCount(FetchDescriptor<ShowV2>())) ?? 0
    }

    /// Distinct episodes across every show, summed from
    /// the bookkeeping in bounded light pages once at
    /// the end of a pass - the number the status line
    /// quotes, never a held dictionary's byproduct.
    private func summedEpisodeCount() -> Int {
        let context = ModelContext(container)
        var total = 0
        var offset = 0
        while true {
            var descriptor = FetchDescriptor<ShowV2>(
                sortBy: [SortDescriptor(\.key)])
            descriptor.propertiesToFetch = [\.episodeCount]
            descriptor.fetchLimit = 5000
            descriptor.fetchOffset = offset
            let page = (try? context.fetch(descriptor)) ?? []
            if page.isEmpty { break }
            total += page.reduce(0) { $0 + $1.episodeCount }
            offset += page.count
            if page.count < 5000 { break }
        }
        return total
    }

    /// Only the shows one page touched, from their
    /// stored bookkeeping. This is the memory fix in one
    /// function: the first cut loaded every show at the
    /// start and held the dictionary - episode-code sets
    /// and all - for the whole pass.
    private func loadShows(
        keys: Set<String>, in context: ModelContext
    ) -> [String: Accumulator] {
        guard !keys.isEmpty else { return [:] }
        var shows: [String: Accumulator] = [:]
        let keyList = Array(keys)
        var index = 0
        while index < keyList.count {
            let chunk = Set(keyList[index..<min(index + 5000, keyList.count)])
            for show in (try? context.fetch(FetchDescriptor<ShowV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? [] {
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
            index += chunk.count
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
    private func recount(showKey: String) {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let wanted = showKey
        let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.showKey == wanted },
            sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)]))) ?? []
        guard let first = rows.first else {
            writeShows([showKey], from: [:], in: context)
            try? context.save()
            return
        }
        let held = loadShows(keys: [showKey], in: context)[showKey]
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
        writeShows([showKey], from: [showKey: show], in: context)
        finalizeCards(keys: [showKey], shows: [showKey: show], in: context)
        try? context.save()
    }

    /// The touched shows' card rows, counts stamped in
    /// the caller's context so they land in the caller's
    /// one save.
    private func finalizeCards(
        keys: Set<String>, shows: [String: Accumulator],
        in context: ModelContext
    ) {
        let wanted = keys.compactMap { shows[$0] }
        var index = 0
        while index < wanted.count {
            let slice = Array(wanted[index..<min(index + 5000, wanted.count)])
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
            index += slice.count
        }
    }
}

// MARK: - The manual regroup (Dec 11, 2026 07:36 EST)

extension SeriesGroupingService {

    private struct RegroupPageOutcome {
        var rows = 0
        var grouped = 0
        var newShows = 0
        var joinedExisting = 0
        var skipped = 0
    }

    /// Re-read the TV rows with no show under the current
    /// identity rules, at Eric's press only (the design
    /// and the ungrouped-only rule are in
    /// SeriesRegroupV2.swift). The backfill's own
    /// machinery throughout, because it already solved
    /// this device: a persisted (title, key) cursor so
    /// each title is visited once and a resume never
    /// re-walks the checked prefix, the standard pace
    /// (1,000-row pages on the TV, 2,000 on the phone,
    /// resting at least as long as each page took), the
    /// bulk gate per page, playback waited out between
    /// pages holding nothing, a fresh context per page
    /// and only that page's shows in memory. Cancel and
    /// error keep the checkpoint; a finished run counts
    /// what is actually left. Refused, plainly, until
    /// the first grouping is ready and while safe mode
    /// holds catalog work - the button says the same, so
    /// this guard is the belt to its braces.
    func regroupUngrouped(
        fresh: Bool,
        pace: SeriesGroupingPaceV2 = .standard,
        defaults: UserDefaults = .standard,
        progress: @MainActor @Sendable (SeriesRegroupStatusV2) -> Void = { _ in }
    ) async -> SeriesRegroupStatusV2 {
        probe.record()
        var status = SeriesRegroupStateV2.stored(defaults: defaults)
            ?? SeriesRegroupStatusV2(version: ShowIdentityV2.version)
        guard SeriesGroupingStateV2.isReady(defaults: defaults),
              !BulkWorkPauseV2.isSafeModePaused else {
            status.errorMessage =
                "grouping is not ready on this device yet, so there is no ungrouped set to re-read."
            return status
        }
        let resuming = !fresh
            && SeriesRegroupStateV2.hasCheckpoint(defaults: defaults)
        if !resuming {
            SeriesRegroupStateV2.clearCursor(defaults: defaults)
            status = SeriesRegroupStatusV2(version: ShowIdentityV2.version)
            do {
                status.before = try ungroupedCount()
            } catch {
                status.errorMessage = error.localizedDescription
                SeriesRegroupStateV2.save(status, defaults: defaults)
                return status
            }
        }
        status.errorMessage = nil
        status.finished = false
        status.remaining = nil
        SeriesRegroupStateV2.save(status, defaults: defaults)
        await progress(status)
        var lastPublished = Date()

        while !Task.isCancelled {
            // Playback first (BulkWorkPauseV2), exactly as
            // the backfill: a run Eric pressed still
            // stands down between pages while something
            // plays on small hardware, and picks itself
            // back up when playback ends.
            await BulkWorkPauseV2.waitOutPlayback()
            if Task.isCancelled || BulkWorkPauseV2.isSafeModePaused { break }
            guard await BulkWorkGateV2.shared.acquire(
                "series regroup", yieldToLoads: true) else { break }
            let started = Date()
            let outcome: RegroupPageOutcome
            do {
                outcome = try regroupOnePage(
                    pageSize: pace.pageSize, defaults: defaults)
            } catch {
                BulkWorkGateV2.shared.release("series regroup")
                status.errorMessage = error.localizedDescription
                SeriesRegroupStateV2.save(status, defaults: defaults)
                refreshGroupingCounts(defaults: defaults)
                await progress(status)
                return status
            }
            BulkWorkGateV2.shared.release("series regroup")
            if outcome.rows == 0 {
                status.finished = true
                status.remaining = (try? ungroupedCount()) ?? status.remaining
                SeriesRegroupStateV2.clearCursor(defaults: defaults)
                break
            }
            status.checked += outcome.rows
            status.grouped += outcome.grouped
            status.newShows += outcome.newShows
            status.joinedExisting += outcome.joinedExisting
            status.skipped += outcome.skipped
            SeriesRegroupStateV2.save(status, defaults: defaults)
            if Date().timeIntervalSince(lastPublished) >= 2 {
                lastPublished = Date()
                await progress(status)
            }
            let rest = pace.restSeconds(
                afterWorkSeconds: Date().timeIntervalSince(started))
            if rest > 0 {
                try? await Task.sleep(for: .milliseconds(Int(rest * 1000)))
            } else {
                await Task.yield()
            }
        }
        // Cancelled or finished, the grouping line's
        // show and episode counts are this run's to
        // refresh - quoting the numbers from before it
        // would be the stale-count bug in a new hat.
        SeriesRegroupStateV2.save(status, defaults: defaults)
        refreshGroupingCounts(defaults: defaults)
        await progress(status)
        return status
    }

    /// One page of ungrouped TV rows in title order past
    /// the cursor, re-read and bookkept in one save.
    /// The predicate rides the kind+title+key index and
    /// the cursor only ever moves forward, so the whole
    /// run is one walk, never a page re-scanning what
    /// earlier pages checked. A show that already exists
    /// is loaded from its bookkeeping and keeps its card
    /// row - new rows join it as non-cards and its counts
    /// are re-stamped in the same save; a show seen for
    /// the first time takes the first of its rows in
    /// title order as the card, the backfill's rule.
    private func regroupOnePage(
        pageSize: Int, defaults: UserDefaults
    ) throws -> RegroupPageOutcome {
        probe.record()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var descriptor: FetchDescriptor<FilmV2>
        if let cursor = SeriesRegroupStateV2.cursor(defaults: defaults) {
            let title = cursor.title
            let key = cursor.key
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate {
                    $0.kind == "tv" && $0.showKey == ""
                        && ($0.title > title
                            || ($0.title == title && $0.key > key))
                },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        } else {
            descriptor = FetchDescriptor<FilmV2>(
                predicate: #Predicate { $0.kind == "tv" && $0.showKey == "" },
                sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        }
        descriptor.fetchLimit = pageSize
        let page = try context.fetch(descriptor)
        guard !page.isEmpty else { return RegroupPageOutcome() }
        var outcome = RegroupPageOutcome(rows: page.count)
        for film in page {
            // The backfill's per-row isolation: an absurd
            // title stays its own card, counted.
            if film.title.count > 2000 {
                film.isCatalogCard = true
                outcome.skipped += 1
            } else {
                SeriesGroupingLogicV2.applyIdentity(to: film)
            }
            film.seriesStamped = true
        }
        let grouped = page.filter(\.isEpisodeRow)
        outcome.grouped = grouped.count
        if !grouped.isEmpty {
            let slugs = sourceSlugs(forKeys: grouped.map(\.key), in: context)
            let keys = Set(grouped.map(\.showKey))
            var shows = loadShows(keys: keys, in: context)
            let newKeys = keys.filter { shows[$0] == nil }
            outcome.newShows = newKeys.count
            outcome.joinedExisting = grouped.filter {
                !newKeys.contains($0.showKey)
            }.count
            for film in grouped {
                var show = shows[film.showKey] ?? Accumulator(
                    key: film.showKey, title: film.showTitle, year: film.year,
                    posterURL: film.posterURL, group: film.group,
                    genreKeys: film.genreKeys,
                    representativeFilmKey: film.key)
                film.isCatalogCard = show.representativeFilmKey == film.key
                if !film.isCatalogCard {
                    film.showEpisodeCount = 0
                    film.showSeasonCount = 0
                }
                show.codes.insert(SeriesGroupingLogicV2.code(
                    season: film.season, episode: film.episode))
                show.rowCount += 1
                if show.posterURL.isEmpty { show.posterURL = film.posterURL }
                show.slugs.formUnion(slugs[film.key] ?? [])
                shows[film.showKey] = show
            }
            writeShows(keys, from: shows, in: context)
            finalizeCards(keys: keys, shows: shows, in: context)
        }
        try context.save()
        if let last = page.last {
            SeriesRegroupStateV2.saveCursor(
                title: last.title, key: last.key, defaults: defaults)
        }
        return outcome
    }

    /// Thrown, never read as zero: zero would tell Eric
    /// there was nothing to regroup when the store
    /// simply failed to answer.
    private func ungroupedCount() throws -> Int {
        let context = ModelContext(container)
        return try context.fetchCount(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.kind == "tv" && $0.showKey == "" }))
    }

    private func refreshGroupingCounts(defaults: UserDefaults) {
        var grouping = SeriesGroupingStateV2.status(defaults: defaults)
        grouping.showCount = showRowCount()
        grouping.episodeCount = summedEpisodeCount()
        SeriesGroupingStateV2.save(grouping, defaults: defaults)
    }
}

extension FilmV2 {
    nonisolated var isEpisodeRow: Bool { !showKey.isEmpty }
}

/// The one grouping pass for the app, and the status the
/// screens render. Started at launch and after load
/// flows; single-flight, never a gate on entry - and
/// since Dec 10, 2026 22:00, never a competitor for
/// first paint either: the first page waits out the
/// profile preload and the guide's first reads
/// (SeriesGroupingPaceV2.initialDelaySeconds), the task
/// runs at utility priority, and the switch in
/// Settings -> Data can stop it before it ever starts.
/// The service is an actor, so the work is off the main
/// thread by construction and the probe records it
/// inside each page; this centre only publishes.
@MainActor
final class SeriesGroupingCenterV2: ObservableObject {
    static let shared = SeriesGroupingCenterV2()
    @Published private(set) var status = SeriesGroupingStateV2.status()
    @Published private(set) var isRunning = false
    /// Waiting out first paint; the store is untouched.
    @Published private(set) var isWaiting = false
    /// Measured, not promised: rows stamped per second
    /// over the current pass, rests included. The
    /// diagnostics line Eric can read instead of us
    /// guessing what a page costs on his TV.
    @Published private(set) var rowsPerSecond: Int?
    private var task: Task<Void, Never>?
    private var rerunRequested = false
    private var passStartedAt: Date?
    private var passStartedProcessed = 0

    func start(container: ModelContainer,
               initialDelaySeconds: Double? = nil) {
        status = SeriesGroupingStateV2.status()
        // Safe mode pauses grouping too (LaunchSafetyV2);
        // Resume re-runs the launch stretch that starts
        // it, and the Settings switch stays the manual
        // door once resumed.
        // Playback is NOT a refusal here: the pass waits
        // between pages, so starting while something plays
        // costs a waiting task, while refusing would lose
        // grouping until the next launch.
        guard status.enabled, !status.pausedAfterCrash,
              !BulkWorkPauseV2.isSafeModePaused else { return }
        if task != nil {
            // A load landed beside the pass: one follow-up,
            // so its tail rows are never left unstamped.
            rerunRequested = true
            return
        }
        let delay = initialDelaySeconds
            ?? SeriesGroupingPaceV2.standard.initialDelaySeconds
        isRunning = true
        isWaiting = delay > 0
        // The shared centre outlives the pass by design.
        task = Task(priority: .utility) {
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            }
            self.isWaiting = false
            guard !Task.isCancelled, SeriesGroupingStateV2.isEnabled() else {
                self.isRunning = false
                self.task = nil
                self.status = SeriesGroupingStateV2.status()
                return
            }
            let service = SeriesGroupingService(container: container)
            repeat {
                self.rerunRequested = false
                self.passStartedAt = Date()
                self.passStartedProcessed =
                    SeriesGroupingStateV2.status().processed
                self.status = await service.run { update in
                    self.status = update
                    if let started = self.passStartedAt {
                        let seconds = Date().timeIntervalSince(started)
                        let rows = update.processed - self.passStartedProcessed
                        if seconds >= 5, rows > 0 {
                            self.rowsPerSecond = Int(Double(rows) / seconds)
                        }
                    }
                }
            } while self.rerunRequested && !Task.isCancelled
                && SeriesGroupingStateV2.isEnabled()
            self.isRunning = false
            self.task = nil
            self.status = SeriesGroupingStateV2.status()
        }
    }

    /// The off switch, mid-pass: the page in flight
    /// finishes its save or is abandoned unsaved, the
    /// cursor and stamps stay, nothing restarts until
    /// the switch goes back on.
    func stop() {
        task?.cancel()
        task = nil
        isRunning = false
        isWaiting = false
        rerunRequested = false
        status = SeriesGroupingStateV2.status()
    }

    /// Eric's Resume after the pass paused itself.
    func resume(container: ModelContainer) {
        SeriesGroupingStateV2.clearUncleanStops()
        status = SeriesGroupingStateV2.status()
        start(container: container, initialDelaySeconds: 0)
    }

    func refreshStatus() {
        status = SeriesGroupingStateV2.status()
    }
}

/// Settings -> Data -> Series grouping, one section both
/// platforms render: the switch, where the pass has
/// got to in plain numbers, and Resume when it paused
/// itself. Reachable at launch whatever the pass is
/// doing, because the pass waits out first paint and
/// this screen reads no catalog.
struct SeriesGroupingSettingsSectionV2: View {
    let container: ModelContainer
    @ObservedObject private var center = SeriesGroupingCenterV2.shared
    @ObservedObject private var regroup = SeriesRegroupCenterV2.shared
    @State private var enabled = SeriesGroupingStateV2.isEnabled()
    @State private var ungroupedCount: Int?

    var body: some View {
        Section("Series grouping") {
            Toggle("Group episodes into shows", isOn: $enabled)
                .onChange(of: enabled) { _, on in
                    SeriesGroupingStateV2.setEnabled(on)
                    if on {
                        center.refreshStatus()
                        center.start(container: container,
                                     initialDelaySeconds: 0)
                    } else {
                        center.stop()
                    }
                }
            Text(detailLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let memory = AppMemoryV2.line() {
                Text(memory)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let ungroupedCount {
                Text("\(ungroupedCount.formatted()) TV titles have no season and episode a panel numbered - specials, loose listings, 24/7 rows - so each stays its own card and still plays.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            SeriesRegroupSettingsV2(
                container: container, groupingEnabled: enabled)
            BackgroundWorkDiagnosticsV2(container: container)
            if center.status.pausedAfterCrash, enabled {
                Button("Resume grouping") {
                    center.resume(container: container)
                }
            }
        }
        .onAppear {
            enabled = SeriesGroupingStateV2.isEnabled()
            center.refreshStatus()
        }
        .task(id: regroup.completionCount) {
            // One fetchCount in the grouping actor, on
            // this screen only - never a catalog walk.
            // Re-run when a regroup ends, so the number
            // beside the button is the new one.
            ungroupedCount = await SeriesGroupingService(
                container: container).ungroupedTVCount()
        }
    }

    private var detailLine: String {
        let status = center.status
        if !enabled {
            return "Off: TV shows episodes and no grouping runs. Everything already grouped is kept, so turning it back on picks up where it stopped."
        }
        if status.pausedAfterCrash {
            return "Paused by itself: the app stopped twice while grouping was running, so it will not restart on its own. \(status.processed.formatted()) of \(status.total.formatted()) episodes were grouped. Resume picks up where it stopped, at the same half speed."
        }
        if let error = status.errorMessage {
            return "Paused: \(error) It picks up where it stopped next launch."
        }
        if status.ready {
            var line = "Done: \(status.showCount.formatted()) shows from \(status.episodeCount.formatted()) episodes. New episodes group in the background after a load."
            if status.skippedRows > 0 {
                line += " \(status.skippedRows.formatted()) titles were too malformed to parse and stay their own card."
            }
            return line
        }
        if center.isWaiting {
            return "Waiting for the guide and catalog to load first, then grouping runs in the background at half speed. TV shows episodes until it finishes."
        }
        if status.total > 0 {
            var line = "Grouping in the background: \(status.processed.formatted()) of \(status.total.formatted()) episodes, resting between pages so the guide and catalog keep loading."
            if let rate = center.rowsPerSecond {
                line += " About \(rate.formatted()) episodes a second on this device."
            }
            return line
        }
        return "Grouping runs in the background after launch, once the guide and catalog have loaded. TV shows episodes until it finishes, then flips all at once."
    }
}
