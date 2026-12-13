// AppPreloadV2Tests.swift
//
// Milestone 5 of the rebuild (docs/REBUILD.md B.7):
// the v2 preload / entry race and the B.3 post-entry
// sequence — v1's AppPreloadTests, ported to the v2
// services and trimmed to what M5 builds:
//
//   - The builders produce exactly the filters the
//     surfaces' first rebuilds will use, and the guide
//     signature matches that filter (adoption can key
//     on it).
//   - Adoption: a signature match is taken (once), a
//     mismatch is not taken and does not consume the
//     preload.
//   - The entry wait is a real race: entry releases
//     when a fast preload lands (after the anti-flash
//     minimum), and releases AT THE CAP when a preload
//     step never returns and ignores cancellation —
//     the regression test for Eric's stuck loading
//     screen (A.5 / B.8.12).
//   - The post-entry sequence's order is fixed:
//     dedupe → enrichment → TMDB warm, and the dedupe
//     outcome passes through.
//
// There is no TMDB warm step in the preload itself
// (M9) and no backfill step (v2 writes projections at
// ingest) — the fake work's call log pins the preload's
// whole call set: scan, guide page, film page.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct AppPreloadV2Tests {

    // MARK: - Fakes

    /// Records the preload work's call order.
    private final class CallLog: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls: [String] = []
        func record(_ call: String) {
            lock.lock()
            calls.append(call)
            lock.unlock()
        }
    }

    private func fakeWork(log: CallLog) -> PreloadWorkV2 {
        PreloadWorkV2(
            guideScan: { filter, _ in
                log.record("scan")
                return GuideScanResultV2(
                    keys: ["chan-a", "chan-b"], total: 2,
                    countryCounts: [:], categoryCounts: [:])
            },
            guidePage: { keys, _ in
                log.record("guidePage")
                return keys.map { key in
                    ChannelRow(ChannelV2(
                        key: key, playlistSlug: "live1", name: key,
                        primaryStreamURL: "https://example.com/\(key).m3u8"))
                }
            },
            filmPage: { _, _ in
                log.record("filmPage")
                return FilmPreloadResultV2(
                    rows: [], toggleHiddenCount: 3, nextOffset: 42,
                    isComplete: false)
            }
        )
    }

    private var defaultFilter: GuideFilterV2 {
        // The restriction is pinned explicitly (Dec 13,
        // 2026): the memberwise default is a
        // KidsRestrictionV2.current() snapshot of global
        // mirrors, and a parallel suite flipping the
        // active profile mid-test made two "identical"
        // signatures compare unequal, so the second
        // start re-ran the work. The test's contract is
        // same-signatures-no-op; the signature must be a
        // fixed value, not a live snapshot.
        GuideFilterV2(
            slugs: ["live1"], country: nil, category: nil,
            favoritesOnly: false, favoriteKeys: [],
            onlyGuideData: false, hideUnplayable: true,
            adultVisible: false, searchQuery: "", programmeTvgKeys: [],
            kidsRestriction: KidsRestrictionV2(isKids: false))
    }

    private var defaultSignature: GuidePreloadSignatureV2 {
        GuidePreloadSignatureV2(profileId: nil, filter: defaultFilter)
    }

    private var defaultFilmFilter: FilmLoadFilterV2 {
        // Same pin as defaultFilter above: the film
        // signature embeds the restriction, so it must
        // be the same fixed value on every access.
        FilmLoadFilterV2(
            sourceIds: ["vod1"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true, adultVisible: false,
            kidsRestriction: KidsRestrictionV2(isKids: false))
    }

    // MARK: - Builders

    @Test func buildersProduceTheFirstRebuildFilters() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "live1", name: "Live 1",
            url: "https://example.com/live1.m3u", kind: .live))
        context.insert(PlaylistV2(
            slug: "live2", name: "Live 2",
            url: "https://example.com/live2.m3u", kind: .live))
        context.insert(PlaylistV2(
            slug: "vod1", name: "VOD 1",
            url: "https://example.com/vod1.m3u", kind: .vod))
        // A profile whose map switches live2 off: the
        // builders must honour it exactly as the views do.
        var settings = ProfileSettings()
        settings.sourceEnabled["live2"] = false
        let profileData = try JSONEncoder().encode(settings)
        let profile = ViewingProfileV2(
            id: "p1", name: "P1",
            settingsJSON: String(data: profileData, encoding: .utf8) ?? "")
        context.insert(profile)
        context.insert(FavoriteV2(key: "chan-a", name: "Chan A", profileId: "p1"))
        try context.save()

        let defaults = UserDefaults(suiteName: "AppPreloadV2Tests-\(UUID().uuidString)")!
        defaults.set("p1", forKey: AppSettingsKey.activeProfileId)
        defer { defaults.removePersistentDomain(forName: "AppPreloadV2Tests") }

        let built = try #require(V2PreloadBuilder.guideFilter(context: context, defaults: defaults))
        #expect(built.filter.slugs == ["live1"])
        #expect(built.filter.favoriteKeys == ["chan-a"])
        #expect(built.filter.category == nil)
        #expect(built.signature.profileId == "p1")
        #expect(built.signature.matches(built.filter))
        // A filter carrying a category (a later rebuild)
        // does NOT match: adoption is for the first
        // rebuild only.
        var later = built.filter
        later.category = "News"
        #expect(!built.signature.matches(later))

        let filmFilter = V2PreloadBuilder.filmFilter(context: context, defaults: defaults)
        #expect(filmFilter.sourceIds == ["vod1"])
        #expect(filmFilter.mode == "movies")
        #expect(filmFilter.hideUnplayable)
    }

    // MARK: - Adoption

    @Test func adoptionIsOneShotAndSignatureKeyed() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let log = CallLog()
        let preload = AppPreloadV2(container: container, work: fakeWork(log: log))
        preload.start(
            guideFilter: defaultFilter, signature: defaultSignature,
            filmFilter: defaultFilmFilter)
        await preload.awaitCompletion()

        // The preload's whole call set, in order — local
        // reads only (see the file header).
        #expect(log.calls == ["scan", "guidePage", "filmPage"])
        #expect(preload.pendingWork.guideScan == false)
        #expect(preload.pendingWork.filmSlice == false)

        // A mismatch takes nothing and consumes nothing.
        var other = defaultFilter
        other.country = "us"
        #expect(preload.takeGuidePreload(matching: other) == nil)

        let taken = try #require(preload.takeGuidePreload(matching: defaultFilter))
        #expect(taken.scan.keys == ["chan-a", "chan-b"])
        #expect(taken.page.map(\.key) == ["chan-a", "chan-b"])
        #expect(taken.pageKeyCount == 2)
        // One-shot: a second take gets nothing.
        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)

        let film = try #require(preload.takeFilmPreload(matching: defaultFilmFilter.signature))
        #expect(film.toggleHiddenCount == 3)
        #expect(film.nextOffset == 42)
        #expect(film.isComplete == false)
        #expect(preload.takeFilmPreload(matching: defaultFilmFilter.signature) == nil)
        // A wrong signature takes nothing.
        #expect(preload.takeFilmPreload(matching: "other|signature") == nil)
    }

    @Test func startingAgainWithTheSameSignaturesIsANoOp() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let log = CallLog()
        let preload = AppPreloadV2(container: container, work: fakeWork(log: log))
        preload.start(
            guideFilter: defaultFilter, signature: defaultSignature,
            filmFilter: defaultFilmFilter)
        await preload.awaitCompletion()
        preload.start(
            guideFilter: defaultFilter, signature: defaultSignature,
            filmFilter: defaultFilmFilter)
        await preload.awaitCompletion()
        // The work ran once, not twice.
        #expect(log.calls == ["scan", "guidePage", "filmPage"])
    }

    // MARK: - The entry race

    @Test func entryCapAndMinimumAreTheContractNumbers() {
        // Eric's 10 seconds, plus the core's 5-second
        // leash (Dec 10, 2026 23:02-23:04).
        #expect(AppPreloadV2.entryCap == .seconds(10))
        #expect(AppPreloadV2.entryCoreExtra == .seconds(5))
        #expect(AppPreloadV2.entryMinimum == .milliseconds(300))
    }

    @Test func entryWaitEntersWhenPreloadIsFast() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let preload = AppPreloadV2(container: container, work: fakeWork(log: CallLog()))
        preload.start(
            guideFilter: defaultFilter, signature: defaultSignature,
            filmFilter: defaultFilmFilter)
        // Both sleeps return at once: the wait still runs
        // its race (preload + minimum both report), and
        // the preload is there to adopt afterwards.
        await preload.waitForEntry { _ in }
        #expect(preload.takeGuidePreload(matching: defaultFilter) != nil)
    }

    @Test func entryWaitReleasesAtCapWhenAStepNeverCompletes() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        // A scan step that never returns on its own —
        // what a pathological store pass looks like from
        // the wait's point of view. Only a wait that never
        // awaits the preload on its way out (see
        // EntryWaitRaceV2) releases at the cap. It DOES
        // honour the test's own cancel() at the end (Dec
        // 10, 2026 test-readiness: the old while-true fake
        // leaked a task that busy-looped the test process
        // forever once cancelled, because try? ate the
        // cancellation - a teardown hazard for the first
        // real run of this suite).
        let hangingWork = PreloadWorkV2(
            guideScan: { _, _ in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return GuideScanResultV2()
            },
            guidePage: { _, _ in [] },
            filmPage: { _, _ in FilmPreloadResultV2() }
        )
        let preload = AppPreloadV2(container: container, work: hangingWork)
        preload.start(
            guideFilter: defaultFilter, signature: defaultSignature,
            filmFilter: defaultFilmFilter)

        // The cap sleep fires at once; the minimum sleep
        // never returns — only the cap can end this wait.
        await preload.waitForEntry(cap: .seconds(6), minimum: .milliseconds(300)) { duration in
            // The cap and the core's extra leash both fire
            // at once; only the minimum hangs.
            if duration == .seconds(6) || duration == AppPreloadV2.entryCoreExtra { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        // Released at the cap, with nothing landed — the
        // views fall back to their normal paths.
        #expect(preload.takeGuidePreload(matching: defaultFilter) == nil)
        #expect(preload.pendingWork.guideScan)
        preload.cancel()
    }

    // MARK: - The post-entry sequence

    /// A thread-safe step recorder for the sequence.
    private final class StepLog: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var steps: [String] = []
        func record(_ step: String) {
            lock.lock()
            steps.append(step)
            lock.unlock()
        }
    }

    @Test func postEntrySequenceRunsInTheFixedOrder() async {
        let log = StepLog()
        let sequence = PostEntrySequenceV2(
            dedupe: {
                log.record("dedupe")
                return FilmDedupeOutcomeV2(entriesMerged: 2, rowsDeleted: 1, saves: 1)
            },
            enrichment: { log.record("enrichment") },
            tmdbWarm: { log.record("tmdbWarm") }
        )
        let outcome = await sequence.run()
        #expect(log.steps == ["dedupe", "enrichment", "tmdbWarm"])
        #expect(outcome.entriesMerged == 2)
    }

    @Test func holderPostEntrySequenceRecordsChangedPasses() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        // Duplicate rows for the holder's own dedupe
        // service to merge.
        for (key, year, url) in [
            ("vod|dup|0", 0, "https://x/1.mp4"),
            ("vod|dup|2010", 2010, "https://x/2.mp4"),
        ] {
            context.insert(FilmV2(
                key: key, title: "Dup", year: year, kind: "movies",
                nameSearch: "dup", isPlayable: true,
                primaryURL: url, primaryFormat: "mp4"))
            context.insert(FilmSourceV2(
                filmKey: key, url: url, format: "mp4", sourceSlug: "v1",
                rank: 0, engineRaw: "avPlayer"))
        }
        try context.save()

        let completion = FilmDedupeCompletionV2()
        let preload = AppPreloadV2(
            container: container, work: fakeWork(log: CallLog()),
            dedupeCompletion: completion)
        await preload.runPostEntrySequence()
        #expect(completion.changedPasses == 1)
        let check = ModelContext(container)
        #expect(try check.fetchCount(FetchDescriptor<FilmV2>()) == 1)
        // A second run merges nothing and does not bump.
        await preload.runPostEntrySequence()
        #expect(completion.changedPasses == 1)
    }
}
