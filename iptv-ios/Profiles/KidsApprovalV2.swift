// KidsApprovalV2.swift
//
// Finding kids approval (Dec 10, 2026, Eric: "I can't
// figure out how to approve content for kids profile",
// then "I can't long press a channel from a kids profile
// because, there's no content", then "no each kid gets
// their own approval list", then "we can have 'Approve
// for all kids' too").
//
// The honest audit of what shipped earlier that night:
// the MODEL was already per kid (approvedFilmKeys /
// approvedChannelKeys live in each ViewingProfileV2's
// own settings JSON, so storage and iCloud sync are per
// profile by construction; there never was a shared
// kids list). The SURFACES were the failure:
//   - TV channels: long-press (hold Select) menu only,
//     in a standard profile only. No channel detail, no
//     visible button, nothing naming the gesture.
//   - TV films: a "Kids" section BELOW the TMDB details
//     on the detail screen - screens of scrolling past
//     a backdrop, header, Play and a cast list.
//   - iPhone: an "Approve for Kids" menu on film and
//     channel detail only (generic label, though the
//     entries named each kid); no card, guide-row or
//     search action; channel detail itself is a
//     secondary sheet.
//   - Shows, both platforms: no approval and no hint
//     that episodes are approved one by one.
//   - Everywhere: invisible when no kids profile
//     exists, invisible INSIDE a kids profile, and the
//     kids empty states said "No channels to show" /
//     filter copy - never that approval exists or where
//     it lives. Eric was standing in the empty profile
//     the design created, with no door.
//   - Settings showed counts and "approve from a card",
//     with no list, no remove, no way to add.
//   - Guide cache keys did not carry approvals, so an
//     approval made for the active kid could not move
//     the Guide even once the defaults were written.
//
// This file is the one parent path both platforms share:
//   - KidsApprovalLogicV2: the pure words and list rules
//     (tested). Every action names the kid. "Approve
//     for all kids" is a convenience that writes into
//     EACH kid's own list; removing one kid later never
//     touches another.
//   - KidsApprovedContentViewV2: one kid's list, headed
//     with whose it is - counts, the approved channels
//     and titles with Remove, and Add: browse or search
//     Channels / Movies / TV episodes and toggle each
//     one, checkmark showing the state. Episodes are
//     individual rows (Eric vetoed show-level approval;
//     a showKey approves nothing). Adult categories are
//     excluded from parent mode too: kids can never see
//     them, so approving one would be a lie with a
//     checkmark. Category approval is deliberately NOT
//     here - per title/channel is the contract Eric
//     picked, and a category grant would silently
//     approve whatever a playlist adds to it tomorrow.
//   - KidsParentApprovalGateV2: the door inside a kids
//     session. Parent PIN pad first (setting the PIN
//     first when none exists), then that kid's browser
//     over the full catalog, without leaving the kids
//     profile. Parent mode is a presented view whose
//     state dies with it: the kids surfaces underneath
//     keep their approved-only filters the whole time,
//     the unlock is never stored, and backgrounding the
//     app re-locks it.
//   - KidsEmptyApprovalViewV2: what an empty kids
//     screen says and offers, focusable on TV.
//
// Catalog reads reuse the bounded actor services with an
// EXPLICIT unrestricted KidsRestrictionV2 (the filters
// default to the active profile's restriction, which is
// exactly what parent mode must step around - in this
// one PIN-gated place, spelled out, never by accident).
// Sources, hidden categories and playback toggles are
// the KID's, so nothing can be approved that the kid's
// own screens would then hide for another reason.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Foundation
import SwiftData
import SwiftUI

/// The pure rules and words, so tests can pin them.
nonisolated enum KidsApprovalLogicV2 {

    /// One kid's action, naming that kid - never a
    /// generic "Approve for Kids".
    static func actionTitle(name: String, approved: Bool) -> String {
        approved ? "Approved for \(name) — remove"
            : "Approve for \(name)"
    }

    /// The all-kids convenience, offered only when there
    /// is more than one kid to mean it about. Symmetric:
    /// when every kid already has it, it removes it from
    /// every kid's own list.
    static func allKidsTitle(approvedForAll: Bool) -> String {
        approvedForAll ? "Approved for all your kids — remove from all"
            : "Approve for all your kids"
    }

    static func showsAllKids(kidsCount: Int) -> Bool { kidsCount > 1 }

    /// Detail approval shows in a standard profile when a
    /// kids profile exists. Inside kids, approval is the
    /// PIN-gated parent door, never a bare button.
    static func showsDetailApproval(activeIsKids: Bool, kidsCount: Int) -> Bool {
        !activeIsKids && kidsCount > 0
    }

    /// Toggle one key in ONE kid's list.
    static func toggled(_ list: [String], key: String) -> [String] {
        list.contains(key) ? list.filter { $0 != key } : list + [key]
    }

    /// Set one key's state in one kid's list (the
    /// all-kids write: each list is edited on its own).
    static func setting(_ list: [String], key: String, approved: Bool) -> [String] {
        if approved {
            return list.contains(key) ? list : list + [key]
        }
        return list.filter { $0 != key }
    }

    /// "Start from another kid's list": union, never a
    /// replacement - approvals this kid already has are
    /// not the other kid's to take away.
    static func merged(_ mine: [String], adding theirs: [String]) -> [String] {
        var out = mine
        for key in theirs where !out.contains(key) { out.append(key) }
        return out
    }

    /// Category snapshot (Eric, Dec 10, 2026 23:45 EST):
    /// approve everything currently in a category as
    /// individual approvals. New arrivals are NOT
    /// included - that was the objection to category
    /// grants - and each one is removable on its own.
    /// The cap is the KVS guard: approvals ride the
    /// profile record, and a giant category could blow
    /// the 1 MB store, so a snapshot over the cap is
    /// refused plainly instead of half-written.
    static let snapshotCap = 1000
    static func snapshotVerdict(
        newCount: Int, existingCount: Int, noun: String = "channels"
    ) -> String? {
        if newCount == 0 { return "Everything in this category is already approved." }
        if newCount > snapshotCap {
            return "That is \(newCount) new \(noun) - over the \(snapshotCap) one snapshot may add, because approvals sync through iCloud's small settings store. Pick a smaller category, or approve them individually."
        }
        if existingCount + newCount > snapshotCap * 2 {
            return "This list would hold \(existingCount + newCount) channels, more than the sync store can safely carry. Remove some first."
        }
        return nil
    }
    static func snapshotMerged(
        existing: [String], categoryKeys: [String]
    ) -> [String] {
        merged(existing, adding: categoryKeys)
    }

    /// One channel, adult or not (Eric, Dec 11, 2026
    /// 01:01 EST: "pressing and holding a channel is
    /// supposed to also have the option of adding it to a
    /// kids profile I thought?"). The SAME classifier the
    /// Guide scan and the category Share use
    /// (AdultCategoryV2), read over every category the
    /// channel itself carries - so a channel that also
    /// sits in an adult category is adult here even when
    /// Eric is holding it in a clean one. No second
    /// definition, and the row already carries its
    /// categoryKeys, so this costs no fetch.
    static func channelIsAdult(categoryKeys: String) -> Bool {
        IngestProjection.keys(in: categoryKeys)
            .contains(where: AdultCategoryV2.isAdult)
    }

    /// Adding is what adult blocks. Removing never is:
    /// a channel approved before this block existed (the
    /// old TV menu and iPhone detail offered it) must
    /// stay removable from the very row that shows it,
    /// not stranded behind Settings.
    static func channelAddAllowed(categoryKeys: String) -> Bool {
        !channelIsAdult(categoryKeys: categoryKeys)
    }
    static func channelKidsItemShown(
        categoryKeys: String, approved: Bool
    ) -> Bool {
        approved || channelAddAllowed(categoryKeys: categoryKeys)
    }
    /// The whole kids block of a channel menu: never
    /// inside a kids profile, never with no kids of this
    /// parent's, and on an adult channel only when a kid
    /// already has it to remove.
    static func showsChannelKidsMenu(
        activeIsKids: Bool, kidsCount: Int,
        categoryKeys: String, anyApproved: Bool
    ) -> Bool {
        !activeIsKids && kidsCount > 0
            && channelKidsItemShown(
                categoryKeys: categoryKeys, approved: anyApproved)
    }

    static func emptyMessage(name: String) -> String {
        "Nothing approved for \(name) yet. A kids profile shows only what a parent approves, one channel or title at a time, and each kid has their own list. A parent can approve content from their own profile — Settings → Profile → \(name) → Approved content — or right here with the parent PIN."
    }

    static func countsLine(titles: Int, channels: Int) -> String {
        "\(channels) channel\(channels == 1 ? "" : "s") · "
            + "\(titles) title\(titles == 1 ? "" : "s") approved"
    }

    /// What a show's detail says instead of an approve
    /// button it must not have.
    static let showHint =
        "Shows are approved episode by episode, never all at once. Open an episode to approve it for a kid, or use Settings → Profile → Approved content."
}

// MARK: - Writes

extension KidsApprovalV2 {

    /// Write one kid's settings and make the running app
    /// agree: when that kid IS the active profile (parent
    /// mode inside the kids session), the approved-key
    /// defaults the filters read are rewritten too, so
    /// the Guide and On Demand underneath pick the change
    /// up through their observed keys - no restart, no
    /// profile round trip.
    static func save(
        _ settings: ProfileSettings, for profile: ViewingProfileV2,
        context: ModelContext
    ) {
        // One state per title, enforced at the one write:
        // every approval path (detail, all-kids, copy,
        // category snapshot) removes a hide; hiding
        // already removed the approval before it got here.
        var settings = settings
        settings.hiddenFilmKeys = settings.hiddenFilmKeys.filter {
            !settings.approvedFilmKeys.contains($0)
        }
        profile.settings = settings
        if ProfileStoreV2.activeProfileId == profile.id {
            let defaults = UserDefaults.standard
            func store(_ keys: [String], _ key: String) {
                let json = (try? JSONEncoder().encode(keys))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                defaults.set(json, forKey: key)
            }
            store(settings.approvedFilmKeys, AppSettingsKey.kidsApprovedFilms)
            store(settings.approvedChannelKeys, AppSettingsKey.kidsApprovedChannels)
            store(settings.hiddenFilmKeys, AppSettingsKey.kidsHiddenFilms)
            defaults.set(settings.movieCeiling, forKey: AppSettingsKey.kidsMovieCeiling)
            defaults.set(settings.tvCeiling, forKey: AppSettingsKey.kidsTVCeiling)
            defaults.set(settings.requirePinToSwitchProfiles,
                         forKey: AppSettingsKey.kidsRequirePinToSwitch)
        }
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }

    /// A newly approved channel owes its guide (the last
    /// EPG load may have skipped its category).
    static func oweGuide(forChannelKey key: String, context: ModelContext) {
        guard let slug = FavoritesScopeV2.slug(ofChannelKey: key),
              let playlist = (try? context.fetch(
                  FetchDescriptor<PlaylistV2>(
                      predicate: #Predicate { $0.slug == slug })))?.first
        else { return }
        playlist.epgRefetchOwed = true
    }

    /// "Approve for all kids" / its removal: the same key
    /// written into, or taken out of, EACH kid's own
    /// list. No shared list exists to write instead, and
    /// a later per-kid removal touches only that kid.
    static func setForAllKids(
        key: String, isFilm: Bool, approved: Bool,
        profiles: [ViewingProfileV2], context: ModelContext
    ) {
        for profile in profiles where profile.settings.kind == .kids {
            var settings = profile.settings
            if isFilm {
                settings.approvedFilmKeys = KidsApprovalLogicV2.setting(
                    settings.approvedFilmKeys, key: key, approved: approved)
            } else {
                settings.approvedChannelKeys = KidsApprovalLogicV2.setting(
                    settings.approvedChannelKeys, key: key, approved: approved)
            }
            profile.settings = approved
                ? switchingOnSources(settings, keys: [key],
                                     isFilm: isFilm, context: context)
                : settings
        }
        if approved, !isFilm { oweGuide(forChannelKey: key, context: context) }
        // One save, and the active-profile defaults if a
        // kid is somehow active (detail approval is
        // standard-only, but the write stays honest).
        if let active = profiles.first(where: {
            $0.id == ProfileStoreV2.activeProfileId && $0.settings.kind == .kids
        }) {
            save(active.settings, for: active, context: context)
        } else {
            try? context.save()
            NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        }
    }

    /// Copy another kid's list in, as a union (see
    /// KidsApprovalLogicV2.merged).
    static func copyList(
        from other: ViewingProfileV2, to profile: ViewingProfileV2,
        context: ModelContext
    ) {
        var settings = profile.settings
        let theirs = other.settings
        settings.approvedFilmKeys = KidsApprovalLogicV2.merged(
            settings.approvedFilmKeys, adding: theirs.approvedFilmKeys)
        settings.approvedChannelKeys = KidsApprovalLogicV2.merged(
            settings.approvedChannelKeys, adding: theirs.approvedChannelKeys)
        for key in theirs.approvedChannelKeys {
            oweGuide(forChannelKey: key, context: context)
        }
        settings = switchingOnSources(
            settings, keys: theirs.approvedChannelKeys,
            isFilm: false, context: context)
        settings = switchingOnSources(
            settings, keys: theirs.approvedFilmKeys,
            isFilm: true, context: context)
        save(settings, for: profile, context: context)
    }
}

extension KidsApprovalV2 {

    /// The channel-row writes, with the adult block IN
    /// the logic and not only in the menu that offers
    /// them - the category Share's double block, per
    /// channel. Everything else is the existing flow
    /// unchanged: toggle/setForAllKids write each kid's
    /// own synced settings, owe the guide, and post the
    /// profiles-changed note CatalogInvalidationV2 rides,
    /// so an approval reaches the Guides at once and
    /// stays individually removable in Approved content.
    /// Returns whether the write happened, so tests can
    /// pin the refusal instead of trusting a hidden item.
    @discardableResult
    static func toggleChannel(
        key: String, categoryKeys: String,
        profile: ViewingProfileV2, context: ModelContext
    ) -> Bool {
        let approved = profile.settings.approvedChannelKeys.contains(key)
        guard approved
            || KidsApprovalLogicV2.channelAddAllowed(
                categoryKeys: categoryKeys)
        else { return false }
        toggle(key: key, isFilm: false, profile: profile, context: context)
        return true
    }

    /// "Approve for all your kids" adds only where
    /// missing (setting() is already that, per list);
    /// its removal half stays allowed on an adult
    /// channel, adding never is.
    @discardableResult
    static func setChannelForAllKids(
        key: String, categoryKeys: String, approved: Bool,
        profiles: [ViewingProfileV2], context: ModelContext
    ) -> Bool {
        guard !approved
            || KidsApprovalLogicV2.channelAddAllowed(
                categoryKeys: categoryKeys)
        else { return false }
        setForAllKids(
            key: key, isFilm: false, approved: approved,
            profiles: profiles, context: context)
        return true
    }

    /// This parent's kids for a row menu, or nobody:
    /// inside a kids profile approval is the PIN-gated
    /// door, another adult's kids are Settings with the
    /// parent-control PIN, and no second PIN is asked
    /// inside the parent's own profile. Computed by the
    /// SCREEN, which already queries profiles, and handed
    /// to rows as values - the old TV menu items ran their
    /// own @Query inside the context menu itself, one more
    /// thing between Eric and the items that nobody could
    /// see from here.
    static func menuKids(
        profiles: [ViewingProfileV2], activeIsKids: Bool
    ) -> [ViewingProfileV2] {
        guard let active = ProfileStoreV2.activeProfile(profiles: profiles)
        else { return [] }
        // The caller's flag comes from a defaults mirror;
        // the active profile's ROW is the truth. A kids
        // session never sees approval items, even when
        // the mirror lags a switch (Dec 11, 2026).
        guard !activeIsKids, active.settings.kind != .kids
        else { return [] }
        return KidsParentV2.kids(of: active, in: profiles)
    }
}

/// The kids block of a channel row's hold menu, one
/// builder both platforms and every channel row share
/// (Guide grid, search, the TV detail strip's Menu):
/// play actions first in the caller's menu, then
/// favorite/recents, then this, behind a divider.
/// State-aware in the existing words - "Approve for
/// Sam", "Approved for Sam - remove", all-kids only
/// with several kids and flipping to remove-from-all
/// when every kid has it - so nothing here is a no-op
/// Add Eric has to guess about. Channels only: film
/// rows keep their own detail approval, unexpanded.
/// This adds at most one row per kid plus one; whether
/// a long kids list scrolls well in the system menu on
/// the real TV is device-only, like the menu itself.
struct ChannelKidsMenuItemsV2: View {
    let key: String
    let categoryKeys: String
    /// This parent's kids, already decided by the screen
    /// (KidsApprovalV2.menuKids); empty renders nothing.
    let kids: [ViewingProfileV2]
    /// In a hold menu this is ONE "Kids approvals" entry
    /// with the per-kid items inside it (Eric, Dec 11,
    /// 2026: "I don't think we need the approve for a kid
    /// in the regular menus, it's fine in the submenu").
    /// A Menu inside a context menu is the system's own
    /// submenu shape on both platforms (the tvOS trap in
    /// this codebase is the reverse - a context menu
    /// inside a Menu never fires). False only where the
    /// caller already is that menu (the TV detail strip's
    /// visible button), so nothing nests twice.
    var asSubmenu: Bool = true
    /// tvOS context menus FLATTEN a nested Menu into the
    /// hold menu itself (Dec 11, 2026: Eric still saw
    /// every per-kid item at top level on the TV Guide,
    /// after the submenu move). Where a host passes this,
    /// the builder renders ONE "Kids approvals\u{2026}"
    /// button instead, and the host presents
    /// ChannelKidsApprovalSheetV2 with the same items.
    /// iOS hosts pass nil: a Menu inside a context menu
    /// is a real submenu there.
    var onOpenApprovals: (() -> Void)? = nil
    @Environment(\.modelContext) private var modelContext

    private func isApproved(_ kid: ViewingProfileV2) -> Bool {
        kid.settings.approvedChannelKeys.contains(key)
    }
    private var shownKids: [ViewingProfileV2] {
        kids.filter {
            KidsApprovalLogicV2.channelKidsItemShown(
                categoryKeys: categoryKeys, approved: isApproved($0))
        }
    }

    var body: some View {
        if !shownKids.isEmpty {
            if asSubmenu, let onOpenApprovals {
                Divider()
                Button {
                    onOpenApprovals()
                } label: {
                    Label("Kids approvals\u{2026}", systemImage: "figure.child")
                }
            } else if asSubmenu {
                Divider()
                Menu {
                    items
                } label: {
                    Label("Kids approvals", systemImage: "figure.child")
                }
            } else {
                items
            }
        }
    }

    @ViewBuilder private var items: some View {
            ForEach(shownKids) { kid in
                Button(KidsApprovalLogicV2.actionTitle(
                    name: kid.name, approved: isApproved(kid))) {
                    KidsApprovalV2.toggleChannel(
                        key: key, categoryKeys: categoryKeys,
                        profile: kid, context: modelContext)
                }
            }
            // All-kids only where adding is allowed at
            // all: on an adult channel the per-kid removes
            // above are the whole story.
            if KidsApprovalLogicV2.showsAllKids(kidsCount: kids.count),
               KidsApprovalLogicV2.channelAddAllowed(
                   categoryKeys: categoryKeys) {
                let all = kids.allSatisfy { isApproved($0) }
                Button(KidsApprovalLogicV2.allKidsTitle(approvedForAll: all)) {
                    KidsApprovalV2.setChannelForAllKids(
                        key: key, categoryKeys: categoryKeys,
                        approved: !all, profiles: kids,
                        context: modelContext)
                }
            }
    }
}

extension View {
    /// focusSection where it exists (tvOS); a no-op
    /// elsewhere - shared files compile for both and
    /// that modifier is tvOS-only API.
    @ViewBuilder func pinFocusSection() -> some View {
        #if os(tvOS)
        self.focusSection()
        #else
        self
        #endif
    }
}

/// The tvOS hold menu's kids sheet: the builder's
/// items (asSubmenu: false) on their own screen, reached
/// from the ONE "Kids approvals\u{2026}" button the TV
/// context menus show (see ChannelKidsMenuItemsV2).
struct ChannelKidsApprovalSheetV2: View {
    let key: String
    let categoryKeys: String
    let kids: [ViewingProfileV2]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text("Kids approvals")
                .font(.system(size: 38, weight: .bold))
            ChannelKidsMenuItemsV2(
                key: key, categoryKeys: categoryKeys,
                kids: kids, asSubmenu: false)
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding(56)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .pinFocusSection()
    }
}

// MARK: - One kid's approved content

/// Settings → Profile → <kid> → Approved content, and
/// the same screen behind the parent PIN inside a kids
/// session. One kid, named in the title and every
/// section; there is no screen where whose list this is
/// could be a guess.
struct KidsApprovedContentViewV2: View {
    let profile: ViewingProfileV2
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]

    private enum AddKind: String, CaseIterable {
        case channels = "Channels"
        case movies = "Movies"
        case episodes = "TV episodes"
    }

    @State private var addKind: AddKind = .channels
    @State private var searchText = ""
    @State private var channelResults: [ChannelRow] = []
    @State private var filmResults: [FilmRow] = []
    @State private var approvedChannels: [ChannelRow] = []
    @State private var approvedFilms: [FilmRow] = []
    @State private var isLoading = false
    @State private var didSearch = false
    @State private var approvedLoaded = false
    @State private var resultNote: String?
    @State private var guideService: GuideCatalogService?
    @State private var filmService: FilmCatalogService?
    @State private var categoryCounts: [String: Int] = [:]
    @State private var pendingSnapshot: (name: String, keys: [String], isFilm: Bool, noun: String)?
    @State private var filmCategoryCounts: [String: [String: Int]] = [:]
    @State private var loadingFilmCategories = false
    @State private var snapshotNote: String?

    private var settings: ProfileSettings { profile.settings }
    private var approvedChannelKeys: Set<String> { Set(settings.approvedChannelKeys) }
    private var approvedFilmKeys: Set<String> { Set(settings.approvedFilmKeys) }
    private var otherKids: [ViewingProfileV2] {
        profiles.filter { $0.settings.kind == .kids && $0.id != profile.id }
    }

    var body: some View {
        // Content first (Eric, Dec 13, 2026: "I still
        // don't see where I'd go to add and remove
        // content for a Kid"). This screen IS the kid's
        // content home - reached from Settings → Profiles
        // → the kid, and from Settings → Sources while
        // the kid's own profile is active - so its first
        // section is "Content for <kid>" with what is
        // approved now (removable) at the top, then the
        // three ways to add, then ratings/sources/
        // imported/hidden. The profile's other controls
        // (parent, exit PIN) sit below the content.
        List {
            headerSection
            approvedSection
            addSection
            if addKind == .channels { snapshotSection } else { filmSnapshotSection }
            resultsSection
            ParentControlsKidSectionV2(profile: profile)
            parentSection
            if !otherKids.isEmpty { copySection }
        }
        .navigationTitle("Content for \(profile.name)")
        .task(id: approvedIdentity) { await loadApproved() }
        .task { if !didSearch { await loadResults() } }
        .confirmationDialog(
            pendingSnapshot.map {
                "Approve \($0.keys.count) \($0.noun) in \($0.name)?"
            } ?? "",
            isPresented: Binding(
                get: { pendingSnapshot != nil },
                set: { if !$0 { pendingSnapshot = nil } }),
            titleVisibility: .visible
        ) {
            if let pending = pendingSnapshot {
                Button("Approve \(pending.keys.count) \(pending.noun)") {
                    applySnapshot(pending)
                }
            }
            Button("Cancel", role: .cancel) { pendingSnapshot = nil }
        } message: {
            Text("A snapshot of the category right now, written as individual approvals you can remove one by one. Anything that arrives in this category later is not included.")
        }
    }

    private var snapshotSection: some View {
        Section("Add by category - approve a whole category") {
            if categoryCounts.isEmpty {
                Text("Categories appear once the channels above have loaded.")
                    .foregroundStyle(.secondary)
            }
            ForEach(categoryCounts.keys.sorted(), id: \.self) { name in
                Button {
                    Task { await prepareSnapshot(name) }
                } label: {
                    Label("\(name) — \(categoryCounts[name] ?? 0) channels",
                          systemImage: "folder.badge.plus")
                }
            }
            if let snapshotNote {
                Text(snapshotNote).font(.callout)
                    .foregroundStyle(.secondary)
            }
            Text("A snapshot, not a standing grant: what is in the category now, individually approved and individually removable. New arrivals stay unapproved until you say so.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func prepareSnapshot(_ name: String) async {
        snapshotNote = nil
        let (guide, _) = services()
        var filter = GuideFilterV2()
        filter.slugs = playlists
            .filter { $0.kind.isLive && KidsApprovalV2.sourceInApprovalScope($0, kid: profile, profiles: profiles) }
            .map(\.slug)
        filter.adultVisible = false
        filter.hideUnplayable = settings.hideUnplayable
        filter.category = name
        filter.hiddenCategories = HiddenCategoriesV2.names(
            settings.hiddenCategories, kind: .live)
        filter.kidsRestriction = KidsRestrictionV2()
        let keys = await guide.scan(filter).keys
        let fresh = keys.filter { !approvedChannelKeys.contains($0) }
        if let refusal = KidsApprovalLogicV2.snapshotVerdict(
            newCount: fresh.count,
            existingCount: settings.approvedChannelKeys.count) {
            snapshotNote = refusal
            return
        }
        pendingSnapshot = (name, fresh, false, "channels")
    }

    private func applySnapshot(
        _ pending: (name: String, keys: [String], isFilm: Bool, noun: String)
    ) {
        var updated = profile.settings
        if pending.isFilm {
            updated.approvedFilmKeys = KidsApprovalLogicV2.snapshotMerged(
                existing: updated.approvedFilmKeys, categoryKeys: pending.keys)
        } else {
            updated.approvedChannelKeys = KidsApprovalLogicV2.snapshotMerged(
                existing: updated.approvedChannelKeys, categoryKeys: pending.keys)
        }
        updated = KidsApprovalV2.switchingOnSources(
            updated, keys: pending.keys, isFilm: pending.isFilm,
            context: modelContext)
        KidsApprovalV2.save(updated, for: profile, context: modelContext)
        if !pending.isFilm {
            for key in pending.keys.prefix(1) {
                KidsApprovalV2.oweGuide(forChannelKey: key, context: modelContext)
            }
        }
        snapshotNote = "\(pending.keys.count) \(pending.noun) from \(pending.name) approved for \(profile.name). Remove any of them below, one by one."
        pendingSnapshot = nil
    }

    // Movies and episodes, the channels shape exactly
    // (Dec 11, 2026): counts first, individual approvals,
    // new arrivals excluded, same KVS guards. Categories
    // load only when asked - counting a million episodes
    // is a bounded walk, but it is still a walk, and it
    // never stands in front of search.
    private var filmMode: String { addKind == .episodes ? "tv" : "movies" }
    private var filmNoun: String { addKind == .episodes ? "episodes" : "movies" }

    private func kidsFilmFilter() -> FilmLoadFilterV2 {
        var sourceIds = Set(playlists
            .filter { $0.kind.isVod && KidsApprovalV2.sourceInApprovalScope($0, kid: profile, profiles: profiles) }
            .map(\.slug))
        for source in archiveSources
        where KidsApprovalV2.sourceInApprovalScope(source, kid: profile, profiles: profiles) {
            sourceIds.insert(source.id)
        }
        var filter = FilmLoadFilterV2(
            sourceIds: sourceIds, mode: filmMode,
            localOnly: settings.localOnly,
            hideWebmOnly: settings.hideWebmOnly,
            hideUnplayable: settings.hideUnplayable,
            adultVisible: false,
            hiddenCategories: HiddenCategoriesV2.names(
                settings.hiddenCategories, kind: .vod))
        filter.kidsRestriction = KidsRestrictionV2()
        filter.seriesGrouped = false
        return filter
    }

    private var filmSnapshotSection: some View {
        Section("Add by category - approve a whole category") {
            if let counts = filmCategoryCounts[filmMode] {
                if counts.isEmpty {
                    Text("No categories in this kid's sources yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(counts.keys.sorted(), id: \.self) { name in
                    Button {
                        Task { await prepareFilmSnapshot(name) }
                    } label: {
                        Label("\(name) — \(counts[name] ?? 0) \(filmNoun)",
                              systemImage: "folder.badge.plus")
                    }
                }
            } else if loadingFilmCategories {
                HStack { ProgressView(); Text("Counting categories\u{2026}") }
            } else {
                Button("Load \(filmNoun) categories") {
                    Task { await loadFilmCategories() }
                }
            }
            if let snapshotNote {
                Text(snapshotNote).font(.callout).foregroundStyle(.secondary)
            }
            Text("A snapshot, not a standing grant: what is in the category now, individually approved and individually removable. New arrivals stay unapproved until you say so.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func loadFilmCategories() async {
        loadingFilmCategories = true
        let mode = filmMode
        let counts = await services().1.categorySnapshot(
            filter: kidsFilmFilter()).counts
        filmCategoryCounts[mode] = counts
        loadingFilmCategories = false
    }

    private func prepareFilmSnapshot(_ name: String) async {
        snapshotNote = nil
        let found = await services().1.categorySnapshot(
            filter: kidsFilmFilter(), group: name)
        let fresh = found.keys.filter { !approvedFilmKeys.contains($0) }
        // The walk caps held keys past the guard; the true
        // total decides refusal, so a giant category is
        // refused by its real size, never half-approved.
        let newTotal = max(fresh.count, found.total
            - (found.keys.count - fresh.count))
        if let refusal = KidsApprovalLogicV2.snapshotVerdict(
            newCount: found.total > found.keys.count ? newTotal : fresh.count,
            existingCount: settings.approvedFilmKeys.count,
            noun: filmNoun) {
            snapshotNote = refusal
            return
        }
        pendingSnapshot = (name, fresh, true, filmNoun)
    }

    /// Reload the approved rows when the list itself
    /// changes (a toggle here, a sync arrival).
    private var approvedIdentity: String {
        settings.approvedChannelKeys.joined(separator: ",")
            + "|" + settings.approvedFilmKeys.joined(separator: ",")
    }

    private var headerSection: some View {
        Section("Content for \(profile.name)") {
            Text("\(profile.name)'s own list — \(KidsApprovalLogicV2.countsLine(titles: settings.approvedFilmKeys.count, channels: settings.approvedChannelKeys.count)).")
                .font(.headline)
            Text("Add or remove everything \(profile.name) can see, right here: what is approved is listed first (select one to remove it), then the three ways to add - by title (search), by category, and by rating (everything at or under a rating you pick). Sources on for \(profile.name), imported videos and the hidden list are on this screen too. Episodes are approved one by one, never a whole show, and adult categories can never be approved. Changes sync to your other devices with \(profile.name)'s profile.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var parentSection: some View {
        Section("Parent") {
            Text(KidsParentV2.relationshipLine(kid: profile, in: profiles))
            if KidsParentV2.isLegacyAssignment(profile, in: profiles),
               let resolved = KidsParentV2.parent(of: profile, in: profiles) {
                Text("\(profile.name) was created before kids had a parent profile, so \(resolved.name), the oldest standard profile, is the parent for now. Confirm that, or pick someone else below.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Confirm \(resolved.name) as the parent") {
                    reassign(to: resolved)
                }
            }
            ForEach(KidsParentV2.standards(profiles)) { adult in
                Button { reassign(to: adult) } label: {
                    Label("Parent: \(adult.name)",
                          systemImage: KidsParentV2.parent(of: profile, in: profiles)?.id == adult.id
                              ? "checkmark.circle.fill" : "person")
                }
            }
            Text("One parent per kid. The parent approves day to day; another adult can always use the parent-control PIN. Reassigning here is also how a parent profile becomes deletable.")
                .font(.callout).foregroundStyle(.secondary)
            if let parent = KidsParentV2.parent(of: profile, in: profiles),
               !parent.settings.isPinLocked {
                Text("Suggested: a PIN on \(parent.name)'s profile keeps kids from switching into it. Set it in \(parent.name)'s profile settings — optional, never required.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func reassign(to adult: ViewingProfileV2) {
        var updated = profile.settings
        updated.parentProfileId = adult.id
        KidsApprovalV2.save(updated, for: profile, context: modelContext)
    }

    private var addSection: some View {
        Section("Add by title - search") {
            HStack(spacing: 12) {
                ForEach(AddKind.allCases, id: \.self) { kind in
                    Button {
                        addKind = kind
                        Task { await loadResults() }
                    } label: {
                        Label(kind.rawValue, systemImage: addKind == kind
                              ? "checkmark.circle.fill" : "circle")
                    }
                }
            }
            TextField(
                addKind == .channels ? "Search channels by name"
                    : addKind == .movies ? "Search movies by title"
                    : "Search episodes — show name works",
                text: $searchText)
            HStack(spacing: 12) {
                Button {
                    Task { await loadResults() }
                } label: {
                    Label(searchText.trimmingCharacters(in: .whitespaces).isEmpty
                          ? "Browse" : "Search", systemImage: "magnifyingglass")
                }
                .disabled(isLoading)
                if !searchText.isEmpty {
                    Button("Clear") {
                        searchText = ""
                        Task { await loadResults() }
                    }
                }
                if isLoading { ProgressView() }
            }
            Text("Select a row to approve it for \(profile.name); select it again to remove it. A checkmark means \(profile.name) can already see it.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let resultNote {
                Text(resultNote).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        if addKind == .channels {
            Section("Channels") {
                if channelResults.isEmpty && !isLoading {
                    Text(didSearch
                         ? "No channels match in the sources switched on for \(profile.name). Try fewer words, or check the sources in Settings."
                         : "Loading channels…")
                        .foregroundStyle(.secondary)
                }
                ForEach(channelResults) { row in
                    toggleRow(
                        title: row.name,
                        detail: IngestProjection.keys(in: row.categoryKeys)
                            .joined(separator: " · "),
                        approved: approvedChannelKeys.contains(row.key)) {
                        KidsApprovalV2.toggle(
                            key: row.key, isFilm: false,
                            profile: profile, context: modelContext)
                    }
                }
            }
        } else {
            Section(addKind.rawValue) {
                if filmResults.isEmpty && !isLoading {
                    Text(didSearch
                         ? "Nothing matches in the sources switched on for \(profile.name). Try fewer words, or check the sources in Settings."
                         : "Loading titles…")
                        .foregroundStyle(.secondary)
                }
                ForEach(filmResults) { row in
                    toggleRow(
                        title: filmTitle(row),
                        detail: filmDetail(row),
                        approved: approvedFilmKeys.contains(row.key)) {
                        KidsApprovalV2.toggle(
                            key: row.key, isFilm: true,
                            profile: profile, context: modelContext)
                    }
                }
            }
        }
    }

    private var approvedSection: some View {
        Section("Approved for \(profile.name)") {
            if settings.approvedChannelKeys.isEmpty
                && settings.approvedFilmKeys.isEmpty {
                Text("Nothing yet — \(profile.name)'s profile is empty until you approve something above. Search for a channel or title and select it.")
                    .foregroundStyle(.secondary)
            }
            ForEach(approvedChannels) { row in
                toggleRow(
                    title: row.name,
                    detail: "Channel · select to remove",
                    approved: true) {
                    KidsApprovalV2.toggle(
                        key: row.key, isFilm: false,
                        profile: profile, context: modelContext)
                }
            }
            ForEach(approvedFilms) { row in
                toggleRow(
                    title: filmTitle(row),
                    detail: "Title · select to remove",
                    approved: true) {
                    KidsApprovalV2.toggle(
                        key: row.key, isFilm: true,
                        profile: profile, context: modelContext)
                }
            }
            // Keys whose rows left the catalog (a playlist
            // changed underneath): named, removable, never
            // silently counted.
            ForEach(missingKeys, id: \.self) { entry in
                toggleRow(
                    title: "No longer in the catalog",
                    detail: "\(entry.hasPrefix("film|") ? "Title" : "Channel") · select to remove it from the list",
                    approved: true) {
                    let isFilm = entry.hasPrefix("film|")
                    KidsApprovalV2.toggle(
                        key: String(entry.dropFirst(isFilm ? 5 : 8)),
                        isFilm: isFilm, profile: profile, context: modelContext)
                }
            }
        }
    }

    private var missingKeys: [String] {
        guard approvedLoaded else { return [] }
        let foundChannels = Set(approvedChannels.map(\.key))
        let foundFilms = Set(approvedFilms.map(\.key))
        return settings.approvedChannelKeys
            .filter { !foundChannels.contains($0) }.map { "channel|" + $0 }
            + settings.approvedFilmKeys
            .filter { !foundFilms.contains($0) }.map { "film|" + $0 }
    }

    private var copySection: some View {
        Section("Start from another kid's list") {
            ForEach(otherKids) { other in
                Button {
                    KidsApprovalV2.copyList(
                        from: other, to: profile, context: modelContext)
                } label: {
                    Label(
                        "Add everything on \(other.name)'s list (\(KidsApprovalLogicV2.countsLine(titles: other.settings.approvedFilmKeys.count, channels: other.settings.approvedChannelKeys.count)))",
                        systemImage: "doc.on.doc")
                }
            }
            Text("A copy, not a link: the lists stay separate, and removing something for one kid never changes the other.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func toggleRow(
        title: String, detail: String, approved: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: approved
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(approved ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).lineLimit(2)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Text(approved ? "Approved" : "Approve")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func filmTitle(_ row: FilmRow) -> String {
        row.isEpisode && !row.showTitle.isEmpty
            ? "\(row.showTitle) — \(row.title)" : row.title
    }

    private func filmDetail(_ row: FilmRow) -> String {
        var parts: [String] = []
        if row.season > 0 || row.episode > 0 {
            parts.append("Season \(row.season) · Episode \(row.episode)")
        }
        if row.year > 0 { parts.append(String(row.year)) }
        if !row.group.isEmpty { parts.append(row.group) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Catalog reads (parent mode)

    private func services() -> (GuideCatalogService, FilmCatalogService) {
        let guide = guideService ?? GuideCatalogService(container: modelContext.container)
        let film = filmService ?? FilmCatalogService(container: modelContext.container)
        guideService = guide
        filmService = film
        return (guide, film)
    }

    private func loadApproved() async {
        approvedLoaded = false
        let (guide, film) = services()
        let channelKeys = settings.approvedChannelKeys
        let filmKeys = settings.approvedFilmKeys
        approvedChannels = await guide.page(
            keys: channelKeys, offset: 0,
            limit: max(channelKeys.count, 1)).rows
        approvedFilms = await film.byKeys(filmKeys).rows
        approvedLoaded = true
    }

    private func loadResults() async {
        isLoading = true
        resultNote = nil
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let (guide, film) = services()
        if addKind == .channels {
            // The kid's live sources and hidden categories,
            // adult locked off, restriction explicitly
            // empty: this PIN-gated screen is the one place
            // a kids session may see the full catalog.
            var filter = GuideFilterV2()
            filter.slugs = playlists
                .filter { $0.kind.isLive && KidsApprovalV2.sourceInApprovalScope($0, kid: profile, profiles: profiles) }
                .map(\.slug)
            filter.adultVisible = false
            filter.hideUnplayable = settings.hideUnplayable
            filter.searchQuery = query
            filter.hiddenCategories = HiddenCategoriesV2.names(
                settings.hiddenCategories, kind: .live)
            filter.kidsRestriction = KidsRestrictionV2()
            let scan = await guide.scan(filter)
            if query.isEmpty { categoryCounts = scan.categoryCounts }
            channelResults = await guide.page(
                keys: scan.keys, offset: 0, limit: 80).rows
            resultNote = scan.keys.count > channelResults.count
                ? "Showing the first \(channelResults.count) of \(scan.keys.count) channels — search by name to narrow it down."
                : nil
        } else {
            let mode = addKind == .episodes ? "tv" : "movies"
            var sourceIds = Set(playlists
                .filter { $0.kind.isVod && KidsApprovalV2.sourceInApprovalScope($0, kid: profile, profiles: profiles) }
                .map(\.slug))
            for source in archiveSources
            where KidsApprovalV2.sourceInApprovalScope(source, kid: profile, profiles: profiles) {
                sourceIds.insert(source.id)
            }
            var filter = FilmLoadFilterV2(
                sourceIds: sourceIds, mode: mode,
                localOnly: settings.localOnly,
                hideWebmOnly: settings.hideWebmOnly,
                hideUnplayable: settings.hideUnplayable,
                adultVisible: false,
                hiddenCategories: HiddenCategoriesV2.names(
                    settings.hiddenCategories, kind: .vod))
            filter.kidsRestriction = KidsRestrictionV2()
            // Ungrouped on purpose: episodes are individual
            // approvals, so the parent picks episodes, not
            // show cards that approve nothing.
            filter.seriesGrouped = false
            let keys: [String]
            if query.isEmpty {
                keys = await film.page(filter: filter, offset: 0, limit: 80).keys
                resultNote = "The first titles alphabetically — search by title to find a specific one."
            } else {
                keys = await film.search(filter: filter, query: query, limit: 80).keys
                resultNote = keys.count >= 80
                    ? "Showing the first 80 matches — add a word to narrow it down."
                    : nil
            }
            filmResults = await film.byKeys(keys).rows
        }
        didSearch = true
        isLoading = false
    }
}

// MARK: - The parent door inside a kids session

/// Parent PIN first, then that kid's approved-content
/// screen. The unlock lives only in this view's state:
/// closing it, or backgrounding the app, re-locks, and
/// the full-catalog results die with the child view. The
/// kids surfaces underneath never lose their restriction.
struct KidsParentApprovalGateV2: View {
    let profile: ViewingProfileV2
    /// False from a standard profile's Settings (the
    /// parent is already outside kids); true inside a
    /// kids session, always.
    var requiresPin: Bool = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var unlocked = false
    @State private var pinEntry = ""
    @State private var pinMessage: String?

    private var settingPin: Bool { !ParentPinV2.isSet }

    var body: some View {
        NavigationStack {
            Group {
                if unlocked || !requiresPin {
                    KidsApprovedContentViewV2(profile: profile)
                } else {
                    pinPad
                }
            }
            .toolbar {
                ToolbarItem {
                    Button(unlocked || !requiresPin ? "Done" : "Cancel") {
                        unlocked = false
                        pinEntry = ""
                        dismiss()
                    }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                unlocked = false
                pinEntry = ""
            }
        }
    }

    private var pinPad: some View {
        // The shared door (Dec 11, 2026): throttled, and
        // setup only outside a kids session - this pad
        // used to offer to CREATE the parent PIN to
        // whoever held a kids session with none set.
        ParentPinDoorViewV2(
            door: ParentControlsV2.approvalDoor(
                activeKind: ProfileKindV2(
                    rawValue: UserDefaults.standard.string(
                        forKey: AppSettingsKey.activeProfileKind) ?? "")
                    ?? .standard,
                parentPinSet: ParentPinV2.isSet),
            reason: "Enter the parent PIN to approve content for \(profile.name). \(profile.name)'s profile stays approved-only the whole time."
        ) {
            unlocked = true
        }
        .navigationTitle("Parent: approve content")
    }
}

/// What an empty (or no-match) kids screen says: whose
/// list is empty, where approval lives, and a focusable
/// door right here. Renders nothing outside a kids
/// profile, so surfaces can include it unconditionally
/// in their empty states.
struct KidsEmptyApprovalViewV2: View {
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeKind: String = "standard"
    @State private var showingParentDoor = false
    @FocusState private var doorFocused: Bool

    private var activeKid: ViewingProfileV2? {
        guard activeKind == ProfileKindV2.kids.rawValue else { return nil }
        let active = ProfileStoreV2.activeProfile(profiles: profiles)
        return active?.settings.kind == .kids ? active : nil
    }

    var body: some View {
        if let kid = activeKid {
            VStack(spacing: 16) {
                Label(kid.settings.approvedChannelKeys.isEmpty
                        && kid.settings.approvedFilmKeys.isEmpty
                      ? "Nothing approved for \(kid.name) yet"
                      : "Only approved content shows for \(kid.name)",
                      systemImage: "figure.child")
                    .font(.title3.bold())
                Text(KidsApprovalLogicV2.emptyMessage(name: kid.name))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    showingParentDoor = true
                } label: {
                    Label("Parent: approve content", systemImage: "lock")
                }
                .buttonStyle(.borderedProminent)
                .focused($doorFocused)
            }
            .padding()
            .task {
                // tvOS: an empty kids screen must land the
                // remote on the one door it offers, after a
                // beat for the focus engine (the gate
                // lesson, Dec 10, 2026 21:43).
                #if os(tvOS)
                try? await Task.sleep(nanoseconds: 150_000_000)
                doorFocused = true
                #endif
            }
            .sheet(isPresented: $showingParentDoor) {
                KidsParentApprovalGateV2(profile: kid, requiresPin: true)
            }
        }
    }
}

// MARK: - One parent per kid

/// The parent relationship (Eric, Dec 10, 2026
/// 21:36-21:37). The rule shipped, plainly:
///   - Every kid has ONE parent: a standard profile,
///     picked first when the kid is created. The kid
///     starts from that parent's sources and filters
///     (adult locked off, approvals empty, no locks).
///   - Day to day the named parent manages: approval
///     buttons on titles and channels, and the direct
///     Settings rows, appear in the parent's profile,
///     for that parent's kids. "Approve for all your
///     kids" means exactly those kids, each list written
///     on its own.
///   - The parent-control PIN is the override, so another
///     adult is never locked out in practice: another
///     standard profile can open a kid's list from
///     Settings with that PIN, and the door inside the
///     kids profile always takes it.
///   - Kids created before parents existed resolve to
///     the oldest standard profile, named in the UI as
///     an automatic assignment until confirmed or changed.
///   - A parent with kids cannot be deleted until the
///     kids are reassigned. No orphans, no silent state.
/// Two PINs, kept distinct on purpose: a PROFILE PIN
/// locks entry to one profile and syncs; the
/// PARENT-CONTROL PIN guards kids settings and leaving a
/// kids profile, per device. A PIN on the parent profile
/// is suggested at creation, never required.
enum KidsParentV2 {

    static func standards(_ profiles: [ViewingProfileV2]) -> [ViewingProfileV2] {
        profiles.filter { $0.settings.kind == .standard }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// The stored parent when it still names a standard
    /// profile; otherwise the oldest standard profile
    /// (the legacy assignment).
    static func parent(
        of kid: ViewingProfileV2, in profiles: [ViewingProfileV2]
    ) -> ViewingProfileV2? {
        let adults = standards(profiles)
        return adults.first { $0.id == kid.settings.parentProfileId }
            ?? adults.first
    }

    /// True when the parent was resolved, not chosen.
    static func isLegacyAssignment(
        _ kid: ViewingProfileV2, in profiles: [ViewingProfileV2]
    ) -> Bool {
        !standards(profiles).contains { $0.id == kid.settings.parentProfileId }
    }

    static func kids(
        of parent: ViewingProfileV2, in profiles: [ViewingProfileV2]
    ) -> [ViewingProfileV2] {
        profiles.filter {
            $0.settings.kind == .kids
                && self.parent(of: $0, in: profiles)?.id == parent.id
        }
    }

    /// Day-to-day management: the named parent, in their
    /// own profile. Everyone else goes through the
    /// parent-control PIN.
    static func canManage(
        active: ViewingProfileV2?, kid: ViewingProfileV2,
        in profiles: [ViewingProfileV2]
    ) -> Bool {
        guard let active, active.settings.kind == .standard else { return false }
        return parent(of: kid, in: profiles)?.id == active.id
    }

    static func deletionBlocker(
        _ profile: ViewingProfileV2, in profiles: [ViewingProfileV2]
    ) -> String? {
        let mine = kids(of: profile, in: profiles)
        guard !mine.isEmpty else { return nil }
        return "\(profile.name) is the parent of "
            + mine.map(\.name).joined(separator: ", ")
            + ". Reassign each kid first — Settings → Profile → their Approved content → Parent — then this profile can be deleted. A kid is never left without a parent."
    }

    static func relationshipLine(
        kid: ViewingProfileV2, in profiles: [ViewingProfileV2]
    ) -> String {
        guard let parent = parent(of: kid, in: profiles) else {
            return "\(kid.name) · Kids · no standard profile to be the parent"
        }
        return "\(kid.name) · Kids · parent: \(parent.name)"
            + (isLegacyAssignment(kid, in: profiles)
               ? " (assigned automatically — confirm or change in Approved content)"
               : "")
    }

    /// A kid's starting settings: the PARENT's sources
    /// and filters, not whoever happened to be on screen.
    static func kidsSettings(parent: ViewingProfileV2) -> ProfileSettings {
        var settings = parent.settings
        settings.kind = .kids
        settings.parentProfileId = parent.id
        settings.approvedFilmKeys = []
        settings.approvedChannelKeys = []
        settings.accessPinRecord = ""
        settings.adultVisible = false
        return settings
    }

    /// Create a kid for a chosen parent. The suggested
    /// parent profile PIN is applied only when the parent
    /// has none and a valid one was offered - skippable,
    /// never blocking.
    @MainActor
    static func createKid(
        name: String, parent: ViewingProfileV2, kidPin: String,
        suggestedParentPin: String, context: ModelContext
    ) -> ViewingProfileV2 {
        if !parent.settings.isPinLocked,
           ProfilePinV2.isValidShape(suggestedParentPin) {
            var parentSettings = parent.settings
            parentSettings.accessPinRecord =
                ProfilePinV2.record(pin: suggestedParentPin)
            parent.settings = parentSettings
        }
        let kid = ViewingProfileV2(name: name)
        var settings = kidsSettings(parent: parent)
        settings.accessPinRecord = ProfilePinV2.record(pin: kidPin)
        kid.settings = settings
        context.insert(kid)
        try? context.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        return kid
    }
}

/// Pick the parent first (standard profiles only), with
/// the suggested-but-skippable PIN on the parent profile.
struct KidsParentPickerV2: View {
    let profiles: [ViewingProfileV2]
    @Binding var parentId: String
    @Binding var suggestedParentPin: String

    private var adults: [ViewingProfileV2] { KidsParentV2.standards(profiles) }
    private var selected: ViewingProfileV2? {
        adults.first { $0.id == parentId } ?? adults.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Parent profile").font(.headline)
            if adults.isEmpty {
                Text("A kid needs a standard profile as their parent. Add a standard profile first.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(adults) { adult in
                Button { parentId = adult.id } label: {
                    Label(
                        adult.name + (adult.settings.isPinLocked
                                      ? " · profile PIN set" : ""),
                        systemImage: selected?.id == adult.id
                            ? "checkmark.circle.fill" : "person")
                }
            }
            Text("One parent per kid. The kid starts from the parent's sources and filters, and the parent approves their content day to day. The parent-control PIN can always step in for another adult.")
                .font(.callout).foregroundStyle(.secondary)
            if let selected, !selected.settings.isPinLocked {
                Text("Suggested: a PIN on \(selected.name)'s profile keeps kids from switching into it. Optional — leave it empty to skip. This profile PIN locks entry to \(selected.name); the parent-control PIN is separate and guards kids settings and leaving a kids profile.")
                    .font(.callout).foregroundStyle(.secondary)
                SecureField("Optional 4-digit PIN for \(selected.name)",
                            text: $suggestedParentPin)
            }
        }
    }
}

/// Add a profile, parent first for a kid, then straight
/// to approving content instead of an empty profile.
/// The iPhone picker and Settings share this; the TV
/// gate keeps its ten-foot layout over the same rules.
struct AddProfileViewV2: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    /// Settings switches to a new standard profile; the
    /// gate lands back on the cards. Kids never auto-enter.
    var switchToStandard: Bool = false

    @State private var name = ""
    @State private var kind: ProfileKindV2 = .standard
    @State private var parentId = ""
    @State private var kidPin = ""
    @State private var suggestedParentPin = ""
    @State private var createdKid: ViewingProfileV2?
    @State private var createdNeedsPin = false
    /// The household's first parent PIN, when none exists
    /// yet: a kid cannot be created without one
    /// (ParentControlsV2, Dec 11, 2026) - it used to be
    /// offered after, skippable, and no PIN meant no gates.
    @State private var newParentPin = ""

    private var parent: ViewingProfileV2? {
        KidsParentV2.standards(profiles).first { $0.id == parentId }
            ?? KidsParentV2.standards(profiles).first
    }
    private var canAdd: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && (kidPin.isEmpty || ProfilePinV2.isValidShape(kidPin))
            && (suggestedParentPin.isEmpty
                || ProfilePinV2.isValidShape(suggestedParentPin))
            && (kind == .standard || parent != nil)
            && (kind == .standard || ParentControlsV2.kidCreationAllowed(
                parentPinSet: ParentPinV2.isSet, offeredPin: newParentPin))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Kind") {
                    HStack(spacing: 12) {
                        Button { kind = .standard } label: {
                            Label("Standard", systemImage: kind == .standard
                                  ? "checkmark.circle.fill" : "person")
                        }
                        Button { kind = .kids } label: {
                            Label("Kids", systemImage: kind == .kids
                                  ? "checkmark.circle.fill" : "figure.child")
                        }
                    }
                }
                if kind == .kids {
                    Section {
                        KidsParentPickerV2(
                            profiles: profiles, parentId: $parentId,
                            suggestedParentPin: $suggestedParentPin)
                    }
                }
                Section(kind == .kids ? "Kid" : "Profile") {
                    TextField(kind == .kids ? "Kid's name" : "Profile name",
                              text: $name)
                    Text(kind == .kids
                         ? "Only titles and channels the parent approves, one by one. Adult categories are locked off. It starts empty — approving content is the next step, right after this."
                         : "Sources and filters copy the profile on screen now. History starts empty.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if kind == .kids, !ParentPinV2.isSet {
                    Section("Parent PIN (required)") {
                        SecureField("At least 4 digits", text: $newParentPin)
                        Text("A kids profile needs a parent PIN: it locks Settings and the way out of the kids profile, and gates approving content. One PIN for the household, synced as a salted hash, never the PIN itself.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Section("Profile PIN (optional)") {
                    SecureField("4 digits", text: $kidPin)
                    Text("Locks entry to this profile on every device. The parent-control PIN is separate: it guards kids settings and leaving a kids profile, stays on this device, and can always unlock or reset a profile PIN.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section {
                    Button(kind == .kids ? "Add kid, then approve content"
                           : "Add profile") { add() }
                        .disabled(!canAdd)
                    Button("Cancel", role: .cancel) { dismiss() }
                }
            }
            .navigationTitle("Add profile")
        }
        .sheet(item: $createdKid) { kid in
            KidsParentApprovalGateV2(profile: kid, requiresPin: createdNeedsPin)
        }
        .onChange(of: createdKid?.id) { _, id in
            if id == nil && !name.isEmpty { dismiss() }
        }
    }

    private func add() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if kind == .kids, let parent {
            if !ParentPinV2.isSet { ParentPinV2.set(newParentPin) }
            createdNeedsPin = !ParentPinV2.isSet
            createdKid = KidsParentV2.createKid(
                name: trimmed, parent: parent, kidPin: kidPin,
                suggestedParentPin: suggestedParentPin, context: modelContext)
            return
        }
        let profile = ViewingProfileV2(name: trimmed)
        var settings = ProfileStoreV2.newProfileSettings(
            kind: .standard,
            preserving: ProfileStoreV2.activeProfile(profiles: profiles))
        settings.accessPinRecord = ProfilePinV2.record(pin: kidPin)
        settings = ProfileStoreV2.copyingSourceSwitches(
            settings,
            from: ProfileStoreV2.activeProfile(profiles: profiles),
            context: modelContext)
        profile.settings = settings
        modelContext.insert(profile)
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
        if switchToStandard {
            ProfileStoreV2.switchProfile(
                to: profile, profiles: profiles + [profile], context: modelContext)
        }
        dismiss()
    }
}

// MARK: - Approval switches the source on (Dec 11, 2026)

extension KidsApprovalV2 {
    /// A new source is its adder's alone
    /// (SourceEnablementV2), so approval has two halves
    /// it did not need before. Scope: the parent-facing
    /// screens search the kid's sources AND the parent's,
    /// or content in a source the parent just added could
    /// never be found to approve. Write: approving
    /// anything switches its source on for that kid,
    /// explicitly, or the approval would be a checkmark
    /// over a source their screens never read. Removal
    /// never switches a source off - other approvals may
    /// live there, and approved-only is the boundary.
    static func sourceInApprovalScope(
        _ playlist: PlaylistV2, kid: ViewingProfileV2,
        profiles: [ViewingProfileV2]
    ) -> Bool {
        ProfileStoreV2.isPlaylistEnabled(playlist, profile: kid)
            || KidsParentV2.parent(of: kid, in: profiles).map {
                ProfileStoreV2.isPlaylistEnabled(playlist, profile: $0)
            } == true
    }

    static func sourceInApprovalScope(
        _ source: OnDemandSourceV2, kid: ViewingProfileV2,
        profiles: [ViewingProfileV2]
    ) -> Bool {
        ProfileStoreV2.isSourceEnabled(source, profile: kid)
            || KidsParentV2.parent(of: kid, in: profiles).map {
                ProfileStoreV2.isSourceEnabled(source, profile: $0)
            } == true
    }

    /// The settings with every source holding these keys
    /// switched on. Channel keys carry their slug; film
    /// keys are title identity, so their sources are one
    /// indexed read per chunk of keys (a category snapshot
    /// can hold thousands; the predicate never does).
    static func switchingOnSources(
        _ settings: ProfileSettings, keys: [String],
        isFilm: Bool, context: ModelContext
    ) -> ProfileSettings {
        guard !keys.isEmpty else { return settings }
        var out = settings
        var slugs: Set<String> = []
        if isFilm {
            for start in stride(from: 0, to: keys.count, by: 200) {
                let chunk = Array(keys[start..<min(start + 200, keys.count)])
                let rows = (try? context.fetch(FetchDescriptor<FilmSourceV2>(
                    predicate: #Predicate { chunk.contains($0.filmKey) }))) ?? []
                slugs.formUnion(rows.map(\.sourceSlug))
            }
        } else {
            slugs = Set(keys.compactMap { FavoritesScopeV2.slug(ofChannelKey: $0) })
        }
        for slug in slugs where !slug.isEmpty {
            out.sourceEnabled[slug] = true
        }
        return out
    }
}

// MARK: - The parent PIN door (Dec 11, 2026)

/// One PIN pad for every parent door - Settings in a
/// kids profile, the approval door, the legacy household
/// setting its first PIN - so the throttle and the words
/// cannot drift per surface. Three wrong tries pause
/// entry for 30 seconds (ProfilePinV2.pauseSeconds, the
/// gate's own rule). The locked-no-PIN state offers no
/// setup, on purpose: the person holding a kids session
/// may be the kid, and the old approval door let them
/// create the parent PIN and approve anything. Its one
/// button goes to Who's watching, where an adult profile
/// is asked to set the PIN before entering.
/// Pad metrics, one set per platform (pure, tested).
nonisolated enum PinPadMetricsV2 {
    #if os(tvOS)
    nonisolated static let keyWidth: CGFloat = 104
    nonisolated static let keyHeight: CGFloat = 64
    nonisolated static let spacing: CGFloat = 14
    #else
    nonisolated static let keyWidth: CGFloat = 76
    nonisolated static let keyHeight: CGFloat = 54
    nonisolated static let spacing: CGFloat = 10
    #endif
    /// The submit row spans the grid: three keys plus
    /// the two gaps between them.
    nonisolated static var submitWidth: CGFloat {
        keyWidth * 3 + spacing * 2
    }
}

/// THE PIN pad (Dec 13, 2026, second rework). Eric on
/// device, on the first rework: "it doesn't even have a
/// way to submit, it leaves things highlighted after
/// you select them and the sizing is awkward."
///
/// What was actually wrong, per pad:
///   - The TV gate pad used DEFAULT button styles: the
///     system draws its own focus card, and its Enter
///     key was .borderedProminent - permanently
///     accent-filled whether focused or not, a stuck
///     highlight by design. Digit keys had a width and
///     no height, so the grid stretched unevenly.
///   - The shared door drew its highlight from its
///     focus state, but its Unlock key was ALSO
///     .borderedProminent (permanently lit), it sat
///     OUTSIDE the pad's focus section below the grid -
///     in the TV Settings sheet it fell below the fold
///     of a pad that no longer scrolls, so on the TV
///     there was effectively no submit - and a pressed
///     digit keeps focus, so its accent fill standing
///     after a press read as a stuck selection.
///
/// The unified rules, both pads, one component:
///   - Every key is .plain; EVERY visual - digits,
///     Delete, Clear/Back, and the submit key - is
///     drawn from the ONE focus state in this file.
///     No system button style contributes a fill, so
///     nothing can stay lit except the key focus is
///     actually on, and the submit is never pre-lit.
///   - Submit is a labelled key INSIDE the grid, full
///     grid width, always focusable (never disabled -
///     a disabled key is a focus hole on tvOS);
///     submitting too short a PIN is the caller's
///     message, not a dead key.
///   - Fixed key sizes from PinPadMetricsV2, centered,
///     no container stretching, no scrolling.
///   - Entered digits show ONLY in the caller's dots
///     row; a key press changes no key's appearance.
struct PinPadV2: View {
    @Binding var entry: String
    var maxDigits: Int = 12
    var submitTitle: String
    /// Row 4's third key: Clear (the door) or Back
    /// (the TV gate). Delete is always row 4 left.
    var thirdKeyTitle: String
    var onThirdKey: () -> Void
    var onSubmit: () -> Void

    @FocusState private var focusedKey: String?

    private func keyLabel(
        _ label: String, id: String, font: Font,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(font)
                .frame(width: PinPadMetricsV2.keyWidth,
                       height: PinPadMetricsV2.keyHeight)
                .background(
                    focusedKey == id
                        ? Color.accentColor
                        : Color.secondary.opacity(0.18),
                    in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(focusedKey == id ? Color.white : Color.primary)
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .focused($focusedKey, equals: id)
    }

    var body: some View {
        VStack(spacing: PinPadMetricsV2.spacing) {
            ForEach([["1", "2", "3"], ["4", "5", "6"],
                     ["7", "8", "9"]], id: \.self) { row in
                HStack(spacing: PinPadMetricsV2.spacing) {
                    ForEach(row, id: \.self) { digit in
                        keyLabel(digit, id: digit,
                                 font: .title3.weight(.semibold)) {
                            if entry.count < maxDigits { entry += digit }
                        }
                    }
                }
            }
            HStack(spacing: PinPadMetricsV2.spacing) {
                keyLabel("Delete", id: "delete", font: .callout.weight(.semibold)) {
                    if !entry.isEmpty { entry.removeLast() }
                }
                keyLabel("0", id: "0", font: .title3.weight(.semibold)) {
                    if entry.count < maxDigits { entry += "0" }
                }
                keyLabel(thirdKeyTitle, id: "third",
                         font: .callout.weight(.semibold),
                         action: onThirdKey)
            }
            Button(action: onSubmit) {
                Text(submitTitle)
                    .font(.title3.weight(.bold))
                    .frame(width: PinPadMetricsV2.submitWidth,
                           height: PinPadMetricsV2.keyHeight)
                    .background(
                        focusedKey == "submit"
                            ? Color.accentColor
                            : Color.secondary.opacity(0.30),
                        in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(
                        focusedKey == "submit" ? Color.white : Color.primary)
                    .contentShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .focused($focusedKey, equals: "submit")
            #if os(iOS)
            .keyboardShortcut(.return, modifiers: [])
            #endif
        }
        .pinFocusSection()
        .task {
            #if os(tvOS)
            try? await Task.sleep(nanoseconds: 150_000_000)
            if focusedKey == nil { focusedKey = "1" }
            #endif
        }
    }
}

struct ParentPinDoorViewV2: View {
    let door: ParentControlsV2.Door
    /// What is behind this door, in one sentence.
    let reason: String
    var onUnlock: () -> Void

    @State private var pinEntry = ""
    @State private var pinMessage: String?
    @State private var wrongAttempts = 0
    @State private var pausedUntil: Date?

    var body: some View {
        // NOT a ScrollView (Dec 11, 2026): the pad is
        // fixed-size, and wrapping it in a scroll view
        // made tvOS scroll on every focus move. The pad
        // itself is PinPadV2 (Dec 13, 2026): one focus
        // state, every key's visual drawn from it, the
        // submit a labelled key inside the grid.
        VStack(spacing: 20) {
                Image(systemName: "lock.fill")
                    .font(.title)
                    .foregroundStyle(.secondary)
                Text(door == .needsSetup ? "Set a parent PIN"
                     : door == .lockedNoPin ? "Locked" : "Parent PIN")
                    .font(.title).bold()
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if door == .lockedNoPin {
                    Button {
                        NotificationCenter.default.post(
                            name: .iptvSwitchProfileRequested, object: nil)
                    } label: {
                        Label("Who's watching", systemImage: "person.crop.circle")
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    pad
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
    }

    private var explanation: String {
        switch door {
        case .needsSetup:
            return "This household has a kids profile and no parent PIN yet. Choose at least 4 digits - it locks Settings and the way out of a kids profile, gates approving content, and syncs as a salted hash, never the PIN itself. " + reason
        case .lockedNoPin:
            return "No parent PIN is set yet, so this stays locked in a kids profile. A parent sets one from their own profile - Who's watching asks before an adult profile opens. Approved shows and channels keep playing exactly as they are."
        case .needsPin, .open:
            return reason
        }
    }

    private var pad: some View {
        VStack(spacing: 20) {
            Text(pinEntry.isEmpty ? "\u{2014}"
                 : String(repeating: "\u{2022}", count: pinEntry.count))
                .font(.title2.bold())
            if let pinMessage {
                Text(pinMessage).font(.callout).foregroundStyle(.red)
            }
            // The one pad (PinPadV2): submit is a labelled
            // key inside the grid, always focusable - the
            // old Unlock sat below the grid, disabled until
            // the PIN was long enough, and in the TV sheet
            // below the fold: no submit Eric could reach.
            PinPadV2(
                entry: $pinEntry,
                submitTitle: door == .needsSetup ? "Save parent PIN" : "Unlock",
                thirdKeyTitle: "Clear",
                onThirdKey: { pinEntry = "" },
                onSubmit: { submit() })
        }
    }

    private func submit() {
        if let pausedUntil, pausedUntil > Date() {
            pinMessage = "Too many wrong tries. Wait a few seconds."
            pinEntry = ""
            return
        }
        if door == .needsSetup {
            guard ParentPinV2.isValidShape(pinEntry) else { return }
            ParentPinV2.set(pinEntry)
            pinEntry = ""
            pinMessage = nil
            onUnlock()
            return
        }
        guard ParentPinV2.isValidShape(pinEntry) else {
            // The submit key is never disabled (a dead
            // key is a focus hole), so a too-short entry
            // is answered here, plainly.
            pinMessage = "Enter at least 4 digits."
            return
        }
        if ParentPinV2.isSet, ParentPinV2.verify(pinEntry) {
            wrongAttempts = 0
            pinEntry = ""
            pinMessage = nil
            onUnlock()
        } else {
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
        }
    }
}

/// Settings, whole, behind the parent PIN in a kids
/// profile (Dec 11, 2026, Eric: "the settings need to be
/// behind that pin"). Before this, neither platform
/// gated Settings at all: sources could be added,
/// removed and switched, the config imported or exported,
/// history cleared, rails and filters flipped, the TMDB
/// key and diagnostics opened - only bits of the Profile
/// section were disabled. Gating the tab whole, in one
/// shared wrapper, is what keeps a future Settings screen
/// from being born ungated. The unlock lives in this
/// view's state only: leaving the tab, backgrounding, or
/// the profile changing re-locks it. A standard profile
/// in a household with kids and no PIN sets one here
/// first (ParentControlsV2); everyone else never sees it.
struct ParentGatedSettingsV2<Content: View>: View {
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @AppStorage(AppSettingsKey.activeProfileKind) private var activeKindRaw: String = "standard"
    @Environment(\.scenePhase) private var scenePhase
    @State private var unlocked = false
    @ViewBuilder let content: () -> Content

    private var door: ParentControlsV2.Door {
        ParentControlsV2.settingsDoor(
            activeKind: ProfileKindV2(rawValue: activeKindRaw) ?? .standard,
            hasKids: profiles.contains { $0.settings.kind == .kids },
            parentPinSet: ParentPinV2.isSet,
            unlocked: unlocked)
    }

    var body: some View {
        Group {
            if door == .open {
                content()
            } else {
                ParentPinDoorViewV2(
                    door: door,
                    reason: "Settings in a kids profile - sources, profiles, filters, data, all of it - needs the parent PIN. It locks again when you leave Settings."
                ) {
                    unlocked = true
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { unlocked = false }
        }
        .onChange(of: activeKindRaw) { _, _ in unlocked = false }
        .onDisappear { unlocked = false }
    }
}
