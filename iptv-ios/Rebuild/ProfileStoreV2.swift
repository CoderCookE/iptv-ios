// ProfileStoreV2.swift
//
// Viewing profiles on the v2 store — Milestone 6 of the
// rebuild (docs/REBUILD.md B.7): v1's ProfileStore semantics
// (Profiles.swift) carried onto ViewingProfileV2 /
// PlaylistV2 / OnDemandSourceV2, unchanged in behaviour:
//
//   - profiles share the playlists; a profile only remembers
//     which sources are switched on for it (the per-source
//     map on its settings) and a snapshot of the app toggles;
//   - switching saves the current snapshot into the profile
//     being left, then applies the new profile's snapshot to
//     UserDefaults, so every view that reads those keys —
//     Guide, On Demand, Settings — follows;
//   - the active profile's id lives in UserDefaults under
//     the SAME key v1 used (AppSettingsKey.activeProfileId,
//     B.6: settings need no copy — UserDefaults is
//     store-independent), and the snapshot / apply mechanics
//     themselves are v1's model-agnostic ProfileStore
//     functions, called from here rather than duplicated;
//   - the per-source map is the only thing read through a
//     store: the READ side already exists as
//     GuideProfileSelection (M4's seam); this file is the
//     WRITE side — CRUD, switching, per-source flips.
//
// One v1 smell is deliberately NOT carried over (lesson
// L7's family): no Keychain or store work hides inside a
// model getter. ViewingProfileV2.settings below is a pure
// JSON encode/decode of the row's own settingsJSON blob —
// the same accessor v1's ViewingProfile carries — and
// nothing else.
//
// User-scale work on the caller's (main) context, per
// B.3.3: profile rows are counted in single digits.

import Foundation
import SwiftData

extension ViewingProfileV2 {
    /// The profile's settings, decoded from settingsJSON.
    /// "" (or anything undecodable) means the app's
    /// defaults — a profile that has never saved anything
    /// changes nothing when it becomes active. Mirrors
    /// v1 ViewingProfile.settings exactly.
    var settings: ProfileSettings {
        get {
            guard !settingsJSON.isEmpty,
                  let data = settingsJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(ProfileSettings.self, from: data)
            else { return ProfileSettings() }
            return decoded
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue),
                  let json = String(data: data, encoding: .utf8)
            else { return }
            settingsJSON = json
        }
    }
}

enum ProfileStoreV2 {

    // MARK: - Active profile

    /// The active profile's id, in UserDefaults — the same
    /// storage v1's ProfileStore uses (one key, one value;
    /// the two stores never hold competing ids because the
    /// id names a row in whichever store is live).
    static var activeProfileId: String? {
        get { ProfileStore.activeProfileId }
        set { ProfileStore.activeProfileId = newValue }
    }

    /// The active profile from a fetched list: the stored
    /// id when it names a profile, else the oldest profile.
    /// Nil when there are no profiles at all. (The read
    /// seam, GuideProfileSelection, with the stored id
    /// filled in.)
    static func activeProfile(profiles: [ViewingProfileV2]) -> ViewingProfileV2? {
        GuideProfileSelection.activeProfile(profiles: profiles, activeId: activeProfileId)
    }

    /// Make sure a Default profile exists in the v2 store.
    /// Called at launch (the gate's prepare, and
    /// ContentView's task) so the v2 Guide and On Demand
    /// never run without one. A fresh store gets "Default"
    /// holding the current settings, so creating profiles
    /// changes nothing until the user switches.
    @MainActor
    static func ensureDefaultProfile(context: ModelContext) {
        guard let existing = try? context.fetch(FetchDescriptor<ViewingProfileV2>()),
              !existing.isEmpty
        else {
            let profile = ViewingProfileV2(name: "Default")
            profile.settings = snapshotCurrentSettings()
            context.insert(profile)
            try? context.save()
            activeProfileId = profile.id
            return
        }
        if activeProfileId == nil {
            activeProfileId = existing.sorted { $0.createdAt < $1.createdAt }.first?.id
        }
    }

    // MARK: - Switching

    /// Switch to another profile: save the current settings
    /// into the profile being left, then write the new
    /// profile's settings over them. The views follow
    /// because they read the same UserDefaults keys the
    /// snapshot writes.
    @MainActor
    static func switchProfile(to newProfile: ViewingProfileV2, profiles: [ViewingProfileV2], context: ModelContext) {
        if let current = activeProfile(profiles: profiles), current.id != newProfile.id {
            current.settings = snapshotCurrentSettings(preserving: current)
        }
        activeProfileId = newProfile.id
        ProfileStore.apply(newProfile.settings)
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    /// Delete a profile. The last profile cannot be
    /// deleted. When the active profile is deleted, the
    /// oldest remaining profile becomes active and its
    /// settings are applied.
    @MainActor
    @discardableResult
    static func deleteProfile(_ profile: ViewingProfileV2, profiles: [ViewingProfileV2], context: ModelContext) -> Bool {
        guard profiles.count > 1 else { return false }
        let wasActive = activeProfile(profiles: profiles)?.id == profile.id
        context.delete(profile)
        try? context.save()
        let remaining = profiles.filter { $0.id != profile.id }
        if wasActive, let next = remaining.sorted(by: { $0.createdAt < $1.createdAt }).first {
            activeProfileId = next.id
            ProfileStore.apply(next.settings)
        }
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        return true
    }

    // MARK: - Settings snapshot

    /// The settings on screen right now, as a snapshot. The
    /// toggle reads are v1's model-agnostic snapshot
    /// (ProfileStore.snapshotCurrentSettings); the
    /// per-source map comes from the profile being saved:
    /// a snapshot must never wipe the map, because the map
    /// is the only record of which sources that profile
    /// has switched on.
    static func snapshotCurrentSettings(preserving profile: ViewingProfileV2? = nil) -> ProfileSettings {
        var snapshot = ProfileStore.snapshotCurrentSettings(preserving: nil)
        snapshot.sourceEnabled = profile?.settings.sourceEnabled ?? [:]
        return snapshot
    }

    // MARK: - Per-source on/off

    /// Whether one source (playlist slug, or Archive / API
    /// source id) is switched on for a profile: the
    /// profile's map wins, else the source's own isEnabled.
    /// Nil profile means "no profiles yet" — fall back to
    /// the source's own switch.
    static func isSourceEnabled(id: String, fallback: Bool, profile: ViewingProfileV2?) -> Bool {
        guard let profile else { return fallback }
        return profile.settings.sourceEnabled[id] ?? fallback
    }

    /// Whether one playlist is switched on for a profile
    /// (the M4 read seam).
    static func isPlaylistEnabled(_ playlist: PlaylistV2, profile: ViewingProfileV2?) -> Bool {
        GuideProfileSelection.isPlaylistEnabled(playlist, profile: profile)
    }

    /// Whether one Archive / API source is switched on for
    /// a profile.
    static func isSourceEnabled(_ source: OnDemandSourceV2, profile: ViewingProfileV2?) -> Bool {
        isSourceEnabled(id: source.id, fallback: source.isEnabled, profile: profile)
    }

    /// Set one source's switch for a profile. The playlist
    /// / source row itself is never rewritten — only the
    /// profile's map.
    @MainActor
    static func setSourceEnabled(_ enabled: Bool, id: String, profile: ViewingProfileV2, context: ModelContext) {
        var settings = profile.settings
        settings.sourceEnabled[id] = enabled
        profile.settings = settings
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    /// Set one playlist's switch for a profile.
    @MainActor
    static func setPlaylistEnabled(_ enabled: Bool, for playlist: PlaylistV2, profile: ViewingProfileV2, context: ModelContext) {
        setSourceEnabled(enabled, id: playlist.slug, profile: profile, context: context)
    }

    /// Set every source's switch for a profile at once (the
    /// Settings All on/off): playlist slugs and Archive /
    /// API source ids live in the one map, as in v1.
    @MainActor
    static func setAllSourcesEnabled(_ enabled: Bool, playlistSlugs: [String], sourceIds: [String], profile: ViewingProfileV2, context: ModelContext) {
        var settings = profile.settings
        for slug in playlistSlugs {
            settings.sourceEnabled[slug] = enabled
        }
        for id in sourceIds {
            settings.sourceEnabled[id] = enabled
        }
        profile.settings = settings
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }
}
