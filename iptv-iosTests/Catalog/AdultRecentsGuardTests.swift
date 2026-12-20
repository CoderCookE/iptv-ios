// AdultRecentsGuardTests.swift
//
// "It should never end up in recently watched at all"
// (Eric, Dec 19, 2026): the ban is at the RECORDING,
// not the display. These tests pin: the pure rule over
// the one adult classifier; the setting's default
// (on) in the mirror and in a profile written before
// the setting existed; the playback write paths
// leaving NO row (and not moving an existing one) for
// adult items while on, and recording normally while
// off; and the enable-time cleanup removing exactly
// the adult rows of the one profile.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct AdultRecentsGuardTests {

    // MARK: - The pure rule

    @Test func filmRuleUsesTheOneClassifier() {
        #expect(AdultRecentsGuardV2.shouldRecordFilm(group: "Movies", hideAdult: true))
        #expect(!AdultRecentsGuardV2.shouldRecordFilm(group: "XXX Adult", hideAdult: true))
        #expect(!AdultRecentsGuardV2.shouldRecordFilm(group: "Adult", hideAdult: true))
        #expect(AdultRecentsGuardV2.shouldRecordFilm(group: "XXX Adult", hideAdult: false))
        // Adult Swim is a cartoon block, not adult -
        // the classifier's own exception rides along.
        #expect(AdultRecentsGuardV2.shouldRecordFilm(group: "Adult Swim", hideAdult: true))
    }

    @Test func channelRuleReadsTheStoredCategoryList() {
        #expect(AdultRecentsGuardV2.shouldRecordChannel(
            categoryKeys: ";News;Sports;", hideAdult: true))
        #expect(!AdultRecentsGuardV2.shouldRecordChannel(
            categoryKeys: ";US;XXX Adult;", hideAdult: true))
        #expect(AdultRecentsGuardV2.shouldRecordChannel(
            categoryKeys: ";US;XXX Adult;", hideAdult: false))
        #expect(AdultRecentsGuardV2.shouldRecordChannel(
            categoryKeys: "", hideAdult: true))
    }

    // MARK: - The setting's defaults

    @Test func mirrorDefaultsOnAndReadsTheSwitch() {
        let suite = "adult-recents-guard-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AdultRecentsGuardV2.isEnabled(defaults: defaults))
        defaults.set(false, forKey: AppSettingsKey.hideAdultInRecentlyWatched)
        #expect(!AdultRecentsGuardV2.isEnabled(defaults: defaults))
        defaults.set(true, forKey: AppSettingsKey.hideAdultInRecentlyWatched)
        #expect(AdultRecentsGuardV2.isEnabled(defaults: defaults))
    }

    @Test func profileWrittenBeforeTheSettingDefaultsOn() throws {
        let legacy = try JSONDecoder().decode(
            ProfileSettings.self, from: Data("{}".utf8))
        #expect(legacy.hideAdultInRecentlyWatched)
        var off = ProfileSettings()
        off.hideAdultInRecentlyWatched = false
        let roundTripped = try JSONDecoder().decode(
            ProfileSettings.self,
            from: JSONEncoder().encode(off))
        #expect(!roundTripped.hideAdultInRecentlyWatched)
        #expect(!AdultRecentsGuardV2.isEnabled(for: roundTripped))
    }

    // MARK: - The write paths

    /// The service reads the ACTIVE profile's applied
    /// mirror. Pin it per test and restore whatever the
    /// shared standard defaults held (the Dec 11 race
    /// rule: never leave a moved mirror behind).
    private func withMirror<T>(
        _ value: Bool?, _ body: () async throws -> T
    ) async throws -> T {
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: AppSettingsKey.hideAdultInRecentlyWatched)
        if let value {
            defaults.set(value, forKey: AppSettingsKey.hideAdultInRecentlyWatched)
        } else {
            defaults.removeObject(forKey: AppSettingsKey.hideAdultInRecentlyWatched)
        }
        defer {
            if let prior {
                defaults.set(prior, forKey: AppSettingsKey.hideAdultInRecentlyWatched)
            } else {
                defaults.removeObject(forKey: AppSettingsKey.hideAdultInRecentlyWatched)
            }
        }
        return try await body()
    }

    private func makeContainer() throws -> ModelContainer {
        try RebuildSchema.makeContainer(inMemory: true)
    }

    @Test func adultFilmLeavesNoResumeRowWhileOn() async throws {
        let container = try makeContainer()
        let service = PlaybackService(container: container)
        try await withMirror(true) {
            _ = await service.saveResume(
                key: "vod|adult|2020", positionSeconds: 300, durationSeconds: 900,
                title: "Late Night", year: 2020, posterURL: "",
                group: "XXX Adult", profileId: "p-adult")
            _ = await service.saveResume(
                key: "vod|dune|2021", positionSeconds: 300, durationSeconds: 900,
                title: "Dune", year: 2021, posterURL: "",
                group: "Movies", profileId: "p-adult")
        }
        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<ResumePositionV2>())
        #expect(rows.map(\.contentKey) == ["vod|dune|2021"])
    }

    @Test func adultFilmRecordsWhileOffAndIsNotMovedWhileOn() async throws {
        let container = try makeContainer()
        let service = PlaybackService(container: container)
        try await withMirror(false) {
            _ = await service.saveResume(
                key: "vod|adult|2020", positionSeconds: 100, durationSeconds: 900,
                title: "Late Night", year: 2020, posterURL: "",
                group: "XXX Adult", profileId: "p-adult")
        }
        // Back on: a later play must not move the row
        // that exists from before - no timestamp bump,
        // no new position.
        try await withMirror(true) {
            _ = await service.saveResume(
                key: "vod|adult|2020", positionSeconds: 800, durationSeconds: 900,
                title: "Late Night", year: 2020, posterURL: "",
                group: "XXX Adult", profileId: "p-adult")
        }
        let saved = await service.resumePosition(
            forKey: "vod|adult|2020", profileId: "p-adult")
        #expect(saved.positionSeconds == 100)
    }

    @Test func adultChannelLeavesNoRecentRowWhileOn() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "panel|xxx", playlistSlug: "panel", name: "XXX",
            primaryStreamURL: "https://edge.example/x.m3u8",
            categoryKeys: ";US;XXX Adult;"))
        context.insert(ChannelV2(
            key: "panel|news", playlistSlug: "panel", name: "News",
            primaryStreamURL: "https://edge.example/n.m3u8",
            categoryKeys: ";US;News;"))
        try context.save()
        let service = PlaybackService(container: container)
        try await withMirror(true) {
            _ = await service.recordRecentlyWatched(
                key: "panel|xxx", name: "XXX", profileId: "p-adult")
            _ = await service.recordRecentlyWatched(
                key: "panel|news", name: "News", profileId: "p-adult")
        }
        var rows = try context.fetch(FetchDescriptor<RecentlyWatchedV2>())
        #expect(rows.map(\.contentKey) == ["panel|news"])
        try await withMirror(false) {
            _ = await service.recordRecentlyWatched(
                key: "panel|xxx", name: "XXX", profileId: "p-adult")
        }
        rows = try context.fetch(FetchDescriptor<RecentlyWatchedV2>())
        #expect(Set(rows.map(\.contentKey)) == ["panel|news", "panel|xxx"])
    }

    // MARK: - Enable-time cleanup

    @Test func cleanupRemovesOnlyThatProfilesAdultRows() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "panel|xxx", playlistSlug: "panel", name: "XXX",
            primaryStreamURL: "https://edge.example/x.m3u8",
            categoryKeys: ";US;XXX Adult;"))
        context.insert(ChannelV2(
            key: "panel|news", playlistSlug: "panel", name: "News",
            primaryStreamURL: "https://edge.example/n.m3u8",
            categoryKeys: ";US;News;"))
        context.insert(ResumePositionV2(
            key: "vod|adult|2020", positionSeconds: 10, durationSeconds: 900,
            title: "Late Night", year: 2020, group: "XXX Adult",
            profileId: "p-clean"))
        context.insert(ResumePositionV2(
            key: "vod|dune|2021", positionSeconds: 10, durationSeconds: 900,
            title: "Dune", year: 2021, group: "Movies",
            profileId: "p-clean"))
        context.insert(ResumePositionV2(
            key: "vod|adult2|2019", positionSeconds: 10, durationSeconds: 900,
            title: "Other Profile Adult", year: 2019, group: "XXX Adult",
            profileId: "p-other"))
        context.insert(RecentlyWatchedV2(
            key: "panel|xxx", name: "XXX", profileId: "p-clean"))
        context.insert(RecentlyWatchedV2(
            key: "panel|news", name: "News", profileId: "p-clean"))
        try context.save()

        let removed = WatchHistoryV2.clearAdultEntries(
            context: context, profileId: "p-clean")
        #expect(removed.films == 1)
        #expect(removed.channels == 1)
        let resumes = try context.fetch(FetchDescriptor<ResumePositionV2>())
        #expect(Set(resumes.map(\.contentKey))
            == ["vod|dune|2021", "vod|adult2|2019"])
        let recents = try context.fetch(FetchDescriptor<RecentlyWatchedV2>())
        #expect(recents.map(\.contentKey) == ["panel|news"])
        // Catalog rows are never the cleanup's business.
        #expect(try context.fetchCount(FetchDescriptor<ChannelV2>()) == 2)
    }
}
