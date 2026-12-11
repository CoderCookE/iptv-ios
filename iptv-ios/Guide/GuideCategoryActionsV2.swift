// GuideCategoryActionsV2.swift
//
// Hold a Guide category: hide it, or share it to a kids
// profile (Eric, Dec 11, 2026 00:48 EST: "pressing and
// holding a category should also let me hide or share
// it to a kids profile"; 00:51: "we have an unhide path
// in settings already").
//
// Neither action is a new system, and that is the whole
// design:
//
//   - Hide writes ProfileSettings.hiddenCategories -
//     the SAME store Settings -> a playlist ->
//     Categories toggles (PlaylistCategoriesViewV2).
//     It is already per profile and already synced: it
//     lives in the profile's settings JSON, which rides
//     the profile record through iCloud, and every flip
//     posts iptvProfilesChanged. A category hidden here
//     therefore appears switched off in Settings, and
//     switching it back on there brings it back in the
//     Guide, because both Guides put the hidden
//     signature in their rebuild key. No second list,
//     no new unhide screen.
//     One Guide category can be merged from several
//     playlists, while the store is per playlist slug,
//     so hiding writes "live|Name" under every slug the
//     scan saw carrying it (GuideScanResultV2.
//     categorySlugs). Unhiding in Settings is per
//     playlist, exactly as it already was: switch one
//     playlist's copy back on and that copy returns.
//     Semantics are PlaylistCategoriesV2's, unchanged:
//     hidden categories leave the Guide list, All and
//     search; a favorite channel still shows, and
//     Recently Viewed reads its own rows. Favorites and
//     Recently Viewed themselves are not hideable - they
//     are pinned rows, not playlist categories, and the
//     store has no slug to write them under.
//
//   - Share is the existing kids category snapshot
//     (KidsApprovalV2), surfaced from the category: the
//     kid's own sources and hidden categories, adult
//     locked off, exact new-channel count before
//     confirming, individual approvals, new arrivals
//     NOT included, individually removable, the same
//     KVS guards (1,000 new / 2,000 list) refused
//     plainly. Adult categories are never shareable:
//     absent from the menu AND refused in the logic, and
//     the snapshot scan runs adultVisible false, so a
//     channel that also sits in an adult category never
//     rides along inside a clean one.
//
// Who may do what, consistent with what exists: inside
// a kids profile neither action is offered - children
// do not hide their own categories or approve their own
// content; the PIN-gated parent door is the way in
// there. From a standard profile, sharing offers only
// THIS parent's kids (KidsParentV2.kids), which is
// exactly the day-to-day approval buttons' rule - the
// parent is already inside their own profile, past its
// PIN if it has one, so no second PIN is asked, and
// another adult still goes through Settings with the
// parent-control PIN. Nothing is weakened: this menu
// can reach strictly less than the Approved content
// screen can.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Foundation
import SwiftData
import SwiftUI

/// The pure rules, pinned by tests.
nonisolated enum CategoryActionsLogicV2 {

    /// Hiding is a standard profile's own housekeeping.
    static func canHide(activeIsKids: Bool) -> Bool { !activeIsKids }

    /// Sharing needs a standard profile, at least one of
    /// this parent's kids, and a category that is not
    /// adult - the adult block is a rule, not a UI habit.
    static func canShare(
        category: String, activeIsKids: Bool, kidsCount: Int
    ) -> Bool {
        !activeIsKids && kidsCount > 0
            && !AdultCategoryV2.isAdult(category)
    }

    /// The stored hidden shape after hiding one merged
    /// Guide category: "live|Name" under every slug that
    /// carries it, everything else untouched. No slugs
    /// means no write - a category the scan cannot place
    /// must not invent a playlist to hide it under.
    static func hiddenStored(
        _ stored: [String: [String]],
        category: String, slugs: [String]
    ) -> [String: [String]] {
        var out = stored
        for slug in slugs {
            out = HiddenCategoriesV2.setting(
                out, slug: slug, kind: .live,
                name: category, hidden: true)
        }
        return out
    }

    /// Hiding the standing pick clears the named
    /// selection to All categories - staying on a
    /// category you just hid would show an empty Guide
    /// with no row to explain it. Hiding any other
    /// category leaves the session pick alone.
    static func selectionAfterHiding(
        hidden: String, selected: String?
    ) -> String? {
        selected == hidden ? nil : selected
    }
}

/// One prepared share, counts exact, waiting on the
/// confirmation. Entries only for kids who would gain
/// something; a kid who already has it all is named in
/// neither the count nor the write.
struct CategorySharePendingV2: Equatable {
    struct Entry: Equatable {
        var kidId: String
        var kidName: String
        var keys: [String]
    }
    var category: String
    var entries: [Entry]

    var title: String {
        let parts = entries.map {
            "\($0.keys.count) new channel\($0.keys.count == 1 ? "" : "s") for \($0.kidName)"
        }
        return "Approve " + parts.joined(separator: ", ")
            + " from \(category)?"
    }
}

enum CategoryShareOutcomeV2 {
    case pending(CategorySharePendingV2)
    case refused(String)
}

enum GuideCategoryActionsV2 {

    /// Hide one live category for this profile, in the
    /// Settings store. False when there is nothing honest
    /// to write (kids profile, or no slug carries it).
    @discardableResult
    static func hide(
        category: String, slugs: [String],
        profile: ViewingProfileV2?, context: ModelContext
    ) -> Bool {
        guard let profile, profile.settings.kind != .kids,
              !slugs.isEmpty else { return false }
        var settings = profile.settings
        settings.hiddenCategories = CategoryActionsLogicV2.hiddenStored(
            settings.hiddenCategories, category: category, slugs: slugs)
        profile.settings = settings
        try? context.save()
        NotificationCenter.default.post(
            name: .iptvProfilesChanged, object: nil)
        return true
    }

    /// Prepare the snapshot for one kid or all of this
    /// parent's kids. Each kid is scanned under their
    /// OWN sources and hidden categories - the Approved
    /// content screen's filter, field for field - on a
    /// fresh service, so the Guide's held rows and scan
    /// cache are never evicted by a long press. Channel
    /// light rows only, in the service's actor.
    static func prepareShare(
        category: String, kids: [ViewingProfileV2],
        playlists: [PlaylistV2], container: ModelContainer
    ) async -> CategoryShareOutcomeV2 {
        // The hard block, in the logic as well as the menu.
        guard !AdultCategoryV2.isAdult(category) else {
            return .refused(
                "\(category) is an adult category. Adult categories are never shared to a kids profile.")
        }
        guard !kids.isEmpty else {
            return .refused(
                "No kids have this profile as their parent, so there is nobody to share to from here.")
        }
        let guide = GuideCatalogService(container: container)
        // Scope is the kid's sources and their parent's
        // (KidsApprovalV2.sourceInApprovalScope): a
        // category in a source the parent just added is
        // exactly the one they are long-pressing.
        let profiles = (try? ModelContext(container).fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? []
        var entries: [CategorySharePendingV2.Entry] = []
        for kid in kids where kid.settings.kind == .kids {
            let settings = kid.settings
            var filter = GuideFilterV2()
            filter.slugs = playlists
                .filter {
                    $0.kind.isLive
                        && KidsApprovalV2.sourceInApprovalScope(
                            $0, kid: kid, profiles: profiles)
                }
                .map(\.slug)
            filter.adultVisible = false
            filter.hideUnplayable = settings.hideUnplayable
            filter.category = category
            filter.hiddenCategories = HiddenCategoriesV2.names(
                settings.hiddenCategories, kind: .live)
            filter.kidsRestriction = KidsRestrictionV2()
            let keys = await guide.scan(filter).keys
            let approved = Set(settings.approvedChannelKeys)
            let fresh = keys.filter { !approved.contains($0) }
            if fresh.isEmpty { continue }
            if let refusal = KidsApprovalLogicV2.snapshotVerdict(
                newCount: fresh.count,
                existingCount: settings.approvedChannelKeys.count) {
                return .refused("For \(kid.name): " + refusal)
            }
            entries.append(.init(
                kidId: kid.id, kidName: kid.name, keys: fresh))
        }
        guard !entries.isEmpty else {
            return .refused(
                "Everything in \(category) is already approved, or none of it is in a source switched on for them.")
        }
        return .pending(CategorySharePendingV2(
            category: category, entries: entries))
    }

    /// Write the confirmed snapshot: individual approvals
    /// in each kid's own list, through the existing save
    /// (sync note included), guide owed per playlist the
    /// approvals came from.
    static func applyShare(
        _ pending: CategorySharePendingV2,
        profiles: [ViewingProfileV2], context: ModelContext
    ) -> String {
        var lines: [String] = []
        for entry in pending.entries {
            guard let kid = profiles.first(where: { $0.id == entry.kidId }),
                  kid.settings.kind == .kids else { continue }
            var settings = kid.settings
            settings.approvedChannelKeys = KidsApprovalLogicV2.snapshotMerged(
                existing: settings.approvedChannelKeys,
                categoryKeys: entry.keys)
            settings = KidsApprovalV2.switchingOnSources(
                settings, keys: entry.keys, isFilm: false,
                context: context)
            KidsApprovalV2.save(settings, for: kid, context: context)
            var owed: Set<String> = []
            for key in entry.keys {
                if let slug = FavoritesScopeV2.slug(ofChannelKey: key),
                   owed.insert(slug).inserted {
                    KidsApprovalV2.oweGuide(
                        forChannelKey: key, context: context)
                }
            }
            lines.append(
                "\(entry.keys.count) channels from \(pending.category) approved for \(entry.kidName).")
        }
        try? context.save()
        return lines.isEmpty
            ? "Nothing was written - that kids profile is no longer here."
            : lines.joined(separator: " ")
                + " Remove any of them one by one in Settings, Approved content."
    }
}

/// The long-press menu's shared half, both platforms:
/// open, hide, share per kid. Flat buttons, never a
/// submenu - a tvOS context menu is a short list the
/// remote walks, and each kid named is clearer than a
/// nested menu anyway.
struct CategoryContextMenuItemsV2: View {
    let category: String
    let activeIsKids: Bool
    /// This parent's kids only (KidsParentV2.kids).
    let kids: [ViewingProfileV2]
    let onOpen: () -> Void
    let onHide: () -> Void
    let onShare: ([ViewingProfileV2]) -> Void

    var body: some View {
        Button("Open \(category)") { onOpen() }
        if CategoryActionsLogicV2.canShare(
            category: category, activeIsKids: activeIsKids,
            kidsCount: kids.count) {
            ForEach(kids) { kid in
                Button("Share to \(kid.name)") { onShare([kid]) }
            }
            if KidsApprovalLogicV2.showsAllKids(kidsCount: kids.count) {
                Button("Share to all your kids") { onShare(kids) }
            }
        }
        if CategoryActionsLogicV2.canHide(activeIsKids: activeIsKids) {
            Button("Hide category", role: .destructive) { onHide() }
        }
    }
}

/// The share confirmation and its plain-worded outcome,
/// one modifier both Guides wear so the wording and the
/// guards cannot drift between platforms.
struct CategoryShareDialogsV2: ViewModifier {
    @Binding var pending: CategorySharePendingV2?
    @Binding var note: String?
    let profiles: [ViewingProfileV2]
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                pending?.title ?? "",
                isPresented: Binding(
                    get: { pending != nil },
                    set: { if !$0 { pending = nil } }),
                titleVisibility: .visible
            ) {
                if let share = pending {
                    Button("Approve") {
                        pending = nil
                        note = GuideCategoryActionsV2.applyShare(
                            share, profiles: profiles,
                            context: modelContext)
                    }
                }
                Button("Cancel", role: .cancel) { pending = nil }
            } message: {
                Text("A snapshot of the category right now, written as individual approvals you can remove one by one. Anything that arrives in this category later is not included.")
            }
            .alert(
                "Category",
                isPresented: Binding(
                    get: { note != nil },
                    set: { if !$0 { note = nil } })
            ) {
                Button("OK", role: .cancel) { note = nil }
            } message: {
                Text(note ?? "")
            }
    }
}
