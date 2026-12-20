// WatchHistoryV2.swift
//
// Deleting watch history, in one place (Dec 10, 2026,
// Eric: "we also need the ability to delete recently
// watched"). What existed and what did not, by audit:
//
//   - RecentlyWatchedV2 is CHANNELS only, and Settings
//     already deleted them one by one and all at once,
//     iPhone and TV. It does not sync at all, so a
//     deletion cannot resurrect — each device's channel
//     history is its own.
//   - Films and imported videos live only as
//     ResumePositionV2 (Continue Watching is
//     resume-driven; there is no separate film history
//     record). A rail entry could be removed by
//     long-press / hold Select, but there was no list of
//     them anywhere and no clear-all — the actual gap
//     behind Eric's ask. Settings → Profile → Recently
//     Watched now carries both halves on both platforms.
//
// Semantics, stated because two records invite drift:
// removing a film removes its resume position (they are
// the same row — there is no "keep my place but hide the
// entry" state to offer honestly), plus any channel row
// under the same key, as the rail's remove always did.
// Clearing channels never touches resume, and clearing
// Continue Watching never touches channels. Favourites,
// playlists and the catalog are never touched by any of
// it, and playing something again simply records it
// again.
//
// Sync: resume deletions already propagate as
// tombstones (SetupSyncV2 stamps an item gone from the
// previous document, merge honours it by time, apply
// deletes the row on the other device, 180 days), so
// deleting the row here is the whole job — no second
// deletion record to keep in step. The one standard
// limit: a resume that had never synced from this
// device can still arrive from the other device's copy,
// because absence before a first sync is not deletion.
//
// Profiles (Dec 10, 2026, later): history is per profile
// - see HistoryProfileV2 below. Deletes here touch only
// the active profile's rows. Favourites stay shared in
// this slice, stated there.

import Foundation
import SwiftData

enum WatchHistoryV2 {

    // Every delete names its profile, defaulting to the
    // active one (Dec 11, 2026 CI): the id lives in shared
    // UserDefaults, Swift Testing runs suites in parallel,
    // and a profile suite holding an id there mid-test
    // re-keyed another suite's history rows under it
    // (774/776 - the two failures were this race, not the
    // code under test). Callers in the app take the
    // default; tests say whose history they mean.

    /// Remove one film / imported video: its resume row
    /// and any channel row under the same key.
    static func removeFilm(
        key contentKey: String, context: ModelContext,
        profileId: String = HistoryProfileV2.currentId()
    ) {
        let key = HistoryProfileV2.key(profileId: profileId, contentKey: contentKey)
        let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.key == key }))) ?? []
        for row in resumes { context.delete(row) }
        let watched = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.key == key }))) ?? []
        for row in watched { context.delete(row) }
        try? context.save()
        CatalogInvalidationV2.shared.bump()
    }

    /// Clear Continue Watching: every resume row, and
    /// nothing else. The sync tombstones follow from the
    /// rows being gone (see the header).
    static func clearFilms(
        context: ModelContext,
        profileId: String = HistoryProfileV2.currentId()
    ) {
        let mine = profileId
        let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.profileId == mine }))) ?? []
        for row in resumes { context.delete(row) }
        try? context.save()
        CatalogInvalidationV2.shared.bump()
    }

    /// Remove one channel from Recently Watched.
    static func removeChannel(
        key contentKey: String, context: ModelContext,
        profileId: String = HistoryProfileV2.currentId()
    ) {
        let key = HistoryProfileV2.key(profileId: profileId, contentKey: contentKey)
        let watched = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.key == key }))) ?? []
        for row in watched { context.delete(row) }
        try? context.save()
        CatalogInvalidationV2.shared.bump()
    }

    /// Turning "Hide adult content in Recently Watched"
    /// on (Dec 19, 2026): remove this profile's adult
    /// rows from BOTH halves of the history - resume
    /// rows whose group is adult (Continue Watching),
    /// and channel rows whose channel's categories are
    /// adult (Recently Watched). Catalog rows are never
    /// touched; the channel fetch only reads. The
    /// deletions are ordinary row deletions, so the
    /// sync tombstones carry them to the other device
    /// like any other clear. Returns what was removed.
    static func clearAdultEntries(
        context: ModelContext,
        profileId: String = HistoryProfileV2.currentId()
    ) -> (films: Int, channels: Int) {
        var films = 0
        let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.profileId == profileId }))) ?? []
        for row in resumes
        where AdultRecentsGuardV2.isAdultFilm(group: row.group) {
            context.delete(row)
            films += 1
        }
        var channels = 0
        let watched = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.profileId == profileId }))) ?? []
        if !watched.isEmpty {
            let keyList = Array(Set(watched.map(\.contentKey)))
            let found = (try? context.fetch(FetchDescriptor<ChannelV2>(
                predicate: #Predicate { keyList.contains($0.key) }))) ?? []
            let adultKeys = Set(found
                .filter {
                    AdultRecentsGuardV2.isAdultChannel(
                        categoryKeys: $0.categoryKeys)
                }
                .map(\.key))
            for row in watched where adultKeys.contains(row.contentKey) {
                context.delete(row)
                channels += 1
            }
        }
        if films + channels > 0 {
            try? context.save()
            CatalogInvalidationV2.shared.bump()
        }
        return (films: films, channels: channels)
    }

    /// Clear the channel history, and nothing else.
    static func clearChannels(
        context: ModelContext,
        profileId: String = HistoryProfileV2.currentId()
    ) {
        let mine = profileId
        let watched = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.profileId == mine }))) ?? []
        for row in watched { context.delete(row) }
        try? context.save()
        CatalogInvalidationV2.shared.bump()
    }
}

/// Who history belongs to (Eric, Dec 10, 2026: "shared
/// history is definitely a problem"). Resume, Continue
/// Watching and recently watched are per profile;
/// favourites stayed shared in that slice, deliberately,
/// and got their own pass Dec 11, 2026
/// (FavoritesProfileV2) - same composite shape, copying
/// to the standard profiles where history went to the
/// oldest.
///
/// Migration, least-surprising: legacy shared history goes
/// to the OLDEST STANDARD profile (Eric's, in practice),
/// never copied to everyone and never to a kids profile -
/// kids inheriting adult history is the problem itself.
/// With no standard profile it stays unassigned and
/// invisible until one exists.
nonisolated enum HistoryProfileV2 {
    static func currentId(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: AppSettingsKey.activeProfileId) ?? ""
    }
    static func key(profileId: String, contentKey: String) -> String {
        profileId.isEmpty ? contentKey : "hist|\(profileId)|\(contentKey)"
    }
    static func currentKey(_ contentKey: String) -> String {
        key(profileId: currentId(), contentKey: contentKey)
    }
    /// The profile a synced history id belongs to, for caps.
    static func profileId(ofHistoryKey key: String) -> String {
        let parts = key.split(separator: "|", maxSplits: 2).map(String.init)
        return parts.count == 3 && parts[0] == "hist" ? parts[1] : ""
    }
    static func contentKey(ofHistoryKey key: String) -> String {
        let parts = key.split(separator: "|", maxSplits: 2).map(String.init)
        return parts.count == 3 && parts[0] == "hist" ? parts[2] : key
    }
}

extension WatchHistoryV2 {
    /// Give legacy shared rows to the oldest standard
    /// profile. Runs at launch after the Default ensure;
    /// a no-op once nothing is unassigned. A collision
    /// with a row the profile already made keeps the newer.
    @MainActor
    static func migrateSharedHistory(context: ModelContext) {
        let profiles = (try? context.fetch(FetchDescriptor<ViewingProfileV2>(
            sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        guard let owner = profiles.first(where: { $0.settings.kind == .standard })
        else { return }
        let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>())) ?? []
        let assigned = Dictionary(
            resumes.filter { !$0.profileId.isEmpty }.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first })
        for row in resumes where row.profileId.isEmpty {
            let content = row.contentKey.isEmpty ? row.key : row.contentKey
            let target = HistoryProfileV2.key(profileId: owner.id, contentKey: content)
            if let held = assigned[target] {
                if row.updatedAt <= held.updatedAt { context.delete(row); continue }
                context.delete(held)
                // Save the delete before re-keying onto its
                // unique key: two rows holding one unique
                // value in a single save is a constraint
                // failure the try? below would swallow,
                // leaving the migration to retry - and
                // re-fail - every launch (Dec 10, 2026
                // launch audit). History is user-scale, so
                // the extra save is nothing.
                try? context.save()
            }
            row.profileId = owner.id
            row.contentKey = content
            row.key = target
        }
        let watched = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>())) ?? []
        let watchedAssigned = Dictionary(
            watched.filter { !$0.profileId.isEmpty }.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first })
        for row in watched where row.profileId.isEmpty {
            let content = row.contentKey.isEmpty ? row.key : row.contentKey
            let target = HistoryProfileV2.key(profileId: owner.id, contentKey: content)
            if let held = watchedAssigned[target] {
                if row.watchedAt <= held.watchedAt { context.delete(row); continue }
                context.delete(held)
                try? context.save()
            }
            row.profileId = owner.id
            row.contentKey = content
            row.key = target
        }
        try? context.save()
    }

    /// A deleted profile's history goes with it.
    @MainActor
    static func deleteHistory(profileId: String, context: ModelContext) {
        let wanted = profileId
        for row in (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.profileId == wanted }))) ?? [] {
            context.delete(row)
        }
        for row in (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.profileId == wanted }))) ?? [] {
            context.delete(row)
        }
    }
}
