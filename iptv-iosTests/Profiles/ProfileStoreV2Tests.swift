// ProfileStoreV2Tests.swift
//
// Milestone 6 of the rebuild (docs/REBUILD.md B.7): the
// v2 profile write side carries v1 ProfileStore's
// semantics exactly —
//
//   - a Default profile is ensured, holding the current
//     settings, and becomes active;
//   - switching saves the on-screen snapshot into the
//     profile being left (its per-source map preserved)
//     and applies the new profile's settings;
//   - the last profile cannot be deleted; deleting the
//     active one promotes the oldest remaining;
//   - a per-source flip writes ONLY the profile's map —
//     the playlist / source row is never rewritten;
//   - a snapshot never wipes the per-source map.
//
// The suite is @MainActor and serialised: ProfileStoreV2
// is main-actor work over the view context (B.3.3), and
// the active-profile id lives in shared UserDefaults, so
// tests must not interleave. Each test restores the
// stored active id it found.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct ProfileStoreV2Tests {

    private func makeContainer() throws -> ModelContainer {
        try RebuildSchema.makeContainer(inMemory: true)
    }

    /// Ensure on an empty store creates exactly one
    /// "Default" profile and makes it active; a second
    /// ensure adds nothing.
    @Test func ensureCreatesDefaultOnce() throws {
        let savedActive = ProfileStoreV2.activeProfileId
        defer { ProfileStoreV2.activeProfileId = savedActive }
        ProfileStoreV2.activeProfileId = nil
        let container = try makeContainer()
        let context = ModelContext(container)

        ProfileStoreV2.ensureDefaultProfile(context: context)
        var profiles = try context.fetch(FetchDescriptor<ViewingProfileV2>())
        #expect(profiles.count == 1)
        #expect(profiles.first?.name == "Default")
        #expect(ProfileStoreV2.activeProfileId == profiles.first?.id)

        ProfileStoreV2.ensureDefaultProfile(context: context)
        profiles = try context.fetch(FetchDescriptor<ViewingProfileV2>())
        #expect(profiles.count == 1)
    }

    /// The settings accessor round-trips through
    /// settingsJSON, and "" decodes to the defaults.
    @Test func settingsAccessorRoundTrips() throws {
        let profile = ViewingProfileV2(name: "P")
        #expect(profile.settings.hideUnplayable == true)
        #expect(profile.settings.sourceEnabled.isEmpty)

        var settings = ProfileSettings()
        settings.sourceEnabled = ["panel": false]
        settings.favoritesOnly = true
        profile.settings = settings

        let reread = profile.settings
        #expect(reread.sourceEnabled == ["panel": false])
        #expect(reread.favoritesOnly == true)
        #expect(!profile.settingsJSON.isEmpty)
    }

    /// A snapshot preserves the per-source map of the
    /// profile being saved — the map is the only record
    /// of that profile's source switches.
    @Test func snapshotPreservesSourceMap() throws {
        let profile = ViewingProfileV2(name: "P")
        var settings = ProfileSettings()
        settings.sourceEnabled = ["panel": false, "ia-feature": true]
        profile.settings = settings

        let snapshot = ProfileStoreV2.snapshotCurrentSettings(preserving: profile)
        #expect(snapshot.sourceEnabled == ["panel": false, "ia-feature": true])

        let fresh = ProfileStoreV2.snapshotCurrentSettings(preserving: nil)
        #expect(fresh.sourceEnabled.isEmpty)
    }

    /// Switching profiles: the profile being left receives
    /// the current snapshot WITH its map intact, the new
    /// profile becomes active, and its stored toggle
    /// values are applied to UserDefaults.
    @Test func switchSavesLeftProfileAndAppliesNew() throws {
        let savedActive = ProfileStoreV2.activeProfileId
        defer { ProfileStoreV2.activeProfileId = savedActive }
        let container = try makeContainer()
        let context = ModelContext(container)

        let first = ViewingProfileV2(name: "First", createdAt: Date(timeIntervalSince1970: 100))
        var firstSettings = ProfileSettings()
        firstSettings.sourceEnabled = ["panel": false]
        first.settings = firstSettings
        let second = ViewingProfileV2(name: "Second", createdAt: Date(timeIntervalSince1970: 200))
        var secondSettings = ProfileSettings()
        secondSettings.favoritesOnly = true
        secondSettings.onlyGuideData = true
        second.settings = secondSettings
        context.insert(first)
        context.insert(second)
        try context.save()
        ProfileStoreV2.activeProfileId = first.id

        // On-screen state at the moment of the switch:
        // both toggles off (differing from Second's stored
        // on, matching neither profile's map concerns).
        UserDefaults.standard.set(false, forKey: AppSettingsKey.favoritesOnly)
        UserDefaults.standard.set(false, forKey: AppSettingsKey.onlyGuideData)

        ProfileStoreV2.switchProfile(to: second, profiles: [first, second], context: context)

        #expect(ProfileStoreV2.activeProfileId == second.id)
        // The profile left behind kept its map through the
        // snapshot it received.
        #expect(first.settings.sourceEnabled == ["panel": false])
        // The new profile's stored settings were applied.
        #expect(UserDefaults.standard.bool(forKey: AppSettingsKey.onlyGuideData) == true)
        // Except where the Guide LANDS (GuideLandingV2,
        // Dec 11, 2026, Eric: "when the app loads we
        // should default to favorites in the guide if
        // there are any"): switchProfile applies the
        // stored settings and then landOnFavorites decides
        // favoritesOnly from the profile's stars alone.
        // Second stored it on but has starred nothing, so
        // it lands on its ordinary default — the stored
        // flag this test used to assert is no longer the
        // landing's input.
        #expect(UserDefaults.standard.bool(forKey: AppSettingsKey.favoritesOnly) == false)

        // Give Second a star and come back: now it lands
        // on Favorites, even though the snapshot taken on
        // the way out stored favoritesOnly off. First,
        // starless, lands ordinary in between.
        context.insert(FavoriteV2(
            key: "panel|alpha.us", name: "Alpha", profileId: second.id))
        try context.save()
        ProfileStoreV2.switchProfile(to: first, profiles: [first, second], context: context)
        #expect(UserDefaults.standard.bool(forKey: AppSettingsKey.favoritesOnly) == false)
        ProfileStoreV2.switchProfile(to: second, profiles: [first, second], context: context)
        #expect(ProfileStoreV2.activeProfileId == second.id)
        #expect(UserDefaults.standard.bool(forKey: AppSettingsKey.favoritesOnly) == true)
    }

    /// Deleting the last profile is refused; deleting the
    /// active one promotes the oldest remaining profile.
    @Test func deleteRules() throws {
        let savedActive = ProfileStoreV2.activeProfileId
        defer { ProfileStoreV2.activeProfileId = savedActive }
        let container = try makeContainer()
        let context = ModelContext(container)

        let only = ViewingProfileV2(name: "Only", createdAt: Date(timeIntervalSince1970: 100))
        context.insert(only)
        try context.save()
        ProfileStoreV2.activeProfileId = only.id

        let refused = ProfileStoreV2.deleteProfile(only, profiles: [only], context: context)
        #expect(refused == false)
        #expect(try context.fetch(FetchDescriptor<ViewingProfileV2>()).count == 1)

        let other = ViewingProfileV2(name: "Other", createdAt: Date(timeIntervalSince1970: 200))
        context.insert(other)
        try context.save()
        ProfileStoreV2.activeProfileId = other.id

        let deleted = ProfileStoreV2.deleteProfile(other, profiles: [only, other], context: context)
        #expect(deleted == true)
        #expect(ProfileStoreV2.activeProfileId == only.id)
        #expect(try context.fetch(FetchDescriptor<ViewingProfileV2>()).count == 1)
    }

    /// A per-source flip writes only the profile's map:
    /// the playlist row's own isEnabled is untouched, and
    /// the read side reports the map's verdict over the
    /// row's fallback.
    @Test func perSourceFlipWritesMapOnly() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let playlist = PlaylistV2(slug: "panel", name: "Panel", url: "https://panel.example/get.php", kind: .both, isEnabled: true)
        let profile = ViewingProfileV2(name: "P")
        context.insert(playlist)
        context.insert(profile)
        try context.save()

        ProfileStoreV2.setPlaylistEnabled(false, for: playlist, profile: profile, context: context)

        #expect(playlist.isEnabled == true)
        #expect(profile.settings.sourceEnabled["panel"] == false)
        #expect(ProfileStoreV2.isPlaylistEnabled(playlist, profile: profile) == false)
        // No profile at all: the row's own switch rules.
        #expect(ProfileStoreV2.isPlaylistEnabled(playlist, profile: nil) == true)
    }

    /// All on/off writes every id — playlist slugs and
    /// Archive source ids together — into the one map.
    @Test func setAllSourcesEnabledWritesEveryId() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let profile = ViewingProfileV2(name: "P")
        context.insert(profile)
        try context.save()

        ProfileStoreV2.setAllSourcesEnabled(
            false, playlistSlugs: ["a", "b"], sourceIds: ["ia-feature"],
            profile: profile, context: context)

        #expect(profile.settings.sourceEnabled == ["a": false, "b": false, "ia-feature": false])
    }
    /// Eric, Dec 10: toggles reset on every relaunch.
    /// The picker shows on every cold launch; choosing
    /// the SAME profile must save the settings on screen
    /// into it, never apply its stale row over them.
    @Test func rechoosingYourselfSavesTogglesInsteadOfResetting() throws {
        let savedActive = ProfileStoreV2.activeProfileId
        let defaults = UserDefaults.standard
        let savedOnlyGuide = defaults.object(forKey: AppSettingsKey.onlyGuideData)
        defer {
            ProfileStoreV2.activeProfileId = savedActive
            if let savedOnlyGuide {
                defaults.set(savedOnlyGuide, forKey: AppSettingsKey.onlyGuideData)
            } else {
                defaults.removeObject(forKey: AppSettingsKey.onlyGuideData)
            }
        }
        let container = try makeContainer()
        let context = ModelContext(container)
        let profile = ViewingProfileV2(name: "Default")
        var stale = ProfileSettings()
        stale.onlyGuideData = true
        stale.sourceEnabled = ["riverman": true]
        profile.settings = stale
        context.insert(profile)
        try context.save()
        ProfileStoreV2.activeProfileId = profile.id
        // The user turned it off while running.
        defaults.set(false, forKey: AppSettingsKey.onlyGuideData)

        ProfileStoreV2.switchProfile(
            to: profile, profiles: [profile], context: context)

        #expect(defaults.bool(forKey: AppSettingsKey.onlyGuideData) == false)
        let fresh = ModelContext(container)
        let reread = try #require(
            fresh.fetch(FetchDescriptor<ViewingProfileV2>()).first)
        #expect(reread.settings.onlyGuideData == false)
        #expect(reread.settings.sourceEnabled["riverman"] == true)
    }
}
