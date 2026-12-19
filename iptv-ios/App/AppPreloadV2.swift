// AppPreloadV2.swift
//
// Launch preload and entry for the v2 surface —
// Milestone 5 of the rebuild (docs/REBUILD.md B.7):
// v1's AppPreload, rebuilt over the v2 services, plus
// the B.3 post-entry sequence the milestone names.
//
// The discipline is A.5, unchanged:
//   - The preload does LOCAL READS ONLY: the Guide's
//     stage-1 scan + first page (GuideCatalogService) and
//     On Demand's first filtered film slice
//     (FilmCatalogService), warmed behind the profile
//     picker. It never starts a playlist refresh, never
//     fetches EPG, and — unlike v1's — has NO TMDB warm
//     step in the preload itself: the warm lives in the
//     post-entry sequence below (B.3.5), cache-only,
//     where M9's EnrichmentService fills the slot.
//     There is also no backfill step: v2 computes its
//     projections at ingest (M2), so there is nothing
//     to backfill.
//   - The film slice is warmed under the SAME
//     FilmLoadFilterV2 the tab will load with (see
//     V2PreloadBuilder), so what is warmed is what the
//     tab shows; adoption is one-shot and
//     signature-keyed, exactly as v1's was.
//   - Entry is a CONTINUATION RACE (EntryWaitRaceV2):
//     nothing awaits the preload on the way out, so a
//     step that never returns and ignores cancellation
//     still cannot hold the loading screen past the cap
//     (B.8.12 — the task-group shape v1 shipped first
//     made the cap cosmetic).
//   - Store-writing passes run AFTER entry, sequenced
//     (B.3.5): dedupe → enrichment → TMDB cache-only
//     warm. M5 fixed the sequence's ORDER and tested it
//     with the last two steps as slots; M9 filled the
//     slots with EnrichmentService (see
//     runPostEntrySequence).
//
// The holder also owns the v2 load plumbing the host
// shares between tabs — one GuideLoadCenter, one
// GuideLoadRunner, one DedupeService per app (the M4
// load centre's ownership rule: the host owns one and
// hands it to the surfaces) — and republishes the
// runner's finish signals as V2LoadEvents counters the
// Guide and On Demand both observe.

import Combine
import Foundation
import SwiftData

// MARK: - Signatures and builders

/// What a guide preload was computed for, as plain
/// values. It matches a GuideFilterV2 when that filter
/// is the one the Guide's first rebuild builds: the
/// active profile's enabled live slugs, the persisted
/// Guide toggles, every favourite key, the
/// Settings-chosen country, and NO category / search /
/// programme keys — the Guide seeds its default category
/// only after its first rebuild, so its first scan never
/// carries one.
struct GuidePreloadSignatureV2: Equatable, Sendable {
    /// The profile the preload was warmed for.
    /// Informational: two profiles with identical visible
    /// settings produce the same filter, and the same
    /// scan — the filter match below is what decides
    /// adoption, not this id.
    var profileId: String?
    var filter: GuideFilterV2

    /// True when `other` is exactly the first-rebuild
    /// filter this preload was computed for.
    func matches(_ other: GuideFilterV2) -> Bool {
        // The fence is part of the identity (Dec 13, 2026):
        // this comparison used to omit the kids
        // restriction, so a scan warmed for a kid -
        // approved channels only, none of the parent's
        // favorites in it - could be ADOPTED by the
        // parent's Guide after switching back, which then
        // reported "No channels to show" and "None of
        // your favorites can show" over a full catalog.
        // The TV model's adoption already compared it;
        // the iPhone's now does too.
        filter.kidsRestriction == other.kidsRestriction
            && Set(filter.slugs) == Set(other.slugs)
            && filter.country == other.country
            && other.category == nil
            && other.searchQuery.isEmpty
            && other.programmeTvgKeys.isEmpty
            && filter.favoritesOnly == other.favoritesOnly
            && filter.onlyGuideData == other.onlyGuideData
            && filter.hideUnplayable == other.hideUnplayable
            && filter.adultVisible == other.adultVisible
            && Set(filter.favoriteKeys) == Set(other.favoriteKeys)
            && filter.hiddenCategories == other.hiddenCategories
            // Recents are in the scan now (count and pinned
            // category), so a scan warmed for a different
            // recents list must not be adopted. Order is
            // meaning, so this is the array, not a set.
            && !other.recentlyViewedOnly
            && filter.recentlyViewedKeys == other.recentlyViewedKeys
    }
}

/// What the preload's film read produces: the first
/// filtered slice of On Demand's catalog as FilmRow
/// values, plus where the tab's own load resumes the
/// scan when the slice did not reach the end of the
/// store.
struct FilmPreloadResultV2: Equatable, Sendable {
    var rows: [FilmRow] = []
    var toggleHiddenCount: Int = 0
    var nextOffset: Int = 0
    var isComplete: Bool = false
}

/// Builds the filters the v2 surfaces' first rebuilds
/// will use, from the v2 store and the persisted
/// settings — the same inputs the views read (their
/// playlists / profiles / favourites and their
/// @AppStorage toggles), read here through a user-scale
/// context because the views do not exist yet. The
/// defaults are the views' declared defaults, so the
/// signatures the preload warms under are the signatures
/// the views compute for themselves, and adoption can
/// key on them.
enum V2PreloadBuilder {

    @MainActor
    static func guideFilter(
        context: ModelContext, defaults: UserDefaults = .standard,
        hideUnplayableOverride: Bool? = nil
    ) -> (filter: GuideFilterV2, signature: GuidePreloadSignatureV2)? {
        guard let playlists = try? context.fetch(
                FetchDescriptor<PlaylistV2>(sortBy: [SortDescriptor(\.createdAt)])),
              let profiles = try? context.fetch(
                FetchDescriptor<ViewingProfileV2>(sortBy: [SortDescriptor(\.createdAt)])),
              let favorites = try? context.fetch(
                FetchDescriptor<FavoriteV2>(sortBy: [SortDescriptor(\.createdAt)]))
        else { return nil }

        let profile = GuideProfileSelection.activeProfile(
            profiles: profiles,
            activeId: defaults.string(forKey: AppSettingsKey.activeProfileId))
        // This profile's Recently Viewed, most recent first
        // (Dec 10, 2026 late: the preload scan carried no
        // recents at all, so an adopted scan counted zero
        // and the core window held no guide data for the
        // pinned category beside Favorites). User-scale
        // rows, capped by the same pure rule the Guides use.
        let profileId = profile?.id ?? ""
        let recentRows = (try? context.fetch(
            FetchDescriptor<RecentlyWatchedV2>(
                predicate: #Predicate { $0.profileId == profileId }))) ?? []
        let recentlyViewedKeys = RecentlyViewedV2.orderedKeys(
            recentRows.map { (key: $0.contentKey, watchedAt: $0.watchedAt) })
        let slugs = playlists
            .filter { GuideProfileSelection.isPlaylistEnabled($0, profile: profile) && $0.kind.isLive }
            .map(\.slug)

        func bool(_ key: String, default defaultValue: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? defaultValue
        }
        var filter = GuideFilterV2(
            slugs: slugs,
            country: GuideSettingsCountryV2.filterValue(
                forDefaultCountry: defaults.string(forKey: AppSettingsKey.defaultGuideCountry) ?? ""),
            category: nil,
            favoritesOnly: bool(AppSettingsKey.favoritesOnly, default: false),
            // This profile's stars (Dec 11, 2026): the
            // core window loads the favorites of the
            // person who just picked their card, and the
            // signature the Guide computes for itself
            // carries the same set, so adoption matches.
            favoriteKeys: favorites
                .filter { $0.profileId == profileId }
                .map(\.contentKey),
            onlyGuideData: bool(AppSettingsKey.onlyGuideData, default: false),
            // The TV Guide has no hide-unplayable control
            // and always hides; the iPhone reads the
            // toggle. Adult is the KIDS-EFFECTIVE value
            // the views read - the raw toggle here made a
            // kids profile's warmed scan fail its own
            // signature match and be thrown away whole
            // (Dec 10, 2026 preload audit).
            hideUnplayable: hideUnplayableOverride
                ?? bool(AppSettingsKey.hideUnplayable, default: true),
            adultVisible: ProfileKindV2.effectiveAdultVisible(
                setting: bool(AppSettingsKey.adultVisible, default: false),
                kindRaw: defaults.string(
                    forKey: AppSettingsKey.activeProfileKind) ?? "standard"),
            searchQuery: "",
            programmeTvgKeys: [],
            hiddenCategories: HiddenCategoriesV2.names(
                GuideProfileSelection.settings(of: profile).hiddenCategories, kind: .live),
            recentlyViewedKeys: recentlyViewedKeys
        )
        // The fence from the profile's ROW, like the film
        // builder below (Dec 13, 2026): the memberwise
        // default reads the defaults mirrors, which can
        // still describe the profile being left when a
        // warm starts - and a warmed scan carrying the
        // wrong fence is exactly what adoption must never
        // hand across a switch, in either direction.
        filter.kidsRestriction = KidsRestrictionV2.from(
            settings: GuideProfileSelection.settings(of: profile))
        return (filter, GuidePreloadSignatureV2(profileId: profile?.id, filter: filter))
    }

    @MainActor
    static func filmFilter(
        context: ModelContext, defaults: UserDefaults = .standard
    ) -> FilmLoadFilterV2 {
        let playlists = (try? context.fetch(
            FetchDescriptor<PlaylistV2>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let archiveSources = (try? context.fetch(
            FetchDescriptor<OnDemandSourceV2>())) ?? []
        let profiles = (try? context.fetch(
            FetchDescriptor<ViewingProfileV2>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let profile = GuideProfileSelection.activeProfile(
            profiles: profiles,
            activeId: defaults.string(forKey: AppSettingsKey.activeProfileId))
        let profileSettings = GuideProfileSelection.settings(of: profile)

        var sourceIds = Set(playlists
            .filter { GuideProfileSelection.isPlaylistEnabled($0, profile: profile) && $0.kind.isVod }
            .map(\.slug))
        sourceIds.formUnion(archiveSources
            .filter { ProfileStoreV2.isSourceEnabled($0, profile: profile) }
            .map(\.id))

        func bool(_ key: String, default defaultValue: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? defaultValue
        }
        var filmFilter = FilmLoadFilterV2(
            sourceIds: sourceIds,
            mode: defaults.string(forKey: AppSettingsKey.moviesOrTV) ?? "movies",
            localOnly: bool(AppSettingsKey.localOnly, default: false),
            hideWebmOnly: bool(AppSettingsKey.hideWebmOnly, default: false),
            hideUnplayable: bool(AppSettingsKey.hideUnplayable, default: true),
            adultVisible: ProfileKindV2.effectiveAdultVisible(
                setting: bool(AppSettingsKey.adultVisible, default: false),
                kindRaw: defaults.string(
                    forKey: AppSettingsKey.activeProfileKind) ?? "standard"),
            hiddenCategories: HiddenCategoriesV2.names(
                profileSettings.hiddenCategories, kind: .vod)
        )
        // The warmed slice must carry the CHOSEN
        // profile's fence from its row: the memberwise
        // default reads the defaults mirrors, which at
        // warm time can still describe the profile being
        // left - a parent's warmed slice must never be
        // adoptable inside a kid's session (its signature
        // now cannot match the kid's filter, by
        // construction).
        filmFilter.kidsRestriction = KidsRestrictionV2.from(
            settings: profileSettings)
        return filmFilter
    }
}

// MARK: - The preload's work seam

/// The ONLY work a preload may do: local store reads
/// through the catalog services. No playlist refresh, no
/// EPG fetch, no TMDB call — the preload cannot start
/// any of those because it is never handed those entry
/// points. The seam exists so the tests can prove the
/// call set and drive the entry race with hanging fakes.
struct PreloadWorkV2 {
    var guideScan: (GuideFilterV2, ModelContainer) async -> GuideScanResultV2
    var guidePage: ([String], ModelContainer) async -> [ChannelRow]
    var filmPage: (FilmLoadFilterV2, ModelContainer) async -> FilmPreloadResultV2
    /// The programme window for the rows about to land
    /// (Dec 10, 2026: the piece the preload never did,
    /// so the Guide's first paint always owed it).
    /// Defaulted so the tests' fakes stay three closures.
    var guideWindow: ([String], Date, ModelContainer) async
        -> [String: [ProgrammeRow]] = { _, _, _ in [:] }

    /// nonisolated: the live work is the DEFAULT the
    /// holder falls back to, and it is evaluated in
    /// nonisolated contexts — under the project's default
    /// MainActor isolation an unannotated static would be
    /// MainActor-isolated and unreachable there (v1's
    /// Dec 8 build error, same class). The getter only
    /// builds closures; each closure hops to its service
    /// actor for the work itself.
    nonisolated static var live: PreloadWorkV2 {
        PreloadWorkV2(
            guideScan: { filter, container in
                await GuideCatalogService(container: container).scan(filter)
            },
            guidePage: { keys, container in
                await GuideCatalogService(container: container)
                    .page(keys: keys, offset: 0, limit: keys.count).rows
            },
            filmPage: { filter, container in
                let service = FilmCatalogService(container: container)
                // The bounded first slice, not a full
                // catalog page (FilmCatalogConstants
                // .firstSliceSize): the preload must land
                // inside the entry cap, and the tab pages
                // the rest in behind a painted grid.
                let slice = await service.page(
                    filter: filter, offset: 0,
                    limit: FilmCatalogConstants.firstSliceSize)
                let rows = await service.byKeys(slice.keys)
                return FilmPreloadResultV2(
                    rows: rows.rows,
                    toggleHiddenCount: slice.toggleHiddenCount,
                    nextOffset: slice.nextOffset,
                    isComplete: slice.isExhausted)
            },
            guideWindow: { ids, start, container in
                await GuideCatalogService(container: container).window(
                    channelIds: ids, windowStart: start,
                    hoursShown: 12).programmesByChannel
            }
        )
    }
}

// MARK: - The post-entry sequence (B.3.5)

/// The fixed post-entry sequence, as a value the tests
/// can drive with recorders: dedupe first, enrichment
/// second (it awaits dedupe — the two store-writing
/// passes never run concurrently), the TMDB cache-only
/// warm last. M5 pinned the ORDER with the last two as
/// slots; M9's holder wiring fills them with the real
/// EnrichmentService steps (see AppPreloadV2).
struct PostEntrySequenceV2 {
    var dedupe: () async -> FilmDedupeOutcomeV2
    var enrichment: () async -> Void
    var tmdbWarm: () async -> Void

    func run() async -> FilmDedupeOutcomeV2 {
        let outcome = await dedupe()
        await enrichment()
        await tmdbWarm()
        return outcome
    }
}

// MARK: - Load events (the shared runner's signals)

/// The shared GuideLoadRunner's finish signals,
/// republished as monotonic counters: the Guide's
/// refresh epoch and On Demand's load epoch both derive
/// from these, so a load finished on either tab rebuilds
/// both surfaces' stores views — the store changed under
/// both.
@MainActor
final class V2LoadEvents: ObservableObject {
    /// Bumped when a whole load flow finishes.
    @Published private(set) var finished = 0
    /// Bumped as each playlist inside a flow lands.
    @Published private(set) var playlistLoaded = 0
    /// Bumped when the Guide's catalog changes mid-load
    /// on the Guide's own cadence (LoadVisibilityGateV2) —
    /// the sidebar's tick, never On Demand's.
    @Published private(set) var guideCatalogChanged = 0

    func recordLoadsFinished() { finished += 1 }
    func recordPlaylistLoaded() { playlistLoaded += 1 }
    func recordGuideCatalogChanged() { guideCatalogChanged += 1 }
}

// MARK: - The entry race

/// One entry wait's race state: which outcomes have
/// reported — the preload landed, the brief minimum
/// elapsed, the hard cap elapsed — and the continuation
/// to resume, exactly once, when the wait is decided.
/// Main-actor isolated like the holder itself, so the
/// reporting tasks serialise through here with no locks.
///
/// Why a continuation race and not a task group: a task
/// group's scope cannot exit until EVERY child task has
/// completed — `cancelAll()` only asks. v1's group shape
/// awaited the preload task's value inside the group, so
/// when the cap child delivered its event the group still
/// sat waiting for the preload itself, and the loading
/// screen stayed up for exactly as long as the preload
/// took (Eric, Dec 8: stuck on "Loading your guide…").
/// Here, nothing awaits the preload on the way out: the
/// wait is a plain continuation resumed by whichever
/// report decides it, and the preload watcher task is
/// left to report into an already-decided race as a
/// no-op whenever the preload eventually lands.
@MainActor
private final class EntryWaitRaceV2 {
    private var continuation: CheckedContinuation<Void, Never>?
    private var preloadDone = false
    private var minimumDone = false
    private(set) var decided = false
    private var capTask: Task<Void, Never>?
    private var minimumTask: Task<Void, Never>?

    func begin(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func track(capTask: Task<Void, Never>, minimumTask: Task<Void, Never>) {
        self.capTask = capTask
        self.minimumTask = minimumTask
    }

    func preloadFinished() {
        preloadDone = true
        decideIfReady()
    }

    func minimumElapsed() {
        minimumDone = true
        decideIfReady()
    }

    func capElapsed() {
        decide()
    }

    private func decideIfReady() {
        if preloadDone && minimumDone { decide() }
    }

    private func decide() {
        guard !decided, let continuation else { return }
        decided = true
        self.continuation = nil
        // The sleepers have done their deciding; cancel
        // them so a long sleep doesn't linger. The preload
        // watcher is deliberately NOT cancelled and NOT
        // awaited — see the class comment.
        capTask?.cancel()
        minimumTask?.cancel()
        continuation.resume()
    }
}

// MARK: - The holder

/// The app-level preload holder. The gate owns it,
/// starts the preload while the picker is up, and hands
/// it to ContentView, which passes it to the v2 Guide
/// and On Demand; those take their pieces out of it
/// (once each) when they first build.
@MainActor
final class AppPreloadV2: ObservableObject {

    /// How long the post-picker loading screen may hold
    /// entry at most. A hard bound: when it expires, the
    /// app enters with whatever has landed and the views
    /// finish the rest with their normal paths.
    /// nonisolated: an immutable constant, read from
    /// nonisolated contexts (waitForEntry's default
    /// arguments) — the companion-trap rule (B.3.6).
    nonisolated static let entryCap: Duration = .seconds(10)
    /// The core's extra leash past the cap (favorites,
    /// categories, rows, guide data - ProfilePreloadV2).
    nonisolated static let entryCoreExtra: Duration = .seconds(5)
    /// The loading screen's minimum time on screen, so a
    /// fast preload doesn't flash it for a single frame.
    nonisolated static let entryMinimum: Duration = .milliseconds(300)
    /// Quiet stretch after entry loads before dedupe and
    /// enrichment may walk the catalog (see
    /// runPostEntrySequence).
    nonisolated static let bulkLaunchDelaySeconds: Double = 45

    /// The v2 store everything here reads.
    let container: ModelContainer
    /// The one load centre for the v2 surfaces (see the
    /// file header).
    let loadCenter: GuideLoadCenter
    /// The one load runner for the v2 surfaces.
    let loadRunner: GuideLoadRunner
    /// The runner's finish signals, republished.
    let loadEvents: V2LoadEvents
    /// The one dedupe service for the app (single-flight
    /// lives inside it, B.3.4).
    let dedupeService: DedupeService
    /// The one enrichment service for the app (M9):
    /// the post-entry sequence's enrichment step runs
    /// it after dedupe, and On Demand's boundary
    /// enrichment shares its film-key claims.
    let enrichmentService: EnrichmentService
    /// Where dedupe outcomes are published for the
    /// views' RailFreeze boundaries.
    let dedupeCompletion: FilmDedupeCompletionV2

    private let work: PreloadWorkV2
    private var task: Task<Void, Never>?
    /// The signatures the current (in-flight or landed)
    /// preload was started for. Starting again with the
    /// same pair is a no-op; a different pair (Eric
    /// picked a different profile than the picker
    /// preload) restarts the preload.
    private var startedGuideSignature: GuidePreloadSignatureV2?
    private var startedFilmSignature: String?
    /// This run's flags: core ready, Start now pressed.
    private(set) var completion = PreloadCompletionV2()
    private(set) var coreOwed: [String] = []

    /// The warmed guide scan and its first page, with the
    /// signature they were computed for. Nil until the
    /// preload lands, and nil again once taken.
    private(set) var guideSignature: GuidePreloadSignatureV2?
    private(set) var guideScan: GuideScanResultV2?
    private(set) var guideFirstPage: [ChannelRow]?
    /// How many of the scan's keys the first page
    /// consumed — the slice size, not the row count (a
    /// channel deleted between scan and page makes the
    /// page shorter than the slice).
    private(set) var guidePageKeyCount = 0
    /// On Demand's first filtered catalog slice, and the
    /// filter signature it was warmed under. Nil until
    /// landed / taken.
    private(set) var filmPreload: FilmPreloadResultV2?
    private(set) var filmPreloadSignature: String?

    init(
        container: ModelContainer,
        work: PreloadWorkV2? = nil,
        dedupeCompletion: FilmDedupeCompletionV2 = .shared
    ) {
        self.container = container
        self.work = work ?? .live
        self.dedupeCompletion = dedupeCompletion
        let center = GuideLoadCenter()
        loadCenter = center
        let events = V2LoadEvents()
        loadEvents = events
        let runner = GuideLoadRunner(container: container, center: center)
        runner.onLoadsFinished = { events.recordLoadsFinished() }
        runner.onPlaylistLoaded = { _ in events.recordPlaylistLoaded() }
        runner.onGuideCatalogChanged = { _ in events.recordGuideCatalogChanged() }
        loadRunner = runner
        dedupeService = DedupeService(container: container)
        enrichmentService = EnrichmentService(container: container)
    }

    /// Start warming, once per signature pair. Runs the
    /// scan, its first page, then the film slice, storing
    /// each piece AS IT LANDS: if the entry cap releases
    /// entry mid-warm, the finished pieces are still
    /// adoptable, and only the unfinished piece falls
    /// back to the view's normal path.
    func start(
        guideFilter: GuideFilterV2,
        signature: GuidePreloadSignatureV2,
        filmFilter: FilmLoadFilterV2,
        profileName: String = "your profile"
    ) {
        if startedGuideSignature == signature,
           startedFilmSignature == filmFilter.signature { return }
        task?.cancel()
        startedGuideSignature = signature
        startedFilmSignature = filmFilter.signature
        guideSignature = nil
        guideScan = nil
        guideFirstPage = nil
        guidePageKeyCount = 0
        filmPreload = nil
        filmPreloadSignature = nil
        completion = PreloadCompletionV2()
        coreOwed = ProfilePreloadCoreV2.owed(
            scanDone: false, rowsDone: false, windowDone: false)
        ProfilePreloadWindowCacheV2.shared.clear()
        let completion = self.completion
        let container = self.container
        let work = self.work
        // Core first, extras only with time left - the
        // shared contract in ProfilePreloadV2. This run
        // may start behind the picker, which is more
        // time, not less: the cutoff reads the run's own
        // clock either way.
        task = Task {
            let log = ProfilePreloadLogV2.shared
            log.beginRun(profileName: profileName)
            var started = log.beginStep("Loading favorites and categories…")
            let scan = await work.guideScan(guideFilter, container)
            guard !Task.isCancelled else { return }
            let slice = Array(scan.keys.prefix(GuideCatalogConstants.pageSize))
            let page = await work.guidePage(slice, container)
            guard !Task.isCancelled else { return }
            self.guideSignature = signature
            self.guideScan = scan
            self.guideFirstPage = page
            self.guidePageKeyCount = slice.count
            log.finishStep("Favorites, categories and guide rows", since: started,
                           detail: "\(scan.matchingCount) channels, "
                               + "\(scan.categoryCounts.count) categories, "
                               + "\(page.count) rows ready")
            self.coreOwed = ProfilePreloadCoreV2.owed(
                scanDone: true, rowsDone: true, windowDone: false)
            started = log.beginStep("Loading guide data…")
            // Favorites and Recently Viewed: both pinned
            // categories get rows and guide data in the core.
            let favoriteKeys = Array(
                (Array(guideFilter.favoriteKeys.prefix(100))
                    + guideFilter.recentlyViewedKeys)
                .filter { guideFilter.kidsRestriction.allowsChannel($0) })
            let favorites = favoriteKeys.isEmpty
                ? [] : await work.guidePage(favoriteKeys, container)
            let rows = page + favorites.filter { favorite in
                !page.contains { $0.key == favorite.key }
            }
            if !rows.isEmpty {
                let windowStart = GuideWindowMath.windowStart(for: Date())
                let ids = rows.map(\.tvgKey)
                let programmes = await work.guideWindow(ids, windowStart, container)
                ProfilePreloadWindowCacheV2.shared.store(
                    channelIds: ids, windowStart: windowStart, hours: 12,
                    programmes: programmes)
                log.finishStep("Guide data", since: started,
                               detail: "\(programmes.count) channels with "
                                   + "programs, favorites and recents included")
            } else {
                log.finishStep("Guide data", since: started, detail: "no rows yet")
            }
            guard !Task.isCancelled else { return }
            self.coreOwed = []
            completion.coreDone = true
            if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds) {
                started = log.beginStep("Loading channel logos…")
                let fetched = await ProfilePreloadImagesV2.prefetch(
                    rows.map(\.logoURL), cap: ProfilePreloadImagesV2.logoCap)
                log.finishStep("Channel logos", since: started,
                               detail: "\(fetched) fetched")
            }
            guard !Task.isCancelled else { return }
            guard ProfilePreloadCoreV2.mayStartExtra(
                elapsed: log.elapsedSeconds) else {
                log.note("On Demand: not started in the window (core took "
                    + "the time); it loads on first open.")
                completion.isDone = true
                return
            }
            started = log.beginStep("Loading On Demand…")
            let films = await work.filmPage(filmFilter, container)
            guard !Task.isCancelled else { return }
            self.filmPreload = films
            self.filmPreloadSignature = filmFilter.signature
            log.finishStep("On Demand first slice", since: started,
                           detail: "\(films.rows.count) titles ready")
            if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds) {
                started = log.beginStep("Loading TMDB rails…")
                let entry = await TmdbRailsCenterV2.shared.load(
                    filter: filmFilter, container: container)
                log.finishStep("TMDB rails", since: started,
                               detail: entry?.rails.hasRails == true
                                   ? "held in the rails center" : "none to hold")
            }
            if ProfilePreloadCoreV2.mayStartExtra(elapsed: log.elapsedSeconds) {
                started = log.beginStep("Loading posters…")
                let fetched = await ProfilePreloadImagesV2.prefetch(
                    films.rows.map(\.posterURL),
                    cap: ProfilePreloadImagesV2.posterCap)
                log.finishStep("Posters", since: started,
                               detail: "\(fetched) fetched")
            }
            completion.isDone = true
        }
    }

    /// Cancel the in-flight preload (the gate does this
    /// if it goes away before entry). A landed preload is
    /// unaffected.
    func cancel() {
        task?.cancel()
    }

    /// For the tests, and for the entry wait's preload
    /// watcher: suspend until the started preload has
    /// landed (or been cancelled). Nothing ever BLOCKS
    /// entry on this — the watcher only reports the
    /// landing (see waitForEntry / EntryWaitRaceV2).
    func awaitCompletion() async {
        await task?.value
    }

    /// What entry is still waiting on, read from the
    /// landed pieces: a piece that hasn't landed for the
    /// started signatures is pending. (No backfill
    /// pendings exist in v2 — projections are written at
    /// ingest.)
    var pendingWork: (guideScan: Bool, filmSlice: Bool) {
        (guideScan: guideScan == nil, filmSlice: filmPreload == nil)
    }

    /// What the post-picker loading screen waits for: the
    /// preload to finish, but never longer than `cap`,
    /// and never less than `minimum` so the screen doesn't
    /// flash. When the cap expires first, this returns
    /// anyway: the app enters with whatever has landed,
    /// the views adopt what exists, and the rest finishes
    /// through their normal paths. The release is
    /// STRUCTURAL (see EntryWaitRaceV2), not a race the
    /// preload can lose by being slow.
    ///
    /// The sleep is injectable so the tests can drive the
    /// cap and the minimum deterministically, with no real
    /// timers.
    func waitForEntry(
        cap: Duration = AppPreloadV2.entryCap,
        minimum: Duration = AppPreloadV2.entryMinimum,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        let race = EntryWaitRaceV2()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            race.begin(continuation)
            let completion = self.completion
            let capTask = Task {
                try? await sleep(cap)
                // The core's leash: past Eric's 10 seconds
                // only a core still owed holds the screen,
                // and only for the extra - then entry, with
                // the diagnostics naming what is owed.
                if !completion.coreDone, !completion.skipped {
                    try? await sleep(AppPreloadV2.entryCoreExtra)
                }
                race.capElapsed()
            }
            // Start now: a flag the loading screen sets,
            // read in slices - the wait still never awaits
            // the work itself.
            Task {
                while !completion.skipped, !race.decided {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if Task.isCancelled { return }
                }
                if completion.skipped { race.capElapsed() }
            }
            let minimumTask = Task {
                try? await sleep(minimum)
                race.minimumElapsed()
            }
            race.track(capTask: capTask, minimumTask: minimumTask)
            // The preload watcher: reports when the preload
            // task lands, whenever that is. Nothing awaits
            // this task — if the cap decided the wait first,
            // its report lands in a decided race and does
            // nothing.
            Task {
                await self.awaitCompletion()
                race.preloadFinished()
            }
        }
    }

    // MARK: - Adoption (one-shot)

    /// Take the warmed guide scan + first page, when they
    /// were computed for exactly this filter. Taking
    /// clears them: a later rebuild always rescans, so a
    /// refresh or an EPG load that lands after the preload
    /// can never be masked by it. A mismatch takes nothing
    /// and leaves the preload stored.
    func takeGuidePreload(
        matching filter: GuideFilterV2
    ) -> (scan: GuideScanResultV2, page: [ChannelRow], pageKeyCount: Int)? {
        guard let signature = guideSignature, signature.matches(filter),
              let scan = guideScan, let page = guideFirstPage
        else { return nil }
        let taken = (scan: scan, page: page, pageKeyCount: guidePageKeyCount)
        guideSignature = nil
        guideScan = nil
        guideFirstPage = nil
        guidePageKeyCount = 0
        return taken
    }

    /// Take On Demand's warmed film slice, when it was
    /// warmed under exactly this filter signature. Taking
    /// clears it. A mismatch takes nothing and leaves the
    /// preload stored (the tab loads under its own filter
    /// instead — the same fall-back the guide preload
    /// has).
    func takeFilmPreload(matching signature: String) -> FilmPreloadResultV2? {
        guard filmPreloadSignature == signature, let result = filmPreload
        else { return nil }
        filmPreload = nil
        filmPreloadSignature = nil
        return result
    }

    // MARK: - The post-entry sequence

    /// The B.3 post-entry sequence, all three steps
    /// real since M9: the dedupe pass (this holder's
    /// single-flight service), then EnrichmentService's
    /// run — which awaits the same dedupe through the
    /// sequence's order, so the two store-writing
    /// passes never overlap — then the TMDB cache-only
    /// warm over the film slice the preload warmed.
    /// The warm's inputs are snapshotted here, as
    /// values: the mode the tab opens in, and the
    /// warmed slice's films. When On Demand has
    /// already taken the slice the warm runs over no
    /// films — the tab warms its own held rows at its
    /// boundary instead. The dedupe outcome is recorded
    /// on the completion signal, so a pass that merged
    /// rows republishes On Demand's rails at a
    /// RailFreeze boundary.
    func runPostEntrySequence() async {
        // First paint outranks the background walks
        // (Dec 10 cold launch): entry may have released
        // at the cap with the preload still reading, and
        // starting dedupe's whole-catalog walk on top of
        // it — plus the tab's own first slice — is how a
        // stored catalog stayed empty for as long as it
        // did. The sequence waits for the preload to land
        // (or be cancelled) before it touches the store.
        // Nothing on screen awaits this: the views are
        // already in, painting from stored rows.
        await awaitCompletion()
        // Interrupted loads continue BEFORE dedupe (Dec 10,
        // 2026): dedupe re-keys films, and a checkpoint's
        // seen keys must meet the catalog the interrupted
        // load left. This also heals a store a
        // pre-checkpoint build left partial, once. Nothing
        // on screen awaits it — the load bar carries the
        // counts and the Cancel, and a load nobody asked
        // for still never starts by itself.
        // Twice-stopped loads stay held through Resume
        // (LaunchSafetyV2); a manual Refresh still works.
        if !BulkJobHoldV2.isHeld(BulkJobV2.loads) {
            await loadRunner.resumeInterruptedLoads()
            // Guides that never loaded or went stale (Dec 10,
            // 2026): before dedupe, because programmes on
            // screen outrank a background walk.
            await loadRunner.refreshStaleGuides()
        }
        // The whole-catalog passes do not start at launch
        // any more (Dec 10, 2026 launch audit): dedupe and
        // enrichment each walk 1.17M rows and hold
        // whole-catalog value arrays, and they used to
        // begin the moment entry and the guide loads
        // settled - exactly when the tabs are painting,
        // posters are decoding and Eric is deciding
        // whether the app opened. Loads and guides above
        // are what he is waiting on; these are not, so
        // they wait out a quiet stretch first. The
        // cursor-paged rewrite of the arrays themselves
        // stays deferred item 1 in docs/REBUILD.md.
        try? await Task.sleep(
            for: .seconds(Self.bulkLaunchDelaySeconds))
        guard !BulkWorkPauseV2.isSafeModePaused else { return }
        // Playing something already? The whole-catalog
        // passes wait here and run when playback ends,
        // instead of being abandoned until the next launch
        // or, worse, running beside the stream.
        await BulkWorkPauseV2.waitOutPlayback()
        guard !BulkWorkPauseV2.isSafeModePaused, !Task.isCancelled else { return }
        let dedupe = dedupeService
        let enrichment = enrichmentService
        let warmMode = UserDefaults.standard.string(
            forKey: AppSettingsKey.moviesOrTV) ?? "movies"
        let warmFilms = (filmPreload?.rows ?? []).map {
            TmdbFilmInputV2(
                key: $0.key, title: $0.title,
                year: $0.year, kind: $0.kind)
        }
        let sequence = PostEntrySequenceV2(
            dedupe: { await dedupe.run() },
            enrichment: { _ = await enrichment.run() },
            tmdbWarm: {
                _ = await enrichment.warm(mode: warmMode, films: warmFilms)
            }
        )
        let outcome = await sequence.run()
        dedupeCompletion.record(outcome: outcome)
    }
}
