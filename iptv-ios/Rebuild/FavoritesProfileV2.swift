// FavoritesProfileV2.swift
//
// Favorites belong to the profile (Eric, Dec 10, 2026
// 23:45 EST, the feature list; deferred that night on
// purpose - a schema change on a huge store at midnight
// deserved its own run, and this is it). The shape is
// per-profile history's, already shipped and already
// survived Eric's devices: a composite unique key
// ("fav|<profileId>|<channelKey>"), the profile and the
// channel as defaulted scalar fields, sync ids and
// tombstones per profile by construction. Favorites are
// CHANNELS - films cannot be starred anywhere in the
// app - so there is no film half to split.
//
// Migration, Eric's call ("we don't have any users it
// doesn't matter, it's just me"): the shared stars are
// COPIED to every existing standard profile, kids get
// none (their approvals are a separate list a parent
// chose; inheriting an adult's stars is the kids problem
// itself). Copying rather than history's oldest-profile
// rule because a star list two adults built together
// should not vanish from one of them; un-starring is one
// press, re-finding a channel in 26,000 is not. The
// table is user-scale (dozens), so the migration is one
// small idempotent pass at launch behind the same safe
// mode as history's - no checkpoint, because there are
// no pages to checkpoint. A legacy row arriving later
// through sync (the other device had not updated yet)
// is migrated by the same pass after the apply, and the
// bare id tombstones on the next stamped sync because
// the snapshot still holds it and the store no longer
// does.
//
// What stays shared, deliberately: the catalog. Ingest
// favorites-first scans every profile's stars (a channel
// somebody starred should land early whoever is
// watching), EPG tiers put the current profile's stars
// first and everyone else's in tier three, and load
// ordering puts the current profile's favorites-bearing
// sources first without dropping anyone else's. Current
// first, never current only.

import Foundation
import SwiftData
import SwiftUI

nonisolated enum FavoriteProfileV2 {
    static func key(profileId: String, channelKey: String) -> String {
        profileId.isEmpty ? channelKey : "fav|\(profileId)|\(channelKey)"
    }
    /// The profile a composite favorite key belongs to,
    /// "" for a legacy bare channel key. Channel keys
    /// carry their own "|", so the split stops at two.
    static func profileId(ofFavoriteKey key: String) -> String {
        let parts = key.split(separator: "|", maxSplits: 2).map(String.init)
        return parts.count == 3 && parts[0] == "fav" ? parts[1] : ""
    }
    static func channelKey(ofFavoriteKey key: String) -> String {
        let parts = key.split(separator: "|", maxSplits: 2).map(String.init)
        return parts.count == 3 && parts[0] == "fav" ? parts[2] : key
    }
    /// A cache key's spelling of one profile's stars.
    /// The count alone was the old key, and two profiles
    /// with the same number of different stars would have
    /// shared a scan - user-scale, so the keys themselves
    /// are the honest signature.
    static func signature(_ channelKeys: some Collection<String>) -> String {
        channelKeys.sorted().joined(separator: ",")
    }
}

enum FavoritesProfileV2 {

    /// Copy legacy shared stars to every standard
    /// profile, then remove the shared rows. A no-op once
    /// nothing is unassigned; with no standard profile the
    /// shared rows stay, invisible, until one exists. A
    /// star a profile already made for itself wins over
    /// the copy (its own name and date stand).
    @MainActor
    static func migrateSharedFavorites(context: ModelContext) {
        let rows = (try? context.fetch(FetchDescriptor<FavoriteV2>())) ?? []
        let shared = rows.filter { $0.profileId.isEmpty }
        guard !shared.isEmpty else { return }
        let profiles = (try? context.fetch(FetchDescriptor<ViewingProfileV2>(
            sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let standard = profiles.filter { $0.settings.kind == .standard }
        guard !standard.isEmpty else { return }
        var held = Set(rows.filter { !$0.profileId.isEmpty }.map(\.key))
        for row in shared {
            let channel = row.contentKey.isEmpty ? row.key : row.contentKey
            for profile in standard {
                let target = FavoriteProfileV2.key(
                    profileId: profile.id, channelKey: channel)
                guard held.insert(target).inserted else { continue }
                context.insert(FavoriteV2(
                    key: channel, name: row.name, tvgId: row.tvgId,
                    streamURL: row.streamURL, createdAt: row.createdAt,
                    profileId: profile.id))
            }
            context.delete(row)
        }
        try? context.save()
    }

    /// A deleted profile's stars go with it. Sync follows
    /// from the rows being gone: the next stamped sync
    /// tombstones each composite id, so the other device
    /// deletes its copies instead of resurrecting them.
    @MainActor
    static func deleteFavorites(profileId: String, context: ModelContext) {
        let wanted = profileId
        for row in (try? context.fetch(FetchDescriptor<FavoriteV2>(
            predicate: #Predicate { $0.profileId == wanted }))) ?? [] {
            context.delete(row)
        }
    }
}

/// Where the Guide lands (Eric, Dec 11, 2026 00:15
/// EST: "when the app loads we should default to
/// favorites in the guide if there are any"). Decided
/// once, at the one door every cold launch and profile
/// switch already passes through - switchProfile, after
/// the profile's settings are applied and before the
/// preload starts, so the warmed rows ARE the landing
/// rows (the preload builder reads the same default)
/// and All never flashes first. A manual category pick
/// afterwards is the session's, untouched by tab
/// returns and data ticks, because nothing re-runs
/// this. Kids get their own stars when they have marked
/// any approved channels, and otherwise the approved
/// list whole - approvals are not favorites and are
/// never renamed into them. Favorites also outrank a
/// Settings default category: Eric asked for the
/// landing, and the category is one pick away.
nonisolated enum GuideLandingV2 {
    static func favoritesOnly(hasFavorites: Bool) -> Bool { hasFavorites }
}

extension FavoritesProfileV2 {
    /// Land this profile's Guide on Favorites when it has
    /// any, on its ordinary default when it has none.
    /// One bounded count, never the table.
    @MainActor
    static func landOnFavorites(profileId: String, context: ModelContext) {
        let wanted = profileId
        let count = (try? context.fetchCount(FetchDescriptor<FavoriteV2>(
            predicate: #Predicate { $0.profileId == wanted }))) ?? 0
        UserDefaults.standard.set(
            GuideLandingV2.favoritesOnly(hasFavorites: count > 0),
            forKey: AppSettingsKey.favoritesOnly)
    }

    /// Star or unstar one channel for the CURRENT
    /// profile, the one toggle every surface calls
    /// (Eric, Dec 11, 2026 00:12 EST: "Click the star in
    /// the IOS app should let you add it to favorites" -
    /// the Guide row star). Read fresh from the store by
    /// composite key, never from a view's captured list:
    /// the grid sits behind an EquatableView, and a
    /// closure holding an old star list inserts a
    /// duplicate unique key whose save fails silently -
    /// a star that does nothing, which is the report.
    /// Sync follows from the row: an insert is a new
    /// per-profile record, a delete tombstones on the
    /// next stamped sync.
    @MainActor
    static func toggle(_ channel: ChannelRow, context: ModelContext) {
        let wanted = FavoriteProfileV2.key(
            profileId: HistoryProfileV2.currentId(),
            channelKey: channel.key)
        let held = (try? context.fetch(FetchDescriptor<FavoriteV2>(
            predicate: #Predicate { $0.key == wanted }))) ?? []
        if let existing = held.first {
            context.delete(existing)
        } else {
            context.insert(FavoriteV2(
                key: channel.key, name: channel.name,
                tvgId: channel.tvgId,
                streamURL: channel.primaryStreamURL))
        }
        try? context.save()
        CatalogInvalidationV2.shared.bump()
    }
}

#if os(iOS)
/// The star itself, one shape on every iOS row: its own
/// button beside the row's tap area (never inside it -
/// a nested button in SwiftUI is a decoration), at
/// least 48 points each way with the whole frame as the
/// hit shape, filled yellow for this profile's stars
/// and an outline otherwise. A kids profile's rows are
/// approved-only before favorites are ever consulted
/// (the scan's first clause), so a kid's star can only
/// mark a channel a parent already approved - never a
/// side door to the catalog.
struct FavoriteStarButtonV2: View {
    let channelName: String
    let isFavorite: Bool
    var height: CGFloat = 48
    let onToggle: () -> Void

    var body: some View {
        Button {
            onToggle()
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.title3)
                .foregroundStyle(isFavorite ? Color.yellow : Color.secondary)
                .frame(width: 48, height: max(height, 48))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityLabel(isFavorite
            ? "Remove \(channelName) from Favorites"
            : "Add \(channelName) to Favorites")
    }
}
#endif
