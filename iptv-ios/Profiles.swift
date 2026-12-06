// Profiles.swift
//
// Viewing profiles — shared playlists, per-profile visibility.
//
// A profile is NOT a separate library: every profile sees the same
// playlists, the same films, the same favourites. A profile only
// remembers what is hidden and shown — which playlists / sources
// are switched on, which Guide and On Demand toggles are on, Adult
// visibility, the default country / category, and the Movies-or-TV
// pick. Switching a profile switches those settings, not the
// underlying library. Favourites stay shared.
//
// How it works: the toggles the app already stores in UserDefaults
// stay where they are. A profile stores a snapshot of them, plus a
// per-source on/off map. Switching profiles saves the current
// snapshot into the profile being left and writes the new
// profile's snapshot into UserDefaults, so every view that reads
// those keys — Guide, On Demand, Settings — follows without
// changing how it reads them. The per-source map is the only thing
// read through ProfileStore: a source's switch reads the active
// profile's map first and falls back to the playlist's own
// isEnabled, so a playlist added before profiles existed keeps
// working, and a profile that never touched a source doesn't
// override it.
//
// Profiles themselves are local SwiftData rows. Their settings
// (and which profile is active) are the part that syncs via iCloud
// Key-Value Storage, in the sync milestone — the playlists, films,
// favourites, and every credential stay on the device.

import Foundation
import SwiftData

/// The visibility settings one profile remembers. Every field has
/// the app's own default, so a profile created from a snapshot
/// always restores exactly what was on screen when it was saved.
/// Decoding tolerates missing keys (a profile written by an older
/// build), because the synthesised decoder reads defaulted
/// properties with decodeIfPresent.
struct ProfileSettings: Codable {
    /// Source id (playlist slug, or Archive / API source id) ->
    /// switched on. Absent means "fall back to the source's own
    /// isEnabled" — a profile that never touched a source doesn't
    /// override it.
    var sourceEnabled: [String: Bool] = [:]
    var favoritesOnly: Bool = false
    var onlyGuideData: Bool = false
    var adultVisible: Bool = false
    var hideUnplayable: Bool = true
    var hideWebmOnly: Bool = false
    var localOnly: Bool = false
    var showTmdbDetails: Bool = true
    var showWhereToWatch: Bool = true
    var showTrending: Bool = true
    var showSuggestions: Bool = true
    var moviesOrTV: String = "movies"
    var defaultGuideCountry: String = ""
    var defaultGuideCategory: String = ""
}

/// One viewing profile. The first profile created is "Default".
@Model
final class ViewingProfile {
    @Attribute(.unique) var id: String
    var name: String
    var createdAt: Date
    /// The profile's settings, JSON-encoded. "" means the app's
    /// defaults — a profile that has never saved anything changes
    /// nothing when it becomes active.
    var settingsJSON: String = ""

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

    init(id: String = UUID().uuidString, name: String,
         createdAt: Date = Date(), settings: ProfileSettings = ProfileSettings()) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.settingsJSON = {
            guard let data = try? JSONEncoder().encode(settings),
                  let json = String(data: data, encoding: .utf8)
            else { return "" }
            return json
        }()
    }
}

extension Notification.Name {
    /// Posted when a profile's stored settings change (switch,
    /// add, rename, delete, or a per-source on/off flip) so
    /// ICloudSettingsSync can push the new profile state.
    /// The UserDefaults toggle observer covers toggle flips; this
    /// covers the profile rows themselves, which live in SwiftData.
    static let iptvProfilesChanged = Notification.Name("iptv.profilesChanged")
}

enum ProfileStore {

    // MARK: - Active profile

    /// The active profile's id, in UserDefaults. This is what
    /// syncs via iCloud in the sync milestone — the id, never any
    /// credential.
    static var activeProfileId: String? {
        get { UserDefaults.standard.string(forKey: AppSettingsKey.activeProfileId) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: AppSettingsKey.activeProfileId)
            } else {
                UserDefaults.standard.removeObject(forKey: AppSettingsKey.activeProfileId)
            }
        }
    }

    /// The active profile from a fetched list: the stored id when
    /// it names a profile, else the oldest profile. Nil when there
    /// are no profiles at all (before the default is created).
    static func activeProfile(profiles: [ViewingProfile]) -> ViewingProfile? {
        if let id = activeProfileId,
           let match = profiles.first(where: { $0.id == id }) {
            return match
        }
        return profiles.sorted { $0.createdAt < $1.createdAt }.first
    }

    /// Make sure a Default profile exists. Called at launch
    /// (ContentView) so the Guide and On Demand never run without
    /// one. A fresh install gets "Default" holding the current
    /// settings, so creating profiles changes nothing until the
    /// user switches.
    @MainActor
    static func ensureDefaultProfile(context: ModelContext) {
        guard let existing = try? context.fetch(FetchDescriptor<ViewingProfile>()),
              !existing.isEmpty
        else {
            let profile = ViewingProfile(name: "Default", settings: snapshotCurrentSettings())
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

    /// Switch to another profile: save the current settings into
    /// the profile being left, then write the new profile's
    /// settings over them. The views follow because they read the
    /// same UserDefaults keys the snapshot writes.
    @MainActor
    static func switchProfile(to newProfile: ViewingProfile, profiles: [ViewingProfile], context: ModelContext) {
        if let current = activeProfile(profiles: profiles), current.id != newProfile.id {
            current.settings = snapshotCurrentSettings(preserving: current)
        }
        activeProfileId = newProfile.id
        apply(newProfile.settings)
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    /// Delete a profile. The last profile cannot be deleted. When
    /// the active profile is deleted, the oldest remaining profile
    /// becomes active and its settings are applied.
    @MainActor
    @discardableResult
    static func deleteProfile(_ profile: ViewingProfile, profiles: [ViewingProfile], context: ModelContext) -> Bool {
        guard profiles.count > 1 else { return false }
        let wasActive = activeProfile(profiles: profiles)?.id == profile.id
        context.delete(profile)
        try? context.save()
        let remaining = profiles.filter { $0.id != profile.id }
        if wasActive, let next = remaining.sorted(by: { $0.createdAt < $1.createdAt }).first {
            activeProfileId = next.id
            apply(next.settings)
        }
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        return true
    }

    // MARK: - Settings snapshot / apply

    /// The settings on screen right now, as a snapshot. The
    /// per-source map comes from the profile being saved (or stays
    /// empty for a brand-new profile): a snapshot must never wipe
    /// the map, because the map is the only record of which sources
    /// that profile has switched on.
    static func snapshotCurrentSettings(preserving profile: ViewingProfile? = nil) -> ProfileSettings {
        let defaults = UserDefaults.standard
        func bool(_ key: String, default defaultValue: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? defaultValue
        }
        return ProfileSettings(
            sourceEnabled: profile?.settings.sourceEnabled ?? [:],
            favoritesOnly: bool(AppSettingsKey.favoritesOnly, default: false),
            onlyGuideData: bool(AppSettingsKey.onlyGuideData, default: false),
            adultVisible: bool(AppSettingsKey.adultVisible, default: false),
            hideUnplayable: bool(AppSettingsKey.hideUnplayable, default: true),
            hideWebmOnly: bool(AppSettingsKey.hideWebmOnly, default: false),
            localOnly: bool(AppSettingsKey.localOnly, default: false),
            showTmdbDetails: bool(AppSettingsKey.showTmdbDetails, default: true),
            showWhereToWatch: bool(AppSettingsKey.showWhereToWatch, default: true),
            showTrending: bool(AppSettingsKey.showTrending, default: true),
            showSuggestions: bool(AppSettingsKey.showSuggestions, default: true),
            moviesOrTV: defaults.string(forKey: AppSettingsKey.moviesOrTV) ?? "movies",
            defaultGuideCountry: defaults.string(forKey: AppSettingsKey.defaultGuideCountry) ?? "",
            defaultGuideCategory: defaults.string(forKey: AppSettingsKey.defaultGuideCategory) ?? ""
        )
    }

    /// Write one profile's settings over the settings on screen.
    /// The per-source map is NOT written here — it lives on the
    /// profile and is read through isSourceEnabled, so switching
    /// profiles never rewrites any playlist row.
    static func apply(_ settings: ProfileSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.favoritesOnly, forKey: AppSettingsKey.favoritesOnly)
        defaults.set(settings.onlyGuideData, forKey: AppSettingsKey.onlyGuideData)
        defaults.set(settings.adultVisible, forKey: AppSettingsKey.adultVisible)
        defaults.set(settings.hideUnplayable, forKey: AppSettingsKey.hideUnplayable)
        defaults.set(settings.hideWebmOnly, forKey: AppSettingsKey.hideWebmOnly)
        defaults.set(settings.localOnly, forKey: AppSettingsKey.localOnly)
        defaults.set(settings.showTmdbDetails, forKey: AppSettingsKey.showTmdbDetails)
        defaults.set(settings.showWhereToWatch, forKey: AppSettingsKey.showWhereToWatch)
        defaults.set(settings.showTrending, forKey: AppSettingsKey.showTrending)
        defaults.set(settings.showSuggestions, forKey: AppSettingsKey.showSuggestions)
        defaults.set(settings.moviesOrTV, forKey: AppSettingsKey.moviesOrTV)
        defaults.set(settings.defaultGuideCountry, forKey: AppSettingsKey.defaultGuideCountry)
        defaults.set(settings.defaultGuideCategory, forKey: AppSettingsKey.defaultGuideCategory)
    }

    // MARK: - Per-source on/off

    /// Whether one source (playlist slug, or Archive / API source
    /// id) is switched on for a profile: the profile's map wins,
    /// else the source's own isEnabled. Nil profile means "no
    /// profiles yet" — fall back to the source's own switch.
    static func isSourceEnabled(id: String, fallback: Bool, profile: ViewingProfile?) -> Bool {
        guard let profile else { return fallback }
        return profile.settings.sourceEnabled[id] ?? fallback
    }

    /// Whether one playlist is switched on for a profile.
    static func isPlaylistEnabled(_ playlist: UserPlaylist, profile: ViewingProfile?) -> Bool {
        isSourceEnabled(id: playlist.slug, fallback: playlist.isEnabled, profile: profile)
    }

    /// Set one source's switch for a profile. The playlist / source
    /// row itself is never rewritten — only the profile's map.
    static func setSourceEnabled(_ enabled: Bool, id: String, profile: ViewingProfile, context: ModelContext) {
        var settings = profile.settings
        settings.sourceEnabled[id] = enabled
        profile.settings = settings
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    /// Set one playlist's switch for a profile.
    static func setPlaylistEnabled(_ enabled: Bool, for playlist: UserPlaylist, profile: ViewingProfile, context: ModelContext) {
        setSourceEnabled(enabled, id: playlist.slug, profile: profile, context: context)
    }

    /// Set every playlist's switch for a profile at once (All on/off).
    static func setAllPlaylistsEnabled(_ enabled: Bool, playlists: [UserPlaylist], profile: ViewingProfile, context: ModelContext) {
        var settings = profile.settings
        for playlist in playlists {
            settings.sourceEnabled[playlist.slug] = enabled
        }
        profile.settings = settings
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }
}
