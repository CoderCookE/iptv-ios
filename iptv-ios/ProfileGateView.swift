// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// ProfileGateView.swift
//
// First-launch profile picker.
//
// On first launch — when no profile has been chosen yet — the app
// shows the profile picker before the Guide / tab UI, so the user
// picks a profile before entering the app. Once a profile is
// chosen, the choice is persisted (AppSettingsKey.profileChosen)
// and later launches go straight into ContentView as before; the
// picker is never shown again.
//
// An upgrade is not a first launch: a profile was already active
// before this feature existed, so that counts as the choice and
// the picker is skipped silently — the user is never prompted for
// a decision they already made. The flag is local-only and not
// synced: a fresh install on another device asks again.
//
// Deliberately separate from ContentView: the tab shell keeps
// working exactly as before, and profile switching in Settings
// (ProfileStore.switchProfile) is untouched — the picker just
// calls the same switch, then records the choice.

import SwiftUI
import SwiftData

struct ProfileGateView: View {
    @Environment(\.modelContext) private var modelContext
    @AppStorage(AppSettingsKey.profileChosen) private var profileChosen = false
    @State private var needsPicker = false

    var body: some View {
        Group {
            if profileChosen {
                ContentView()
            } else if needsPicker {
                ProfilePickerView {
                    profileChosen = true
                }
            } else {
                ProgressView("Loading…")
            }
        }
        .task {
            resolveGate()
        }
    }

    /// Decide once, at launch, whether this is a first launch.
    /// Runs on the main actor (a .task on a View is main-actor
    /// isolated), so the UserDefaults reads and the profile
    /// creation below are safe here.
    @MainActor
    private func resolveGate() {
        guard !profileChosen else { return }
        if ProfileStore.activeProfileId != nil {
            // A profile was already active — an upgrade, or a
            // profile restored before this gate ran. That is the
            // choice: record it and go straight in, no prompt.
            profileChosen = true
            return
        }
        // Fresh install: no profile was ever active. Make sure the
        // Default profile exists so the picker always has at
        // least one row, then show it.
        ProfileStore.ensureDefaultProfile(context: modelContext)
        needsPicker = true
    }
}

/// The first-launch picker itself: the profiles, a tap to choose
/// one, and the same "Add profile…" flow Settings has. Choosing
/// switches to that profile (ProfileStore.switchProfile, the same
/// call Settings uses) and the gate records the choice, so the
/// app opens on that profile from then on.
struct ProfilePickerView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfile.createdAt) private var profiles: [ViewingProfile]
    var onChosen: () -> Void

    @State private var showingAddProfile = false
    @State private var newProfileName = ""

    private var activeProfile: ViewingProfile? {
        ProfileStore.activeProfile(profiles: profiles)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(profiles) { profile in
                        Button {
                            choose(profile)
                        } label: {
                            HStack {
                                Text(profile.name)
                                Spacer()
                                if profile.id == activeProfile?.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Who's watching?")
                } footer: {
                    Text("Profiles share your playlists — a profile only remembers which sources are shown and which filters are on. Pick one to continue; you can switch profiles any time in Settings → Profile.")
                }

                Section {
                    Button("Add profile…") { showingAddProfile = true }
                }
            }
            .navigationTitle("Choose a profile")
            .alert("Add profile", isPresented: $showingAddProfile) {
                TextField("Profile name", text: $newProfileName)
                Button("Add") { addProfile() }
                Button("Cancel", role: .cancel) { newProfileName = "" }
            } message: {
                Text("The new profile starts as a copy of the settings on screen now.")
            }
        }
    }

    private func choose(_ profile: ViewingProfile) {
        ProfileStore.switchProfile(to: profile, profiles: profiles, context: modelContext)
        onChosen()
    }

    /// Same as Settings' Add profile: a new profile starting as a
    /// copy of the current settings, switched to at once — and
    /// that switch is the choice, so the gate records it.
    private func addProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let profile = ViewingProfile(
            name: name,
            settings: ProfileStore.snapshotCurrentSettings(preserving: activeProfile))
        modelContext.insert(profile)
        try? modelContext.save()
        newProfileName = ""
        ProfileStore.switchProfile(to: profile, profiles: profiles + [profile], context: modelContext)
        onChosen()
    }
}

#Preview {
    ProfileGateView()
        .modelContainer(for: [UserPlaylist.self, OnDemandSource.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self, ViewingProfile.self], inMemory: true)
}

#endif // os(iOS)
