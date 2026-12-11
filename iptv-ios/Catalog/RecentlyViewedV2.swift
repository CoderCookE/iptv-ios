// RecentlyViewedV2.swift
//
// Recently Viewed channels (Eric, Dec 10, 2026 21:40,
// "lets add it" 23:34 EST): a category pinned beside
// Favorites in the Guide, both platforms, most recent
// first, 30 per profile. The rows already existed
// (RecentlyWatchedV2, per profile, written when a live
// player actually reaches playing - AVPlayer readyToPlay
// and VLC's playing state, never a detail open, never a
// failed attempt; no extra watched-seconds threshold,
// because Eric said playback start and channel surfing
// IS the list's point). This file is the pure ordering
// rule both Guides and the cap share.
//
// Identity is the channel key favorites use, so a
// playlist reload keeps the list; a channel that no
// longer exists simply matches nothing in the scan and
// drops quietly. Kids see only approved channels
// because the scan applies the kids restriction before
// every clause - unapproving a channel removes it here
// at once. Local first; sync later can ride the same
// per-profile keys history already uses, with tombstones
// added then (REBUILD.md).

import Foundation

nonisolated enum RecentlyViewedV2 {
    nonisolated static let cap = 30
    nonisolated static let categoryName = "Recently Viewed"
    nonisolated static let emptyMessage =
        "Channels you watch will show up here, most recent first."

    /// Most recent first, deduped by channel (a re-watch
    /// is the newest row, so it leads), capped.
    static func orderedKeys(
        _ rows: [(key: String, watchedAt: Date)], cap: Int = cap
    ) -> [String] {
        var seen: Set<String> = []
        var keys: [String] = []
        for row in rows.sorted(by: { $0.watchedAt > $1.watchedAt })
        where seen.insert(row.key).inserted {
            keys.append(row.key)
            if keys.count >= cap { break }
        }
        return keys
    }

    /// Why the pinned category is empty, in its three
    /// honest shapes. No filter is named that the
    /// category bypasses, and profile visibility is
    /// respected without a banner about it (Eric,
    /// Dec 11, 2026).
    static func empty(
        stored: Int, present: Int, heldBack: Int, loading: Bool
    ) -> String {
        if loading { return "Loading your recently viewed channels\u{2026}" }
        if stored == 0 { return emptyMessage }
        if present == 0 {
            return "You have watched \(stored) channel\(stored == 1 ? "" : "s"), but none are in a switched-on source right now. Turning the source back on in Settings brings them back; the list itself is untouched."
        }
        if heldBack >= present {
            return "Your recently viewed channels can't show under this profile's current settings. The list itself is untouched."
        }
        return emptyMessage
    }

    /// Where TV focus lands when a row is removed: the
    /// next row, else the previous, else nil (the header).
    static func focusAfterRemoval(
        keys: [String], removing: String
    ) -> String? {
        guard let index = keys.firstIndex(of: removing) else { return keys.first }
        if index + 1 < keys.count { return keys[index + 1] }
        return index > 0 ? keys[index - 1] : nil
    }

    /// Keys past the cap, for the write path's trim.
    static func keysToTrim(
        _ rows: [(key: String, watchedAt: Date)], cap: Int = cap
    ) -> [String] {
        let keep = Set(orderedKeys(rows, cap: cap))
        return rows.map(\.key).filter { !keep.contains($0) }
    }
}
