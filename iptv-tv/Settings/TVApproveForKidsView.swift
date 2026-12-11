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

    /// This parent's kids, day to day (KidsParentV2).
    /// Another adult uses the parent-control PIN in
    /// Settings; approval buttons never guess.
    private var kidsProfiles: [ViewingProfileV2] {
        guard let active = ProfileStoreV2.activeProfile(profiles: profiles)
        else { return [] }
        return KidsParentV2.kids(of: active, in: profiles)
    }

    var body: some View {
        if activeKind != ProfileKindV2.kids.rawValue, !kidsProfiles.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Approve for a kid").font(.title2).bold()
                Text("Each kid has their own list. Approving here changes only that kid's profile.").font(.callout).foregroundStyle(.secondary)
                ForEach(kidsProfiles) { profile in
                    let approved = (isFilm
                        ? profile.settings.approvedFilmKeys
                        : profile.settings.approvedChannelKeys).contains(key)
                    Button {
                        toggle(profile)
                    } label: {
                        Label(
                            KidsApprovalLogicV2.actionTitle(
                                name: profile.name, approved: approved),
                            systemImage: approved
                                ? "checkmark.circle.fill" : "figure.child")
                    }
                }
                if isFilm {
                    ForEach(kidsProfiles) { profile in
                        let hidden = profile.settings.hiddenFilmKeys.contains(key)
                        Button {
                            KidsApprovalV2.toggleHidden(
                                key: key, profile: profile, context: modelContext)
                        } label: {
                            Label(hidden ? "Hidden from \(profile.name) - unhide"
                                    : "Hide from \(profile.name)",
                                  systemImage: hidden ? "eye.slash.fill" : "eye.slash")
                        }
                    }
                }
                if KidsApprovalLogicV2.showsAllKids(kidsCount: kidsProfiles.count) {
                    let all = kidsProfiles.allSatisfy {
                        (isFilm ? $0.settings.approvedFilmKeys
                            : $0.settings.approvedChannelKeys).contains(key)
                    }
                    Button {
                        KidsApprovalV2.setForAllKids(
                            key: key, isFilm: isFilm, approved: !all,
                            profiles: kidsProfiles, context: modelContext)
                    } label: {
                        Label(KidsApprovalLogicV2.allKidsTitle(approvedForAll: all),
                              systemImage: all ? "checkmark.circle.fill" : "figure.2.and.child.holdinghands")
                    }
                }
            }
            .focusSection()
        } else if activeKind != ProfileKindV2.kids.rawValue {
            Text(profiles.contains(where: { $0.settings.kind == .kids })
                     ? "No kids have this profile as their parent. Approval buttons appear in the parent's profile; another adult can manage a kid from Settings → Profiles → Kids & parent PIN with the parent-control PIN."
                     : "No kids profile yet. Add one in Settings → Profiles → Add profile — pick the parent first — and approval buttons will appear here, named for each kid.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func toggle(_ profile: ViewingProfileV2) {
        KidsApprovalV2.toggle(
            key: key, isFilm: isFilm, profile: profile, context: modelContext)
    }
}

// The long-press menu's half lived here until Dec 11,
// 2026 01:01 EST: TV-only, channels in the Guide only,
// its own @Query inside the context menu, and no adult
// block. Channel row menus are ChannelKidsMenuItemsV2
// now (KidsApprovalV2.swift), both platforms, kids
// handed in as values - one builder, so no surface can
// quietly offer what another refuses. What remains
// here is film detail's visible section.
#endif // os(tvOS)
