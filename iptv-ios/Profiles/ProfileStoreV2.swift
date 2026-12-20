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

import CryptoKit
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

/// The active profile's kids restriction, as a value the
/// catalog filters capture AT CONSTRUCTION (Dec 10, 2026).
/// This is the enforcement seam, chosen so no call site can
/// miss it: GuideFilterV2 and FilmLoadFilterV2 default this
/// field to current(), so Guide, search, On Demand, rails'
/// library match, related films and preloads all enforce
/// approved-only without any of them remembering to. A kids
/// profile with nothing approved sees nothing - empty is
/// safe, leaky is not. Cache keys and signatures carry it,
/// so a standard profile's cached scan can never serve a
/// kids one.
nonisolated struct KidsRestrictionV2: Equatable, Sendable {
    var isKids: Bool = false
    var approvedFilmKeys: Set<String> = []
    var approvedChannelKeys: Set<String> = []
    var hiddenFilmKeys: Set<String> = []
    var movieCeiling: String = ""
    var tvCeiling: String = ""

    func allowsFilm(_ key: String) -> Bool {
        !isKids || (!hiddenFilmKeys.contains(key)
            && approvedFilmKeys.contains(key))
    }
    /// The whole PRD #6 sentence: hidden beats the
    /// ceiling, approval admits unrated and above-
    /// ceiling, unrated is otherwise out. A show hide
    /// (the showKey in the hidden set) hides its
    /// episodes; episodes carry the show's stamped
    /// certification, so the show's rating governs.
    func allowsFilm(
        _ key: String, showKey: String, kind: String,
        certification: String
    ) -> Bool {
        guard isKids else { return true }
        if hiddenFilmKeys.contains(key)
            || (!showKey.isEmpty && hiddenFilmKeys.contains(showKey)) {
            return false
        }
        if approvedFilmKeys.contains(key) { return true }
        return RatingCeilingV2.admits(
            kind: kind, certification: certification,
            movieCeiling: movieCeiling, tvCeiling: tvCeiling)
    }
    /// Per-title approval, grouped or not (Eric, Dec 10,
    /// 2026: "nah we don't need show level approval").
    /// A showKey never approves anything: a kids profile
    /// sees a show only through episodes a parent approved
    /// one by one, and the episode list shows only those.
    func allowsFilm(_ key: String, showKey: String) -> Bool {
        if isKids, !showKey.isEmpty, hiddenFilmKeys.contains(showKey) {
            return false
        }
        return allowsFilm(key)
    }
    func allowsChannel(_ key: String) -> Bool {
        !isKids || approvedChannelKeys.contains(key)
    }
    var signature: String {
        isKids
            ? "kids|\(approvedFilmKeys.sorted().joined(separator: ","))|\(approvedChannelKeys.sorted().joined(separator: ","))|h:\(hiddenFilmKeys.sorted().joined(separator: ","))|c:\(movieCeiling)/\(tvCeiling)"
            : "standard"
    }

    /// The restriction a profile's OWN settings row
    /// carries - no defaults in between (Dec 11, 2026,
    /// the kids-fence fix). Paige's row said "0 channels,
    /// 2 titles approved" in the parent's menu while her
    /// On Demand showed everything: the data was right,
    /// and the surfaces were reading a defaults snapshot
    /// captured under the previous profile. Every catalog
    /// filter now takes its restriction from the active
    /// profile's row, through here.
    static func from(settings: ProfileSettings) -> KidsRestrictionV2 {
        guard settings.kind == .kids else { return KidsRestrictionV2() }
        return KidsRestrictionV2(
            isKids: true,
            approvedFilmKeys: Set(settings.approvedFilmKeys),
            approvedChannelKeys: Set(settings.approvedChannelKeys),
            hiddenFilmKeys: Set(settings.hiddenFilmKeys),
            movieCeiling: settings.movieCeiling,
            tvCeiling: settings.tvCeiling)
    }

    /// The active profile's restriction, from its row:
    /// the id is read from defaults directly (always
    /// current), the restriction from the row it names.
    static func active(profiles: [ViewingProfileV2]) -> KidsRestrictionV2 {
        guard let active = ProfileStoreV2.activeProfile(profiles: profiles)
        else { return current() }
        return from(settings: active.settings)
    }

    static func current(defaults: UserDefaults = .standard) -> KidsRestrictionV2 {
        guard defaults.string(forKey: AppSettingsKey.activeProfileKind)
            == ProfileKindV2.kids.rawValue else { return KidsRestrictionV2() }
        func keys(_ key: String) -> Set<String> {
            guard let data = defaults.string(forKey: key)?.data(using: .utf8),
                  let list = try? JSONDecoder().decode([String].self, from: data)
            else { return [] }
            return Set(list)
        }
        return KidsRestrictionV2(
            isKids: true,
            approvedFilmKeys: keys(AppSettingsKey.kidsApprovedFilms),
            approvedChannelKeys: keys(AppSettingsKey.kidsApprovedChannels),
            hiddenFilmKeys: keys(AppSettingsKey.kidsHiddenFilms),
            movieCeiling: defaults.string(forKey: AppSettingsKey.kidsMovieCeiling) ?? "",
            tvCeiling: defaults.string(forKey: AppSettingsKey.kidsTVCeiling) ?? "")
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
    /// Parent-approved content for a kids profile (Dec 10,
    /// 2026, Eric: "a way to have approved on demand
    /// content as well, similar to how we have favorites in
    /// Live Channels"): film keys and channel keys a parent
    /// approved from a standard profile. In the settings
    /// JSON, so approvals sync with the profile whole and
    /// un-approving is just the key leaving the list (no
    /// tombstone needed for a whole-row sync; two devices
    /// editing approvals at once is last-writer-wins, the
    /// settings rule). Film keys are title identity today;
    /// when series grouping lands, a show approval becomes
    /// its showKey and episodes resolve through it.
    var approvedFilmKeys: [String] = []
    var approvedChannelKeys: [String] = []
    /// Optional 4-digit access PIN for THIS profile
    /// (Eric, Dec 10, 2026), distinct from the parent
    /// PIN: "salt|sha256", never the PIN. In the settings
    /// JSON on purpose, so the lock syncs - a profile
    /// locked on the phone is locked on the TV. The
    /// parent PIN stays per device in the Keychain and is
    /// the master that can unlock or reset this one.
    var accessPinRecord: String = ""
    /// The single parent profile of a kids profile
    /// (Eric, Dec 10, 2026 21:36-21:37: "when you create
    /// a kids profile you should select the parent profile
    /// first"; "a single parent per kid"). A standard
    /// profile's id, in the settings JSON so it syncs with
    /// the kid whole. "" on standard profiles, and on kids
    /// created before parents existed - those resolve to
    /// the oldest standard profile, said out loud in the
    /// UI until a parent confirms or changes it
    /// (KidsParentV2). Rules live in KidsApprovalV2.swift.
    var parentProfileId: String = ""
    var isPinLocked: Bool { !accessPinRecord.isEmpty }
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
    /// Hide adult content in Recently Watched (Dec 19,
    /// 2026, Eric: "it should never end up in recently
    /// watched at all"): while on, the history write
    /// paths refuse adult rows entirely - nothing is
    /// recorded, so nothing can resurface when the
    /// switch is later turned off. Default ON, unlike
    /// adultVisible: Recently Watched surfaces on shared
    /// screens, and a household that wants adult titles
    /// recorded can turn it off per profile. Kids are
    /// fenced regardless; this switch never weakens
    /// that (it only ever removes recordings).
    var hideAdultInRecentlyWatched: Bool = true
    var hideUnplayable: Bool = true
    var hideWebmOnly: Bool = false
    var localOnly: Bool = false
    var showTmdbDetails: Bool = true
    var showWhereToWatch: Bool = true
    var showTrending: Bool = true
    var showSuggestions: Bool = true
    /// Rail switches per profile (Dec 10, 2026 late):
    /// every On Demand rail on/off and the hidden-rail
    /// sets lived as device-global toggles, so one
    /// person turning Trending off turned it off for
    /// everyone, kids included. In the settings JSON
    /// they sync per profile under the profile record
    /// merge, and the global toggle sync no longer
    /// carries them. Trending and suggestions were
    /// already here; these are the rest.
    var showFeatured: Bool = true
    var showCuratedRails: Bool = true
    var showGenreRails: Bool = true
    var showDecadeRails: Bool = true
    var showContinueWatching: Bool = true
    var showImportedVideos: Bool = true
    var showNewlyAdded: Bool = true
    var showHighestRated: Bool = true
    var hiddenGenreRails: String = ""
    var hiddenCuratedRails: String = ""
    var hiddenDecadeRails: String = ""
    var moviesOrTV: String = "movies"
    var defaultGuideCountry: String = ""
    var defaultGuideCategory: String = ""
    /// Per-kid, off by default (Eric, Dec 11, 2026:
    /// a PIN to leave the kids profile "feels a little
    /// unnecessary though we can have it as an option",
    /// "at the discretion of the parent"). Off with no
    /// PIN on the adult profile means a kid can switch
    /// to that adult - the parent screen says so.
    var requirePinToSwitchProfiles: Bool = false
    /// Rating ceilings (PRD #6): "" = off. US
    /// certification strings; see RatingCeilingV2.
    var movieCeiling: String = ""
    var tvCeiling: String = ""
    /// Explicit per-kid hides, film keys and show keys.
    /// One state per title: hiding removes an approval,
    /// approving removes a hide (latest action wins).
    var hiddenFilmKeys: [String] = []
    /// Imported group switches: group key -> on.
    /// Absent reads ImportedEnablementV2.
    var importedGroupEnabled: [String: Bool] = [:]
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
        approvedFilmKeys = try c.decodeIfPresent([String].self, forKey: .approvedFilmKeys) ?? []
        approvedChannelKeys = try c.decodeIfPresent([String].self, forKey: .approvedChannelKeys) ?? []
        accessPinRecord = try c.decodeIfPresent(String.self, forKey: .accessPinRecord) ?? ""
        parentProfileId = try c.decodeIfPresent(String.self, forKey: .parentProfileId) ?? ""
        sourceEnabled = try c.decodeIfPresent([String: Bool].self, forKey: .sourceEnabled) ?? d.sourceEnabled
        hiddenCategories = try c.decodeIfPresent([String: [String]].self, forKey: .hiddenCategories) ?? d.hiddenCategories
        favoritesOnly = try c.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? d.favoritesOnly
        onlyGuideData = try c.decodeIfPresent(Bool.self, forKey: .onlyGuideData) ?? d.onlyGuideData
        adultVisible = try c.decodeIfPresent(Bool.self, forKey: .adultVisible) ?? d.adultVisible
        hideAdultInRecentlyWatched = try c.decodeIfPresent(Bool.self, forKey: .hideAdultInRecentlyWatched) ?? d.hideAdultInRecentlyWatched
        hideUnplayable = try c.decodeIfPresent(Bool.self, forKey: .hideUnplayable) ?? d.hideUnplayable
        hideWebmOnly = try c.decodeIfPresent(Bool.self, forKey: .hideWebmOnly) ?? d.hideWebmOnly
        localOnly = try c.decodeIfPresent(Bool.self, forKey: .localOnly) ?? d.localOnly
        showTmdbDetails = try c.decodeIfPresent(Bool.self, forKey: .showTmdbDetails) ?? d.showTmdbDetails
        showWhereToWatch = try c.decodeIfPresent(Bool.self, forKey: .showWhereToWatch) ?? d.showWhereToWatch
        showTrending = try c.decodeIfPresent(Bool.self, forKey: .showTrending) ?? d.showTrending
        showSuggestions = try c.decodeIfPresent(Bool.self, forKey: .showSuggestions) ?? d.showSuggestions
        // A profile written before rail switches moved in
        // seeds them from this device's current global
        // choices, once - factory defaults here would
        // silently turn every rail back on at first apply.
        // Every existing profile starts from what the
        // household had, then diverges on its own.
        let device = UserDefaults.standard
        func deviceBool(_ key: String) -> Bool {
            device.object(forKey: key) as? Bool ?? true
        }
        showFeatured = try c.decodeIfPresent(Bool.self, forKey: .showFeatured) ?? deviceBool(AppSettingsKey.showFeatured)
        showCuratedRails = try c.decodeIfPresent(Bool.self, forKey: .showCuratedRails) ?? deviceBool(AppSettingsKey.showCuratedRails)
        showGenreRails = try c.decodeIfPresent(Bool.self, forKey: .showGenreRails) ?? deviceBool(AppSettingsKey.showGenreRails)
        showDecadeRails = try c.decodeIfPresent(Bool.self, forKey: .showDecadeRails) ?? deviceBool(AppSettingsKey.showDecadeRails)
        showContinueWatching = try c.decodeIfPresent(Bool.self, forKey: .showContinueWatching) ?? deviceBool(AppSettingsKey.showContinueWatching)
        showImportedVideos = try c.decodeIfPresent(Bool.self, forKey: .showImportedVideos) ?? deviceBool(AppSettingsKey.showImportedVideos)
        showNewlyAdded = try c.decodeIfPresent(Bool.self, forKey: .showNewlyAdded) ?? deviceBool(AppSettingsKey.showNewlyAdded)
        showHighestRated = try c.decodeIfPresent(Bool.self, forKey: .showHighestRated) ?? deviceBool(AppSettingsKey.showHighestRated)
        hiddenGenreRails = try c.decodeIfPresent(String.self, forKey: .hiddenGenreRails) ?? device.string(forKey: AppSettingsKey.hiddenGenreRails) ?? ""
        hiddenCuratedRails = try c.decodeIfPresent(String.self, forKey: .hiddenCuratedRails) ?? device.string(forKey: AppSettingsKey.hiddenCuratedRails) ?? ""
        hiddenDecadeRails = try c.decodeIfPresent(String.self, forKey: .hiddenDecadeRails) ?? device.string(forKey: AppSettingsKey.hiddenDecadeRails) ?? ""
        moviesOrTV = try c.decodeIfPresent(String.self, forKey: .moviesOrTV) ?? d.moviesOrTV
        defaultGuideCountry = try c.decodeIfPresent(String.self, forKey: .defaultGuideCountry) ?? d.defaultGuideCountry
        defaultGuideCategory = try c.decodeIfPresent(String.self, forKey: .defaultGuideCategory) ?? d.defaultGuideCategory
        requirePinToSwitchProfiles = try c.decodeIfPresent(Bool.self, forKey: .requirePinToSwitchProfiles) ?? false
        movieCeiling = try c.decodeIfPresent(String.self, forKey: .movieCeiling) ?? ""
        tvCeiling = try c.decodeIfPresent(String.self, forKey: .tvCeiling) ?? ""
        hiddenFilmKeys = try c.decodeIfPresent([String].self, forKey: .hiddenFilmKeys) ?? []
        importedGroupEnabled = try c.decodeIfPresent([String: Bool].self, forKey: .importedGroupEnabled) ?? [:]
    }

    enum CodingKeys: String, CodingKey {
        case kindRaw, approvedFilmKeys, approvedChannelKeys, accessPinRecord, parentProfileId
        case sourceEnabled, hiddenCategories, favoritesOnly
        case onlyGuideData, adultVisible, hideUnplayable, hideWebmOnly
        case hideAdultInRecentlyWatched
        case localOnly, showTmdbDetails, showWhereToWatch, showTrending
        case showSuggestions, moviesOrTV, defaultGuideCountry
        case defaultGuideCategory
        case showFeatured, showCuratedRails, showGenreRails, showDecadeRails, showContinueWatching, showImportedVideos, showNewlyAdded, showHighestRated
        case hiddenGenreRails, hiddenCuratedRails, hiddenDecadeRails
        case requirePinToSwitchProfiles, movieCeiling, tvCeiling, hiddenFilmKeys, importedGroupEnabled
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

    /// The id of the Default THIS device seeded, if it
    /// ever did (Dec 11, 2026 fresh-install profiles).
    /// Provenance for SeededDefaultV2: an untouched
    /// seed retires when synced profiles arrive, but a
    /// Default the household already knows must not, and
    /// the row itself cannot tell the two apart.
    static let seededDefaultIdKey = "sync.seededDefaultProfileId.v2"
    static var seededDefaultProfileId: String? {
        get { UserDefaults.standard.string(forKey: seededDefaultIdKey) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: seededDefaultIdKey)
            } else {
                UserDefaults.standard.removeObject(forKey: seededDefaultIdKey)
            }
        }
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
            seededDefaultProfileId = profile.id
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
                // Kind and approvals must be true even on
                // the re-choose-yourself path.
                apply(current.settings)
                FavoritesProfileV2.landOnFavorites(
                    profileId: newProfile.id, context: context)
                try? context.save()
                NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
                return
            }
        }
        activeProfileId = newProfile.id
        apply(newProfile.settings)
        FavoritesProfileV2.landOnFavorites(
            profileId: newProfile.id, context: context)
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
        // Never orphan a kid (Dec 10, 2026): a parent
        // with kids cannot be deleted until each kid is
        // reassigned in their Approved content screen.
        // The Settings screens say so and disable Delete;
        // this is the backstop.
        guard KidsParentV2.kids(of: profile, in: profiles).isEmpty
        else { return false }
        let wasActive = activeProfile(profiles: profiles)?.id == profile.id
        // Tombstone it (ProfileTombstonesV2): without this
        // the union push resurrected every deleted profile
        // from the other device.
        var tombstones = UserDefaults.standard.dictionary(
            forKey: ProfileTombstonesV2.localKey) as? [String: Double] ?? [:]
        tombstones[profile.id] = Date().timeIntervalSince1970
        UserDefaults.standard.set(tombstones, forKey: ProfileTombstonesV2.localKey)
        WatchHistoryV2.deleteHistory(profileId: profile.id, context: context)
        FavoritesProfileV2.deleteFavorites(profileId: profile.id, context: context)
        context.delete(profile)
        try? context.save()
        let remaining = profiles.filter { $0.id != profile.id }
        if wasActive, let next = remaining.sorted(by: { $0.createdAt < $1.createdAt }).first {
            activeProfileId = next.id
            apply(next.settings)
        }
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        // Eric, Dec 10 2026 20:53: "whenever you delete a
        // profile it should bring you back to the Log In
        // screen" - any profile, both platforms (iOS gate
        // already listens; TV root listens now). The last
        // profile cannot be deleted (guard above), so the
        // gate always has a card; approvals/settings go
        // with the row, tombstone stops resurrection.
        NotificationCenter.default.post(
            name: .iptvSwitchProfileRequested, object: nil)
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
            approvedFilmKeys: profile?.settings.approvedFilmKeys ?? [],
            approvedChannelKeys: profile?.settings.approvedChannelKeys ?? [],
            accessPinRecord: profile?.settings.accessPinRecord ?? "",
            parentProfileId: profile?.settings.parentProfileId ?? "",
            sourceEnabled: profile?.settings.sourceEnabled ?? [:],
            hiddenCategories: profile?.settings.hiddenCategories ?? [:],
            favoritesOnly: bool(AppSettingsKey.favoritesOnly, fallback: false),
            onlyGuideData: bool(AppSettingsKey.onlyGuideData, fallback: false),
            adultVisible: bool(AppSettingsKey.adultVisible, fallback: false),
            hideAdultInRecentlyWatched: bool(AppSettingsKey.hideAdultInRecentlyWatched, fallback: true),
            hideUnplayable: bool(AppSettingsKey.hideUnplayable, fallback: true),
            hideWebmOnly: bool(AppSettingsKey.hideWebmOnly, fallback: false),
            localOnly: bool(AppSettingsKey.localOnly, fallback: false),
            showTmdbDetails: bool(AppSettingsKey.showTmdbDetails, fallback: true),
            showWhereToWatch: bool(AppSettingsKey.showWhereToWatch, fallback: true),
            showTrending: bool(AppSettingsKey.showTrending, fallback: true),
            showSuggestions: bool(AppSettingsKey.showSuggestions, fallback: true),
            showFeatured: bool(AppSettingsKey.showFeatured, fallback: true),
            showCuratedRails: bool(AppSettingsKey.showCuratedRails, fallback: true),
            showGenreRails: bool(AppSettingsKey.showGenreRails, fallback: true),
            showDecadeRails: bool(AppSettingsKey.showDecadeRails, fallback: true),
            showContinueWatching: bool(AppSettingsKey.showContinueWatching, fallback: true),
            showImportedVideos: bool(AppSettingsKey.showImportedVideos, fallback: true),
            showNewlyAdded: bool(AppSettingsKey.showNewlyAdded, fallback: true),
            showHighestRated: bool(AppSettingsKey.showHighestRated, fallback: true),
            hiddenGenreRails: defaults.string(forKey: AppSettingsKey.hiddenGenreRails) ?? "",
            hiddenCuratedRails: defaults.string(forKey: AppSettingsKey.hiddenCuratedRails) ?? "",
            hiddenDecadeRails: defaults.string(forKey: AppSettingsKey.hiddenDecadeRails) ?? "",
            moviesOrTV: defaults.string(forKey: AppSettingsKey.moviesOrTV) ?? "movies",
            defaultGuideCountry: defaults.string(forKey: AppSettingsKey.defaultGuideCountry) ?? "",
            defaultGuideCategory: defaults.string(forKey: AppSettingsKey.defaultGuideCategory) ?? ""
        )
        snapshot.requirePinToSwitchProfiles = profile?.settings.requirePinToSwitchProfiles ?? false
        snapshot.movieCeiling = profile?.settings.movieCeiling ?? ""
        snapshot.tvCeiling = profile?.settings.tvCeiling ?? ""
        snapshot.hiddenFilmKeys = profile?.settings.hiddenFilmKeys ?? []
        snapshot.importedGroupEnabled = profile?.settings.importedGroupEnabled ?? [:]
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
        // Source enablement and filters copy the screen;
        // approvals and locks never do. Kids starts
        // approved-only and empty.
        settings.approvedFilmKeys = []
        settings.approvedChannelKeys = []
        settings.accessPinRecord = ""
        settings.parentProfileId = ""
        settings.requirePinToSwitchProfiles = false
        settings.movieCeiling = ""; settings.tvCeiling = ""
        settings.hiddenFilmKeys = []
        if kind == .kids { settings.importedGroupEnabled = [:] }
        if kind == .kids {
            settings.adultVisible = false
            // Kids start calm: TMDB-driven rails (which can
            // name titles nobody approved) and imported
            // videos off; Continue Watching and the library
            // rails, which only ever hold approved titles,
            // stay. A parent can turn any of it back on.
            settings.showFeatured = false
            settings.showTrending = false
            settings.showCuratedRails = false
            settings.showSuggestions = false
            settings.showHighestRated = false
            settings.showImportedVideos = false
        }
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
        func store(_ keys: [String], _ key: String) {
            let json = (try? JSONEncoder().encode(keys))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            defaults.set(json, forKey: key)
        }
        store(settings.approvedFilmKeys, AppSettingsKey.kidsApprovedFilms)
        store(settings.approvedChannelKeys, AppSettingsKey.kidsApprovedChannels)
        store(settings.hiddenFilmKeys, AppSettingsKey.kidsHiddenFilms)
        defaults.set(settings.movieCeiling, forKey: AppSettingsKey.kidsMovieCeiling)
        defaults.set(settings.tvCeiling, forKey: AppSettingsKey.kidsTVCeiling)
        defaults.set(settings.requirePinToSwitchProfiles,
                     forKey: AppSettingsKey.kidsRequirePinToSwitch)
        defaults.set(
            ProfileKindV2.effectiveAdultVisible(
                setting: settings.adultVisible, kindRaw: settings.kindRaw),
            forKey: AppSettingsKey.adultVisible)
        defaults.set(settings.hideAdultInRecentlyWatched,
                     forKey: AppSettingsKey.hideAdultInRecentlyWatched)
        defaults.set(settings.hideUnplayable, forKey: AppSettingsKey.hideUnplayable)
        defaults.set(settings.hideWebmOnly, forKey: AppSettingsKey.hideWebmOnly)
        defaults.set(settings.localOnly, forKey: AppSettingsKey.localOnly)
        defaults.set(settings.showTmdbDetails, forKey: AppSettingsKey.showTmdbDetails)
        defaults.set(settings.showWhereToWatch, forKey: AppSettingsKey.showWhereToWatch)
        defaults.set(settings.showTrending, forKey: AppSettingsKey.showTrending)
        defaults.set(settings.showSuggestions, forKey: AppSettingsKey.showSuggestions)
        defaults.set(settings.showFeatured, forKey: AppSettingsKey.showFeatured)
        defaults.set(settings.showCuratedRails, forKey: AppSettingsKey.showCuratedRails)
        defaults.set(settings.showGenreRails, forKey: AppSettingsKey.showGenreRails)
        defaults.set(settings.showDecadeRails, forKey: AppSettingsKey.showDecadeRails)
        defaults.set(settings.showContinueWatching, forKey: AppSettingsKey.showContinueWatching)
        defaults.set(settings.showImportedVideos, forKey: AppSettingsKey.showImportedVideos)
        defaults.set(settings.showNewlyAdded, forKey: AppSettingsKey.showNewlyAdded)
        defaults.set(settings.showHighestRated, forKey: AppSettingsKey.showHighestRated)
        defaults.set(settings.hiddenGenreRails, forKey: AppSettingsKey.hiddenGenreRails)
        defaults.set(settings.hiddenCuratedRails, forKey: AppSettingsKey.hiddenCuratedRails)
        defaults.set(settings.hiddenDecadeRails, forKey: AppSettingsKey.hiddenDecadeRails)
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
        SourceEnablementV2.isEnabled(
            explicit: profile?.settings.sourceEnabled[source.id],
            rowEnabled: source.isEnabled,
            addedByProfileId: source.addedByProfileId,
            profileId: profile?.id)
    }

    /// A new STANDARD profile copies the screen, switches
    /// included - explicitly, row by row (Dec 11, 2026).
    /// Copying only the map no longer copies the screen:
    /// a source the creator added and never toggled has
    /// no map entry, and under SourceEnablementV2 it is
    /// the creator's alone until somebody switches it.
    /// Stamping the creator's effective switches keeps
    /// "sources copy the profile on screen" true for a
    /// standard profile made on purpose. Kids never get
    /// this: a kid starts empty, and approving content is
    /// what switches a source on for them.
    @MainActor
    static func copyingSourceSwitches(
        _ settings: ProfileSettings, from source: ViewingProfileV2?,
        context: ModelContext
    ) -> ProfileSettings {
        guard let source else { return settings }
        var out = settings
        for playlist in (try? context.fetch(FetchDescriptor<PlaylistV2>())) ?? [] {
            out.sourceEnabled[playlist.slug] =
                isPlaylistEnabled(playlist, profile: source)
        }
        for row in (try? context.fetch(FetchDescriptor<OnDemandSourceV2>())) ?? [] {
            out.sourceEnabled[row.id] = isSourceEnabled(row, profile: source)
        }
        return out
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

/// The parent PIN (Dec 10, 2026, Eric: "a kids profile
/// would likely have it's settings locked behind a pin").
/// Four or more digits, stored only as a salted SHA-256 in
/// the Keychain, per device, never logged, never synced.
/// It gates leaving a kids profile and the kids settings
/// surfaces; wrong entries just fail (no lockout empire
/// for a household lock - the content is approved-only
/// either way). Forgotten: from a standard profile on
/// another device the kids profile can be deleted, or the
/// PIN record cleared by reinstalling; device-auth reset
/// is the named follow-up in docs/REBUILD.md.
enum ParentPinV2 {
    static var isSet: Bool { KeychainHelper.parentPinRecord != nil }

    nonisolated static func isValidShape(_ pin: String) -> Bool {
        pin.count >= 4 && pin.allSatisfy(\.isNumber)
    }

    static func set(_ pin: String) {
        guard isValidShape(pin) else { return }
        let salt = UUID().uuidString
        KeychainHelper.parentPinRecord = "\(salt)|\(hash(pin: pin, salt: salt))"
    }

    static func verify(_ pin: String) -> Bool {
        guard let record = KeychainHelper.parentPinRecord else { return true }
        let parts = record.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return false }
        return hash(pin: pin, salt: parts[0]) == parts[1]
    }

    nonisolated static func hash(pin: String, salt: String) -> String {
        SHA256.hash(data: Data("\(salt)|\(pin)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// The preload budget, pure (tested): local favourites
/// work is always absorbed; network gets up to 8 seconds
/// of the loading window; after that Eric lands and the
/// rest finishes behind Loading... rows. Fast work means
/// no hold at all.
nonisolated enum PreloadBudgetV2 {
    /// Eric's window (Dec 10, 2026 23:02): 10 seconds
    /// after a profile is picked, spent on real work -
    /// see ProfilePreloadV2 for the audit that found it
    /// landing in milliseconds and the sequence that
    /// uses it now.
    static let windowSeconds: Double = 10
    /// The core's longer leash: favorites, categories,
    /// real guide rows and their guide data may hold the
    /// screen this long, and not a second longer.
    /// Nice-to-haves never extend anything.
    static let coreSeconds: Double = 15
    /// A nice-to-have step starts only inside this.
    static let extraCutoffSeconds: Double = 7
    static let networkSeconds: Double = windowSeconds
    static func shouldHold(
        elapsed: Double, localDone: Bool, networkDone: Bool
    ) -> Bool {
        if !localDone { return true }
        if networkDone { return false }
        return elapsed < networkSeconds
    }
    static func statusLine(
        favoritesReady: Int, kids: Bool, guideLoading: Bool
    ) -> String {
        let subject = kids
            ? (favoritesReady == 1 ? "approved channel" : "approved channels")
            : (favoritesReady == 1 ? "favorite" : "favorites")
        if favoritesReady == 0 {
            return guideLoading ? "Loading the guide…" : "Ready"
        }
        let ready = "\(favoritesReady) \(subject) ready"
        return guideLoading ? ready + " · guide loading…" : ready
    }

    /// The hard budget (Dec 10, 2026 21:44, Eric stuck
    /// on "1 favorite, loading guide" on the real TV).
    /// Root cause of the hang: the gate polled the budget
    /// by racing the fetch in a task group - one child
    /// awaiting the fetch task's value, one sleeping a
    /// beat - and a task group CANNOT return while a
    /// child is still running, and awaiting an
    /// unstructured task's value does not respond to the
    /// group's cancellation. So the first budget check
    /// blocked until the whole owed-guide fetch finished:
    /// whole XMLTV downloads, on a TV, however long the
    /// panel took. The 8 seconds never got a second look.
    /// This wait never awaits the work at all: it sleeps
    /// in slices and reads a flag the work sets when it
    /// happens to finish. Nothing the network, the runner
    /// or a panel does can extend it.
    @MainActor
    static func landWithin(
        seconds: Double, completion: PreloadCompletionV2,
        coreSeconds: Double? = nil,
        clock: PreloadWaitClockV2? = nil
    ) async {
        // Nil is the live clock, resolved here on the main
        // actor: a default argument is a nonisolated context
        // even on a @MainActor function (CI, Dec 11, 2026).
        let clock = clock ?? .live
        let started = clock.now()
        let deadline = started.addingTimeInterval(max(0, seconds))
        // The core's leash (Dec 10, 2026 23:04, Eric:
        // "make sure there is at least something
        // usable"): past the window, only a core still
        // owed holds the screen, and only to its own
        // hard cap. Start now ends it at once. Still
        // slices and flags - nothing here awaits work.
        let coreDeadline = started.addingTimeInterval(
            max(seconds, coreSeconds ?? seconds))
        while !completion.isDone, !completion.skipped {
            let now = clock.now()
            if now >= coreDeadline { break }
            if now >= deadline, completion.coreDone { break }
            await clock.sleep(0.1)
        }
    }
}

/// The budget wait's clock and sleep, as a seam (Dec 11,
/// 2026, CI three rounds running: a 0.3s budget took
/// 2.73s, then 17.18s, then 14.38s of wall clock under
/// 783 parallel @MainActor suites, and every fix was a
/// bigger allowance - a bound that measures the CI
/// scheduler, not the budget). Production is the live
/// clock and the same 100ms Task.sleep, unchanged; tests
/// hand in a fake whose sleep advances its own time, so
/// the cap, the core leash and Start now are proved by
/// exact slice counts. A wait that ignored the cap or
/// sat out the work fails by hundreds of slices, on any
/// scheduler, in no time at all.
@MainActor
final class PreloadWaitClockV2 {
    private let readNow: () -> Date
    private let doSleep: (TimeInterval) async -> Void

    init(now: @escaping () -> Date,
         sleep: @escaping (TimeInterval) async -> Void) {
        self.readNow = now
        self.doSleep = sleep
    }

    static var live: PreloadWaitClockV2 {
        PreloadWaitClockV2(
            now: { Date() },
            sleep: { seconds in
                try? await Task.sleep(
                    nanoseconds: UInt64(seconds * 1_000_000_000))
            })
    }

    func now() -> Date { readNow() }
    func sleep(_ seconds: TimeInterval) async { await doSleep(seconds) }
}

/// "The background work finished", as a flag - the only
/// thing the budget wait ever reads (see landWithin).
@MainActor
final class PreloadCompletionV2 {
    var isDone = false
    /// Favorites, categories, guide rows and guide data
    /// are in hand (ProfilePreloadV2).
    var coreDone = false
    /// Eric pressed Start now.
    var skipped = false
    init() {}
}

/// PIN gate logic, pure: only leaving kids for standard
/// is gated, only when a PIN exists on this device.
enum TvPinGateV2 {
    static func needsPin(
        fromKind: ProfileKindV2, toKind: ProfileKindV2, pinSet: Bool
    ) -> Bool {
        pinSet && fromKind == .kids && toKind != .kids
    }
}


/// Per-profile access PINs and the gate hierarchy, pure
/// (Eric, Dec 10, 2026). Rules, stated once:
/// - Leaving kids for a standard profile, or adding a
///   profile while kids is active, needs the parent PIN
///   when this device has one. The parent PIN also
///   unlocks the target - one entry, not two.
/// - Otherwise a locked profile asks its own 4-digit PIN,
///   and the parent PIN is accepted too (the master, and
///   the forgotten-PIN path).
/// - Cold launch and every switch ask; warm resume keeps
///   the session, as the gate always has (a timeout is a
///   later call, not a silent surprise).
/// - Three wrong tries pause entry for 30 seconds. No
///   lockout empire.
nonisolated enum ProfilePinV2 {
    static func isValidShape(_ pin: String) -> Bool {
        pin.count == 4 && pin.allSatisfy(\.isNumber)
    }
    static func record(pin: String, salt: String = UUID().uuidString) -> String {
        guard isValidShape(pin) else { return "" }
        return "\(salt)|\(ParentPinV2.hash(pin: pin, salt: salt))"
    }
    static func verify(pin: String, record: String) -> Bool {
        let parts = record.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return false }
        return ParentPinV2.hash(pin: pin, salt: parts[0]) == parts[1]
    }

    enum Requirement: Equatable, Sendable {
        case none, parent, profileOrParent
    }

    static func requirement(
        fromKind: ProfileKindV2, toKind: ProfileKindV2,
        targetLocked: Bool, parentPinSet: Bool,
        requirePinToSwitch: Bool = false
    ) -> Requirement {
        // Leaving kids is gated only when that kid's
        // parent opted in (Eric, Dec 11, 2026 - an
        // option, off by default, parent's discretion).
        // A locked target still asks its own PIN either way.
        if requirePinToSwitch, parentPinSet, fromKind == .kids, toKind != .kids { return .parent }
        return targetLocked ? .profileOrParent : .none
    }

    static func addRequirement(
        activeKind: ProfileKindV2, parentPinSet: Bool
    ) -> Requirement {
        parentPinSet && activeKind == .kids ? .parent : .none
    }

    /// Deleting a profile (Dec 10, 2026 late; Eric kept
    /// two PINs, so each does its own job here). A locked
    /// standard profile asks its own PIN, parent PIN
    /// accepted as the master. A kids profile asks the
    /// PARENT PIN, never the kid's own - and with no parent
    /// PIN on this device the screens offer no delete at
    /// all, rather than an ungated one a kid can reach.
    /// An unlocked standard profile keeps the plain
    /// confirmation: no lock exists to ask for.
    static func deleteRequirement(
        kind: ProfileKindV2, targetLocked: Bool, parentPinSet: Bool
    ) -> Requirement {
        if kind == .kids { return parentPinSet ? .parent : .none }
        return targetLocked ? .profileOrParent : .none
    }
    static func deleteOffered(kind: ProfileKindV2, parentPinSet: Bool) -> Bool {
        kind != .kids || parentPinSet
    }
    static func deleteAllows(
        _ requirement: Requirement,
        profilePinMatches: Bool, parentPinMatches: Bool
    ) -> Bool {
        switch requirement {
        case .none: return true
        case .parent: return parentPinMatches
        case .profileOrParent: return profilePinMatches || parentPinMatches
        }
    }
    static func deletePinPrompt(_ requirement: Requirement) -> String {
        requirement == .parent ? "Parent PIN" : "Profile or parent PIN"
    }

    static func pauseSeconds(wrongAttempts: Int) -> Int {
        wrongAttempts >= 3 ? 30 : 0
    }
}

/// One per-title kids approval toggle, both platforms:
/// the key joins or leaves the profile's synced list, and
/// a newly approved channel owes its guide (the last EPG
/// load may have skipped its category).
@MainActor
enum KidsApprovalV2 {
    static func toggle(
        key: String, isFilm: Bool,
        profile: ViewingProfileV2, context: ModelContext
    ) {
        var settings = profile.settings
        if isFilm {
            if settings.approvedFilmKeys.contains(key) {
                settings.approvedFilmKeys = settings.approvedFilmKeys.filter { $0 != key }
            } else {
                let state = KidsTitleStateV2.approving(
                    key, approved: settings.approvedFilmKeys,
                    hidden: settings.hiddenFilmKeys)
                settings.approvedFilmKeys = state.approved
                settings.hiddenFilmKeys = state.hidden
            }
        } else {
            settings.approvedChannelKeys = settings.approvedChannelKeys.contains(key)
                ? settings.approvedChannelKeys.filter { $0 != key }
                : settings.approvedChannelKeys + [key]
        }
        if !isFilm, settings.approvedChannelKeys.contains(key) {
            oweGuide(forChannelKey: key, context: context)
        }
        // Approving switches the source on for this kid
        // (KidsApprovalV2.switchingOnSources); a removal
        // changes no switch.
        let nowApproved = isFilm
            ? settings.approvedFilmKeys.contains(key)
            : settings.approvedChannelKeys.contains(key)
        if nowApproved {
            settings = switchingOnSources(
                settings, keys: [key], isFilm: isFilm, context: context)
        }
        // save() also rewrites the approved-key defaults
        // when this kid is the active profile (parent mode
        // inside a kids session, KidsApprovalV2.swift).
        save(settings, for: profile, context: context)
    }

    /// Hide / unhide one film or show key for one kid.
    /// Latest explicit action wins (KidsTitleStateV2).
    static func toggleHidden(
        key: String, profile: ViewingProfileV2, context: ModelContext
    ) {
        var settings = profile.settings
        if settings.hiddenFilmKeys.contains(key) {
            settings.hiddenFilmKeys = KidsTitleStateV2.unhiding(
                key, hidden: settings.hiddenFilmKeys)
        } else {
            let state = KidsTitleStateV2.hiding(
                key, approved: settings.approvedFilmKeys,
                hidden: settings.hiddenFilmKeys)
            settings.approvedFilmKeys = state.approved
            settings.hiddenFilmKeys = state.hidden
        }
        save(settings, for: profile, context: context)
    }
}

/// Who a source is on for (Dec 11, 2026, Eric: "the
/// parents control on the kid profile are a bit lax ...
/// make sure that turning on a new profile doesn't
/// automatically turn it on for everyone", clarified a
/// minute later: "add a new source yea sorry").
///
/// The laxity was one fallback: a profile with no entry
/// in its source map read the ROW's isEnabled, every add
/// path inserts the row switched on, so a new source was
/// on for every profile that had never touched it -
/// kids included, on every device it synced to. Approved-
/// only kept a kid from SEEING its titles, but the source
/// was in their guide loads, their EPG wants and their
/// Settings, and another adult got a catalog they never
/// asked for.
///
/// The rule, pure and the only place it is decided:
/// - an explicit per-profile switch always wins;
/// - no profile at all reads the row (the no-profiles-yet
///   seam, unchanged);
/// - a legacy row (no adder recorded - everything added
///   before this rule, and the one-time setup copy) reads
///   the row, so nothing a household already watches
///   turns off under them;
/// - a row with an adder is on only for the profile that
///   added it, and only while the row itself is on (a
///   config import can land a source switched off).
/// Kids are never the adder in practice - Settings is
/// behind the parent PIN for them - and approving a
/// title or channel writes the kid's explicit switch, so
/// approved content always shows.
nonisolated enum SourceEnablementV2 {
    static func isEnabled(
        explicit: Bool?, rowEnabled: Bool,
        addedByProfileId: String, profileId: String?
    ) -> Bool {
        if let explicit { return explicit }
        guard let profileId else { return rowEnabled }
        if addedByProfileId.isEmpty { return rowEnabled }
        return addedByProfileId == profileId && rowEnabled
    }

    /// The active profile's id, readable from the actors
    /// that insert sources (samples) without a hop.
    static func currentProfileId() -> String {
        UserDefaults.standard.string(
            forKey: AppSettingsKey.activeProfileId) ?? ""
    }
}

/// The parent-control doors, pure (Dec 11, 2026). The
/// audit behind these, plainly: the parent PIN was
/// optional, and every gate read "only when a PIN
/// exists", so no PIN meant no gates at all; Settings
/// itself was never gated on either platform - a kid
/// could add and remove sources, import or export the
/// config, clear history and flip every rail, with only
/// bits of the Profile section disabled; and the approval
/// door inside a kids session, finding no PIN, offered
/// to CREATE one, so the child holding the remote could
/// set the parent PIN and approve anything.
///
/// The rules now:
/// - a kids profile cannot be created without a parent
///   PIN existing or being set in the same flow;
/// - Settings in a kids profile is behind the parent
///   PIN, whole, both platforms; with no PIN yet (kids
///   made before this rule) it is simply locked - setup
///   never happens inside a kids session, because the
///   person holding it may be the kid;
/// - a standard profile in a household with kids and no
///   PIN is asked to set one before Settings opens, and
///   at the profile gate before entering - the legacy
///   household is closed at the first adult door, and a
///   kid is never locked out of already-approved content
///   while that waits;
/// - the approval door verifies, sets up only outside a
///   kids session, and is locked inside one with no PIN.
/// Wrong tries keep the existing throttle: three, then
/// 30 seconds (ProfilePinV2.pauseSeconds).
nonisolated enum ParentControlsV2 {
    enum Door: Equatable, Sendable {
        /// No lock applies.
        case open
        /// Enter the parent PIN.
        case needsPin
        /// No PIN exists and this side of the door may
        /// create one (a standard profile).
        case needsSetup
        /// No PIN exists and this side may not (a kids
        /// session). A parent sets one from their own
        /// profile.
        case lockedNoPin
    }

    static func settingsDoor(
        activeKind: ProfileKindV2, hasKids: Bool,
        parentPinSet: Bool, unlocked: Bool
    ) -> Door {
        if activeKind == .kids {
            if !parentPinSet { return .lockedNoPin }
            return unlocked ? .open : .needsPin
        }
        return hasKids && !parentPinSet ? .needsSetup : .open
    }

    static func approvalDoor(
        activeKind: ProfileKindV2, parentPinSet: Bool
    ) -> Door {
        if parentPinSet { return .needsPin }
        return activeKind == .kids ? .lockedNoPin : .needsSetup
    }

    /// Creating a kid: a PIN already set, or a valid one
    /// offered in the flow. Never skippable, never after.
    static func kidCreationAllowed(
        parentPinSet: Bool, offeredPin: String
    ) -> Bool {
        parentPinSet || ParentPinV2.isValidShape(offeredPin)
    }

    /// The legacy household at the gate: entering a
    /// standard profile while kids exist and no parent
    /// PIN does asks the adult to set one first. Entering
    /// a kids profile never does - approved content stays
    /// frictionless, and setup is not a kid's door.
    static func adultEntryNeedsPinSetup(
        targetKind: ProfileKindV2, hasKids: Bool, parentPinSet: Bool
    ) -> Bool {
        targetKind != .kids && hasKids && !parentPinSet
    }
}
