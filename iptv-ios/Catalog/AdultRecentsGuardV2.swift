// AdultRecentsGuardV2.swift
//
// "It should never end up in recently watched at all"
// (Eric, Dec 19, 2026). Adult content is kept OUT of
// the history records, not filtered at display: while
// a profile's Hide adult content in Recently Watched
// setting is on (the default), the write paths refuse
// to record it - no resume row for Continue Watching,
// no Recently Watched row for a live channel, no
// timestamp bump on a row already there, and sync
// apply does not re-add adult rows for a profile whose
// switch is on. Turning the switch on also clears the
// adult rows already recorded (WatchHistoryV2's
// clearAdultEntries). What was never recorded cannot
// come back when the switch is turned off; recording
// simply resumes from then on.
//
// One adult rule: AdultCategoryV2, the classifier the
// Guide and the kids fence already use. A film's group
// and a channel's stored category list are judged by
// it here exactly as there - no second detector. Kids
// profiles are fenced separately and harder; this
// guard never weakens that, it only ever refuses or
// removes recordings.

import Foundation

nonisolated enum AdultRecentsGuardV2 {

    /// The active profile's switch, read from the
    /// defaults mirror ProfileStoreV2.apply writes.
    /// Absent means ON - the ProfileSettings default,
    /// so a profile (or a build) that predates the
    /// setting hides adult recordings.
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: AppSettingsKey.hideAdultInRecentlyWatched) as? Bool ?? true
    }

    /// One profile's own switch, for the paths that
    /// handle many profiles' rows at once (sync apply).
    static func isEnabled(for settings: ProfileSettings) -> Bool {
        settings.hideAdultInRecentlyWatched
    }

    /// A film / episode's group, judged once.
    static func isAdultFilm(group: String) -> Bool {
        AdultCategoryV2.isAdult(group)
    }

    static func shouldRecordFilm(group: String, hideAdult: Bool) -> Bool {
        !hideAdult || !isAdultFilm(group: group)
    }

    /// A channel's stored category list: ";"-joined,
    /// the shape ChannelV2.categoryKeys stores and the
    /// Guide scan splits the same way.
    static func isAdultChannel(categoryKeys: String) -> Bool {
        categoryKeys.split(separator: ";")
            .contains { AdultCategoryV2.isAdult(String($0)) }
    }

    static func shouldRecordChannel(categoryKeys: String, hideAdult: Bool) -> Bool {
        !hideAdult || !isAdultChannel(categoryKeys: categoryKeys)
    }
}
