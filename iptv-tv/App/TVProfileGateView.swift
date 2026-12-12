// TVProfileGateView.swift
//
// Who's watching on the Apple TV (Eric, Dec 10, 2026
// 20:48: "the Apple TV version also doesn't seem to have
// the profile screen?"). He was right: TV entry went
// setup copy -> Default -> seed -> sync -> straight into
// the tabs in whatever profile was last active. Profile
// switching existed only buried in Settings -> Profile
// (76pt avatars, real but undiscoverable), the Guide
// header name was not focusable, and there was no PIN.
// The TV is the shared family screen; the gate matters
// more here, especially kids.
//
// Cold launch shows this gate (iOS parity); warm resume
// keeps the session. Big focusable cards, kids kind
// named, one-profile still a card (never zero focusable).
// Leaving a kids profile for a standard one asks the
// parent PIN when one is set on THIS TV (per device,
// salted hash in Keychain, never synced); no PIN yet and
// a kids profile exists offers setting one here.
// Approved-only is enforced by the catalog filters as
// before - the gate changes who, never what kids may see.
//
// After the pick, the preload window (Eric 20:49: use
// that load time to get the favourites loaded): local
// work always, owed-guide network up to the budget, then
// land with Loading... rows and finish in background.
// Never an artificial hold, never a hostage.

#if os(tvOS)
import SwiftUI
import SwiftData

struct TVProfileGateView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @Query private var favorites: [FavoriteV2]
    @EnvironmentObject private var runner: GuideLoadRunner

    /// The window's work and models (ProfilePreloadV2).
    let preload: TVProfilePreloadV2
    @ObservedObject private var preloadLog = ProfilePreloadLogV2.shared
    /// A seed-only TV whose iCloud profiles had not
    /// arrived inside the gate's bounded wait says so;
    /// the query above puts them on screen when they land.
    @ObservedObject private var icloudSync = ICloudSettingsSync.shared
    /// Called once a profile is chosen and the preload
    /// budget is spent or the work is done.
    let onChosen: () -> Void

    @State private var pendingProfile: ViewingProfileV2?
    @State private var pinEntry = ""
    @State private var pinMessage: String?
    @State private var settingPin = false
    @State private var pinRequirement: ProfilePinV2.Requirement = .none
    @State private var pendingAdd = false
    @State private var addingProfile = false
    @State private var newName = ""
    @State private var newKind: ProfileKindV2 = .standard
    @State private var newPin = ""
    @State private var addMessage: String?
    @State private var wrongAttempts = 0
    @State private var pausedUntil: Date?
    @State private var loadingLine: String?
    @State private var approveNowProfile: ViewingProfileV2?
    @State private var approveNowNeedsPin = false
    @State private var newParentId = ""
    @State private var suggestedParentPin = ""
    /// The household's first parent PIN (ParentControlsV2).
    @State private var newParentPin = ""
    @FocusState private var focusedId: String?
    @Namespace private var gateFocusScope

    /// What should hold focus, for whichever gate screen
    /// is up (Dec 10, 2026 21:43, Eric on the real TV:
    /// "no profiles highlighted", remote dead). Root
    /// cause: focus was assigned ONCE, in the gate's
    /// onAppear - which at cold launch can run before
    /// the @Query has profiles and before the focus
    /// engine will take an assignment - with no
    /// prefersDefaultFocus, no focus scope, and no retry
    /// when the cards arrived. A nil or dropped
    /// assignment left a screen of buttons with nothing
    /// focused, and .card over black gave no ring worth
    /// seeing even when focus existed. Now: a focus
    /// scope, the last profile preferred by default, a
    /// task that re-assigns focus whenever the screen or
    /// the profile list changes (after a beat, so the
    /// engine is ready), and a card style with an
    /// unmistakable ring and scale.
    private var focusKey: String {
        if loadingLine != nil { return "loading" }
        if pendingProfile != nil || settingPin || pendingAdd { return "pin" }
        if addingProfile { return "add" }
        return "gate|" + profiles.map(\.id).joined(separator: ",")
    }

    private var defaultFocusId: String? {
        if loadingLine != nil { return "loading" }
        if pendingProfile != nil || settingPin || pendingAdd { return "pin-1" }
        if addingProfile { return "add-standard" }
        return active?.id ?? profiles.first?.id ?? "add-profile"
    }

    private var active: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let loadingLine {
                VStack(spacing: 24) {
                    ProgressView()
                    Text(preloadLog.currentLine ?? loadingLine)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                    // The focus stop, and a real one: the
                    // window is spent by default, never a
                    // hostage (Eric, Dec 10, 2026).
                    Button("Start now") {
                        preload.completion.skipped = true
                    }
                    .focused($focusedId, equals: "loading")
                }
            } else if pendingProfile != nil || settingPin || pendingAdd {
                pinPad
            } else if addingProfile {
                addFlow
            } else {
                gate
            }
        }
        .focusScope(gateFocusScope)
        .task(id: focusKey) {
            // A beat for the focus engine and the cards
            // to exist, then land focus - and land it
            // again if the first assignment was dropped.
            // Focus left over from the previous screen
            // (a profile id on the PIN pad) counts as no
            // focus: re-land it on this screen's default.
            let valid: Set<String> = {
                if loadingLine != nil { return ["loading"] }
                if pendingProfile != nil || settingPin || pendingAdd {
                    return Set((0...9).map { "pin-\($0)" })
                        .union(["pin-delete", "pin-enter", "pin-back"])
                }
                if addingProfile { return ["add-standard"] }
                return Set(profiles.map(\.id) + ["add-profile"])
            }()
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled { return }
                if let focusedId, valid.contains(focusedId) { break }
                focusedId = defaultFocusId
            }
        }
        .onExitCommand {
            // Menu goes BACK a screen, never out of the
            // app mid-gate.
            if pendingProfile != nil || settingPin || pendingAdd {
                pendingProfile = nil; settingPin = false; pendingAdd = false
                pinEntry = ""; pinMessage = nil; focusedId = nil
            } else if addingProfile {
                addingProfile = false; addMessage = nil; focusedId = nil
            }
        }
        .sheet(item: $approveNowProfile) { kid in
            KidsParentApprovalGateV2(
                profile: kid, requiresPin: approveNowNeedsPin)
        }
    }

    private var gate: some View {
        VStack(spacing: 48) {
            Text("Who is watching?")
                .font(.system(size: 56, weight: .bold))
                .foregroundStyle(.white)
            if profiles.isEmpty {
                ProgressView("Loading profiles…")
                Button("Continue") { onChosen() }
                    .focused($focusedId, equals: "add-profile")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 40) {
                    ForEach(profiles) { profile in
                        profileCard(profile)
                    }
                    // Add profile (Eric, Dec 10, 2026 21:14 -
                    // tonight's gate shipped without it, and TV
                    // Settings could only add a name-only
                    // standard profile, so there was NO way to
                    // create a kids profile on the TV).
                    Button { startAdd() } label: {
                        VStack(spacing: 18) {
                            ZStack {
                                Circle().strokeBorder(
                                    style: StrokeStyle(lineWidth: 3, dash: [8, 7]))
                                    .frame(width: 180, height: 180)
                                Image(systemName: "plus")
                                    .font(.system(size: 70, weight: .semibold))
                            }
                            .foregroundStyle(.secondary)
                            Text("Add profile")
                                .font(.system(size: 34, weight: .semibold))
                            Text("Standard or Kids")
                                .font(.system(size: 24))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 240, height: 320)
                    }
                    .buttonStyle(TVProfileCardButtonStyle())
                    .focused($focusedId, equals: "add-profile")
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 24)
                }
                .focusSection()
                // No free-standing "set a parent PIN" button
                // (Dec 11, 2026): setup is asked when an
                // adult profile opens (pick), not offered to
                // whoever is holding the remote.
                if icloudSync.profilesMayStillArrive {
                    Text("Still checking iCloud for your profiles - they will appear here when they arrive.")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                }
                Text("Switch any time in Settings → Profiles.")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(64)
    }

    private func profileCard(_ profile: ViewingProfileV2) -> some View {
        Button {
            pick(profile)
        } label: {
            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.9))
                        .frame(width: 180, height: 180)
                    Text(String(profile.name.prefix(1)).uppercased())
                        .font(.system(size: 80, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Text(profile.name)
                    .font(.system(size: 34, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if profile.settings.isPinLocked {
                        Image(systemName: "lock.fill")
                    }
                    Text(profile.settings.kind == .kids ? "Kids" : " ")
                }
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            }
            .frame(width: 240, height: 320)
        }
        .buttonStyle(TVProfileCardButtonStyle())
        .focused($focusedId, equals: profile.id)
        .prefersDefaultFocus(
            profile.id == (active?.id ?? profiles.first?.id),
            in: gateFocusScope)
    }

    private var pinPad: some View {
        VStack(spacing: 28) {
            Text(settingPin ? "Set parent PIN" : (pinRequirement == .profileOrParent ? "Profile PIN" : "Parent PIN"))
                .font(.system(size: 44, weight: .bold))
                .foregroundStyle(.white)
            Text(pinEntry.isEmpty ? "—" : String(repeating: "•", count: pinEntry.count))
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
            if let pinMessage {
                Text(pinMessage).font(.system(size: 24)).foregroundStyle(.secondary)
            }
            VStack(spacing: 16) {
                ForEach(0..<3, id: \.self) { row in
                    HStack(spacing: 16) {
                        ForEach(1...3, id: \.self) { column in
                            digitButton(row * 3 + column)
                        }
                    }
                }
                HStack(spacing: 16) {
                    // Every key bound to the ONE focus
                    // state (Dec 11, 2026): Delete / Enter /
                    // Back were unbound here, so the focus
                    // engine's highlight and the tracked
                    // focus parted company and digits kept
                    // stale highlights.
                    Button("Delete") {
                        if !pinEntry.isEmpty { pinEntry.removeLast() }
                    }
                    .focused($focusedId, equals: "pin-delete")
                    digitButton(0)
                    Button("Enter") { submitPin() }
                        .buttonStyle(.borderedProminent)
                        .focused($focusedId, equals: "pin-enter")
                }
                Button("Back") {
                    pendingProfile = nil
                    pendingAdd = false
                    settingPin = false
                    pinEntry = ""
                    pinMessage = nil
                }
                .focused($focusedId, equals: "pin-back")
            }
            .focusSection()
        }
        .padding(64)
    }

    private func digitButton(_ digit: Int) -> some View {
        Button("\(digit)") {
            if pinEntry.count < 8 { pinEntry += String(digit) }
        }
        .frame(width: 110)
        .focused($focusedId, equals: "pin-\(digit)")
        .prefersDefaultFocus(digit == 1, in: gateFocusScope)
    }

    private func pick(_ profile: ViewingProfileV2) {
        // The legacy household (Dec 11, 2026): kids exist,
        // no parent PIN does, and an adult profile is being
        // opened - set the PIN first, then pick again. A
        // kids profile is never asked; approved content
        // stays frictionless and setup is not a kid's door.
        if ParentControlsV2.adultEntryNeedsPinSetup(
            targetKind: profile.settings.kind,
            hasKids: profiles.contains { $0.settings.kind == .kids },
            parentPinSet: ParentPinV2.isSet) {
            pinEntry = ""
            pinMessage = "This household has a kids profile and no parent PIN yet. Choose at least 4 digits - it locks Settings and the way out of a kids profile. Then pick your profile again."
            settingPin = true
            return
        }
        let requirement = ProfilePinV2.requirement(
            fromKind: active?.settings.kind ?? .standard,
            toKind: profile.settings.kind,
            targetLocked: profile.settings.isPinLocked,
            parentPinSet: ParentPinV2.isSet,
            requirePinToSwitch: active?.settings.requirePinToSwitchProfiles ?? false)
        guard requirement != .none else { choose(profile); return }
        pendingProfile = profile
        pinRequirement = requirement
        pinEntry = ""
        pinMessage = requirement == .parent
            ? "Leaving the kids profile needs the parent PIN. It also unlocks \(profile.name)."
            : "\(profile.name) is locked. Enter its 4-digit PIN - the parent PIN works too."
    }

    private func startAdd() {
        if ProfilePinV2.addRequirement(
            activeKind: active?.settings.kind ?? .standard,
            parentPinSet: ParentPinV2.isSet) == .parent {
            pendingAdd = true
            pinRequirement = .parent
            pinEntry = ""
            pinMessage = "Adding a profile from a kids profile needs the parent PIN."
            return
        }
        addingProfile = true; focusedId = nil
    }

    private var addFlow: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 28) {
            Text("Add profile")
                .font(.system(size: 48, weight: .bold)).foregroundStyle(.white)
            TextField("Profile name", text: $newName)
                .frame(width: 700)
            HStack(spacing: 20) {
                Button {
                    newKind = .standard
                } label: {
                    Label("Standard", systemImage: newKind == .standard
                          ? "checkmark.circle.fill" : "person")
                }
                .focused($focusedId, equals: "add-standard")
                .prefersDefaultFocus(true, in: gateFocusScope)
                Button {
                    newKind = .kids
                } label: {
                    Label("Kids", systemImage: newKind == .kids
                          ? "checkmark.circle.fill" : "figure.child")
                }
            }
            if newKind == .kids {
                KidsParentPickerV2(
                    profiles: profiles, parentId: $newParentId,
                    suggestedParentPin: $suggestedParentPin)
                    .frame(width: 900, alignment: .leading)
                if !ParentPinV2.isSet {
                    Text("A kids profile needs a parent PIN: it locks Settings and the way out of the kids profile, and gates approving content. One PIN for the household, synced as a salted hash.")
                        .font(.system(size: 24)).foregroundStyle(.secondary)
                        .frame(width: 900, alignment: .leading)
                    SecureField("Parent PIN, at least 4 digits (required)",
                                text: $newParentPin)
                        .frame(width: 700)
                }
            }
            Text(newKind == .kids
                 ? "Only titles and channels the parent approves, one by one. Adult categories are locked off. It starts empty — approving content is the next step, right after this."
                 : "Sources and filters copy the profile on screen now. History starts empty.")
                .font(.system(size: 24)).foregroundStyle(.secondary)
                .frame(width: 900, alignment: .leading)
            TextField("Optional 4-digit profile PIN", text: $newPin)
                .frame(width: 700)
            Text("A profile PIN locks this profile on every device. The parent PIN is separate, stays on this TV, and can always unlock or reset it.")
                .font(.system(size: 22)).foregroundStyle(.secondary)
                .frame(width: 900, alignment: .leading)
            if let addMessage {
                Text(addMessage).font(.system(size: 24)).foregroundStyle(.red)
            }
            HStack(spacing: 20) {
                Button("Add profile") { createProfile() }
                    .buttonStyle(.borderedProminent)
                Button("Back") { addingProfile = false; addMessage = nil }
            }
        }
        .padding(64)
        .focusSection()
        }
    }

    private func createProfile() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { addMessage = "Give the profile a name."; return }
        guard newPin.isEmpty || ProfilePinV2.isValidShape(newPin) else {
            addMessage = "A profile PIN is exactly 4 digits, or leave it empty."
            return
        }
        guard suggestedParentPin.isEmpty
                || ProfilePinV2.isValidShape(suggestedParentPin) else {
            addMessage = "The suggested parent profile PIN is exactly 4 digits, or leave it empty."
            return
        }
        if newKind == .kids, !ParentControlsV2.kidCreationAllowed(
            parentPinSet: ParentPinV2.isSet, offeredPin: newParentPin) {
            addMessage = "A kids profile needs a parent PIN of at least 4 digits."
            return
        }
        if newKind == .kids, !ParentPinV2.isSet {
            ParentPinV2.set(newParentPin)
        }
        let profile: ViewingProfileV2
        if newKind == .kids {
            guard let parent = KidsParentV2.standards(profiles)
                .first(where: { $0.id == newParentId })
                ?? KidsParentV2.standards(profiles).first else {
                addMessage = "A kid needs a standard profile as their parent. Add one first."
                return
            }
            profile = KidsParentV2.createKid(
                name: name, parent: parent, kidPin: newPin,
                suggestedParentPin: suggestedParentPin, context: modelContext)
        } else {
            profile = ViewingProfileV2(name: name)
            var settings = ProfileStoreV2.newProfileSettings(
                kind: .standard, preserving: active)
            settings.accessPinRecord = ProfilePinV2.record(pin: newPin)
            settings = ProfileStoreV2.copyingSourceSwitches(
                settings, from: active, context: modelContext)
            profile.settings = settings
            modelContext.insert(profile)
            try? modelContext.save()
            NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        }
        newName = ""; newPin = ""; newKind = .standard; addMessage = nil; suggestedParentPin = ""
        addingProfile = false
        // A new kids profile's next step is approving
        // content, offered now instead of dropping the
        // parent into an empty profile to figure out
        // (Eric, Dec 10, 2026 21:33). No parent PIN on
        // this TV yet: the approval door sets one first.
        if profile.settings.kind == .kids {
            approveNowNeedsPin = !ParentPinV2.isSet
            approveNowProfile = profile
        }
    }

    private func submitPin() {
        if let pausedUntil, pausedUntil > Date() {
            pinMessage = "Too many wrong tries. Wait a few seconds."
            return
        }
        if settingPin {
            guard ParentPinV2.isValidShape(pinEntry) else {
                pinMessage = "At least 4 digits."
                return
            }
            ParentPinV2.set(pinEntry)
            settingPin = false
            pinEntry = ""
            pinMessage = nil
            return
        }
        let parentOK = ParentPinV2.isSet && ParentPinV2.verify(pinEntry)
        let profileOK = pendingProfile.map {
            ProfilePinV2.verify(pin: pinEntry, record: $0.settings.accessPinRecord)
        } ?? false
        let ok = pinRequirement == .parent ? parentOK : (profileOK || parentOK)
        guard ok else {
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
            return
        }
        wrongAttempts = 0
        pinEntry = ""
        pinMessage = nil
        if pendingAdd {
            pendingAdd = false
            addingProfile = true; focusedId = nil
            return
        }
        let profile = pendingProfile
        pendingProfile = nil
        if let profile { choose(profile) }
    }

    /// Switch, then spend the loading window on this
    /// profile's favourites first: local count/rows are
    /// setup-scale (instant), owed guides fetch through
    /// the one runner (tier one = this profile's
    /// favourites, single-flight with launch loads) up
    /// to the budget, then land either way.
    private func choose(_ profile: ViewingProfileV2) {
        ProfileStoreV2.switchProfile(
            to: profile, profiles: profiles, context: modelContext)
        let kids = profile.settings.kind == .kids
        let ready = kids
            ? profile.settings.approvedChannelKeys.count
            : favorites.filter { $0.profileId == profile.id }.count
        loadingLine = PreloadBudgetV2.statusLine(
            favoritesReady: ready, kids: kids, guideLoading: true)
        // The window, actually used (Eric, Dec 10, 2026
        // 23:02: "it lands almost immediately, we don't
        // even use it"). This used to call ONLY
        // fetchOwedGuides(), which returns in
        // milliseconds on a normal launch - no scan, no
        // rows, no guide data, and the Guide owed all of
        // it on landing. Now the preload runs the core
        // first in the tabs' own models (ProfilePreloadV2),
        // owed guides fetch beside it through the one
        // runner, and neither is ever awaited by the gate:
        // the budget polls flags, 10 seconds for the
        // window, 15 only if the core is still owed,
        // Start now at once.
        preload.start(profileName: profile.name)
        Task { @MainActor in await runner.fetchOwedGuides() }
        let completion = preload.completion
        Task { @MainActor in
            await PreloadBudgetV2.landWithin(
                seconds: PreloadBudgetV2.windowSeconds,
                completion: completion,
                coreSeconds: PreloadBudgetV2.coreSeconds)
            ProfilePreloadLogV2.shared.noteLanding(owed: preload.coreOwed)
            loadingLine = nil
            onChosen()
        }
    }
}

/// The gate card's focus treatment: a bright ring, a
/// filled ground and a real scale-up, readable from a
/// couch. .card over a black ZStack was a subtle tint
/// at best - Eric could not tell whether anything was
/// highlighted, because effectively nothing looked it.
struct TVProfileCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVProfileCardBody(
            label: configuration.label, isPressed: configuration.isPressed)
    }
}

private struct TVProfileCardBody<Label: View>: View {
    let label: Label
    let isPressed: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        label
                .background(
                    RoundedRectangle(cornerRadius: 28)
                        .fill(isFocused ? Color.white.opacity(0.18)
                              : Color.white.opacity(0.06)))
                .overlay(
                    RoundedRectangle(cornerRadius: 28)
                        .strokeBorder(isFocused ? Color.white : Color.clear,
                                      lineWidth: 6))
                .scaleEffect(isFocused ? 1.08 : 1.0)
                .opacity(isPressed ? 0.7 : 1.0)
                .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}

#endif // os(tvOS)
