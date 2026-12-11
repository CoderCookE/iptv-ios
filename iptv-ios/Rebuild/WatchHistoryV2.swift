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
// Profiles: these records carry no profile in v2 (nor do
// favourites) — watch history is the device's, shared by
// profiles, and the Settings copy says so rather than
// pretending a per-profile delete exists. Scoping
// playback writes per profile is its own design change,
// recorded in docs/REBUILD.md, not smuggled in here.

import Foundation
import SwiftData

enum WatchHistoryV2 {

    /// Remove one film / imported video: its resume row
    /// and any channel row under the same key.
    static func removeFilm(key: String, context: ModelContext) {
        let resumes = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.key == key }))) ?? []
        for row in resumes { context.delete(row) }
        let watched = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.key == key }))) ?? []
        for row in watched { context.delete(row) }
        try? context.save()
    }

    /// Clear Continue Watching: every resume row, and
    /// nothing else. The sync tombstones follow from the
    /// rows being gone (see the header).
    static func clearFilms(context: ModelContext) {
        let resumes = (try? context.fetch(
            FetchDescriptor<ResumePositionV2>())) ?? []
        for row in resumes { context.delete(row) }
        try? context.save()
    }

    /// Remove one channel from Recently Watched.
    static func removeChannel(key: String, context: ModelContext) {
        let watched = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.key == key }))) ?? []
        for row in watched { context.delete(row) }
        try? context.save()
    }

    /// Clear the channel history, and nothing else.
    static func clearChannels(context: ModelContext) {
        let watched = (try? context.fetch(
            FetchDescriptor<RecentlyWatchedV2>())) ?? []
        for row in watched { context.delete(row) }
        try? context.save()
    }
}
