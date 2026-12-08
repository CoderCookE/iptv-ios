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
//  - Locality: the preload's whole call set is the three local
//    reads in its PreloadWork seam — scan, guide page, film
//    page. The holder is never handed a refresh / EPG / TMDB
//    entry point, so it cannot call one; the fake-work test
//    pins the exact calls it makes, in order.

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
            filmPage: { _ in
                log.record("filmPage")
                return []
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

        // Locality: the preload made exactly the three local
        // reads, in order — no refresh, EPG or TMDB entry point
        // exists in its seam, so none can have been called.
        #expect(log.calls == ["scan", "guidePage", "filmPage"])

        let taken = try #require(preload.takeGuidePreload(matching: defaultFilter))
        #expect(taken.scan.keys == ["a", "b"])
        #expect(taken.scan.total == 2)
        #expect(taken.pageKeyCount == 2)
        // One-shot: a second take gets nothing.
        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)
        // The film page is taken once too.
        #expect(preload.takeFilmFirstPage() != nil)
        #expect(preload.takeFilmFirstPage() == nil)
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
        #expect(preload.takeFilmFirstPage() == nil)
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
        let films = try #require(preload.takeFilmFirstPage())
        #expect(films.map(\.key) == ["f1"])
    }
}
