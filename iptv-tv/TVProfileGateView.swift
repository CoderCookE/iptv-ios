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
    @FocusState private var focusedId: String?

    private var active: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let loadingLine {
                VStack(spacing: 24) {
                    ProgressView()
                    Text(loadingLine)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
            } else if pendingProfile != nil || settingPin || pendingAdd {
                pinPad
            } else if addingProfile {
                addFlow
            } else {
                gate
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
            } else {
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
                    .buttonStyle(.card)
                }
                .focusSection()
                if profiles.contains(where: { $0.settings.kind == .kids }),
                   !ParentPinV2.isSet {
                    Button("Set a parent PIN on this TV") {
                        pinEntry = ""
                        pinMessage = "Choose a PIN of at least 4 digits. It stays on this TV."
                        settingPin = true
                    }
                }
                Text("Switch any time in Settings → Profile.")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(64)
        .onAppear { focusedId = active?.id ?? profiles.first?.id }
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
        .buttonStyle(.card)
        .focused($focusedId, equals: profile.id)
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
                    Button("Delete") {
                        if !pinEntry.isEmpty { pinEntry.removeLast() }
                    }
                    digitButton(0)
                    Button("Enter") { submitPin() }
                        .buttonStyle(.borderedProminent)
                }
                Button("Back") {
                    pendingProfile = nil
                    pendingAdd = false
                    settingPin = false
                    pinEntry = ""
                    pinMessage = nil
                }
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
    }

    private func pick(_ profile: ViewingProfileV2) {
        let requirement = ProfilePinV2.requirement(
            fromKind: active?.settings.kind ?? .standard,
            toKind: profile.settings.kind,
            targetLocked: profile.settings.isPinLocked,
            parentPinSet: ParentPinV2.isSet)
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
        addingProfile = true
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
            addingProfile = true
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
            : favorites.count
        loadingLine = PreloadBudgetV2.statusLine(
            favoritesReady: ready, kids: kids, guideLoading: true)
        Task { @MainActor in
            let work = Task { await runner.fetchOwedGuides() }
            let started = Date()
            while !work.isCancelled {
                let elapsed = Date().timeIntervalSince(started)
                // Poll the budget; the fetch itself keeps
                // running in the runner after we land.
                if elapsed >= PreloadBudgetV2.networkSeconds { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
                if await isFinished(work) { break }
            }
            loadingLine = nil
            onChosen()
        }
    }

    private func isFinished(_ task: Task<Void, Never>) async -> Bool {
        // A finished task returns immediately; race it
        // against a beat rather than blocking the gate.
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}
#endif // os(tvOS)
