// ProfilePreloadV2.swift
//
// The profile loading window, actually used (Eric,
// Dec 10, 2026 23:02 EST: "we don't seem to be taking
// advantage of our 10 seconds of loading time after a
// profile is selected" - then, clarifying: "o no, it
// lands almost immediately, we don't even use it", and
// "the point of that 10 second window is to try to make
// sure there is at least something usable").
//
// What the audit found, in code:
//   - TV: the gate's choose() called ONLY
//     runner.fetchOwedGuides(), which returns at once
//     when no playlist carries epgRefetchOwed (the
//     normal launch: owed is a category re-shown or a
//     kids approval, not staleness). The completion
//     flag was set within milliseconds, landWithin
//     exited on its first slice, and the Guide then
//     owed everything: the channel scan, its first
//     page, the 12-hour programme window, every logo -
//     and On Demand owed its grid page and rail scan
//     whenever Eric first opened it. There was no TV
//     preload holder at all; AppPreloadV2 was iOS-only
//     in practice.
//   - iOS: a real preload existed (guide scan + first
//     page + a 1,200-row film slice), started behind
//     the picker, so a quick pick waited only for what
//     was left of it and a slow pick waited for
//     nothing. It never fetched the programme window
//     (300 channels x 12 hours - the Guide's first
//     paint still owed it), never touched a logo or a
//     poster, and its builder read the raw adult
//     toggle where the views read the kids-effective
//     one, so a kids profile's warmed scan could fail
//     the signature match and be thrown away whole.
//     The cap was 6 seconds, not Eric's 10.
//
// The contract now, both platforms, core first and
// provably (something usable beats everything
// attempted):
//   CORE - 1) the guide scan (favorites, categories and
//   counts are one pass; a second favorites scan would
//   pay the channel table twice for a count the first
//   pass already has), 2) the Guide's first page of
//   real rows plus the favorites' rows when they are
//   not that page, 3) the 12-hour programme window for
//   those rows, handed to the grid through the cache
//   below so landing does not refetch it.
//   WITH TIME LEFT - 4) On Demand's first slice/grid
//   page, 5) its rails, 6) bounded logo/poster
//   prefetch for the rows that will actually be on
//   screen. A nice-to-have step only STARTS inside the
//   cutoff; one already running at the cap finishes
//   behind the landed screen, in the same model the
//   screen reads, never duplicated.
//   BUDGET - 10 seconds for the window as a whole; the
//   core alone gets a longer leash (15) because landing
//   on spinners at 10 to honour a round number is the
//   bug Eric reported, and never a second past that.
//   "Start now" is always there. Work that finishes in
//   2 seconds lands in 2 seconds - no padding, ever.
//
// Every step is timed and the run's lines are kept
// (Settings -> Data, and the loading screen names the
// step it is on), so "is it using the time" is a
// reading, not an argument. If the cap hits with the
// core still owed, the lines say exactly what is owed.
//
// Memory, AppleTV5,3 first: the scan is the scan the
// Guide always did (light rows, key list), the window
// is the window the grid always fetched (300 channels,
// plus favorites), images go through the existing
// thumbnailed, cost-limited PosterImageCache in small
// batches, and On Demand holds a grid page and bounded
// rails. Nothing here holds a second copy of anything:
// the TV holder owns the very models the tabs read,
// and the window cache is taken once, by the first
// grid that can use it.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Combine
import Foundation
import SwiftData
import UIKit

// MARK: - Step timing, kept where Eric can read it

/// One preload run's honest record: the step on screen
/// now, and a line per finished step with its
/// milliseconds. Persisted whole at every change, so
/// Settings -> Data shows the last run even after a
/// relaunch, and a run that died mid-step still shows
/// how far it got. Main-actor: steps report from the
/// preload tasks, which hop here to write.
@MainActor
final class ProfilePreloadLogV2: ObservableObject {
    static let shared = ProfilePreloadLogV2()

    /// What the loading screen says right now.
    @Published private(set) var currentLine: String?
    @Published private(set) var lines: [String] = []

    private var runStartedAt: Date?
    private var firstPaintNoted = true
    private let defaults: UserDefaults
    private static let key = "preload.lastRunLines.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lines = defaults.stringArray(forKey: Self.key) ?? []
    }

    func beginRun(profileName: String) {
        runStartedAt = Date()
        firstPaintNoted = false
        currentLine = "Loading \(profileName)…"
        lines = ["Profile loading — \(profileName), "
            + Date().formatted(date: .abbreviated, time: .standard)]
        persist()
    }

    /// Name the step starting now; returns its start, to
    /// hand back to finishStep.
    @discardableResult
    func beginStep(_ line: String) -> Date {
        currentLine = line
        return Date()
    }

    func finishStep(_ name: String, since started: Date, detail: String = "") {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        lines.append("\(name): \(ms) ms" + (detail.isEmpty ? "" : " — \(detail)"))
        persist()
    }

    func note(_ line: String) {
        lines.append(line)
        persist()
    }

    /// Seconds since this run began (0 with no run) - the
    /// nice-to-have cutoff reads this, never a guess.
    var elapsedSeconds: Double {
        runStartedAt.map { Date().timeIntervalSince($0) } ?? 0
    }

    /// The gate landed: how long the window actually
    /// held, and what was still owed if anything was.
    func noteLanding(owed: [String]) {
        let held = String(format: "%.1f", elapsedSeconds)
        lines.append(owed.isEmpty
            ? "Landed after \(held) s with the core ready."
            : "Landed after \(held) s, still owed: "
                + owed.joined(separator: ", ")
                + " (finishing behind the screen).")
        currentLine = nil
        persist()
    }

    /// The first Guide paint after landing, once per run:
    /// rows on screen, and how long after the pick. This
    /// is the number the whole window exists to shrink.
    func noteFirstPaint(rows: Int, surface: String) {
        guard !firstPaintNoted, rows > 0 else { return }
        firstPaintNoted = true
        let at = String(format: "%.1f", elapsedSeconds)
        lines.append("First \(surface) paint: \(rows) rows, \(at) s after the pick.")
        persist()
    }

    private func persist() {
        defaults.set(Array(lines.suffix(24)), forKey: Self.key)
    }
}

// MARK: - The programme window handoff

/// The window the preload fetched, for the first grid
/// that can use it. Keyed by what actually decides the
/// programmes - the window start, the hours, and the
/// channel ids COVERED (the Guide's first page plus the
/// favorites, so a favorites landing is covered too) -
/// never by a view's channelsVersion or EPG-loading
/// set, which move for reasons that do not change a
/// single stored programme. GuideWindowStoreV2 consults
/// this only for its FIRST fetch and taking clears it:
/// a later signature change (a page appended, a guide
/// load finishing, the hour rolling) always refetches,
/// so a refresh can never be masked by the preload.
@MainActor
final class ProfilePreloadWindowCacheV2 {
    static let shared = ProfilePreloadWindowCacheV2()

    private var covered: Set<String> = []
    private var windowStart: Date?
    private var hours = 0
    private var programmes: [String: [ProgrammeRow]] = [:]

    func store(
        channelIds: [String], windowStart: Date, hours: Int,
        programmes: [String: [ProgrammeRow]]
    ) {
        covered = Set(channelIds)
        self.windowStart = windowStart
        self.hours = hours
        self.programmes = programmes
    }

    /// The preloaded programmes when they cover exactly
    /// this fetch's window and every channel it asks
    /// for. A miss takes nothing.
    func take(matching signature: GuideWindowSignatureV2) -> [String: [ProgrammeRow]]? {
        guard windowStart == signature.windowStart,
              hours == signature.hoursShown,
              !signature.channelIds.isEmpty,
              Set(signature.channelIds).isSubset(of: covered)
        else { return nil }
        let taken = programmes
        covered = []
        windowStart = nil
        hours = 0
        programmes = [:]
        return taken
    }

    func clear() {
        covered = []
        windowStart = nil
        hours = 0
        programmes = [:]
    }
}

// MARK: - Bounded image prefetch

/// Logos and posters for the rows about to be on
/// screen, through the one thumbnailed, cost-limited
/// cache the rows themselves read - so a prefetched
/// image is the image, not a warm URLCache and a second
/// decode. Bounded three ways: a count cap, small
/// batches (an A8 decoding thirty posters at once is a
/// stall, not a preload), and a short per-image timeout
/// (decoration never holds the window; a slow panel
/// logo loads when its row asks, as before). Already
/// cached images are free and skipped.
enum ProfilePreloadImagesV2 {
    #if os(tvOS)
    nonisolated static let logoCap = 24
    nonisolated static let posterCap = 24
    #else
    nonisolated static let logoCap = 36
    nonisolated static let posterCap = 36
    #endif
    nonisolated static let batchSize = 4
    nonisolated static let timeoutSeconds: Double = 4

    /// The urls worth fetching, pure (tested): first
    /// occurrences in row order, empties and repeats
    /// dropped, capped.
    nonisolated static func wanted(_ urls: [String], cap: Int) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for url in urls where !url.isEmpty && seen.insert(url).inserted {
            result.append(url)
            if result.count >= cap { break }
        }
        return result
    }

    @MainActor
    static func prefetch(_ urls: [String], cap: Int) async -> Int {
        let wanted = wanted(urls, cap: cap)
            .filter { PosterImageCache.shared.image(for: $0) == nil }
        var fetched = 0
        var index = 0
        while index < wanted.count {
            if Task.isCancelled || BulkWorkPauseV2.isPlaybackPaused { break }
            let batch = Array(wanted[index..<min(index + batchSize, wanted.count)])
            index += batch.count
            let images = await withTaskGroup(
                of: (String, UIImage?).self
            ) { group in
                for urlString in batch {
                    group.addTask {
                        guard let url = URL(string: urlString) else {
                            return (urlString, nil)
                        }
                        return (urlString, await PosterImageCache.fetchPoster(
                            from: url, timeout: timeoutSeconds))
                    }
                }
                var collected: [(String, UIImage?)] = []
                for await item in group { collected.append(item) }
                return collected
            }
            for (urlString, image) in images {
                if let image {
                    PosterImageCache.shared.store(image, for: urlString)
                    fetched += 1
                }
            }
        }
        return fetched
    }
}

// MARK: - What is still owed

/// The landing verdict, pure (tested): the core pieces
/// by name when they are missing, so the loading copy
/// and the diagnostics say the same true thing.
nonisolated enum ProfilePreloadCoreV2 {
    static func owed(
        scanDone: Bool, rowsDone: Bool, windowDone: Bool
    ) -> [String] {
        var owed: [String] = []
        if !scanDone { owed.append("favorites and categories") }
        if !rowsDone { owed.append("guide rows") }
        if !windowDone { owed.append("guide data") }
        return owed
    }

    /// A nice-to-have step may start only inside the
    /// cutoff: starting the rail scan at 9.5 seconds
    /// does not use the window, it just moves the stall
    /// behind the landing.
    static func mayStartExtra(elapsed: Double) -> Bool {
        elapsed < PreloadBudgetV2.extraCutoffSeconds
    }
}

// MARK: - The TV holder

/// The TV's preload: it owns the very models the Guide
/// and On Demand tabs read, so the handoff is identity,
/// not a copy and not a refetch - the tabs' first
/// rebuilds recognise the filter the preload already
/// ran (or is still running) and adopt it. The root
/// creates one per session and hands it to the gate and
/// the tabs; picking a different profile re-runs it
/// under that profile's filters, and the models replace
/// their rows only when the new scan lands, as they
/// always have.
@MainActor
final class TVProfilePreloadV2: ObservableObject {
    let guideModel: TVChannelListModel
    let onDemandModel: TVOnDemandModel
    private let container: ModelContainer
    private var task: Task<Void, Never>?

    /// The run the gate is waiting on.
    private(set) var completion = PreloadCompletionV2()
    private(set) var coreOwed: [String] = ProfilePreloadCoreV2.owed(
        scanDone: false, rowsDone: false, windowDone: false)

    init(container: ModelContainer) {
        self.container = container
        guideModel = TVChannelListModel(container: container)
        onDemandModel = TVOnDemandModel(container: container)
    }

    /// Start the window's work for the profile just
    /// chosen (the gate has already switched, so the
    /// builders read it as active - the same builders,
    /// and now the same effective toggles, as the tabs).
    /// Returns at once; the gate polls `completion` and
    /// never awaits this task.
    func start(profileName: String) {
        task?.cancel()
        completion = PreloadCompletionV2()
        coreOwed = ProfilePreloadCoreV2.owed(
            scanDone: false, rowsDone: false, windowDone: false)
        ProfilePreloadWindowCacheV2.shared.clear()
        let completion = self.completion
        task = Task { @MainActor in
            await self.run(profileName: profileName)
            completion.isDone = true
        }
    }

    private func run(profileName: String) async {
        let log = ProfilePreloadLogV2.shared
        log.beginRun(profileName: profileName)
        let context = ModelContext(container)
        guard let built = V2PreloadBuilder.guideFilter(
            context: context, hideUnplayableOverride: true)
        else {
            log.note("No sources to preload.")
            coreOwed = []
            completion.coreDone = true
            return
        }
        let filmFilter = V2PreloadBuilder.filmFilter(context: context)

        // CORE 1+2: the scan and the first page, in the
        // Guide's own model. One pass carries favorites,
        // categories and counts.
        var started = log.beginStep("Loading favorites and categories…")
        await guideModel.preload(filter: built.filter)
        guard !Task.isCancelled else { return }
        log.finishStep("Favorites, categories and guide rows", since: started,
                       detail: "\(guideModel.matchingCount) channels, "
                           + "\(guideModel.categories.count) categories, "
                           + "\(guideModel.rows.count) rows ready")
        coreOwed = ProfilePreloadCoreV2.owed(
            scanDone: guideModel.hasLoadedOnce,
            rowsDone: guideModel.hasLoadedOnce, windowDone: false)

        // CORE 3: their guide data - the first page plus
        // the favorites' rows, one window fetch.
        started = log.beginStep("Loading guide data…")
        let favoriteRows = await favoriteRows(
            filter: built.filter, service: guideModel.catalog)
        let rows = guideModel.rows + favoriteRows.filter { favorite in
            !guideModel.rows.contains { $0.key == favorite.key }
        }
        let windowStart = GuideWindowMath.windowStart(for: Date())
        if !rows.isEmpty {
            let ids = rows.map(\.tvgKey)
            let window = await guideModel.catalog.window(
                channelIds: ids, windowStart: windowStart,
                hoursShown: TVGuideGridMath.fetchedHours)
            ProfilePreloadWindowCacheV2.shared.store(
                channelIds: ids, windowStart: windowStart,
                hours: TVGuideGridMath.fetchedHours,
                programmes: window.programmesByChannel)
            log.finishStep("Guide data", since: started,
                           detail: "\(window.programmesByChannel.count) channels "
                               + "with programs, favorites and recents included")
        } else {
            log.finishStep("Guide data", since: started, detail: "no rows yet")
        }
        guard !Task.isCancelled else { return }
        coreOwed = ProfilePreloadCoreV2.owed(
            scanDone: guideModel.hasLoadedOnce,
            rowsDone: guideModel.hasLoadedOnce, windowDone: true)
        completion.coreDone = coreOwed.isEmpty

        // WITH TIME LEFT, in order. Each step checks the
        // cutoff before starting; what does not start is
        // named, and the tab does it on first open
        // exactly as before.
        if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds) {
            started = log.beginStep("Loading channel logos…")
            let fetched = await ProfilePreloadImagesV2.prefetch(
                rows.map(\.logoURL), cap: ProfilePreloadImagesV2.logoCap)
            log.finishStep("Channel logos", since: started,
                           detail: "\(fetched) fetched")
        }
        guard !Task.isCancelled else { return }
        if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds),
           !filmFilter.sourceIds.isEmpty {
            started = log.beginStep("Loading On Demand…")
            await onDemandModel.preloadGrid(filter: filmFilter)
            log.finishStep("On Demand first page", since: started,
                           detail: "\(onDemandModel.gridRows.count) titles ready")
        } else {
            log.note("On Demand: not started in the window (core took the time); "
                + "it loads on first open.")
        }
        guard !Task.isCancelled else { return }
        if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds),
           !filmFilter.sourceIds.isEmpty {
            started = log.beginStep("Loading On Demand shelves…")
            await onDemandModel.preloadRails(filter: filmFilter)
            log.finishStep("On Demand shelves", since: started,
                           detail: "\(onDemandModel.totalCount) titles counted")
        }
        guard !Task.isCancelled else { return }
        if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds),
           !filmFilter.sourceIds.isEmpty {
            started = log.beginStep("Loading TMDB rails…")
            let entry = await TmdbRailsCenterV2.shared.load(
                filter: filmFilter, container: container)
            log.finishStep("TMDB rails", since: started,
                           detail: entry?.rails.hasRails == true
                               ? "held in the rails center" : "none to hold")
        }
        guard !Task.isCancelled else { return }
        if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds) {
            started = log.beginStep("Loading posters…")
            let posters = onDemandModel.gridRows.map(\.posterURL)
                + onDemandModel.newlyAdded.map(\.posterURL)
            let fetched = await ProfilePreloadImagesV2.prefetch(
                posters, cap: ProfilePreloadImagesV2.posterCap)
            log.finishStep("Posters", since: started, detail: "\(fetched) fetched")
        }
    }

    /// The favorites' rows by key, bounded - the scan
    /// already counted them; this is one indexed page so
    /// their guide data and logos are in the window even
    /// when the Guide opens on every channel. Kids: the
    /// filter's approved set is the scan itself, and
    /// favorite keys outside it are dropped here too.
    private func favoriteRows(
        filter: GuideFilterV2, service: GuideCatalogService
    ) async -> [ChannelRow] {
        // Favorites plus Recently Viewed (at most 30 more):
        // both pinned categories belong in the core window.
        let keys = Array(
            (Array(filter.favoriteKeys.prefix(100)) + filter.recentlyViewedKeys)
            .filter { filter.kidsRestriction.allowsChannel($0) })
        guard !keys.isEmpty else { return [] }
        return await service.page(keys: keys, offset: 0, limit: keys.count).rows
    }
}
