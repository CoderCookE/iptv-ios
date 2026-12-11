// TVSettingsProfileView.swift
//
// Settings → Profile on the Apple TV — M11d of the
// rebuild (docs/REBUILD.md B.7): who's watching, and
// what that profile shows. This is the screen that
// unlocks the filters M11b/c deliberately did not
// apply ("a filter with no TV control is a filter the
// user cannot undo from the couch"): Guide country and
// only-guide-data, adult visibility, the film toggles
// (hide unplayable, Hide WEBM-only, Local only), the
// rail switches for the rails the TV actually draws,
// film-detail toggles and watch providers. Each family
// is its own sub-screen, so no screen is dozens of
// unrelated focusable switches.
//
// Semantics are the iPhone's, exactly, because they are
// the same stored keys: toggles are AppStorage over
// AppSettingsKey (a profile switch rewrites them
// through ProfileStoreV2, so every tab follows),
// hidden rails are the same HiddenRailSet strings, the
// country list comes from one GuideCatalogService
// scan's byproducts held in state, providers are
// SettingsViewLogicV2's groups over the TMDB directory
// plus the recorded preferences. What is NOT here:
// switches for the TMDB rails and the imported-video
// rail — M11c cut those surfaces on TV deliberately,
// and a switch for a rail the TV does not draw would
// be a lie with a toggle on it.
//
// Profiles on TV are the TV store's own (the targets'
// iCloud key-value stores are separate, so the
// iPhone's profiles never arrive here). Switching,
// adding, renaming and deleting all work; identity
// sign-in is not a thing this app has — M11e is
// PLAYLIST sign-in, not people.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVSettingsProfileView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @Query(sort: \RecentlyWatchedV2.watchedAt, order: .reverse)
    private var allRecentlyWatched: [RecentlyWatchedV2]
    private var recentlyWatched: [RecentlyWatchedV2] {
        allRecentlyWatched.filter { $0.profileId == HistoryProfileV2.currentId() }
    }

    let container: ModelContainer

    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData = false
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry = ""
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails = true
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails = true

    @State private var newProfileName = ""
    @State private var renameName = ""
    @State private var showingDeleteConfirm = false
    @State private var deletePinEntry = ""
    @State private var deletePinAttempts = 0
    @State private var deletePinPausedUntil: Date?
    @State private var message: String?
    @State private var newKind: ProfileKindV2 = .standard
    @State private var newPin = ""
    @State private var currentPinEntry = ""
    @State private var replacementPin = ""
    @State private var parentPinEntry = ""
    @State private var newParentId = ""
    @State private var suggestedParentPin = ""
    @State private var overrideKid: ViewingProfileV2?
    @State private var approveNowKid: ViewingProfileV2?

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var guideStatus: String {
        var parts: [String] = []
        if favoritesOnly { parts.append("Favorites only") }
        if onlyGuideData { parts.append("Only guide data") }
        if !defaultGuideCountry.isEmpty {
            parts.append(defaultGuideCountry == "xx"
                ? "Unknown country" : defaultGuideCountry.uppercased())
        }
        return parts.isEmpty ? "Everything shows" : parts.joined(separator: " · ")
    }

    var body: some View {
        List {
            Section("Who's watching") {
                ForEach(profiles) { profile in
                    Button {
                        // A lock or the kids boundary is never
                        // bypassed from Settings: the gate asks.
                        if ProfilePinV2.requirement(
                            fromKind: activeProfile?.settings.kind ?? .standard,
                            toKind: profile.settings.kind,
                            targetLocked: profile.settings.isPinLocked
                                && profile.id != activeProfile?.id,
                            parentPinSet: ParentPinV2.isSet) != .none {
                            NotificationCenter.default.post(
                                name: .iptvSwitchProfileRequested, object: nil)
                            return
                        }
                        ProfileStoreV2.switchProfile(
                            to: profile, profiles: profiles, context: modelContext)
                        message = "Now watching as \(profile.name). The Guide and On Demand follow this profile's sources and filters."
                    } label: {
                        HStack(spacing: 24) {
                            // A real avatar at TV distance
                            // (Dec 10, 2026): 76pt initial
                            // circle, the same mark as the
                            // iPhone picker, checkmark kept.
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
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                TVSettingsSubRow(title: "Manage profiles",
                                 subtitle: "Add, rename or delete a profile") {
                    manageProfiles
                }
            }
            if profiles.contains(where: { $0.settings.kind == .kids }) {
                Section("Kids — approved content") {
                    if activeProfile?.settings.kind == .kids {
                        // Inside kids: the PIN-gated door, for
                        // this kid's list only.
                        KidsEmptyApprovalViewV2()
                    } else {
                        ForEach(profiles.filter { $0.settings.kind == .kids }) { kid in
                            if KidsParentV2.canManage(
                                active: activeProfile, kid: kid, in: profiles) {
                                TVSettingsSubRow(
                                    title: "\(kid.name) — Approved content",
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
                                    Label("\(kid.name) — Approved content (parent-control PIN)",
                                          systemImage: "lock")
                                }
                                Text(KidsParentV2.relationshipLine(kid: kid, in: profiles)
                                     + ". The parent manages day to day; the parent-control PIN lets another adult step in.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Text("Each kid has their own list and one parent. You can also approve from a title's screen, or the Approve for a kid menu in the Guide.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Section("What shows") {
                TVSettingsSubRow(title: "Guide", subtitle: guideStatus) {
                    TVGuideSettingsView(container: container)
                }
                TVSettingsSubRow(title: "On Demand",
                                 subtitle: "Title filters and the main rails") {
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
                TVSettingsSubRow(title: "Film details",
                                 subtitle: "TMDB details and Where to watch") {
                    TVFilmDetailSettingsView()
                }
                TVSettingsSubRow(title: "Watch providers",
                                 subtitle: KeychainHelper.tmdbAPIKey == nil
                                     ? "Needs a TMDB key"
                                     : "Which services Where to watch may name") {
                    TVWatchProvidersView(container: container)
                }
            }
            Section("History") {
                TVSettingsSubRow(
                    title: "Recently Watched",
                    subtitle: recentlyWatched.isEmpty
                        ? "Nothing watched yet"
                        : "\(recentlyWatched.count) channel\(recentlyWatched.count == 1 ? "" : "s")") {
                    TVRecentlyWatchedView()
                }
            }
        }
        .navigationTitle("Profile")
        .sheet(item: $overrideKid) { kid in
            KidsParentApprovalGateV2(profile: kid, requiresPin: true)
        }
    }

    private var manageProfiles: some View {
        List {
            Section {
                Text("Profiles share this TV's playlists — a profile only remembers which sources are shown and which filters are on. Profiles sync with the iPhone through iCloud.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Add a profile") {
                TextField("Profile name", text: $newProfileName)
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
                if newKind == .kids {
                    KidsParentPickerV2(
                        profiles: profiles, parentId: $newParentId,
                        suggestedParentPin: $suggestedParentPin)
                }
                TextField("Optional 4-digit profile PIN", text: $newPin)
                Button("Add profile") { addProfile() }
                    .disabled(newProfileName.trimmingCharacters(in: .whitespaces).isEmpty
                              || !(newPin.isEmpty || ProfilePinV2.isValidShape(newPin))
                              || activeProfile?.settings.kind == .kids)
                Text(activeProfile?.settings.kind == .kids
                     ? "Adding profiles is locked in a kids profile. Switch out with the parent PIN first."
                     : "Kids sees only titles and channels a parent approves, one by one, and starts empty. Sources and filters copy this profile; history and locks never do. A profile PIN locks it on every device.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if activeProfile?.settings.kind != .kids {
                Section("Kids and PINs") {
                    ForEach(profiles.filter { $0.settings.kind == .kids }) { kids in
                        Text("\(kids.name) (Kids) · \(kids.settings.approvedFilmKeys.count) titles · \(kids.settings.approvedChannelKeys.count) channels approved. Manage it under Kids — approved content, above.")
                            .font(.callout)
                    }
                    Text(ParentPinV2.isSet
                         ? "Parent PIN is set. It gates leaving Kids and can unlock or reset any profile PIN, and it is the same on every device (synced as a salted hash)."
                         : "No parent PIN yet. It gates leaving Kids and can unlock or reset any profile PIN, and syncs as a salted hash.")
                        .font(.callout).foregroundStyle(.secondary)
                    TextField("Parent PIN, 4 or more digits", text: $parentPinEntry)
                    Button(ParentPinV2.isSet ? "Change parent PIN" : "Set parent PIN") {
                        ParentPinV2.set(parentPinEntry); parentPinEntry = ""
                        message = "Parent PIN saved on this TV."
                    }
                    .disabled(!ParentPinV2.isValidShape(parentPinEntry))
                }
            }
            if let active = activeProfile {
                Section("This profile · \(active.name)") {
                    TextField("New name", text: $renameName)
                    Button("Rename") {
                        let name = renameName.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        active.name = name
                        try? modelContext.save()
                        renameName = ""
                        NotificationCenter.default.post(
                            name: .iptvProfilesChanged, object: nil)
                    }
                    .disabled(renameName.trimmingCharacters(in: .whitespaces).isEmpty)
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
                    if let message {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                    if let blocker = KidsParentV2.deletionBlocker(active, in: profiles) {
                        Text(blocker).font(.callout).foregroundStyle(.secondary)
                    } else if profiles.count > 1 {
                        if ProfilePinV2.deleteOffered(
                            kind: active.settings.kind,
                            parentPinSet: ParentPinV2.isSet) {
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
                }
            }
        }
        .navigationTitle("Manage profiles")
        .sheet(item: $approveNowKid) { kid in
            KidsParentApprovalGateV2(
                profile: kid, requiresPin: !ParentPinV2.isSet)
        }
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
            Text("The profile's saved settings go with it. Playlists, films and favorites are shared and stay.")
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
            let kid = KidsParentV2.createKid(
                name: name, parent: parent, kidPin: newPin,
                suggestedParentPin: suggestedParentPin, context: modelContext)
            message = "\(name) added, parent: \(parent.name). Approve content now — their profile is empty until you do."
            newProfileName = ""; newPin = ""; newKind = .standard; suggestedParentPin = ""
            approveNowKid = kid
            return
        }
        let profile = ViewingProfileV2(name: name)
        var settings = ProfileStoreV2.newProfileSettings(
            kind: .standard, preserving: activeProfile)
        settings.accessPinRecord = ProfilePinV2.record(pin: newPin)
        profile.settings = settings
        modelContext.insert(profile)
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        message = "\(name) added\(newKind == .kids ? " as a Kids profile. Next step: approve content for them under Kids — approved content on the Profile screen; their profile is empty until you do." : ".") Pick it above or on Who is watching."
        newProfileName = ""; newPin = ""; newKind = .standard
    }
}

// MARK: - Guide

struct TVGuideSettingsView: View {
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    let container: ModelContainer

    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible = false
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
            } footer: {
                Text("Only guide data hides channels with no program listings. Channels with no playable address are always hidden on this TV — a row Select cannot play is a dead stop for the remote.")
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
                Text("Genre and decade rails have their own screens in Profile. The TMDB rails (Featured, Trending, For you, Highest rated, the curated lists) and the YouTube & Vimeo rail are iPhone surfaces for now, so there are no switches for them here.")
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

// MARK: - Recently Watched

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
                    Text("Removing a title also removes its saved place, here and on your other device. This is this profile's history only; favorites are still shared, and your library stays.")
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
                                modelContext.delete(row)
                                try? modelContext.save()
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
                for row in rows { modelContext.delete(row) }
                try? modelContext.save()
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
