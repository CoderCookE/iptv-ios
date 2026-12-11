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
    @State private var loadingLine: String?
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
            } else if pendingProfile != nil || settingPin {
                pinPad
            } else {
                gate
            }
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
                Text(profile.settings.kind == .kids ? "Kids" : " ")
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
            Text(settingPin ? "Set parent PIN" : "Parent PIN")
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
        let fromKind = active?.settings.kind ?? .standard
        if TvPinGateV2.needsPin(
            fromKind: fromKind, toKind: profile.settings.kind,
            pinSet: ParentPinV2.isSet) {
            pendingProfile = profile
            pinEntry = ""
            pinMessage = "Leaving the kids profile needs the parent PIN."
            return
        }
        choose(profile)
    }

    private func submitPin() {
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
        guard ParentPinV2.verify(pinEntry) else {
            pinEntry = ""
            pinMessage = "That PIN didn't match. Try again."
            return
        }
        let profile = pendingProfile
        pendingProfile = nil
        pinEntry = ""
        pinMessage = nil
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
