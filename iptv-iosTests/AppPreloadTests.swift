// AppPreloadTests.swift
//
// Tests for the every-launch profile picker and the launch
// preload behind it (see ProfileGateView.swift /
// AppPreload.swift):
//
//  - The gate decision: fresh install, upgrade and normal
//    launches ALL show the picker now.
//  - Gate preparation: a fresh install gets a Default profile
//    (so the picker always has a row), and choosing a profile
//    records it as the active profile — the same
//    ProfileStore.switchProfile the picker calls.
//  - The preload builder produces exactly the filter the
//    Guide's first rebuild will use, and its signature matches
//    that filter.
//  - Adoption: a signature match is taken (once), a mismatch
//    is not taken and does not consume the preload, and a
//    missing preload falls back (nil takes).
//  - Locality: the preload's whole call set is the local
//    work in its PreloadWork seam — the projection backfills,
//    scan, guide page, film page, and the TMDB warm step. The holder is never handed
//    a refresh / EPG / networked-TMDB entry point, so it
//    cannot call one; the warm step's live implementation is
//    handed only TmdbService's cache-read entry points, which
//    have no network fall-through. The fake-work test pins
//    the exact calls it makes, in order.
//  - The TMDB warm step is part of the entry wait's ready
//    set: entry waits for it when it is fast, and the cap
//    still releases entry when it hangs.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@MainActor
struct AppPreloadTests {

    // MARK: - Fixtures

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: GuideChannel.self, VodFilm.self, UserPlaylist.self,
                 ViewingProfile.self, Favorite.self,
                 TmdbCacheEntry.self, WatchProviderPref.self,
            configurations: config)
    }

    private var defaultSignature: GuidePreloadSignature {
        GuidePreloadSignature(
            profileId: nil, slugs: ["p1"], favoritesOnly: false,
            onlyGuideData: false, hideUnplayable: true,
            adultVisible: false, favoriteKeys: [])
    }

    private var defaultFilter: GuideFilter {
        GuideFilter(slugs: ["p1"])
    }

    /// Records the preload's calls, in order. Locked because
    /// the scan closure runs off the main actor.
    private final class CallLog: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls: [String] = []
        func record(_ call: String) {
            lock.lock()
            calls.append(call)
            lock.unlock()
        }
    }

    private func fakeWork(log: CallLog) -> PreloadWork {
        PreloadWork(
            backfill: { _ in
                log.record("backfill")
            },
            scan: { _, _ in
                log.record("scan")
                return GuideScanResult(
                    keys: ["a", "b"], total: 2,
                    countryCounts: ["us": 2], categoryCounts: ["News": 2],
                    hasAdultChannels: false, hasUnplayableChannels: false)
            },
            guidePage: { keys, _ in
                log.record("guidePage")
                return []
            },
            filmPage: { _, _ in
                log.record("filmPage")
                return FilmPreloadResult(films: [], toggleHiddenCount: 0, nextOffset: 0, isComplete: true)
            },
            tmdbWarm: { filter, _, _ in
                log.record("tmdbWarm")
                return TmdbWarmResult(mode: filter.mode)
            }
        )
    }

    // MARK: - Gate decision

    @Test func gateShowsPickerForEveryLaunchState() {
        // Fresh install: nothing chosen, no active profile.
        #expect(ProfileGatePolicy.showsPicker(profileChosen: false, hasActiveProfile: false))
        // Upgrade: a profile was already active before the
        // every-launch picker existed.
        #expect(ProfileGatePolicy.showsPicker(profileChosen: false, hasActiveProfile: true))
        // Normal launch: chosen on a previous launch.
        #expect(ProfileGatePolicy.showsPicker(profileChosen: true, hasActiveProfile: true))
        #expect(ProfileGatePolicy.showsPicker(profileChosen: true, hasActiveProfile: false))
    }

    @Test func freshInstallGatePreparationCreatesDefaultProfile() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        ProfileStore.ensureDefaultProfile(context: context)
        let profiles = try context.fetch(FetchDescriptor<ViewingProfile>())
        #expect(profiles.count == 1)
        #expect(profiles.first?.name == "Default")
        #expect(ProfileStore.activeProfileId == profiles.first?.id)
    }

    @Test func choosingAProfileRecordsItAsActive() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let first = ViewingProfile(name: "First")
        let second = ViewingProfile(name: "Second")
        context.insert(first)
        context.insert(second)
        try context.save()
        ProfileStore.switchProfile(to: second, profiles: [first, second], context: context)
        #expect(ProfileStore.activeProfileId == second.id)
        #expect(ProfileStore.activeProfile(profiles: [first, second])?.id == second.id)
    }

    // MARK: - Preload builder

    @Test func builderProducesTheGuideFirstFilter() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(UserPlaylist(slug: "p1", name: "Live", url: "https://x/p1.m3u", kind: .live))
        context.insert(UserPlaylist(slug: "v1", name: "VOD", url: "https://x/v1.m3u", kind: .vod))
        try context.save()
        ProfileStore.ensureDefaultProfile(context: context)

        let built = try #require(GuidePreloadBuilder.defaultFilter(context: context))
        // Only the enabled LIVE playlist is in the Guide filter;
        // no country / category / search — the Guide seeds its
        // defaults only after its first rebuild.
        #expect(built.filter.slugs == ["p1"])
        #expect(built.filter.country == nil)
        #expect(built.filter.category == nil)
        #expect(built.filter.searchQuery.isEmpty)
        #expect(built.filter.programmeTvgKeys.isEmpty)
        #expect(built.signature.matches(built.filter))
    }

    // MARK: - Adoption

    @Test func preloadAdoptedOnSignatureMatchExactlyOnce() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let log = CallLog()
        let preload = AppPreload(work: fakeWork(log: log))
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()

        // Locality: the preload made exactly the four seam
        // calls, in order — no refresh, EPG or networked-TMDB
        // entry point exists in its seam, so none can have
        // been called; the warm step is the cache-only one.
        #expect(log.calls == ["backfill", "scan", "guidePage", "filmPage", "tmdbWarm"])

        let taken = try #require(preload.takeGuidePreload(matching: defaultFilter))
        #expect(taken.scan.keys == ["a", "b"])
        #expect(taken.scan.total == 2)
        #expect(taken.pageKeyCount == 2)
        // One-shot: a second take gets nothing.
        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)
        // The film slice is taken once too, under the filter
        // signature the preload warmed it with — the one the
        // builder computes for this store.
        let filmSignature = FilmPreloadBuilder.loadFilter(context: context).signature
        #expect(preload.takeFilmPreload(matching: filmSignature) != nil)
        #expect(preload.takeFilmPreload(matching: filmSignature) == nil)
        // A different signature takes nothing.
        #expect(preload.takeFilmPreload(matching: "other|signature") == nil)
        // The TMDB warm result is taken once too, under the
        // same film filter signature.
        #expect(preload.takeTmdbWarm(matching: filmSignature) != nil)
        #expect(preload.takeTmdbWarm(matching: filmSignature) == nil)
        #expect(preload.takeTmdbWarm(matching: "other|signature") == nil)
    }

    @Test func preloadMismatchIsNotAdoptedAndNotConsumed() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let preload = AppPreload(work: fakeWork(log: CallLog()))
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()

        var otherFilter = defaultFilter
        otherFilter.country = "us"
        #expect(preload.takeGuidePreload(matching: otherFilter) == nil)

        var otherSlugs = defaultFilter
        otherSlugs.slugs = ["other"]
        #expect(preload.takeGuidePreload(matching: otherSlugs) == nil)

        // The mismatches did not consume it: the matching take
        // still succeeds.
        #expect(preload.takeGuidePreload(matching: defaultFilter) != nil)
    }

    @Test func missingPreloadFallsBack() {
        let preload = AppPreload(work: fakeWork(log: CallLog()))
        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)
        #expect(preload.takeFilmPreload(matching: "any") == nil)
        #expect(preload.takeTmdbWarm(matching: "any") == nil)
    }

    // MARK: - Live seam, end to end over the local store

    @Test func livePreloadReadsTheLocalStore() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(GuideChannel(key: "b", playlistSlug: "p1", name: "Beta News",
                                    tvgId: "", categories: ["News"], country: "us",
                                    streamURL: "https://x/b.m3u8", hasGuideData: false))
        context.insert(GuideChannel(key: "a", playlistSlug: "p1", name: "Alpha News",
                                    tvgId: "", categories: ["News"], country: "us",
                                    streamURL: "https://x/a.m3u8", hasGuideData: false))
        context.insert(VodFilm(key: "f1", title: "Film One", fileURL: "https://x/1.mp4"))
        try context.save()

        let preload = AppPreload()
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()

        let taken = try #require(preload.takeGuidePreload(matching: defaultFilter))
        #expect(taken.scan.keys == ["a", "b"])
        #expect(taken.page.map(\.key) == ["a", "b"])
        // The warmed film slice is the tab's own filtered load
        // in miniature: the fixture film (slug-less source,
        // Movies mode) passes the builder's default filter.
        let filmSignature = FilmPreloadBuilder.loadFilter(context: context).signature
        let films = try #require(preload.takeFilmPreload(matching: filmSignature))
        #expect(films.films.map(\.key) == ["f1"])
        #expect(films.isComplete)
    }

    @Test func builderReadsTheSettingsCountry() throws {
        // The Guide's first rebuild now carries the
        // Settings-chosen country, so the preload must too —
        // with an injected, suite-scoped UserDefaults so the
        // test is deterministic and touches nothing global.
        let suiteName = "AppPreloadTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(UserPlaylist(slug: "p1", name: "Live", url: "https://x/p1.m3u", kind: .live))
        try context.save()
        ProfileStore.ensureDefaultProfile(context: context)

        defaults.set("uk", forKey: AppSettingsKey.defaultGuideCountry)
        var built = try #require(GuidePreloadBuilder.defaultFilter(context: context, defaults: defaults))
        #expect(built.filter.country == "uk")
        #expect(built.signature.matches(built.filter))
        // A filter with a different country must NOT adopt this
        // preload (the Guide rescans instead).
        var otherFilter = built.filter
        otherFilter.country = "us"
        #expect(!built.signature.matches(otherFilter))

        defaults.set("xx", forKey: AppSettingsKey.defaultGuideCountry)
        built = try #require(GuidePreloadBuilder.defaultFilter(context: context, defaults: defaults))
        #expect(built.filter.country == "")
        #expect(built.signature.matches(built.filter))

        defaults.removeObject(forKey: AppSettingsKey.defaultGuideCountry)
        built = try #require(GuidePreloadBuilder.defaultFilter(context: context, defaults: defaults))
        #expect(built.filter.country == nil)
        #expect(built.signature.matches(built.filter))
    }

    // MARK: - Entry wait (the post-picker loading screen)

    /// A sleep that returns at once and records what it was
    /// asked for — the deterministic stand-in for the entry
    /// wait's timers.
    private final class SleepLog: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var durations: [Duration] = []
        func record(_ duration: Duration) {
            lock.lock()
            durations.append(duration)
            lock.unlock()
        }
    }

    @Test func entryCapIsSixSeconds() {
        // Eric's number: the post-picker loading screen may
        // hold entry for up to ~6 seconds while the preload
        // lands. The cap is a maximum, not a fixed wait — the
        // wait still ends the moment the preload is ready (see
        // the fast-preload test below) — and the anti-flash
        // minimum is unchanged.
        #expect(AppPreload.entryCap == .seconds(6))
        #expect(AppPreload.entryMinimum == .milliseconds(300))
    }

    @Test func entryWaitEntersWhenPreloadIsFast() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let preload = AppPreload(work: fakeWork(log: CallLog()))
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)

        let sleeps = SleepLog()
        await preload.waitForEntry(cap: AppPreload.entryCap, minimum: .milliseconds(300)) { duration in
            sleeps.record(duration)
        }
        // It waited (the race ran: cap + minimum sleeps were
        // both started) and the preload is there to adopt.
        #expect(sleeps.durations.contains(.seconds(6)))
        #expect(sleeps.durations.contains(.milliseconds(300)))
        #expect(preload.takeGuidePreload(matching: defaultFilter) != nil)
    }

    @Test func entryWaitEntersAtTheCapWhenPreloadIsSlow() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // A scan that never lands until cancelled.
        let slowWork = PreloadWork(
            scan: { _, _ in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return GuideScanResult()
            },
            guidePage: { _, _ in [] },
            filmPage: { _, _ in FilmPreloadResult(films: [], toggleHiddenCount: 0, nextOffset: 0, isComplete: true) },
            tmdbWarm: { filter, _, _ in TmdbWarmResult(mode: filter.mode) }
        )
        let preload = AppPreload(work: slowWork)
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)

        // The cap sleep fires at once; the minimum sleep never
        // returns — only the cap can end this wait.
        await preload.waitForEntry(cap: .seconds(6), minimum: .milliseconds(300)) { duration in
            if duration == .seconds(6) { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        // Entered at the cap, with nothing landed — the views
        // fall back to their normal paths (nil takes).
        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)
        preload.cancel()
    }

    @Test func entryWaitEntersWithPartialStateWhenPreloadIsCancelled() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let cancellableWork = PreloadWork(
            scan: { _, _ in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return GuideScanResult()
            },
            guidePage: { _, _ in [] },
            filmPage: { _, _ in FilmPreloadResult(films: [], toggleHiddenCount: 0, nextOffset: 0, isComplete: true) },
            tmdbWarm: { filter, _, _ in TmdbWarmResult(mode: filter.mode) }
        )
        let preload = AppPreload(work: cancellableWork)
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        preload.cancel()

        await preload.waitForEntry(cap: .seconds(6), minimum: .milliseconds(300)) { _ in }
        // No error, and whatever state exists is partial at
        // most: an empty scan, or nothing to take at all.
        if let taken = preload.takeGuidePreload(matching: defaultFilter) {
            #expect(taken.scan.keys.isEmpty)
        }
    }

    @Test func startingForADifferentProfileRestartsThePreload() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // The fake scan answers from the filter's slugs, so the
        // two profiles' preloads are distinguishable.
        let work = PreloadWork(
            scan: { filter, _ in
                GuideScanResult(keys: [filter.slugs.first ?? "?"], total: 1)
            },
            guidePage: { _, _ in [] },
            filmPage: { _, _ in FilmPreloadResult(films: [], toggleHiddenCount: 0, nextOffset: 0, isComplete: true) },
            tmdbWarm: { filter, _, _ in TmdbWarmResult(mode: filter.mode) }
        )
        let preload = AppPreload(work: work)
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()

        var otherSignature = defaultSignature
        otherSignature.slugs = ["p2"]
        var otherFilter = defaultFilter
        otherFilter.slugs = ["p2"]
        preload.start(filter: otherFilter, signature: otherSignature, context: context)
        await preload.awaitCompletion()

        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)
        let taken = try #require(preload.takeGuidePreload(matching: otherFilter))
        #expect(taken.scan.keys == ["p2"])
    }

    // MARK: - TMDB warm step (part of the ready set)

    @Test func entryWaitCoversTheWarmStep() async throws {
        // The warm step is inside the preload task, so the
        // entry wait's ready set includes it: with everything
        // fast, entry happens with the warm result takeable.
        let container = try makeContainer()
        let context = ModelContext(container)
        let log = CallLog()
        let preload = AppPreload(work: fakeWork(log: log))
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.waitForEntry(cap: AppPreload.entryCap, minimum: .milliseconds(300)) { _ in }
        #expect(log.calls == ["backfill", "scan", "guidePage", "filmPage", "tmdbWarm"])
        let filmSignature = FilmPreloadBuilder.loadFilter(context: context).signature
        #expect(preload.takeTmdbWarm(matching: filmSignature) != nil)
    }

    @Test func entryWaitCapReleasesWhenWarmStepHangs() async throws {
        // A warm step that never lands must not hold entry:
        // the cap releases with partial state, and the tab's
        // normal TMDB paths finish the job after entry.
        let container = try makeContainer()
        let context = ModelContext(container)
        let hangingWarm = PreloadWork(
            scan: { _, _ in GuideScanResult() },
            guidePage: { _, _ in [] },
            filmPage: { _, _ in FilmPreloadResult(films: [], toggleHiddenCount: 0, nextOffset: 0, isComplete: true) },
            tmdbWarm: { filter, _, _ in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return TmdbWarmResult(mode: filter.mode)
            }
        )
        let preload = AppPreload(work: hangingWarm)
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)

        // The cap sleep fires at once; the minimum never
        // returns — only the cap can end this wait.
        await preload.waitForEntry(cap: .seconds(6), minimum: .milliseconds(300)) { duration in
            if duration == .seconds(6) { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        #expect(preload.takeTmdbWarm(matching: "any") == nil)
        preload.cancel()
    }

    @Test func entryWaitReleasesAtCapWhenAStepNeverCompletes() async throws {
        // The regression test for Eric's stuck loading screen
        // (Dec 8): a preload step that NEVER returns — it
        // does not check cancellation and never finishes,
        // which is what a pathological store pass looks like
        // from the wait's point of view. Entry must still
        // release at the cap. The older hang tests use
        // cancellation-cooperative fakes, which a broken wait
        // can survive by cancelling its way out; this fake
        // cannot be rescued by cancellation at all — only a
        // wait that never awaits the preload on its way out
        // (see EntryWaitRace) passes it. The step hangs in
        // the BACKFILL slot: the position the dedupe pass
        // occupied when it rode inside the preload.
        let container = try makeContainer()
        let context = ModelContext(container)
        let hangingBackfill = PreloadWork(
            backfill: { _ in
                // Never returns, never checks cancellation.
                // (The leaked task outlives the test in the
                // test process — intentional: the step models
                // work that simply never ends.)
                while true {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            },
            scan: { _, _ in GuideScanResult() },
            guidePage: { _, _ in [] },
            filmPage: { _, _ in FilmPreloadResult(films: [], toggleHiddenCount: 0, nextOffset: 0, isComplete: true) },
            tmdbWarm: { filter, _, _ in TmdbWarmResult(mode: filter.mode) }
        )
        let preload = AppPreload(work: hangingBackfill)
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)

        // The cap sleep fires at once; the minimum sleep
        // never returns — only the cap can end this wait.
        await preload.waitForEntry(cap: .seconds(6), minimum: .milliseconds(300)) { duration in
            if duration == .seconds(6) { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        // Released at the cap, with nothing landed — the
        // views fall back to their normal paths.
        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)
        preload.cancel()
    }

    @Test func livePreloadDoesNotRunTheDedupePass() async throws {
        // The ready set is the two projection backfills, the
        // scan, the two first pages and the warm step — NOT
        // the film dedupe pass. Dedupe rode inside the live
        // backfill step briefly (c39b0927), which put a
        // whole-store merge pass ahead of the Guide's first
        // scan and inside the entry wait; it now runs after
        // entry (see ProfileGateView.beginEntry) and after
        // refreshes. Pin: seed duplicate film rows, run the
        // LIVE preload end to end, and the duplicates are
        // still separate rows — the preload did not merge
        // them (the projection backfill ran: it only fills
        // projection fields, it never merges rows).
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(VodFilm(
            key: "vod|dup|0", title: "Dup", year: 0, group: "Action",
            fileURL: "https://x/1.mp4", format: "mp4",
            sources: [VodFilmSource(url: "https://x/1.mp4", format: "mp4", playlistSlug: "v1")]))
        context.insert(VodFilm(
            key: "vod|dup|2010", title: "Dup", year: 2010, group: "Action",
            fileURL: "https://x/2.mp4", format: "mp4",
            sources: [VodFilmSource(url: "https://x/2.mp4", format: "mp4", playlistSlug: "v1")]))
        try context.save()

        let preload = AppPreload()
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()

        let films = try context.fetch(FetchDescriptor<VodFilm>())
        #expect(films.count == 2)
    }

    @Test func liveWarmAppliesCachedEnrichmentAndRails() async throws {
        // End to end over the local store + the local TMDB
        // cache: the live warm step reads ONLY cache rows
        // (seeded here — no network exists in this test) and
        // leaves the film slice enriched and the rail data
        // takeable.
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(VodFilm(key: "f1", title: "Warm Film", fileURL: "https://x/1.mp4"))
        try context.save()
        // Seed the TMDB cache: a metadata row carrying genres
        // for the film, and a trending row for its mode.
        let store = TmdbCacheStores.store(for: container)
        await store.write(
            key: TmdbService.cacheKey(title: "Warm Film", year: 0), kind: "metadata",
            value: TmdbDetails(id: 5, title: "Warm Film",
                               genres: [TmdbGenre(id: 18, name: "Drama")]))
        await store.write(
            key: "trending|movie", kind: "trending",
            value: TmdbSearchResponse(results: [TmdbTitle(id: 7, title: "Trending One")]))

        let preload = AppPreload()
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()

        let filmSignature = FilmPreloadBuilder.loadFilter(context: context).signature
        let films = try #require(preload.takeFilmPreload(matching: filmSignature))
        // The cached genres were applied to the slice's film
        // itself, behind the picker — the tab's first render
        // already carries them.
        #expect(films.films.first?.genres == ["Drama"])
        let warm = try #require(preload.takeTmdbWarm(matching: filmSignature))
        #expect(warm.trending.map(\.id) == [7])
        #expect(warm.genresApplied == 1)
    }

    // MARK: - The entry ready set: backfills + pending work

    @Test func pendingWorkIncludesBackfillsWhenStaleRowsExist() throws {
        // A store with pre-projection rows — including the
        // state a previous session dying mid-backfill leaves
        // behind: the rows are simply still stale at launch.
        // A FRESH preload holder (this launch) must read both
        // backfills as pending work-to-do, alongside the
        // not-yet-started preload pieces.
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(GuideChannel(key: "a", playlistSlug: "p1", name: "Alpha News",
                                    tvgId: "alpha.us", categories: ["News"], country: "us",
                                    streamURL: "https://x/a.m3u8", hasGuideData: true))
        context.insert(VodFilm(key: "f1", title: "Film One", fileURL: "https://x/1.mp4"))
        try context.save()

        let preload = AppPreload(work: fakeWork(log: CallLog()))
        let pending = preload.pendingWork(context: context)
        #expect(pending.channelBackfill)
        #expect(pending.filmBackfill)
        #expect(pending.guideScan)
        #expect(pending.filmSlice)
        #expect(pending.tmdbWarm)
        #expect(!pending.isEmpty)
    }

    @Test func pendingWorkEmptiesAfterBackfillsAndPreloadLand() async throws {
        // The same stale store, after the live backfill step
        // and a full preload run: nothing is pending — entry
        // owes no page any work.
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(GuideChannel(key: "a", playlistSlug: "p1", name: "Alpha News",
                                    tvgId: "alpha.us", categories: ["News"], country: "us",
                                    streamURL: "https://x/a.m3u8", hasGuideData: true))
        context.insert(VodFilm(key: "f1", title: "Film One", fileURL: "https://x/1.mp4"))
        try context.save()

        await PreloadWork.live.backfill(context)
        let preload = AppPreload(work: fakeWork(log: CallLog()))
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()
        let pending = preload.pendingWork(context: context)
        #expect(!pending.channelBackfill)
        #expect(!pending.filmBackfill)
        #expect(pending.isEmpty)
    }

    @Test func pendingWorkFollowsTheStartedSignature() async throws {
        // Profile switch at the picker: the landed set for the
        // first profile says nothing about the second — after
        // the restart, its pieces read pending again until the
        // new preload lands.
        let container = try makeContainer()
        let context = ModelContext(container)
        let preload = AppPreload(work: fakeWork(log: CallLog()))
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        await preload.awaitCompletion()
        #expect(preload.pendingWork(context: context).isEmpty)

        var otherSignature = defaultSignature
        otherSignature.slugs = ["p2"]
        var otherFilter = defaultFilter
        otherFilter.slugs = ["p2"]
        preload.start(filter: otherFilter, signature: otherSignature, context: context)
        let pending = preload.pendingWork(context: context)
        #expect(pending.guideScan)
        #expect(pending.filmSlice)
        #expect(pending.tmdbWarm)
        await preload.awaitCompletion()
        #expect(preload.pendingWork(context: context).isEmpty)
    }

    @Test func piecesLandProgressivelyBeforeTheWarmStep() async throws {
        // Cap-release honesty: with the warm step hanging, the
        // pieces that DID finish — guide scan/page and the film
        // slice — are stored and adoptable, not thrown away
        // with the unfinished piece.
        let container = try makeContainer()
        let context = ModelContext(container)
        let work = PreloadWork(
            scan: { _, _ in GuideScanResult(keys: ["a"], total: 1) },
            guidePage: { _, _ in [] },
            filmPage: { _, _ in FilmPreloadResult(films: [], toggleHiddenCount: 0, nextOffset: 0, isComplete: true) },
            tmdbWarm: { filter, _, _ in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return TmdbWarmResult(mode: filter.mode)
            }
        )
        let preload = AppPreload(work: work)
        preload.start(filter: defaultFilter, signature: defaultSignature, context: context)
        // Bounded poll for the film slice to land (the warm
        // step never does).
        for _ in 0..<100 where preload.filmPreload == nil {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(preload.takeGuidePreload(matching: defaultFilter) != nil)
        let filmSignature = FilmPreloadBuilder.loadFilter(context: context).signature
        #expect(preload.takeFilmPreload(matching: filmSignature) != nil)
        #expect(preload.takeTmdbWarm(matching: filmSignature) == nil)
        preload.cancel()
    }

    @Test func backfillCoordinatorJoinsInFlightRun() async {
        // Single-flight across gate and tab: two callers for
        // the same kind while a run is in flight share ONE
        // execution; a caller after it finished starts a fresh
        // (no-op) run — done-ness is the store's state, not a
        // cached flag.
        let coordinator = BackfillCoordinator()
        let counter = CallLog()
        let work: @MainActor () async -> Void = {
            counter.record("run")
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        async let first: Void = coordinator.runOnce(kind: "channels", work)
        async let second: Void = coordinator.runOnce(kind: "channels", work)
        _ = await (first, second)
        #expect(counter.calls == ["run"])
        await coordinator.runOnce(kind: "channels", work)
        #expect(counter.calls == ["run", "run"])
    }
}
