// RecentlyWatchedStore.swift
//
// Removing things from Recently Watched — the one place that
// deletes history rows, so every list that shows them removes
// them the same way.
//
// What "Recently Watched" is, in this app:
// - Live channels: one RecentlyWatched row per channel, written
//   when playback starts (PlayerViewModel.recordRecentlyWatched),
//   listed in Settings → Recently Watched.
// - Films and imported videos: one VodResume row each, listed in
//   On Demand → Continue Watching. Films never get a
//   RecentlyWatched row; the resume row IS their history.
//
// Removing an entry deletes only those history rows — the
// RecentlyWatched row and the VodResume row for the same key,
// where each exists. It never deletes the channel, the film, the
// imported video, a favourite, or a playlist / source, so the
// title stays in the library / Guide and plays again from the
// start. The two deletes are paired deliberately: a film removed
// from Continue Watching must not reappear there, and a channel
// removed from Recently Watched must not leave a resume row
// behind that would resurrect it.
//
// Clear-all is scoped to the list it clears: clearing Continue
// Watching deletes only VodResume rows; clearing Recently
// Watched in Settings deletes only RecentlyWatched rows. Both
// call sites confirm first (see OnDemandView and SettingsView).

import Foundation
import SwiftData

enum RecentlyWatchedStore {
    /// Remove one entry from Recently Watched: the
    /// RecentlyWatched row and the VodResume row for this key,
    /// where each exists. Nothing else is touched.
    static func remove(key: String, from context: ModelContext) {
        if let history = try? context.fetch(FetchDescriptor<RecentlyWatched>(
            predicate: #Predicate { $0.key == key }
        )).first {
            context.delete(history)
        }
        if let resume = try? context.fetch(FetchDescriptor<VodResume>(
            predicate: #Predicate { $0.key == key }
        )).first {
            context.delete(resume)
        }
        try? context.save()
    }

    /// Clear every film / imported video from Continue Watching:
    /// all VodResume rows. RecentlyWatched (live-channel) rows
    /// are untouched — they have their own Clear all in Settings.
    static func clearContinueWatching(from context: ModelContext) {
        if let resumes = try? context.fetch(FetchDescriptor<VodResume>()) {
            for resume in resumes { context.delete(resume) }
        }
        try? context.save()
    }

    /// Clear every live channel from Recently Watched: all
    /// RecentlyWatched rows. VodResume (Continue Watching) rows
    /// are untouched — they have their own Clear all on On Demand.
    static func clearRecentlyWatched(from context: ModelContext) {
        if let rows = try? context.fetch(FetchDescriptor<RecentlyWatched>()) {
            for row in rows { context.delete(row) }
        }
        try? context.save()
    }
}
