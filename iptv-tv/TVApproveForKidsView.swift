// TVApproveForKidsView.swift
//
// Approve a title or channel for a kids profile on the
// Apple TV (Dec 10, 2026). This was missing entirely:
// kids existed in the model and sync, the TV gate named
// them, and there was no way on the TV to create one or
// approve anything for one. Per title, always - Eric
// vetoed show-level approval, so episodes are approved
// one by one from the episode itself. Invisible in a
// kids profile: children do not approve their own content.

#if os(tvOS)
import SwiftUI
import SwiftData

struct TVApproveForKidsView: View {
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
            VStack(alignment: .leading, spacing: 12) {
                Text("Kids").font(.title2).bold()
                ForEach(kidsProfiles) { profile in
                    let approved = (isFilm
                        ? profile.settings.approvedFilmKeys
                        : profile.settings.approvedChannelKeys).contains(key)
                    Button {
                        toggle(profile)
                    } label: {
                        Label(
                            approved
                                ? "Approved for \(profile.name) — select to remove"
                                : "Approve for \(profile.name)",
                            systemImage: approved
                                ? "checkmark.circle.fill" : "figure.child")
                    }
                }
            }
            .focusSection()
        }
    }

    private func toggle(_ profile: ViewingProfileV2) {
        KidsApprovalV2.toggle(
            key: key, isFilm: isFilm, profile: profile, context: modelContext)
    }
}

/// The long-press menu's half: same buttons, no heading.
struct TVApproveForKidsMenuItems: View {
    let key: String
    let isFilm: Bool
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeKind: String = "standard"

    var body: some View {
        if activeKind != ProfileKindV2.kids.rawValue {
            ForEach(profiles.filter { $0.settings.kind == .kids }) { profile in
                let approved = (isFilm
                    ? profile.settings.approvedFilmKeys
                    : profile.settings.approvedChannelKeys).contains(key)
                Button(approved
                       ? "Remove approval for \(profile.name)"
                       : "Approve for \(profile.name)") {
                    KidsApprovalV2.toggle(
                        key: key, isFilm: isFilm,
                        profile: profile, context: modelContext)
                }
            }
        }
    }
}
#endif // os(tvOS)
