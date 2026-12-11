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
        approvedForAll ? "Approved for all kids — remove from all"
            : "Approve for all kids"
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
            profile.settings = settings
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
        save(settings, for: profile, context: context)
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

    private var settings: ProfileSettings { profile.settings }
    private var approvedChannelKeys: Set<String> { Set(settings.approvedChannelKeys) }
    private var approvedFilmKeys: Set<String> { Set(settings.approvedFilmKeys) }
    private var otherKids: [ViewingProfileV2] {
        profiles.filter { $0.settings.kind == .kids && $0.id != profile.id }
    }

    var body: some View {
        List {
            headerSection
            addSection
            resultsSection
            approvedSection
            if !otherKids.isEmpty { copySection }
        }
        .navigationTitle("\(profile.name) — Approved content")
        .task(id: approvedIdentity) { await loadApproved() }
        .task { if !didSearch { await loadResults() } }
    }

    /// Reload the approved rows when the list itself
    /// changes (a toggle here, a sync arrival).
    private var approvedIdentity: String {
        settings.approvedChannelKeys.joined(separator: ",")
            + "|" + settings.approvedFilmKeys.joined(separator: ",")
    }

    private var headerSection: some View {
        Section {
            Text("\(profile.name)'s own list — \(KidsApprovalLogicV2.countsLine(titles: settings.approvedFilmKeys.count, channels: settings.approvedChannelKeys.count)).")
                .font(.headline)
            Text("Only what is approved here shows in \(profile.name)'s profile: no other channels or titles, in the Guide, On Demand or search. Episodes are approved one by one, never a whole show, and adult categories can never be approved. Changes sync to your other devices with \(profile.name)'s profile.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var addSection: some View {
        Section("Add to \(profile.name)'s list") {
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
                .filter { $0.kind.isLive && ProfileStoreV2.isPlaylistEnabled($0, profile: profile) }
                .map(\.slug)
            filter.adultVisible = false
            filter.hideUnplayable = settings.hideUnplayable
            filter.searchQuery = query
            filter.hiddenCategories = HiddenCategoriesV2.names(
                settings.hiddenCategories, kind: .live)
            filter.kidsRestriction = KidsRestrictionV2()
            let scan = await guide.scan(filter)
            channelResults = await guide.page(
                keys: scan.keys, offset: 0, limit: 80).rows
            resultNote = scan.keys.count > channelResults.count
                ? "Showing the first \(channelResults.count) of \(scan.keys.count) channels — search by name to narrow it down."
                : nil
        } else {
            let mode = addKind == .episodes ? "tv" : "movies"
            var sourceIds = Set(playlists
                .filter { $0.kind.isVod && ProfileStoreV2.isPlaylistEnabled($0, profile: profile) }
                .map(\.slug))
            for source in archiveSources
            where ProfileStoreV2.isSourceEnabled(source, profile: profile) {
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
        ScrollView {
            VStack(spacing: 20) {
                Text(settingPin ? "Set a parent PIN" : "Parent PIN")
                    .font(.title).bold()
                Text(settingPin
                     ? "No parent PIN is set on this device yet. Choose at least 4 digits — it gates approving content and leaving a kids profile, stays on this device, and never syncs."
                     : "Enter the parent PIN to approve content for \(profile.name). \(profile.name)'s profile stays approved-only the whole time.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text(pinEntry.isEmpty ? "—"
                     : String(repeating: "•", count: pinEntry.count))
                    .font(.title2.bold())
                if let pinMessage {
                    Text(pinMessage).font(.callout).foregroundStyle(.red)
                }
                VStack(spacing: 12) {
                    ForEach([["1", "2", "3"], ["4", "5", "6"],
                             ["7", "8", "9"]], id: \.self) { row in
                        HStack(spacing: 12) {
                            ForEach(row, id: \.self) { digit in
                                Button(digit) {
                                    if pinEntry.count < 12 { pinEntry += digit }
                                }
                            }
                        }
                    }
                    HStack(spacing: 12) {
                        Button("Delete") {
                            if !pinEntry.isEmpty { pinEntry.removeLast() }
                        }
                        Button("0") {
                            if pinEntry.count < 12 { pinEntry += "0" }
                        }
                        Button("Clear") { pinEntry = "" }
                    }
                }
                Button {
                    submit()
                } label: {
                    Label(settingPin ? "Save PIN and approve content"
                          : "Unlock — approve content for \(profile.name)",
                          systemImage: "lock.open")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!ParentPinV2.isValidShape(pinEntry))
            }
            .padding()
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Parent: approve content")
    }

    private func submit() {
        if settingPin {
            guard ParentPinV2.isValidShape(pinEntry) else { return }
            ParentPinV2.set(pinEntry)
            pinEntry = ""
            pinMessage = nil
            unlocked = true
            return
        }
        if ParentPinV2.verify(pinEntry) {
            pinEntry = ""
            pinMessage = nil
            unlocked = true
        } else {
            pinEntry = ""
            pinMessage = "That PIN didn't match. Try again."
        }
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
            }
            .padding()
            .sheet(isPresented: $showingParentDoor) {
                KidsParentApprovalGateV2(profile: kid, requiresPin: true)
            }
        }
    }
}
