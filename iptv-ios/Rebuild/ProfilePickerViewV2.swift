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

    @State private var showingAddProfile = false
    @State private var newProfileName = ""

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(profiles) { profile in
                            ProfileCardViewV2(
                                name: profile.name,
                                isActive: profile.id == activeProfile?.id
                            ) {
                                choose(profile)
                            }
                        }
                        Button {
                            showingAddProfile = true
                        } label: {
                            ProfileCardShellV2 {
                                VStack(spacing: 10) {
                                    ZStack {
                                        Circle()
                                            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                            .frame(width: 56, height: 56)
                                        Image(systemName: "plus")
                                            .font(.title3)
                                    }
                                    .foregroundStyle(.secondary)
                                    Text("Add profile")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                }

                Text("Profiles share your playlists — a profile only remembers which sources are shown and which filters are on. Pick one to continue; you can switch profiles any time in Settings → Profile.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Who's watching?")
            .alert("Add profile", isPresented: $showingAddProfile) {
                TextField("Profile name", text: $newProfileName)
                Button("Add") { addProfile() }
                Button("Cancel", role: .cancel) { newProfileName = "" }
            } message: {
                Text("The new profile starts as a copy of the settings on screen now.")
            }
        }
    }

    private func choose(_ profile: ViewingProfileV2) {
        ProfileStoreV2.switchProfile(to: profile, profiles: profiles, context: modelContext)
        onChosen(profile)
    }

    /// Same as Settings' Add profile: a new profile
    /// starting as a copy of the current settings,
    /// switched to at once — and that switch is the
    /// choice, so the gate records it.
    private func addProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let profile = ViewingProfileV2(name: name)
        profile.settings = ProfileStoreV2.snapshotCurrentSettings(preserving: activeProfile)
        modelContext.insert(profile)
        try? modelContext.save()
        newProfileName = ""
        ProfileStoreV2.switchProfile(to: profile, profiles: profiles + [profile], context: modelContext)
        onChosen(profile)
    }
}

/// The shared card shape for the picker row: one fixed
/// size for profile cards and the "+" tile alike.
private struct ProfileCardShellV2<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .frame(width: 116, height: 148)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

/// One profile card: an initial mark in a circle, the
/// name, and — for the active profile — an accent ring
/// plus a checkmark badge.
private struct ProfileCardViewV2: View {
    let name: String
    let isActive: Bool
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ProfileCardShellV2 {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(isActive ? 0.9 : 0.35))
                            .frame(width: 56, height: 56)
                        Text(String(name.prefix(1)).uppercased())
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    Text(name)
                        .font(.subheadline.weight(isActive ? .semibold : .regular))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if isActive {
                        Label("Active", systemImage: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(10)
            }
            .overlay {
                if isActive {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
#endif // os(iOS)
