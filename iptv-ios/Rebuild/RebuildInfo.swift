// RebuildInfo.swift
//
// The rebuild's identity — the single source of truth for
// which build of the rebuild this is. The profile gate
// (ProfileGateView.swift) shows `versionLabel` at the
// bottom of the pre-entry screens so Eric can tell at a
// glance that he is running the right build: he switches
// between main builds and rebuild builds, and between
// rebuild milestones, and the bundle version alone cannot
// tell those apart.
//
// BUMP RULE: the commit that lands each milestone bumps
// `milestone` here (M2, M3, …), in the same commit as the
// milestone's work. This file is the one place the tag
// lives; nothing else hard-codes it.

import Foundation

enum RebuildInfo {
    /// The channel name shown in the version label.
    nonisolated static let channel = "Rebuild"

    /// The current milestone tag (docs/REBUILD.md B.7).
    /// Bump per milestone — see the bump rule above.
    nonisolated static let milestone = "M10"

    /// The label the profile gate renders, e.g.
    /// "1.0 (1) · Rebuild M1": the bundle's short version
    /// and build number, read from the bundle at runtime
    /// (CFBundleShortVersionString / CFBundleVersion), plus
    /// the rebuild identity above. Falls back to "?" for a
    /// missing bundle value rather than hiding the label —
    /// a label that cannot say which build this is has
    /// failed at its only job.
    nonisolated static var versionLabel: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build)) · \(channel) \(milestone)"
    }
}
