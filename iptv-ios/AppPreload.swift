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
// first page of full channels, and On Demand's first film page.
// When Eric taps a profile and enters, GuideView / OnDemandView
// adopt the finished results instead of doing the same work
// again, so the first screens arrive already warm.
//
// LOCAL ONLY, by construction: the preload can only call the
// three reads in PreloadWork — GuideCatalog.scan, the stage-2
// page fetch, FilmCatalog's first page. It never starts a
// playlist refresh, never fetches EPG, never calls TMDB: a
// source whose first load never finished is still only OFFERED
// in the Guide / On Demand, exactly as before (see the offer
// bars there). The seam exists so the tests can prove that call
// set (see AppPreloadTests).
//
// Adoption is a one-shot, pure shortcut. GuideView takes the
// guide preload only on its FIRST rebuild, and only when the
// stored signature matches the filter that rebuild computed;
// OnDemandView takes the film page only while its catalog is
// still empty. Any mismatch, stale result or missing preload
// leaves the views doing exactly what they did before this
// file existed. A preload still in flight when Eric enters is
// NOT adopted later: the views do their own first build, and
// the landed preload is simply never taken.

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

/// The ONLY work a preload may do: three reads over the local
/// store. No PlaylistLoader, no EpgLoader, no TmdbService — the
/// preload cannot start a refresh, an EPG fetch or a TMDB call
/// because it is never handed those entry points.
struct PreloadWork {
    var scan: (GuideFilter, ModelContainer) async -> GuideScanResult
    var guidePage: @MainActor ([String], ModelContext) -> [GuideChannel]
    var filmPage: @MainActor (ModelContext) -> [VodFilm]

    static var live: PreloadWork {
        PreloadWork(
            scan: { filter, container in
                await GuideCatalog.scan(filter, in: container)
            },
            guidePage: { keys, context in
                GuideCatalog.fetchChannels(keys: keys, in: context)
            },
            filmPage: { context in
                FilmCatalog.fetchPage(offset: 0, in: context)
            }
        )
    }
}

/// The app-level preload holder. The gate owns it, starts the
/// preload while the picker is up, and hands it to ContentView
/// through the environment; GuideView and OnDemandView take
/// their pieces out of it (once each) when they first build.
/// The three outcomes the entry wait (see
/// AppPreload.waitForEntry) races: the preload landed, the
/// brief minimum elapsed, or the hard cap elapsed.
private enum EntryWaitEvent {
    case preloadFinished
    case minimumElapsed
    case capElapsed
}

@MainActor
final class AppPreload: ObservableObject {

    /// How long the post-picker loading screen may hold entry
    /// at most (see ProfileGateView). A hard bound: when it
    /// expires, the app enters with whatever has landed and the
    /// views finish the rest with their normal paths.
    static let entryCap: Duration = .seconds(3)
    /// The loading screen's minimum time on screen, so a fast
    /// preload doesn't flash it for a single frame.
    static let entryMinimum: Duration = .milliseconds(300)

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
    /// On Demand's first catalog page. Nil until landed / taken.
    private(set) var filmFirstPage: [VodFilm]?

    init(work: PreloadWork = .live) {
        self.work = work
    }

    /// Start warming, once. Runs the scan on its background
    /// context (GuideCatalog.scan builds its own), then the two
    /// first pages on the main context the views use, so the
    /// objects handed over are main-context objects like any
    /// the views fetch themselves. Entry never waits for this:
    /// the gate does not await it, and the views only take
    /// what has already landed.
    func start(filter: GuideFilter, signature: GuidePreloadSignature, context: ModelContext) {
        if startedSignature == signature { return }
        task?.cancel()
        startedSignature = signature
        guideSignature = nil
        guideScan = nil
        guideFirstPage = nil
        guidePageKeyCount = 0
        filmFirstPage = nil
        let container = context.container
        let work = self.work
        task = Task {
            let scan = await work.scan(filter, container)
            guard !Task.isCancelled else { return }
            let slice = Array(scan.keys.prefix(GuideCatalog.pageSize))
            let page = work.guidePage(slice, context)
            let films = work.filmPage(context)
            guard !Task.isCancelled else { return }
            self.guideSignature = signature
            self.guideScan = scan
            self.guideFirstPage = page
            self.guidePageKeyCount = slice.count
            self.filmFirstPage = films
        }
    }

    /// Cancel the in-flight preload (the gate does this if it
    /// goes away before entry). A landed preload is unaffected.
    func cancel() {
        task?.cancel()
    }

    /// For the tests: wait until the started preload has landed
    /// (or been cancelled). The app itself never waits.
    func awaitCompletion() async {
        await task?.value
    }

    /// What the post-picker loading screen waits for: the
    /// preload (guide scan + first guide page + first film
    /// page — "ready" is all three landed, which is what
    /// AppPreload.start stores) to finish, but never longer
    /// than `cap`, and never less than `minimum` so the screen
    /// doesn't flash. When the cap expires first, this returns
    /// anyway: the app enters with whatever has landed, the
    /// views adopt what exists, and the rest finishes through
    /// their normal paths. Blocks on nothing but the preload
    /// itself — local store reads only, no network waits.
    ///
    /// The sleep is injectable so the tests can drive the cap
    /// and the minimum deterministically, with no real timers.
    func waitForEntry(
        cap: Duration = AppPreload.entryCap,
        minimum: Duration = AppPreload.entryMinimum,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        await withTaskGroup(of: EntryWaitEvent.self) { group in
            group.addTask {
                await self.awaitCompletion()
                return .preloadFinished
            }
            group.addTask {
                try? await sleep(cap)
                return .capElapsed
            }
            group.addTask {
                try? await sleep(minimum)
                return .minimumElapsed
            }
            var finished = false
            var minimumDone = false
            while let event = await group.next() {
                switch event {
                case .preloadFinished: finished = true
                case .minimumElapsed: minimumDone = true
                case .capElapsed:
                    group.cancelAll()
                    return
                }
                if finished && minimumDone {
                    group.cancelAll()
                    return
                }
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

    /// Take On Demand's warmed first page, once.
    func takeFilmFirstPage() -> [VodFilm]? {
        let page = filmFirstPage
        filmFirstPage = nil
        return page
    }
}

#endif // os(iOS)
