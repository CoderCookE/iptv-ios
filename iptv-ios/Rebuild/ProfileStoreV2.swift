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
//     store-independent). Through M9 the snapshot / apply
//     mechanics were v1's model-agnostic ProfileStore
//     functions, called from here rather than duplicated;
//     at M10 those definitions (ProfileSettings itself,
//     the active-id storage, snapshot, apply, and the
//     .iptvProfilesChanged name) MOVE into this file as
//     Profiles.swift is deleted with the v1 layer —
//     byte-identical, only the home changed;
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

/// The visibility settings one profile remembers. Every field has
/// the app's own default, so a profile created from a snapshot
/// always restores exactly what was on screen when it was saved.
/// Decoding tolerates missing keys (a profile written by an older
/// build), because the synthesised decoder reads defaulted
/// properties with decodeIfPresent.
/// What kind of profile this is (Dec 10, 2026, Eric:
/// "what's the status of our children and adult
/// profiles?" - before this, there were no kinds at all:
/// per-profile sources, hidden categories and an
/// adult-categories toggle defaulting off, and nothing
/// stopping anyone flipping it). Kids is a kind; adult
/// stays a setting on a standard profile, because
/// "adult profile" is just a standard one with the toggle
/// on and the sources it wants.
///
/// What Kids ENFORCES today, at the filters every surface
/// shares (Guide, On Demand, search, rails - they all read
/// the same adultVisible clause): adult categories never
/// show, the toggle is locked off, and switching into the
/// profile forces it off whatever was on screen. What it
/// does NOT do yet, plainly: no PIN (a child who can open
/// the profile switcher can leave - the PIN design is in
/// docs/REBUILD.md, Keychain-held, next slice), no age
/// ratings cap (the catalog carries no reliable rating -
/// TMDB votes are not certifications, and inventing a cap
/// from them would be theatre), and watch history /
/// Continue Watching are shared across profiles, so a
/// kids profile can see titles watched elsewhere. Category
/// hiding per profile is the tool for narrowing a kids
/// profile further today.
enum ProfileKindV2: String, Codable, Equatable, Sendable {
    case standard
    case kids

    /// The one enforcement rule: kids never sees adult
    /// categories, whatever the stored toggle says.
    nonisolated static func effectiveAdultVisible(
        setting: Bool, kindRaw: String
    ) -> Bool {
        setting && ProfileKindV2(rawValue: kindRaw) != .kids
    }
}

struct ProfileSettings: Codable, Equatable {
    /// "standard" / "kids" (ProfileKindV2). Inside the
    /// settings JSON on purpose: it syncs with the profile
    /// exactly as the settings do (the KVS payload carries
    /// settingsJSON whole), no schema migration, and an
    /// older build reads the row fine - though an older
    /// build re-saving the profile would drop the key,
    /// which is the honest limit of JSON-carried fields.
    var kindRaw: String = ProfileKindV2.standard.rawValue
    var kind: ProfileKindV2 {
        get { ProfileKindV2(rawValue: kindRaw) ?? .standard }
        set { kindRaw = newValue.rawValue }
    }
    /// Source id (playlist slug, or Archive / API source id) ->
    /// switched on. Absent means "fall back to the source's own
    /// isEnabled" — a profile that never touched a source doesn't
    /// override it.
    var sourceEnabled: [String: Bool] = [:]
    /// Hidden playlist categories (Dec 10, 2026):
    /// slug -> sorted "live|Name" / "vod|Name", hidden
    /// only. See PlaylistCategoriesV2 for semantics.
    /// Defaulted, so an older profile decodes with
    /// nothing hidden.
    var hiddenCategories: [String: [String]] = [:]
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

extension ProfileSettings {
    /// Missing keys mean defaults, field by field. The
    /// synthesised decoder does NOT do this for defaulted
    /// non-optionals - it throws, the settings accessor
    /// catches, and a profile written by an older build
    /// silently becomes factory defaults. That trap was
    /// armed by hiddenCategories and would have fired on
    /// kindRaw; now no added field can reset a profile.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ProfileSettings()
        kindRaw = try c.decodeIfPresent(String.self, forKey: .kindRaw) ?? d.kindRaw
        sourceEnabled = try c.decodeIfPresent([String: Bool].self, forKey: .sourceEnabled) ?? d.sourceEnabled
        hiddenCategories = try c.decodeIfPresent([String: [String]].self, forKey: .hiddenCategories) ?? d.hiddenCategories
        favoritesOnly = try c.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? d.favoritesOnly
        onlyGuideData = try c.decodeIfPresent(Bool.self, forKey: .onlyGuideData) ?? d.onlyGuideData
        adultVisible = try c.decodeIfPresent(Bool.self, forKey: .adultVisible) ?? d.adultVisible
        hideUnplayable = try c.decodeIfPresent(Bool.self, forKey: .hideUnplayable) ?? d.hideUnplayable
        hideWebmOnly = try c.decodeIfPresent(Bool.self, forKey: .hideWebmOnly) ?? d.hideWebmOnly
        localOnly = try c.decodeIfPresent(Bool.self, forKey: .localOnly) ?? d.localOnly
        showTmdbDetails = try c.decodeIfPresent(Bool.self, forKey: .showTmdbDetails) ?? d.showTmdbDetails
        showWhereToWatch = try c.decodeIfPresent(Bool.self, forKey: .showWhereToWatch) ?? d.showWhereToWatch
        showTrending = try c.decodeIfPresent(Bool.self, forKey: .showTrending) ?? d.showTrending
        showSuggestions = try c.decodeIfPresent(Bool.self, forKey: .showSuggestions) ?? d.showSuggestions
        moviesOrTV = try c.decodeIfPresent(String.self, forKey: .moviesOrTV) ?? d.moviesOrTV
        defaultGuideCountry = try c.decodeIfPresent(String.self, forKey: .defaultGuideCountry) ?? d.defaultGuideCountry
        defaultGuideCategory = try c.decodeIfPresent(String.self, forKey: .defaultGuideCategory) ?? d.defaultGuideCategory
    }

    enum CodingKeys: String, CodingKey {
        case kindRaw, sourceEnabled, hiddenCategories, favoritesOnly
        case onlyGuideData, adultVisible, hideUnplayable, hideWebmOnly
        case localOnly, showTmdbDetails, showWhereToWatch, showTrending
        case showSuggestions, moviesOrTV, defaultGuideCountry
        case defaultGuideCategory
    }
}

extension Notification.Name {
    /// Posted when a profile's stored settings change (switch,
    /// add, rename, delete, or a per-source on/off flip) so
    /// ICloudSettingsSync can push the new profile state.
    /// The UserDefaults toggle observer covers toggle flips; this
    /// covers the profile rows themselves, which live in SwiftData.
    static let iptvProfilesChanged = Notification.Name("iptv.profilesChanged")
    /// "Log out" (Dec 10, 2026): any surface can ask for
    /// the Who's-watching gate; the gate owns the state, so
    /// no callback has to be threaded through every tab.
    static let iptvSwitchProfileRequested = Notification.Name("iptv.switchProfileRequested")
}

enum ProfileStoreV2 {

    // MARK: - Active profile

    /// The active profile's id, in UserDefaults — the same
    /// storage v1's ProfileStore uses (one key, one value;
    /// the two stores never hold competing ids because the
    /// id names a row in whichever store is live).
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
        if let current = activeProfile(profiles: profiles) {
            // ALWAYS snapshot the profile being left — and
            // when it is the SAME profile (the picker shows
            // on every cold launch, so re-choosing yourself
            // is the common path), that snapshot is the
            // whole job. The old code skipped the save for
            // a same-id switch and then applied the row's
            // stale settings over UserDefaults: toggles
            // changed since the profile was created were
            // never written into it, and every relaunch
            // reset them (Eric, Dec 10: "the toggle were
            // reset, so it was hiding some of the
            // channels" — his diagnosis, exactly right).
            current.settings = snapshotCurrentSettings(preserving: current)
            if current.id == newProfile.id {
                activeProfileId = newProfile.id
                // The kind key must be true even on the
                // re-choose-yourself path (a kids profile
                // re-picked at launch is still kids).
                UserDefaults.standard.set(
                    current.settings.kindRaw,
                    forKey: AppSettingsKey.activeProfileKind)
                if current.settings.kind == .kids {
                    UserDefaults.standard.set(
                        false, forKey: AppSettingsKey.adultVisible)
                }
                try? context.save()
                NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
                return
            }
        }
        activeProfileId = newProfile.id
        apply(newProfile.settings)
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
            apply(next.settings)
        }
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        return true
    }

    // MARK: - Settings snapshot

    /// The settings on screen right now, as a snapshot. The
    /// toggle reads are v1's model-agnostic snapshot
    /// (ProfileStore.snapshotCurrentSettings in v1, moved
    /// here at M10); the
    /// per-source map comes from the profile being saved:
    /// a snapshot must never wipe the map, because the map
    /// is the only record of which sources that profile
    /// has switched on.
    static func snapshotCurrentSettings(preserving profile: ViewingProfileV2? = nil) -> ProfileSettings {
        let defaults = UserDefaults.standard
        func bool(_ key: String, fallback fallbackValue: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? fallbackValue
        }
        var snapshot = ProfileSettings(
            kindRaw: profile?.settings.kindRaw ?? ProfileKindV2.standard.rawValue,
            sourceEnabled: profile?.settings.sourceEnabled ?? [:],
            hiddenCategories: profile?.settings.hiddenCategories ?? [:],
            favoritesOnly: bool(AppSettingsKey.favoritesOnly, fallback: false),
            onlyGuideData: bool(AppSettingsKey.onlyGuideData, fallback: false),
            adultVisible: bool(AppSettingsKey.adultVisible, fallback: false),
            hideUnplayable: bool(AppSettingsKey.hideUnplayable, fallback: true),
            hideWebmOnly: bool(AppSettingsKey.hideWebmOnly, fallback: false),
            localOnly: bool(AppSettingsKey.localOnly, fallback: false),
            showTmdbDetails: bool(AppSettingsKey.showTmdbDetails, fallback: true),
            showWhereToWatch: bool(AppSettingsKey.showWhereToWatch, fallback: true),
            showTrending: bool(AppSettingsKey.showTrending, fallback: true),
            showSuggestions: bool(AppSettingsKey.showSuggestions, fallback: true),
            moviesOrTV: defaults.string(forKey: AppSettingsKey.moviesOrTV) ?? "movies",
            defaultGuideCountry: defaults.string(forKey: AppSettingsKey.defaultGuideCountry) ?? "",
            defaultGuideCategory: defaults.string(forKey: AppSettingsKey.defaultGuideCategory) ?? ""
        )
        if snapshot.kind == .kids { snapshot.adultVisible = false }
        return snapshot
    }

    /// A new profile's settings: the screen's, with the
    /// kind asked for and kids rules applied from birth.
    static func newProfileSettings(
        kind: ProfileKindV2, preserving profile: ViewingProfileV2?
    ) -> ProfileSettings {
        var settings = snapshotCurrentSettings(preserving: profile)
        settings.kind = kind
        if kind == .kids { settings.adultVisible = false }
        return settings
    }

    /// Write one profile's settings over the settings on
    /// screen. The per-source map is NOT written here —
    /// it lives on the profile and is read through
    /// isSourceEnabled, so switching profiles never
    /// rewrites any playlist row. (v1 ProfileStore.apply,
    /// moved at M10, byte-identical.)
    static func apply(_ settings: ProfileSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.favoritesOnly, forKey: AppSettingsKey.favoritesOnly)
        defaults.set(settings.onlyGuideData, forKey: AppSettingsKey.onlyGuideData)
        defaults.set(settings.kindRaw, forKey: AppSettingsKey.activeProfileKind)
        defaults.set(
            ProfileKindV2.effectiveAdultVisible(
                setting: settings.adultVisible, kindRaw: settings.kindRaw),
            forKey: AppSettingsKey.adultVisible)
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

    /// Write the settings on screen into the active
    /// profile, preserving its source map. Toggles live
    /// in UserDefaults while running; without this they
    /// only entered the profile on a switch AWAY, so the
    /// synced row (and the next cold launch's picker)
    /// carried whatever was true when the profile was
    /// created. The sync push calls this first.
    @MainActor
    static func saveCurrentSettings(context: ModelContext) {
        guard let profiles = try? context.fetch(FetchDescriptor<ViewingProfileV2>()),
              let active = activeProfile(profiles: profiles)
        else { return }
        let snapshot = snapshotCurrentSettings(preserving: active)
        guard active.settings != snapshot else { return }
        active.settings = snapshot
        try? context.save()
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
