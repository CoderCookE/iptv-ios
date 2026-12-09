// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// AppPreload.swift
//
// Launch preload, warmed up behind the profile picker.
//
// The picker now shows on every cold launch (see
// ProfileGateView). While it is on screen, the gate starts this
// preload for the ACTIVE profile: the Guide's stage-1 scan with
// the filters the Guide's first rebuild will use, that scan's
// first page of full channels, On Demand's first film page, and
// a TMDB warm step over that film page (cache-only — see
// below). When Eric taps a profile and enters, GuideView /
// OnDemandView adopt the finished results instead of doing the
// same work again, so the first screens arrive already warm —
// TMDB rails and cached genres included.
//
// LOCAL ONLY, by construction: the preload can only call
// the reads in PreloadWork — the projection backfills (local
// store maintenance via the shared single-flight entry
// points), GuideCatalog.scan, the stage-2 page fetch,
// FilmCatalog's first filtered slice, and the TMDB warm step.
// It never starts a playlist refresh and never fetches EPG.
// The TMDB warm step is CACHE-ONLY by construction: it is
// handed only TmdbService's cache-read entry points
// (cachedTrending / cachedCuratedList / cachedGenresBatch /
// primeProviderCategoriesFromCache), which have no network
// fall-through — a cache miss warms nothing, and the tab's
// normal post-entry paths fetch as before. A source whose
// first load never finished is still only OFFERED in the
// Guide / On Demand, exactly as before (see the offer bars
// there). The seam exists so the tests can prove that call
// set (see AppPreloadTests).
//
// The film slice is warmed under the SAME Settings filter the
// tab will load with (see FilmPreloadBuilder / FilmLoadFilter):
// the preload applies the enabled sources, the Movies/TV mode
// and the Settings toggles up front, exactly as the tab's own
// load does, so what is warmed is what the tab shows.
//
// Adoption is a one-shot, pure shortcut. GuideView takes the
// guide preload only on its FIRST rebuild, and only when the
// stored signature matches the filter that rebuild computed;
// OnDemandView takes the film slice only when its signature
// matches the filter its catalog is loading under. Any
// mismatch, stale result or missing preload leaves the views
// doing exactly what they did before this file existed.
// Pieces are stored as they land (see start), so a preload
// still in flight when Eric enters leaves its FINISHED pieces
// adoptable; the unfinished piece is simply never taken, and
// the views do that piece's work themselves.

import Combine
import Foundation
import SwiftData

/// What a guide preload was computed for, as plain values. It
/// matches a GuideFilter when that filter is the one the
/// Guide's first rebuild builds: the active profile's enabled
/// live slugs, the persisted Guide toggles, every favourite key,
/// the Settings-chosen country (the Guide reads it from the
/// stored default from its first rebuild — see
/// GuideSettingsCountry), and NO category / search — the Guide
/// seeds its default category only after its first rebuild, so
/// its first scan never carries one.
struct GuidePreloadSignature: Equatable {
    /// The profile the preload was warmed for. Informational:
    /// two profiles with identical visible settings produce the
    /// same filter, and the same scan — the filter match below
    /// is what decides adoption, not this id.
    var profileId: String?
    var slugs: [String]
    var country: String? = nil
    var favoritesOnly: Bool
    var onlyGuideData: Bool
    var hideUnplayable: Bool
    var adultVisible: Bool
    var favoriteKeys: [String]

    /// True when `filter` is exactly the first-rebuild filter
    /// this preload was computed for.
    func matches(_ filter: GuideFilter) -> Bool {
        filter.country == country
            && filter.category == nil
            && filter.searchQuery.isEmpty
            && filter.programmeTvgKeys.isEmpty
            && Set(filter.slugs) == Set(slugs)
            && filter.favoritesOnly == favoritesOnly
            && filter.onlyGuideData == onlyGuideData
            && filter.hideUnplayable == hideUnplayable
            && filter.adultVisible == adultVisible
            && Set(filter.favoriteKeys) == Set(favoriteKeys)
    }
}

/// Builds the filter the Guide's first rebuild will use, from
/// the store and the persisted settings — the same inputs
/// GuideView reads (its playlists / profiles / favorites
/// queries and its @AppStorage toggles), read here through the
/// gate's context because GuideView does not exist yet.
enum GuidePreloadBuilder {

    @MainActor
    static func defaultFilter(context: ModelContext, defaults: UserDefaults = .standard) -> (filter: GuideFilter, signature: GuidePreloadSignature)? {
        guard let playlists = try? context.fetch(
                FetchDescriptor<UserPlaylist>(sortBy: [SortDescriptor(\.createdAt)])),
              let profiles = try? context.fetch(
                FetchDescriptor<ViewingProfile>(sortBy: [SortDescriptor(\.createdAt)])),
              let favorites = try? context.fetch(
                FetchDescriptor<Favorite>(sortBy: [SortDescriptor(\.createdAt)]))
        else { return nil }

        let profile = ProfileStore.activeProfile(profiles: profiles)
        let slugs = playlists
            .filter { ProfileStore.isPlaylistEnabled($0, profile: profile) && $0.kind.isLive }
            .map(\.slug)

        // The Guide's @AppStorage toggles, with the same
        // defaults GuideView declares.
        func bool(_ key: String, default defaultValue: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? defaultValue
        }
        let favoritesOnly = bool(AppSettingsKey.favoritesOnly, default: false)
        let onlyGuideData = bool(AppSettingsKey.onlyGuideData, default: false)
        let adultVisible = bool(AppSettingsKey.adultVisible, default: false)
        let hideUnplayable = bool(AppSettingsKey.hideUnplayable, default: true)
        let favoriteKeys = favorites.map(\.key)
        // The Settings-chosen country, exactly as the Guide's
        // first rebuild reads it (see GuideSettingsCountry).
        let country = GuideSettingsCountry.filterValue(
            forDefaultCountry: defaults.string(forKey: AppSettingsKey.defaultGuideCountry) ?? "")

        let filter = GuideFilter(
            slugs: slugs,
            country: country,
            category: nil,
            favoritesOnly: favoritesOnly,
            favoriteKeys: favoriteKeys,
            onlyGuideData: onlyGuideData,
            hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            searchQuery: "",
            programmeTvgKeys: []
        )
        let signature = GuidePreloadSignature(
            profileId: profile?.id,
            slugs: slugs,
            country: country,
            favoritesOnly: favoritesOnly,
            onlyGuideData: onlyGuideData,
            hideUnplayable: hideUnplayable,
            adultVisible: adultVisible,
            favoriteKeys: favoriteKeys
        )
        return (filter, signature)
    }
}

/// What the preload's film read produces: the first filtered
/// slice of On Demand's catalog (see FilmCatalog's
/// fetchFilteredPage), plus where the tab's own load resumes
/// the scan when the slice did not reach the end of the store.
struct FilmPreloadResult {
    var films: [VodFilm]
    var toggleHiddenCount: Int
    var nextOffset: Int
    var isComplete: Bool
}

/// Builds the FilmLoadFilter the On Demand tab will load
/// under, from the store and the persisted settings — the same
/// inputs OnDemandView reads (its playlists / archive-sources
/// / profiles queries and its @AppStorage toggles), read here
/// through the gate's context because OnDemandView does not
/// exist yet. The defaults are the view's declared defaults,
/// so the signature the preload warms under is the signature
/// the tab computes for itself, and adoption can key on it.
enum FilmPreloadBuilder {

    @MainActor
    static func loadFilter(context: ModelContext, defaults: UserDefaults = .standard) -> FilmLoadFilter {
        let playlists = (try? context.fetch(
            FetchDescriptor<UserPlaylist>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let archiveSources = (try? context.fetch(
            FetchDescriptor<OnDemandSource>())) ?? []
        let profiles = (try? context.fetch(
            FetchDescriptor<ViewingProfile>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let profile = ProfileStore.activeProfile(profiles: profiles)

        var sourceIds = Set(playlists
            .filter { ProfileStore.isPlaylistEnabled($0, profile: profile) && $0.kind.isVod }
            .map(\.slug))
        sourceIds.formUnion(archiveSources
            .filter { ProfileStore.isSourceEnabled(id: $0.id, fallback: $0.isEnabled, profile: profile) }
            .map(\.id))

        func bool(_ key: String, default defaultValue: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? defaultValue
        }
        return FilmLoadFilter(
            sourceIds: sourceIds,
            mode: defaults.string(forKey: AppSettingsKey.moviesOrTV) ?? "movies",
            localOnly: bool(AppSettingsKey.localOnly, default: false),
            hideWebmOnly: bool(AppSettingsKey.hideWebmOnly, default: false),
            hideUnplayable: bool(AppSettingsKey.hideUnplayable, default: true),
            adultVisible: bool(AppSettingsKey.adultVisible, default: false)
        )
    }
}

/// What the preload's TMDB warm step produces: the rail data
/// On Demand would otherwise load from the TMDB cache right
/// after entry (trending + the curated lists for the mode),
/// plus how much cached enrichment it applied to the warmed
/// film slice (genres written onto the films themselves —
/// they are the same objects the tab adopts — and provider
/// categories recorded from cached responses). Everything
/// here came from the local TMDB cache; anything not cached
/// is simply absent, and the tab's normal paths fetch it
/// after entry. The featured-today snapshot is not built
/// here: the tab computes it from these same trending /
/// curated inputs, so warming them warms it.
struct TmdbWarmResult {
    /// The Movies/TV mode the rail data was warmed for.
    var mode: String
    var trending: [TmdbTitle] = []
    /// Curated titles by TmdbCuratedList raw value.
    var curated: [String: [TmdbTitle]] = [:]
    var genresApplied: Int = 0
    var providersPrimed: Int = 0
}

/// The ONLY work a preload may do: local store reads, plus
/// the cache-only TMDB warm. No PlaylistLoader refresh, no
/// EpgLoader, and no networked TmdbService entry point — the
/// preload cannot start a refresh, an EPG fetch or a TMDB
/// network call because it is never handed those entry points.
/// (The backfill step calls PlaylistLoader's backfill entry
/// points only — local store maintenance, no fetch.)
struct PreloadWork {
    /// The projection backfills (channels, then films), via
    /// the shared single-flight entry points — the tabs call
    /// the same ones, so whoever runs first does the work and
    /// the other joins or finds it done. Runs FIRST in the
    /// preload: the scan and the film slice read the
    /// projections the backfills fill.
    var backfill: @MainActor (ModelContext) async -> Void = { _ in }
    var scan: (GuideFilter, ModelContainer) async -> GuideScanResult
    var guidePage: @MainActor ([String], ModelContext) -> [GuideChannel]
    var filmPage: @MainActor (FilmLoadFilter, ModelContext) async -> FilmPreloadResult
    /// The TMDB warm step: cache-only reads for the film
    /// slice's mode, and cached enrichment applied to the
    /// slice's films (see TmdbWarmResult).
    var tmdbWarm: @MainActor (FilmLoadFilter, [VodFilm], ModelContext) async -> TmdbWarmResult

    /// nonisolated: `live` is the DEFAULT ARGUMENT of
    /// AppPreload.init(work:), and default arguments are
    /// evaluated in a nonisolated context — under the
    /// project's default MainActor isolation the unannotated
    /// property was MainActor-isolated and the init's default
    /// couldn't reference it (Eric's build, Dec 8). The getter
    /// only builds closures; each closure carries its own
    /// declared isolation (@MainActor where annotated), so
    /// evaluating the getter off the main actor changes
    /// nothing about where the work runs.
    nonisolated static var live: PreloadWork {
        PreloadWork(
            backfill: { context in
                await PlaylistLoader.backfillChannelProjectionsShared(context: context)
                await PlaylistLoader.backfillFilmProjectionsShared(context: context)
                // The film DEDUPE pass is deliberately NOT
                // part of the preload (it rode here briefly —
                // c39b0927 — and a first pass over a large
                // catalog, a fetch + a save per merge group,
                // sat ahead of the scan inside the entry wait;
                // Eric's stuck loading screen, Dec 8). Dedupe
                // is store hygiene, not entry readiness: it
                // runs after entry (see
                // ProfileGateView.beginEntry) and after every
                // film refresh, through the same shared entry
                // point — the catalog converges one launch
                // later instead of gating this one.
            },
            scan: { filter, container in
                await GuideCatalog.scan(filter, in: container)
            },
            guidePage: { keys, context in
                GuideCatalog.fetchChannels(keys: keys, in: context)
            },
            filmPage: { filter, context in
                // The scan runs on the background catalog
                // store (see FilmCatalogStore); only the
                // slice's keys cross back, materialised here
                // on the gate's context for the warm step.
                let values = await FilmCatalogStores.store(for: context.container)
                    .filteredPage(filter: filter, offset: 0)
                return FilmPreloadResult(
                    films: FilmCatalog.fetchByKeys(values.keys, in: context),
                    toggleHiddenCount: values.toggleHiddenCount,
                    nextOffset: values.nextOffset,
                    isComplete: values.isExhausted)
            },
            tmdbWarm: { filter, films, context in
                // CACHE-ONLY: every call below is one of
                // TmdbService's cache-read entry points. They
                // cannot reach the network (a miss returns
                // empty), so the preload's locality rule
                // stands — no TMDB fetch happens behind the
                // picker, whatever the TTLs say.
                let container = context.container
                let mode = filter.mode == "tv" ? "tv" : "movie"
                var result = TmdbWarmResult(mode: filter.mode)
                result.trending = await TmdbService.cachedTrending(
                    mediaKind: mode, container: container)
                for list in TmdbService.TmdbCuratedList.forMode(mode) {
                    let titles = await TmdbService.cachedCuratedList(list, container: container)
                    if !titles.isEmpty {
                        result.curated[list.rawValue] = titles
                    }
                }
                // Cached enrichment for the slice's films:
                // genres from the metadata cache, applied to
                // the film objects themselves (the tab adopts
                // these same objects, so the first render
                // already carries them), one save for the
                // whole slice.
                let genreless = films.filter { $0.genres.isEmpty }
                if !genreless.isEmpty {
                    let batch = await TmdbService.cachedGenresBatch(
                        films: genreless.map { (title: $0.title, year: $0.year) },
                        container: container)
                    for film in genreless {
                        let key = TmdbService.cacheKey(title: film.title, year: film.year)
                        guard let genres = batch[key], !genres.isEmpty else { continue }
                        film.setGenres(genres)
                        result.genresApplied += 1
                    }
                    if result.genresApplied > 0 {
                        try? context.save()
                    }
                }
                // Provider categories from cached responses —
                // the cache-only half of priming, so Settings
                // grouping is warm too.
                result.providersPrimed = await TmdbService.primeProviderCategoriesFromCache(
                    films: films.map { (title: $0.title, year: $0.year) },
                    container: container)
                return result
            }
        )
    }
}

/// The entry ready set as plain values: every piece of local
/// work the gate can absorb before entry, so entry never lands
/// on a page that still owes it. Computed fresh at tap time
/// (see AppPreload.pendingWork) — a piece is pending iff it
/// has not actually been done for the chosen profile: a stale
/// projection row in the store makes a backfill pending
/// however it got there (including a previous session dying
/// mid-backfill), and a preload piece is pending until it has
/// landed for the started signature.
struct PreloadPendingWork: Equatable {
    var channelBackfill: Bool = false
    var filmBackfill: Bool = false
    var guideScan: Bool = false
    var filmSlice: Bool = false
    var tmdbWarm: Bool = false

    var isEmpty: Bool {
        !channelBackfill && !filmBackfill && !guideScan && !filmSlice && !tmdbWarm
    }
}

/// The app-level preload holder. The gate owns it, starts the
/// preload while the picker is up, and hands it to ContentView
/// through the environment; GuideView and OnDemandView take
/// their pieces out of it (once each) when they first build.
/// One entry wait's race state (see
/// AppPreload.waitForEntry): which outcomes have reported —
/// the preload landed, the brief minimum elapsed, the hard
/// cap elapsed — and the continuation to resume, exactly
/// once, when the wait is decided. Main-actor isolated like
/// AppPreload itself, so the reporting tasks serialise
/// through here with no locks.
///
/// Why a continuation race and not a task group: a task
/// group's scope cannot exit until EVERY child task has
/// completed — `cancelAll()` only asks. The group's
/// "preload finished" child suspended in
/// `await task?.value`, and awaiting a task's value does
/// not end when the WAITING task is cancelled: the awaited
/// task is untouched and the waiter stays suspended until
/// it finishes. So when the cap child delivered its event
/// at 6 seconds and the loop returned, the group still sat
/// waiting for the preload child — that is, for the entire
/// preload task — and the loading screen stayed up for
/// exactly as long as the preload took. The cap was
/// cosmetic (Eric, Dec 8: stuck on "Loading your guide…"
/// while a store pass ran inside the preload). Here,
/// nothing awaits the preload on the way out: the wait is
/// a plain continuation resumed by whichever report
/// decides it, and the preload watcher task is left to
/// report into an already-decided race as a no-op whenever
/// the preload eventually lands.
@MainActor
private final class EntryWaitRace {
    private var continuation: CheckedContinuation<Void, Never>?
    private var preloadDone = false
    private var minimumDone = false
    private var decided = false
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
        // The sleepers have done their deciding; cancel them
        // so a long real (or fake) sleep doesn't linger. The
        // preload watcher is deliberately NOT cancelled and
        // NOT awaited — see the class comment.
        capTask?.cancel()
        minimumTask?.cancel()
        continuation.resume()
    }
}

@MainActor
final class AppPreload: ObservableObject {

    /// How long the post-picker loading screen may hold entry
    /// at most (see ProfileGateView). A hard bound: when it
    /// expires, the app enters with whatever has landed and the
    /// views finish the rest with their normal paths.
    /// nonisolated: an immutable constant, read from a
    /// nonisolated context (waitForEntry's default arguments
    /// below) — same default-isolation class as PreloadWork
    /// .live (Eric's build, Dec 8).
    nonisolated static let entryCap: Duration = .seconds(6)
    /// The loading screen's minimum time on screen, so a fast
    /// preload doesn't flash it for a single frame.
    /// nonisolated for the same reason as entryCap.
    nonisolated static let entryMinimum: Duration = .milliseconds(300)

    private let work: PreloadWork
    private var task: Task<Void, Never>?
    /// The signature the current (in-flight or landed) preload
    /// was started for. Starting again with the same signature
    /// is a no-op; a different one (Eric picked a different
    /// profile than the picker preload) restarts the preload.
    private var startedSignature: GuidePreloadSignature?

    /// The warmed guide scan and its first page, with the
    /// signature they were computed for. Nil until the preload
    /// lands, and nil again once taken.
    private(set) var guideSignature: GuidePreloadSignature?
    private(set) var guideScan: GuideScanResult?
    private(set) var guideFirstPage: [GuideChannel]?
    /// How many of the scan's keys the first page consumed —
    /// the slice size, not the object count (see
    /// GuideView.derivedKeysLoaded for why those can differ).
    private(set) var guidePageKeyCount = 0
    /// On Demand's first filtered catalog slice, and the
    /// FilmLoadFilter signature it was warmed under. Nil until
    /// landed / taken.
    private(set) var filmPreload: FilmPreloadResult?
    private(set) var filmPreloadSignature: String?
    /// The TMDB warm step's result, and the film filter
    /// signature it was warmed under (the warm is computed
    /// from the film slice, so it is adopted under the same
    /// signature — see takeTmdbWarm). Nil until landed / taken.
    private(set) var tmdbWarm: TmdbWarmResult?
    private(set) var tmdbWarmSignature: String?

    init(work: PreloadWork = .live) {
        self.work = work
    }

    /// Start warming, once. Runs the scan on its background
    /// context (GuideCatalog.scan builds its own), then the
    /// two first pages and the TMDB warm step on the main
    /// context the views use, so the objects handed over are
    /// main-context objects like any the views fetch
    /// themselves. Entry never waits beyond the cap for
    /// this: the gate races it against AppPreload.entryCap,
    /// and the views only take what has already landed.
    func start(filter: GuideFilter, signature: GuidePreloadSignature, context: ModelContext) {
        if startedSignature == signature { return }
        task?.cancel()
        startedSignature = signature
        guideSignature = nil
        guideScan = nil
        guideFirstPage = nil
        guidePageKeyCount = 0
        filmPreload = nil
        filmPreloadSignature = nil
        tmdbWarm = nil
        tmdbWarmSignature = nil
        // The film slice is warmed under the filter the tab
        // will load with, built from the same store + settings
        // (see FilmPreloadBuilder). A different chosen profile
        // restarts the preload (the guide signature changed),
        // so this is rebuilt per start, for the profile that
        // is active now.
        let filmFilter = FilmPreloadBuilder.loadFilter(context: context)
        let container = context.container
        let work = self.work
        task = Task {
            // The ready set, in dependency order (see
            // PreloadPendingWork): the projection backfills
            // first — the scan and the film slice read the
            // projections they fill — then the scan, its first
            // page, the film slice, and the cache-only TMDB
            // warm step over that slice. Each piece is STORED
            // as it lands, not all at the end: if the entry cap
            // releases entry mid-warm, the finished pieces are
            // still adoptable, and only the unfinished piece
            // falls back to the tab's normal path. (The
            // all-or-nothing landing used to throw the finished
            // work away in exactly that case.)
            await work.backfill(context)
            guard !Task.isCancelled else { return }
            let scan = await work.scan(filter, container)
            guard !Task.isCancelled else { return }
            let slice = Array(scan.keys.prefix(GuideCatalog.pageSize))
            let page = work.guidePage(slice, context)
            guard !Task.isCancelled else { return }
            self.guideSignature = signature
            self.guideScan = scan
            self.guideFirstPage = page
            self.guidePageKeyCount = slice.count
            let films = await work.filmPage(filmFilter, context)
            guard !Task.isCancelled else { return }
            self.filmPreload = films
            self.filmPreloadSignature = filmFilter.signature
            // The TMDB warm step runs last, over the film
            // slice: cache-only rail data + cached enrichment
            // (see PreloadWork.tmdbWarm). It is part of the
            // task, so the entry wait's "ready" set includes
            // it — entry waits for the warm when it is fast,
            // and the 6-second cap still releases entry with
            // partial state when it is slow.
            let warm = await work.tmdbWarm(filmFilter, films.films, context)
            guard !Task.isCancelled else { return }
            self.tmdbWarm = warm
            self.tmdbWarmSignature = filmFilter.signature
        }
    }

    /// Cancel the in-flight preload (the gate does this if it
    /// goes away before entry). A landed preload is unaffected.
    func cancel() {
        task?.cancel()
    }

    /// For the tests, and for the entry wait's preload
    /// watcher: suspend until the started preload has landed
    /// (or been cancelled). Nothing ever BLOCKS entry on
    /// this — the watcher only reports the landing (see
    /// waitForEntry / EntryWaitRace).
    func awaitCompletion() async {
        await task?.value
    }

    /// The pending entry work for the CURRENTLY STARTED
    /// signature, computed from the store + the landed pieces
    /// at call time — the gate computes this at tap time (after
    /// start() has keyed the running task to the chosen
    /// profile), so the entry decision is made from the actual
    /// pending set for that profile, never from a flag an
    /// earlier, narrower run set. Backfill pendings read the
    /// store with the backfills' own stale-row predicates (an
    /// existence fetch, limit 1): a previous session that died
    /// mid-backfill leaves stale rows, so the backfill reads as
    /// pending here and runs behind the picker — it is part of
    /// the ready set, not post-entry cleanup. Piece pendings
    /// read the landed state above: a piece that hasn't landed
    /// for the started signature is pending.
    @MainActor
    func pendingWork(context: ModelContext) -> PreloadPendingWork {
        var pending = PreloadPendingWork()
        var channelCheck = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.nameSearch == "" && $0.name != "" })
        channelCheck.fetchLimit = 1
        pending.channelBackfill = ((try? context.fetchCount(channelCheck)) ?? 0) > 0
        var filmCheck = FetchDescriptor<VodFilm>(
            predicate: #Predicate { $0.nameSearch == "" && $0.title != "" })
        filmCheck.fetchLimit = 1
        pending.filmBackfill = ((try? context.fetchCount(filmCheck)) ?? 0) > 0
        pending.guideScan = guideScan == nil
        pending.filmSlice = filmPreload == nil
        pending.tmdbWarm = tmdbWarm == nil
        return pending
    }

    /// What the post-picker loading screen waits for: the
    /// preload (guide scan + first guide page + first film
    /// page + the TMDB warm step — "ready" is all of it
    /// landed, which is what AppPreload.start stores) to
    /// finish, but never longer than `cap`, and never less
    /// than `minimum` so the screen doesn't flash. When the
    /// cap expires first, this returns anyway: the app enters
    /// with whatever has landed, the views adopt what exists,
    /// and the rest finishes through their normal paths.
    ///
    /// The release is STRUCTURAL, not a race the preload can
    /// lose by being slow: three unstructured tasks report
    /// to an EntryWaitRace, which resumes this wait's
    /// continuation the moment the wait is decided (preload
    /// landed + minimum shown, or the cap elapsed). The
    /// preload watcher is never awaited on the way out — the
    /// previous task-group shape awaited it implicitly at
    /// group exit, which is what held the loading screen
    /// hostage to the whole preload (see EntryWaitRace).
    ///
    /// The sleep is injectable so the tests can drive the cap
    /// and the minimum deterministically, with no real timers.
    func waitForEntry(
        cap: Duration = AppPreload.entryCap,
        minimum: Duration = AppPreload.entryMinimum,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        let race = EntryWaitRace()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            race.begin(continuation)
            let capTask = Task {
                try? await sleep(cap)
                race.capElapsed()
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

    /// Take the warmed guide scan + first page, when they were
    /// computed for exactly this filter. Taking clears them: a
    /// later rebuild always rescans, so a refresh or an EPG
    /// load that lands after the preload can never be masked
    /// by it. A mismatch takes nothing and leaves the preload
    /// stored (it simply never matches again in practice — the
    /// Guide's later filters only move away from the default).
    func takeGuidePreload(matching filter: GuideFilter) -> (scan: GuideScanResult, page: [GuideChannel], pageKeyCount: Int)? {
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

    /// Take On Demand's warmed film slice, when it was warmed
    /// under exactly this filter signature. Taking clears it.
    /// A mismatch takes nothing and leaves the preload stored
    /// (the tab loads under its own filter instead — the same
    /// fall-back the guide preload has).
    func takeFilmPreload(matching signature: String) -> FilmPreloadResult? {
        guard filmPreloadSignature == signature, let result = filmPreload
        else { return nil }
        filmPreload = nil
        filmPreloadSignature = nil
        return result
    }

    /// Take the TMDB warm result, when it was warmed under
    /// exactly this film filter signature (the warm is keyed
    /// to the film load because its enrichment was applied to
    /// that load's slice, and its rail data is for that
    /// load's mode). Taking clears it. A mismatch takes
    /// nothing and leaves the warm stored — the tab runs its
    /// normal TMDB paths instead. (The genres the warm step
    /// applied to the film rows themselves stay applied
    /// either way: they are stored data, not view state.)
    func takeTmdbWarm(matching signature: String) -> TmdbWarmResult? {
        guard tmdbWarmSignature == signature, let result = tmdbWarm
        else { return nil }
        tmdbWarm = nil
        tmdbWarmSignature = nil
        return result
    }
}

#endif // os(iOS)
