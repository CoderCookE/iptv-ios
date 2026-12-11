// ProfilePickerViewV2.swift
//
// The profile picker on the v2 store — Milestone 6 of
// the rebuild (docs/REBUILD.md B.7): v1's ProfilePickerView
// (ProfileGateView.swift) carried onto ViewingProfileV2 /
// ProfileStoreV2, layout and behaviour clause for clause —
// one horizontal row of profile cards, the active profile
// checkmarked, the "+" tile for Add profile, one tap to
// choose (ProfileStoreV2.switchProfile, the same call
// Settings uses), Add starting as a copy of the settings
// on screen now and switching at once.
//
// The gate hands this view the v2 container
// (.modelContainer(rebuildContainer)), so its @Query and
// its context are the v2 store's. It exists alongside the
// v1 picker, which the gate still uses when no v2
// container was handed down (previews only — the app
// always creates one).
//
// The card views are v1's, duplicated rather than shared:
// ProfileCardView / ProfileCardShell are private to
// ProfileGateView.swift, and the two pickers must be free
// to diverge at cutover (M10 deletes the v1 pair).

#if os(iOS)
import SwiftUI
import SwiftData

struct ProfilePickerViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    var onChosen: (ViewingProfileV2) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showingAddProfile = false
    @State private var newProfileName = ""
    @State private var newKind: ProfileKindV2 = .standard
    @State private var newPin = ""
    @State private var pendingProfile: ViewingProfileV2?
    @State private var pendingAdd = false
    @State private var pinRequirement: ProfilePinV2.Requirement = .none
    @State private var pinEntry = ""
    @State private var pinMessage = ""
    @State private var showingPin = false
    @State private var wrongAttempts = 0
    @State private var pausedUntil: Date?
    @State private var showingParentPinSetup = false
    @State private var parentPinEntry = ""

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    /// Profiles are the hero (Dec 10, 2026, Eric: "make
    /// the profile icons bigger, they are kind of weirdly
    /// small on the side" - 56pt circles in 116pt cards,
    /// left-aligned in a horizontal scroll, which on an
    /// iPad is a small cluster against one edge). Who's-
    /// watching sizes, centred: iPad 132pt avatars in
    /// 200x272 cards, phone 100pt in 156x224. Explicit
    /// numbers, no text styles deciding a fixed frame.
    private var metrics: ProfileCardMetricsV2 {
        horizontalSizeClass == .regular
            ? ProfileCardMetricsV2(
                cardWidth: 200, cardHeight: 272, avatar: 132,
                initialSize: 58, nameSize: 21)
            : ProfileCardMetricsV2(
                cardWidth: 156, cardHeight: 224, avatar: 100,
                initialSize: 44, nameSize: 18)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                GeometryReader { geo in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 20) {
                        ForEach(profiles) { profile in
                            ProfileCardViewV2(
                                name: profile.name,
                                isActive: profile.id == activeProfile?.id,
                                isKids: profile.settings.kind == .kids,
                                isLocked: profile.settings.isPinLocked,
                                metrics: metrics
                            ) {
                                choose(profile)
                            }
                        }
                        Button {
                            startAdd()
                        } label: {
                            ProfileCardShellV2(metrics: metrics) {
                                VStack(spacing: 14) {
                                    ZStack {
                                        Circle()
                                            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                                            .frame(width: metrics.avatar, height: metrics.avatar)
                                        Image(systemName: "plus")
                                            .font(.system(size: metrics.initialSize * 0.8))
                                    }
                                    .foregroundStyle(.secondary)
                                    Text("Add profile")
                                        .font(.system(size: metrics.nameSize))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .frame(minHeight: metrics.nameSize * 2.6,
                                               maxHeight: metrics.nameSize * 2.6)
                                    Text(" ")
                                        .font(.system(size: 13))
                                }
                                .padding(12)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    // Centred when they fit, scrollable when
                    // they do not - never a cluster on the side.
                    .frame(minWidth: geo.size.width)
                }
                }
                .frame(height: metrics.cardHeight + 16)

                Text("Profiles share your playlists — a profile only remembers which sources are shown and which filters are on. Pick one to continue; you can switch profiles any time in Settings → Profile.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 560)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Who's watching?")
            .sheet(isPresented: $showingAddProfile) {
                NavigationStack {
                    Form {
                        Section("Profile") {
                            TextField("Profile name", text: $newProfileName)
                            Picker("Kind", selection: $newKind) {
                                Text("Standard").tag(ProfileKindV2.standard)
                                Text("Kids").tag(ProfileKindV2.kids)
                            }
                            .pickerStyle(.segmented)
                            Text(newKind == .kids
                                 ? "Kids sees only titles and channels a parent approves, one by one. Adult categories are locked off. It starts empty."
                                 : "Sources and filters copy the profile on screen now. History starts empty.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Section("Profile PIN (optional)") {
                            SecureField("4 digits", text: $newPin)
                                .keyboardType(.numberPad)
                            Text("Locks this profile on every device. The parent PIN is separate, stays on this device, and can always unlock or reset it.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .navigationTitle("Add profile")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showingAddProfile = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Add") { addProfile(kind: newKind) }
                                .disabled(newProfileName.trimmingCharacters(in: .whitespaces).isEmpty
                                          || !(newPin.isEmpty || ProfilePinV2.isValidShape(newPin)))
                        }
                    }
                }
            }
            .alert(pinRequirement == .profileOrParent ? "Profile PIN" : "Parent PIN",
                   isPresented: $showingPin) {
                SecureField("PIN", text: $pinEntry).keyboardType(.numberPad)
                Button("Enter") { submitPin() }
                Button("Cancel", role: .cancel) {
                    pendingProfile = nil; pendingAdd = false; pinEntry = ""
                }
            } message: { Text(pinMessage) }
            .alert("Set parent PIN", isPresented: $showingParentPinSetup) {
                SecureField("4 or more digits", text: $parentPinEntry)
                    .keyboardType(.numberPad)
                Button("Save") { ParentPinV2.set(parentPinEntry); parentPinEntry = "" }
                Button("Later", role: .cancel) { parentPinEntry = "" }
            } message: {
                Text("It gates leaving Kids on this device and can unlock any profile. It never syncs.")
            }
        }
    }

    private func choose(_ profile: ViewingProfileV2) {
        let requirement = ProfilePinV2.requirement(
            fromKind: activeProfile?.settings.kind ?? .standard,
            toKind: profile.settings.kind,
            targetLocked: profile.settings.isPinLocked,
            parentPinSet: ParentPinV2.isSet)
        guard requirement != .none else { enter(profile); return }
        pendingProfile = profile
        pinRequirement = requirement
        pinEntry = ""
        pinMessage = requirement == .parent
            ? "Leaving the kids profile needs the parent PIN. It also unlocks \(profile.name)."
            : "\(profile.name) is locked. Enter its 4-digit PIN - the parent PIN works too."
        showingPin = true
    }

    private func enter(_ profile: ViewingProfileV2) {
        ProfileStoreV2.switchProfile(to: profile, profiles: profiles, context: modelContext)
        onChosen(profile)
    }

    private func startAdd() {
        if ProfilePinV2.addRequirement(
            activeKind: activeProfile?.settings.kind ?? .standard,
            parentPinSet: ParentPinV2.isSet) == .parent {
            pendingAdd = true
            pinRequirement = .parent
            pinEntry = ""
            pinMessage = "Adding a profile from a kids profile needs the parent PIN."
            showingPin = true
            return
        }
        showingAddProfile = true
    }

    private func submitPin() {
        if let pausedUntil, pausedUntil > Date() {
            pinMessage = "Too many wrong tries. Wait a few seconds."
            showingPin = true
            return
        }
        let parentOK = ParentPinV2.isSet && ParentPinV2.verify(pinEntry)
        let profileOK = pendingProfile.map {
            ProfilePinV2.verify(pin: pinEntry, record: $0.settings.accessPinRecord)
        } ?? false
        guard pinRequirement == .parent ? parentOK : (profileOK || parentOK) else {
            wrongAttempts += 1
            let pause = ProfilePinV2.pauseSeconds(wrongAttempts: wrongAttempts)
            if pause > 0 {
                pausedUntil = Date().addingTimeInterval(Double(pause))
                wrongAttempts = 0
            }
            pinEntry = ""
            pinMessage = pause > 0
                ? "That PIN didn't match. Entry is paused for 30 seconds."
                : "That PIN didn't match. Try again."
            showingPin = true
            return
        }
        wrongAttempts = 0
        pinEntry = ""
        if pendingAdd {
            pendingAdd = false
            showingAddProfile = true
            return
        }
        let profile = pendingProfile
        pendingProfile = nil
        if let profile { enter(profile) }
    }

    /// Lands on the gate ready to pick (not auto-entered:
    /// a new kids profile starts empty, and a locked one
    /// should prove its lock). First kids profile with no
    /// parent PIN on this device offers one now.
    private func addProfile(kind: ProfileKindV2) {
        let name = newProfileName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let firstKids = kind == .kids
            && !profiles.contains { $0.settings.kind == .kids }
        let profile = ViewingProfileV2(name: name)
        var settings = ProfileStoreV2.newProfileSettings(
            kind: kind, preserving: activeProfile)
        settings.accessPinRecord = ProfilePinV2.record(pin: newPin)
        profile.settings = settings
        modelContext.insert(profile)
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        newProfileName = ""; newPin = ""; newKind = .standard
        showingAddProfile = false
        if firstKids, !ParentPinV2.isSet { showingParentPinSetup = true }
    }
}

/// The shared card shape for the picker row: one fixed
/// size for profile cards and the "+" tile alike.
struct ProfileCardMetricsV2 {
    var cardWidth: CGFloat
    var cardHeight: CGFloat
    var avatar: CGFloat
    var initialSize: CGFloat
    var nameSize: CGFloat
}

private struct ProfileCardShellV2<Content: View>: View {
    let metrics: ProfileCardMetricsV2
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .frame(width: metrics.cardWidth, height: metrics.cardHeight)
            .clipped()
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}

/// One profile card: an initial mark in a circle, the
/// name, and — for the active profile — an accent ring
/// plus a checkmark badge.
private struct ProfileCardViewV2: View {
    let name: String
    let isActive: Bool
    var isKids: Bool = false
    var isLocked: Bool = false
    let metrics: ProfileCardMetricsV2
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ProfileCardShellV2(metrics: metrics) {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(isActive ? 0.9 : 0.35))
                            .frame(width: metrics.avatar, height: metrics.avatar)
                        Text(String(name.prefix(1)).uppercased())
                            .font(.system(size: metrics.initialSize, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    // Reserved two-line name region and a
                    // reserved Active line: every card's
                    // avatar sits at the same height whatever
                    // the name does.
                    Text(name)
                        .font(.system(
                            size: metrics.nameSize,
                            weight: isActive ? .semibold : .regular))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.center)
                        .frame(minHeight: metrics.nameSize * 2.6,
                               maxHeight: metrics.nameSize * 2.6)
                        .clipped()
                    if isActive {
                        Label(isKids ? "Active · Kids" : "Active", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    } else if isKids {
                        Label("Kids", systemImage: "figure.child")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    } else if isLocked {
                        Label("Locked", systemImage: "lock.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(" ").font(.system(size: 13))
                    }
                }
                .padding(12)
            }
            .overlay {
                if isActive {
                    RoundedRectangle(cornerRadius: 20)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

/// Who is watching, in the chrome (Dec 10, 2026, Eric:
/// "a way to show what profile a user is in" and "a logout
/// button"): a 30pt initial avatar - one small toolbar
/// item, because the iPad nav row already lost tabs to
/// crowding today - whose menu names the profile, says
/// Kids when it is one, and offers Switch profile, which
/// returns to Who's watching through the gate's own state.
struct ProfileIndicatorV2: View {
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @AppStorage(AppSettingsKey.activeProfileId) private var activeId: String = ""

    private var active: ViewingProfileV2? {
        profiles.first { $0.id == activeId } ?? profiles.first
    }

    var body: some View {
        if let active {
            Menu {
                Text(active.settings.kind == .kids
                    ? "Watching as \(active.name) (Kids)"
                    : "Watching as \(active.name)")
                Button {
                    NotificationCenter.default.post(
                        name: .iptvSwitchProfileRequested, object: nil)
                } label: {
                    Label("Switch profile", systemImage: "person.2.swap")
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.9))
                        .frame(width: 30, height: 30)
                    Text(String(active.name.prefix(1)).uppercased())
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
            }
            .accessibilityLabel("Profile: \(active.name). Switch profile")
        }
    }
}

/// Approve this title/channel for a kids profile, from a
/// standard profile (Dec 10, 2026) - the favourites-like
/// action Eric asked for, on the detail cards. One entry
/// per kids profile, checkmarked when approved; tapping
/// again un-approves. Invisible when there is no kids
/// profile or when a kids profile is active (children do
/// not approve their own content).
struct ApproveForKidsV2: View {
    let key: String
    let isFilm: Bool
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeKind: String = "standard"

    private var kidsProfiles: [ViewingProfileV2] {
        profiles.filter { $0.settings.kind == .kids }
    }

    var body: some View {
        if activeKind != ProfileKindV2.kids.rawValue, !kidsProfiles.isEmpty {
            Menu {
                ForEach(kidsProfiles) { profile in
                    let approved = (isFilm
                        ? profile.settings.approvedFilmKeys
                        : profile.settings.approvedChannelKeys).contains(key)
                    Button {
                        toggle(profile)
                    } label: {
                        Label(
                            approved ? "Approved for \(profile.name)"
                                : "Approve for \(profile.name)",
                            systemImage: approved
                                ? "checkmark.circle.fill" : "figure.child")
                    }
                }
            } label: {
                Label("Approve for Kids", systemImage: "figure.child")
            }
        }
    }

    private func toggle(_ profile: ViewingProfileV2) {
        var settings = profile.settings
        if isFilm {
            settings.approvedFilmKeys = settings.approvedFilmKeys.contains(key)
                ? settings.approvedFilmKeys.filter { $0 != key }
                : settings.approvedFilmKeys + [key]
        } else {
            settings.approvedChannelKeys = settings.approvedChannelKeys.contains(key)
                ? settings.approvedChannelKeys.filter { $0 != key }
                : settings.approvedChannelKeys + [key]
        }
        profile.settings = settings
        // A newly approved channel owes its guide: the
        // last EPG load may have skipped its category.
        if !isFilm, settings.approvedChannelKeys.contains(key),
           let slug = FavoritesScopeV2.slug(ofChannelKey: key),
           let playlist = (try? modelContext.fetch(
               FetchDescriptor<PlaylistV2>(
                   predicate: #Predicate { $0.slug == slug })))?.first {
            playlist.epgRefetchOwed = true
        }
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }
}
#endif // os(iOS)
