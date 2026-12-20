// TVSettingsProfileView.swift
//
// Settings -> Profiles and Settings -> Guide & On Demand
// on the Apple TV. Reorganized Dec 11, 2026 (Eric: the
// TV settings menus are "confusingly organized and hard
// to use"; "the profile settings and the create profile
// stuff is also awkwardly smashed together"; recently
// viewed belongs in Data).
//
// The old Profile screen carried four unrelated jobs on
// one scroll -- switch profile, kids approvals, every
// what-shows filter, and history -- and its Manage
// profiles sub-screen smashed the create form, the
// parent PIN, rename, the profile PIN and delete into
// one list (the create form's own message even rendered
// inside the This profile section, far from the button
// that set it). Now, one job per screen:
//
//   Profiles            who's watching (switch), plus
//                       three doors, nothing else
//   Add profile         the create flow alone, its own
//                       screen, Menu or Cancel backs out
//   This profile        rename, profile PIN, and delete
//                       in its own separated section at
//                       the bottom
//   Kids & parent PIN   approved content per kid and the
//                       parent PIN, together because they
//                       are the same job
//   Guide & On Demand   what the active profile shows:
//                       Guide filters, On Demand filters,
//                       rails, film details, providers
//
// History (Recently Watched / Continue Watching) moved
// to Settings -> Data at Eric's explicit call; the view
// itself still lives in this file, unchanged.
//
// Nothing about what any setting DOES changed in the
// move: same stored keys, same stores, same sync, same
// gates. Switching still routes a lock or the kids
// boundary through the profile gate, adding profiles is
// still locked inside a kids profile, the kids door is
// still parent-PIN-gated, another adult still needs the
// parent-control PIN, delete still asks the right PIN
// before its confirmation, and the adult toggle is
// still disabled in a kids profile. A kids profile
// gains no access it did not have: every screen here was
// reachable before, just buried.
//
// Stacked Lists in one NavigationStack, deliberately not
// a split view: up/down, Select, Menu-back is the shape
// already proven on Eric's TV, and split-view focus
// (which side owns the remote, re-landing when the
// detail changes) cannot be made correct blind. Every
// screen has a focusable row in every state (TVInfoRow
// where a screen is only words).
//
// Semantics are the iPhone's, exactly, because they are
// the same stored keys: toggles are AppStorage over
// AppSettingsKey (a profile switch rewrites them through
// ProfileStoreV2), hidden rails are the same
// HiddenRailSet strings, the country list comes from one
// GuideCatalogService scan held in state, providers are
// SettingsViewLogicV2's groups. No switches for rails
// the TV does not draw.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

// MARK: - Profiles

struct TVSettingsProfileView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]

    @State private var message: String?

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var kidsSubtitle: String {
        if activeProfile?.settings.kind == .kids {
            return "Approved content, behind the parent PIN"
        }
        let kids = profiles.filter { $0.settings.kind == .kids }.count
        let who = kids == 0 ? "No kids profiles yet"
            : "\(kids) kids profile\(kids == 1 ? "" : "s")"
        return who + (ParentPinV2.isSet ? " · Parent PIN set" : " · No parent PIN yet")
    }

    var body: some View {
        List {
            Section("Who's watching") {
                ForEach(profiles) { profile in
                    profileRow(profile)
                }
                if profiles.isEmpty {
                    TVInfoRow(text: "No profiles yet — Add profile below makes the first one.")
                }
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Profiles") {
                TVSettingsSubRow(
                    title: "Add profile",
                    subtitle: activeProfile?.settings.kind == .kids
                        ? "Locked in a kids profile"
                        : "A standard or kids profile, start to finish") {
                    TVCreateProfileView()
                }
                if let active = activeProfile {
                    TVSettingsSubRow(
                        title: "This profile · \(active.name)",
                        subtitle: active.settings.isPinLocked
                            ? "Name and PIN · PIN set"
                            : "Name and PIN · No PIN") {
                        TVThisProfileView()
                    }
                }
                TVSettingsSubRow(title: "Kids & parent PIN",
                                 subtitle: kidsSubtitle) {
                    TVKidsParentPinView()
                }
            }
            Section {
                Text("Profiles share this TV's playlists — a profile remembers which sources are shown, which filters are on, and its own favorites and history. What the active profile shows is in Settings → Guide & On Demand; history is in Settings → Data. Profiles sync with the iPhone through iCloud.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Profiles")
    }

    private func profileRow(_ profile: ViewingProfileV2) -> some View {
        Button {
            // A lock or the kids boundary is never
            // bypassed from Settings: the gate asks.
            if ProfilePinV2.requirement(
                fromKind: activeProfile?.settings.kind ?? .standard,
                toKind: profile.settings.kind,
                targetLocked: profile.settings.isPinLocked
                    && profile.id != activeProfile?.id,
                parentPinSet: ParentPinV2.isSet,
                                requirePinToSwitch: activeProfile?.settings.requirePinToSwitchProfiles ?? false) != .none {
                NotificationCenter.default.post(
                    name: .iptvSwitchProfileRequested, object: nil)
                return
            }
            ProfileStoreV2.switchProfile(
                to: profile, profiles: profiles, context: modelContext)
            message = "Now watching as \(profile.name). The Guide and On Demand follow this profile's sources and filters."
        } label: {
            HStack(spacing: 24) {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(
                            profile.id == activeProfile?.id ? 0.9 : 0.35))
                        .frame(width: 76, height: 76)
                    Text(String(profile.name.prefix(1)).uppercased())
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Image(systemName: profile.id == activeProfile?.id
                      ? "checkmark.circle.fill" : "circle")
                Text(profile.name)
                    .font(.system(size: 30, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if profile.settings.kind == .kids {
                    Text("Kids").foregroundStyle(.secondary)
                }
                if profile.settings.isPinLocked {
                    Image(systemName: "lock.fill")
                }
                Spacer()
                if profile.id == activeProfile?.id {
                    Text("Watching").foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Add profile (its own flow)

/// Creating a profile, alone on its screen (Eric,
/// Dec 11, 2026): name, kind, the parent pick and
/// suggested PIN for a kid, an optional profile PIN, one
/// Add button, and the answer right under it. Menu or
/// Cancel backs out having changed nothing. The creation
/// logic and gates are exactly the old inline form's.
struct TVCreateProfileView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]

    @State private var newProfileName = ""
    @State private var newKind: ProfileKindV2 = .standard
    @State private var newPin = ""
    @State private var newParentId = ""
    @State private var suggestedParentPin = ""
    @State private var message: String?
    @State private var approveNowKid: ViewingProfileV2?
    /// The household's first parent PIN (ParentControlsV2).
    @State private var newParentPin = ""

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    var body: some View {
        List {
            if activeProfile?.settings.kind == .kids {
                Section {
                    TVInfoRow(text: "Adding profiles is locked in a kids profile. Switch out with the parent PIN first — Settings → Profiles, then pick a standard profile.")
                }
            } else {
                Section("Name") {
                    TextField("Profile name", text: $newProfileName)
                }
                Section("Kind") {
                    HStack(spacing: 20) {
                        Button { newKind = .standard } label: {
                            Label("Standard", systemImage: newKind == .standard
                                  ? "checkmark.circle.fill" : "person")
                        }
                        Button { newKind = .kids } label: {
                            Label("Kids", systemImage: newKind == .kids
                                  ? "checkmark.circle.fill" : "figure.child")
                        }
                    }
                    Text(newKind == .kids
                         ? "Kids sees only titles and channels a parent approves, one by one, and starts empty."
                         : "Sources and filters copy the profile you are watching as; history, favorites and locks never do.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if newKind == .kids {
                    Section("Parent") {
                        KidsParentPickerV2(
                            profiles: profiles, parentId: $newParentId,
                            suggestedParentPin: $suggestedParentPin)
                    }
                    if !ParentPinV2.isSet {
                        Section("Parent PIN (required)") {
                            SecureField("At least 4 digits", text: $newParentPin)
                            Text("A kids profile needs a parent PIN: it locks Settings and the way out of the kids profile, and gates approving content. One PIN for the household, synced as a salted hash.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    TextField("Optional 4-digit profile PIN", text: $newPin)
                } header: {
                    Text("Profile PIN (optional)")
                } footer: {
                    Text("A profile PIN locks this profile on every device. Leave it blank for no lock; the parent PIN can always unlock it later.")
                }
                Section {
                    Button("Add profile") { addProfile() }
                        .disabled(newProfileName.trimmingCharacters(in: .whitespaces).isEmpty
                                  || !(newPin.isEmpty || ProfilePinV2.isValidShape(newPin))
                                  || (newKind == .kids
                                      && !ParentControlsV2.kidCreationAllowed(
                                        parentPinSet: ParentPinV2.isSet,
                                        offeredPin: newParentPin)))
                    Button("Cancel") { dismiss() }
                    if let message {
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Add profile")
        .sheet(item: $approveNowKid) { kid in
            KidsParentApprovalGateV2(
                profile: kid, requiresPin: !ParentPinV2.isSet)
        }
    }

    private func addProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if newKind == .kids {
            guard let parent = KidsParentV2.standards(profiles)
                .first(where: { $0.id == newParentId })
                ?? KidsParentV2.standards(profiles).first else {
                message = "A kid needs a standard profile as their parent. Add one first."
                return
            }
            if !ParentPinV2.isSet { ParentPinV2.set(newParentPin) }
            let kid = KidsParentV2.createKid(
                name: name, parent: parent, kidPin: newPin,
                suggestedParentPin: suggestedParentPin, context: modelContext)
            message = "\(name) added, parent: \(parent.name). Approve content now — their profile is empty until you do. Menu goes back when you are done."
            newProfileName = ""; newPin = ""; newKind = .standard; suggestedParentPin = ""
            approveNowKid = kid
            return
        }
        let profile = ViewingProfileV2(name: name)
        var settings = ProfileStoreV2.newProfileSettings(
            kind: .standard, preserving: activeProfile)
        settings.accessPinRecord = ProfilePinV2.record(pin: newPin)
        settings = ProfileStoreV2.copyingSourceSwitches(
            settings, from: activeProfile, context: modelContext)
        profile.settings = settings
        modelContext.insert(profile)
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        message = "\(name) added. Menu goes back to Profiles to switch to it, or add another here."
        newProfileName = ""; newPin = ""; newKind = .standard
    }
}

// MARK: - This profile

/// The active profile's own housekeeping: name, PIN, and
/// delete separated at the bottom so the destructive row
/// is never beside an everyday one. Delete keeps its
/// PIN check before the confirmation, exactly as before.
struct TVThisProfileView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]

    @State private var renameName = ""
    @State private var currentPinEntry = ""
    @State private var replacementPin = ""
    @State private var deletePinEntry = ""
    @State private var deletePinAttempts = 0
    @State private var deletePinPausedUntil: Date?
    @State private var showingDeleteConfirm = false
    @State private var message: String?

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    var body: some View {
        List {
            if let active = activeProfile {
                Section("Name") {
                    TVSettingsFactRow(label: "Watching as", value: active.name)
                    TextField("New name", text: $renameName)
                    Button("Rename") {
                        let name = renameName.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        active.name = name
                        try? modelContext.save()
                        renameName = ""
                        NotificationCenter.default.post(
                            name: .iptvProfilesChanged, object: nil)
                        message = "Renamed to \(name)."
                    }
                    .disabled(renameName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section("Profile PIN") {
                    Text(active.settings.isPinLocked
                         ? "This profile is locked with a 4-digit PIN on every device. Changing or removing it asks the current PIN or the parent PIN."
                         : "No profile PIN. Add a 4-digit PIN to lock this profile on every device; the parent PIN can always unlock it.")
                        .font(.callout).foregroundStyle(.secondary)
                    if active.settings.isPinLocked {
                        TextField("Current or parent PIN", text: $currentPinEntry)
                    }
                    TextField("New 4-digit profile PIN", text: $replacementPin)
                    Button(active.settings.isPinLocked ? "Change profile PIN" : "Set profile PIN") {
                        changeProfilePin(active, to: replacementPin)
                    }
                    .disabled(!ProfilePinV2.isValidShape(replacementPin))
                    if active.settings.isPinLocked {
                        Button("Remove profile PIN") { changeProfilePin(active, to: "") }
                    }
                }
                if let message {
                    Section {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                }
                Section {
                    deleteRows(active)
                } header: {
                    Text("Delete")
                } footer: {
                    Text("Deleting takes this profile's saved settings, history and favorites with it. Playlists and the library are shared and stay.")
                }
            } else {
                Section {
                    TVInfoRow(text: "No profile is active yet — Add profile, one screen back, makes the first one.")
                }
            }
        }
        .navigationTitle("This profile")
        .confirmationDialog("Delete this profile?",
                            isPresented: $showingDeleteConfirm) {
            Button("Delete", role: .destructive) {
                if let active = activeProfile {
                    ProfileStoreV2.deleteProfile(
                        active, profiles: profiles, context: modelContext)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The profile's saved settings, history and favorites go with it. Playlists and the library are shared and stay.")
        }
    }

    @ViewBuilder
    private func deleteRows(_ active: ViewingProfileV2) -> some View {
        if let blocker = KidsParentV2.deletionBlocker(active, in: profiles) {
            Text(blocker).font(.callout).foregroundStyle(.secondary)
        } else if profiles.count <= 1 {
            Text("The only profile cannot be deleted — add another one first.")
                .font(.callout).foregroundStyle(.secondary)
        } else if ProfilePinV2.deleteOffered(
            kind: active.settings.kind, parentPinSet: ParentPinV2.isSet) {
            let requirement = ProfilePinV2.deleteRequirement(
                kind: active.settings.kind,
                targetLocked: active.settings.isPinLocked,
                parentPinSet: ParentPinV2.isSet)
            if requirement != .none {
                TextField(ProfilePinV2.deletePinPrompt(requirement)
                          + " to delete", text: $deletePinEntry)
            }
            Button("Delete this profile", role: .destructive) {
                confirmDelete(active, requirement: requirement)
            }
        } else {
            Text("Deleting a kids profile needs a parent PIN on this TV. Set one from a standard profile first.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    /// The PIN check before the confirmation, so a wrong
    /// PIN never reaches a Delete button. Three wrong
    /// tries pause, the gate's own rule.
    private func confirmDelete(
        _ profile: ViewingProfileV2, requirement: ProfilePinV2.Requirement
    ) {
        if let paused = deletePinPausedUntil, paused > Date() {
            message = "Too many wrong PINs. Wait a few seconds and try again."
            return
        }
        guard ProfilePinV2.deleteAllows(
            requirement,
            profilePinMatches: ProfilePinV2.verify(
                pin: deletePinEntry, record: profile.settings.accessPinRecord),
            parentPinMatches: ParentPinV2.isSet
                && ParentPinV2.verify(deletePinEntry))
        else {
            deletePinAttempts += 1
            let pause = ProfilePinV2.pauseSeconds(wrongAttempts: deletePinAttempts)
            if pause > 0 {
                deletePinPausedUntil = Date().addingTimeInterval(Double(pause))
                deletePinAttempts = 0
            }
            deletePinEntry = ""
            message = "That PIN didn't match, so the profile was not deleted."
            return
        }
        deletePinEntry = ""; deletePinAttempts = 0
        showingDeleteConfirm = true
    }

    private func changeProfilePin(_ profile: ViewingProfileV2, to pin: String) {
        if profile.settings.isPinLocked,
           !ProfilePinV2.verify(pin: currentPinEntry,
                                record: profile.settings.accessPinRecord),
           !(ParentPinV2.isSet && ParentPinV2.verify(currentPinEntry)) {
            message = "That PIN didn't match the profile or parent PIN."
            return
        }
        var settings = profile.settings
        settings.accessPinRecord = ProfilePinV2.record(pin: pin)
        profile.settings = settings
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        currentPinEntry = ""; replacementPin = ""
        message = pin.isEmpty ? "Profile PIN removed." : "Profile PIN saved. It locks this profile on every device."
    }
}

// MARK: - Kids & parent PIN

/// Approved content and the parent PIN, one screen,
/// because they are one job. Inside a kids profile this
/// is only the PIN-gated door for that kid -- the parent
/// PIN form and every other kid stay out of reach, as
/// before.
struct TVKidsParentPinView: View {
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]

    @State private var parentPinEntry = ""
    @State private var parentPinCurrentEntry = ""
    @State private var message: String?
    @State private var overrideKid: ViewingProfileV2?

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var kids: [ViewingProfileV2] {
        profiles.filter { $0.settings.kind == .kids }
    }

    var body: some View {
        List {
            if activeProfile?.settings.kind == .kids {
                Section("Approved content") {
                    KidsEmptyApprovalViewV2()
                }
            } else {
                Section("Approved content") {
                    if kids.isEmpty {
                        TVInfoRow(text: "No kids profiles yet. Settings → Profiles → Add profile makes one — pick the parent there, and the kid starts empty until content is approved here.")
                    }
                    ForEach(kids) { kid in
                        kidRow(kid)
                    }
                    if !kids.isEmpty {
                        Text("Each kid has their own list and one parent. You can also approve from a title's screen, hold a channel in the Guide, or hold a category to share it.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Section("Parent PIN") {
                    Text(ParentPinV2.isSet
                         ? "Parent PIN is set. It gates leaving Kids and can unlock or reset any profile PIN, and it is the same on every device."
                         : "No parent PIN yet. It gates leaving Kids and can unlock or reset any profile PIN, and it is the same on every device.")
                        .font(.callout).foregroundStyle(.secondary)
                    if ParentPinV2.isSet {
                        TextField("Current parent PIN", text: $parentPinCurrentEntry)
                    }
                    TextField("New parent PIN, 4 or more digits", text: $parentPinEntry)
                    Button(ParentPinV2.isSet ? "Change parent PIN" : "Set parent PIN") {
                        if ParentPinRecoveryV2.changeAllowed(
                            pinSet: ParentPinV2.isSet,
                            currentMatches: ParentPinV2.verify(parentPinCurrentEntry),
                            newPinValid: ParentPinV2.isValidShape(parentPinEntry)) {
                            ParentPinV2.set(parentPinEntry)
                            message = "Parent PIN saved. It syncs to your other devices."
                        } else {
                            message = "That current PIN did not match. Nothing changed."
                        }
                        parentPinEntry = ""; parentPinCurrentEntry = ""
                    }
                    Text("Forgot it? Apple TV has no Face ID or passcode prompt an app can call, so reset it on the phone - Settings, Profile, Forgot the parent PIN - and this TV follows by sync.")
                        .font(.callout).foregroundStyle(.secondary)
                    .disabled(!ParentPinV2.isValidShape(parentPinEntry))
                    if let message {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Kids & parent PIN")
        .sheet(item: $overrideKid) { kid in
            KidsParentApprovalGateV2(profile: kid, requiresPin: true)
        }
    }

    @ViewBuilder
    private func kidRow(_ kid: ViewingProfileV2) -> some View {
        if KidsParentV2.canManage(active: activeProfile, kid: kid, in: profiles) {
            TVSettingsSubRow(
                title: "Content for \(kid.name) — approved, categories & ratings",
                subtitle: KidsParentV2.relationshipLine(kid: kid, in: profiles)
                    + " · " + KidsApprovalLogicV2.countsLine(
                        titles: kid.settings.approvedFilmKeys.count,
                        channels: kid.settings.approvedChannelKeys.count)) {
                KidsApprovedContentViewV2(profile: kid)
            }
        } else {
            Button {
                overrideKid = kid
            } label: {
                Label("Content for \(kid.name) — approved, categories & ratings (parent-control PIN)",
                      systemImage: "lock")
            }
            Text(KidsParentV2.relationshipLine(kid: kid, in: profiles)
                 + ". The parent manages day to day; the parent-control PIN lets another adult step in.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Guide & On Demand

/// What the active profile shows, out of the Profile
/// scroll and onto its own root screen: every row names
/// its current value, so most checks never drill in.
/// These are the active profile's settings -- switching
/// profiles switches them.
struct TVGuideOnDemandSettingsView: View {
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    let container: ModelContainer

    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible = false
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry = ""
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly = false
    @AppStorage(AppSettingsKey.localOnly) private var localOnly = false
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails = true
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails = true
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch = true

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var guideStatus: String {
        var parts: [String] = []
        if favoritesOnly { parts.append("Favorites only") }
        if onlyGuideData { parts.append("Only guide data") }
        if adultVisible, activeProfile?.settings.kind != .kids {
            parts.append("Adult categories showing")
        }
        if !defaultGuideCountry.isEmpty {
            parts.append(defaultGuideCountry == "xx"
                ? "Unknown country" : defaultGuideCountry.uppercased())
        }
        return parts.isEmpty ? "Everything shows" : parts.joined(separator: " · ")
    }

    private var onDemandStatus: String {
        var parts: [String] = []
        if hideUnplayable { parts.append("Unplayable hidden") }
        if hideWebmOnly { parts.append("WEBM-only hidden") }
        if localOnly { parts.append("Local only") }
        return parts.isEmpty ? "Every title shows" : parts.joined(separator: " · ")
    }

    var body: some View {
        List {
            Section {
                TVSettingsSubRow(title: "Guide filters", subtitle: guideStatus) {
                    TVGuideSettingsView(container: container)
                }
            } header: {
                Text("Guide")
            } footer: {
                Text("Only guide data, adult categories and country, for \(activeProfile?.name ?? "the active profile"). Hidden categories live with each playlist: Settings → Sources, the playlist, Categories.")
            }
            Section("On Demand") {
                TVSettingsSubRow(title: "Title filters & main rails",
                                 subtitle: onDemandStatus) {
                    TVOnDemandSettingsView()
                }
                TVSettingsSubRow(title: "Genre rails",
                                 subtitle: showGenreRails ? "On" : "Off") {
                    TVGenreRailsView()
                }
                TVSettingsSubRow(title: "Decade rails",
                                 subtitle: showDecadeRails ? "On" : "Off") {
                    TVDecadeRailsView(container: container)
                }
            }
            Section("Film screens") {
                TVSettingsSubRow(
                    title: "Film details",
                    subtitle: "TMDB details \(showTmdbDetails ? "on" : "off") · Where to watch \(showWhereToWatch ? "on" : "off")") {
                    TVFilmDetailSettingsView()
                }
                TVSettingsSubRow(title: "Watch providers",
                                 subtitle: KeychainHelper.tmdbAPIKey == nil
                                     ? "Needs a TMDB key (Settings → Data → TMDB)"
                                     : "Which services Where to watch may name") {
                    TVWatchProvidersView(container: container)
                }
            }
        }
        .navigationTitle("Guide & On Demand")
    }
}

// MARK: - Guide

struct TVGuideSettingsView: View {
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    let container: ModelContainer

    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible = false
    @AppStorage(AppSettingsKey.hideAdultInRecentlyWatched) private var hideAdultInRecentlyWatched = true
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeProfileKind: String = "standard"
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry = ""
    /// Country codes present in the store, from ONE
    /// scan's byproducts, held in state (the iPhone's
    /// rule — never a view-side channel pass).
    @State private var countryCodes: [String] = []

    var body: some View {
        List {
            Section {
                // No Favorites toggle (Dec 10): a Guide category now.
                Toggle("Only guide data", isOn: $onlyGuideData)
                Toggle("Show adult categories", isOn: $adultVisible)
                .disabled(activeProfileKind == ProfileKindV2.kids.rawValue)
                Toggle("Hide adult content in Recently Watched", isOn: $hideAdultInRecentlyWatched)
                    .onChange(of: hideAdultInRecentlyWatched) { _, isOn in
                        // Turning it on cleans the lists
                        // it guards (Dec 19, 2026).
                        if isOn {
                            _ = WatchHistoryV2.clearAdultEntries(
                                context: ModelContext(container))
                        }
                    }
            } footer: {
                Text("Only guide data hides channels with no program listings. Channels with no playable address are always hidden on this TV — a row Select cannot play is a dead stop for the remote. While Hide adult content in Recently Watched is on, adult titles and channels are never added to Recently Watched or Continue Watching, and turning it on removes the ones already there; titles that were never recorded do not come back if you turn it off.")
            }
            Section("Country") {
                countryRow("All countries", value: "")
                countryRow("Unknown", value: "xx")
                ForEach(countryCodes, id: \.self) { code in
                    countryRow(code.uppercased(), value: code)
                }
                if countryCodes.isEmpty {
                    Text("No country data in the loaded channels yet.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Guide")
        .task {
            guard countryCodes.isEmpty, !playlists.isEmpty else { return }
            let scan = await GuideCatalogService(container: container)
                .scan(GuideFilterV2(slugs: playlists.map(\.slug)))
            countryCodes = scan.countryCounts.keys
                .filter { !$0.isEmpty }
                .sorted()
        }
    }

    private func countryRow(_ label: String, value: String) -> some View {
        Button {
            defaultGuideCountry = value
        } label: {
            HStack(spacing: 20) {
                Image(systemName: defaultGuideCountry == value
                      ? "checkmark.circle.fill" : "circle")
                Text(label)
            }
        }
    }
}

// MARK: - On Demand + rails

struct TVOnDemandSettingsView: View {
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable = true
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly = false
    @AppStorage(AppSettingsKey.localOnly) private var localOnly = false
    @AppStorage(AppSettingsKey.showContinueWatching) private var showContinueWatching = true
    @AppStorage(AppSettingsKey.showNewlyAdded) private var showNewlyAdded = true

    var body: some View {
        List {
            Section("Titles") {
                Toggle("Hide titles with no playable source", isOn: $hideUnplayable)
                Toggle("Hide WEBM-only titles", isOn: $hideWebmOnly)
                Toggle("Local only — only titles that play in this app", isOn: $localOnly)
            }
            Section {
                Toggle("Show Continue Watching", isOn: $showContinueWatching)
                Toggle("Show Newly added to the library", isOn: $showNewlyAdded)
            } header: {
                Text("Rails")
            } footer: {
                Text("Genre and decade rails have their own screens one level back, in Guide & On Demand. The TMDB rails (Featured, Trending, For you, Highest rated, the curated lists) and the YouTube & Vimeo rail are iPhone surfaces for now, so there are no switches for them here.")
            }
        }
        .navigationTitle("On Demand")
    }
}

/// One hidden-rail family's switches, over the same
/// HiddenRailSet string the iPhone writes.
func tvRailShownBinding(raw: Binding<String>, id: String) -> Binding<Bool> {
    Binding(
        get: { !HiddenRailSet.decode(raw.wrappedValue).contains(id) },
        set: { shown in
            var ids = HiddenRailSet.decode(raw.wrappedValue)
            if shown { ids.remove(id) } else { ids.insert(id) }
            raw.wrappedValue = HiddenRailSet.encode(ids)
        }
    )
}

struct TVGenreRailsView: View {
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails = true
    @AppStorage(AppSettingsKey.hiddenGenreRails) private var hiddenRaw = ""

    var body: some View {
        List {
            Section {
                Toggle("Show genre rails", isOn: $showGenreRails)
            }
            Section {
                ForEach(FilmGenresV2.canonical, id: \.self) { genre in
                    Toggle("Show \(genre)",
                           isOn: tvRailShownBinding(raw: $hiddenRaw, id: genre))
                        .disabled(!showGenreRails)
                }
            } footer: {
                Text("The master hides every genre rail; one genre off hides just that rail. The genre menu in On Demand still reaches every title.")
            }
        }
        .navigationTitle("Genre rails")
    }
}

struct TVDecadeRailsView: View {
    let container: ModelContainer
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails = true
    @AppStorage(AppSettingsKey.hiddenDecadeRails) private var hiddenRaw = ""
    /// Decades with a rail, from the catalog service's
    /// counts pass — held, never derived in body.
    @State private var decades: [String]?

    var body: some View {
        List {
            Section {
                Toggle("Show decade rails", isOn: $showDecadeRails)
            }
            Section {
                if let decades {
                    if decades.isEmpty {
                        Text("No decade has 4 titles yet — a decade earns a rail, and a switch here, once 4 titles from it are in the library.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(decades, id: \.self) { decade in
                        Toggle("Show \(decade)",
                               isOn: tvRailShownBinding(raw: $hiddenRaw, id: decade))
                            .disabled(!showDecadeRails)
                    }
                } else {
                    ProgressView("Counting decades…")
                }
            }
        }
        .navigationTitle("Decade rails")
        .task {
            decades = await FilmCatalogService(container: container)
                .counts().decadesPresent
        }
    }
}

struct TVFilmDetailSettingsView: View {
    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch = true

    var body: some View {
        List {
            Section {
                Toggle("Show TMDB details (synopsis, cast, rating)", isOn: $showTmdbDetails)
                Toggle("Show Where to watch", isOn: $showWhereToWatch)
            } footer: {
                Text("Both need a TMDB API key — Settings → Data → TMDB. Where to watch is display-only on this TV: there is no browser to open a service in.")
            }
        }
        .navigationTitle("Film details")
    }
}

// MARK: - Watch providers

/// Providers per category, one sub-screen each: the
/// directory runs to dozens, and a remote should never
/// scroll them all to reach Rent. Same held values and
/// same writes as the iPhone (directory ∪ preferences,
/// toggle writes the store and invalidates the cached
/// per-title rows).
struct TVWatchProvidersView: View {
    let container: ModelContainer
    @State private var directory: [TmdbProviderV2] = []
    @State private var prefs: [Int: ProviderPrefStateV2] = [:]
    @State private var groups: [SettingsViewLogicV2.ProviderToggleGroupV2] = []
    @State private var loaded = false
    @State private var loadError: String?

    private var tmdb: TmdbServiceV2 { TmdbServiceV2(container: container) }

    var body: some View {
        List {
            if KeychainHelper.tmdbAPIKey == nil {
                Section {
                    TVInfoRow(text: "Add a TMDB API key in Settings → Data → TMDB to load the provider list. Providers you turn off never appear in film details.")
                }
            } else if !loaded {
                Section {
                    TVInfoRow(text: "Loading providers…")
                    ProgressView()
                }
            } else if groups.isEmpty {
                Section {
                    TVInfoRow(text: loadError ?? "TMDB returned no providers.")
                }
            } else {
                Section {
                    ForEach(groups) { group in
                        let hidden = group.rows.filter { !$0.isEnabled }.count
                        TVSettingsSubRow(
                            title: group.category.rawValue,
                            subtitle: hidden == 0
                                ? "\(group.rows.count) providers, all showing"
                                : "\(group.rows.count) providers · \(hidden) hidden") {
                            groupScreen(categoryId: group.id)
                        }
                    }
                } footer: {
                    Text("Providers you turn off never appear in film details' Where to watch.")
                }
            }
        }
        .navigationTitle("Watch providers")
        .task {
            guard KeychainHelper.tmdbAPIKey != nil, !loaded else { return }
            loaded = true
            directory = await tmdb.providerDirectory()
            prefs = await tmdb.store.providerPrefs()
            groups = SettingsViewLogicV2.watchProviderGroups(
                directory: directory, prefs: prefs)
            if directory.isEmpty && prefs.isEmpty {
                loadError = "Couldn't load providers from TMDB — check the key and try again later."
            }
        }
    }

    @ViewBuilder
    private func groupScreen(categoryId: String) -> some View {
        if let group = groups.first(where: { $0.id == categoryId }) {
            List {
                Section {
                    Button(group.allOn ? "All off" : "All on") {
                        setGroup(group, on: !group.allOn)
                    }
                }
                Section {
                    ForEach(group.rows) { row in
                        Toggle(row.name, isOn: Binding(
                            get: { prefs[row.providerId]?.isEnabled ?? row.isEnabled },
                            set: { setProvider(row, on: $0) }))
                    }
                }
            }
            .navigationTitle(group.category.rawValue)
        } else {
            List { TVInfoRow(text: "These providers are no longer listed.") }
        }
    }

    private func apply(_ row: SettingsViewLogicV2.ProviderToggleRowV2, on: Bool) {
        let existing = prefs[row.providerId]
        prefs[row.providerId] = ProviderPrefStateV2(
            name: existing?.name ?? row.name,
            isEnabled: on,
            lastSeenCategory: existing?.lastSeenCategory ?? row.category.rawValue)
        groups = SettingsViewLogicV2.watchProviderGroups(
            directory: directory, prefs: prefs)
    }

    private func setProvider(_ row: SettingsViewLogicV2.ProviderToggleRowV2, on: Bool) {
        apply(row, on: on)
        let tmdb = tmdb
        Task {
            await tmdb.store.setProviderEnabled(
                providerId: row.providerId, name: row.name, isEnabled: on)
            _ = await tmdb.invalidateForProviderChange()
        }
    }

    private func setGroup(_ group: SettingsViewLogicV2.ProviderToggleGroupV2, on: Bool) {
        let changed = group.rows.filter { $0.isEnabled != on }
        guard !changed.isEmpty else { return }
        for row in changed { apply(row, on: on) }
        let tmdb = tmdb
        Task {
            for row in changed {
                await tmdb.store.setProviderEnabled(
                    providerId: row.providerId, name: row.name, isEnabled: on)
            }
            _ = await tmdb.invalidateForProviderChange()
        }
    }
}

// MARK: - Recently Watched (shown from Settings -> Data,
// Eric Dec 11, 2026; the view itself is unchanged)

struct TVRecentlyWatchedView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecentlyWatchedV2.watchedAt, order: .reverse)
    private var allRows: [RecentlyWatchedV2]
    @Query(sort: \ResumePositionV2.updatedAt, order: .reverse)
    private var allResumeRows: [ResumePositionV2]
    private var rows: [RecentlyWatchedV2] {
        allRows.filter { $0.profileId == HistoryProfileV2.currentId() }
    }
    private var resumeRows: [ResumePositionV2] {
        allResumeRows.filter { $0.profileId == HistoryProfileV2.currentId() }
    }
    @State private var showingClearConfirm = false
    @State private var showingClearFilmsConfirm = false

    var body: some View {
        List {
            // Continue Watching first (Dec 10, 2026): the
            // film half had no list and no clear-all on
            // either platform. Removing a title removes
            // its saved place, and the deletion syncs as a
            // tombstone (WatchHistoryV2).
            if resumeRows.isEmpty {
                Section("Continue Watching") {
                    TVInfoRow(text: "Nothing in Continue Watching — films and shows you start will keep their place here.")
                }
            } else {
                Section {
                    ForEach(resumeRows) { row in
                        HStack(spacing: 24) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.title.isEmpty ? "Untitled title" : row.title)
                                    .font(.title3)
                                Text(row.updatedAt.formatted(
                                    date: .abbreviated, time: .shortened))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Remove", role: .destructive) {
                                WatchHistoryV2.removeFilm(
                                    key: row.contentKey, context: modelContext)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    Button("Clear Continue Watching", role: .destructive) {
                        showingClearFilmsConfirm = true
                    }
                } header: {
                    Text("Continue Watching")
                } footer: {
                    Text("Removing a title also removes its saved place, here and on your other device. This is this profile's history only; favorites and your library stay.")
                }
            }
            if rows.isEmpty {
                Section {
                    TVInfoRow(text: "Nothing watched yet — channels you play will show up here, newest first.")
                }
            } else {
                Section {
                    ForEach(rows) { row in
                        HStack(spacing: 24) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.name).font(.title3)
                                Text(row.watchedAt.formatted(
                                    date: .abbreviated, time: .shortened))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Remove", role: .destructive) {
                                WatchHistoryV2.removeChannel(
                                    key: row.contentKey, context: modelContext)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                } footer: {
                    Text("Removing one only removes it from this list — the channel, its playlist and your favorites stay.")
                }
                Section {
                    Button("Clear all", role: .destructive) {
                        showingClearConfirm = true
                    }
                }
            }
        }
        .navigationTitle("Recently Watched")
        .confirmationDialog("Clear Recently Watched?",
                            isPresented: $showingClearConfirm) {
            Button("Clear all", role: .destructive) {
                WatchHistoryV2.clearChannels(context: modelContext)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Removes every channel from Recently Watched. The channels, their playlists and your favorites stay.")
        }
        .confirmationDialog("Clear Continue Watching?",
                            isPresented: $showingClearFilmsConfirm) {
            Button("Clear all", role: .destructive) {
                WatchHistoryV2.clearFilms(context: modelContext)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Removes every title from Continue Watching, with its saved place, here and on your other device. Channels, favorites and your library stay.")
        }
    }
}

#endif // os(tvOS)
