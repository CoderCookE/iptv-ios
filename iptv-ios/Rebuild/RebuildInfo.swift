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
//
// BUILD STAMP (Dec 10, 2026, Eric: "are you updating the
// version numbers on the build pages?"). We were not, in
// any way that helped: the bundle sat at 1.0 (1) and the
// milestone at M10 through dozens of commits Eric built
// and tested the same day, so the profile gate and both
// About screens could not say which build was on the
// device. `buildStamp` now moves with EVERY commit that
// changes app code (tests/docs-only commits do not change
// the binary, so they do not move it): the date in
// America/New_York, a dot, and a sequence that starts at
// 1 each date and increments per app-code commit that
// date. A run landing three app commits on Dec 11 ships
// 2026-12-11.1, .2, .3 in those commits respectively —
// bumping only at the end of a run leaves the intermediate
// pushes Eric actually builds indistinguishable, which is
// the bug. The marketing version stays 1.0 and the bundle
// build number stays the project's own (App Store
// versioning is not this stamp's job).
//
// Why not generated at build time (a script phase stamping
// the build machine's clock, or the git SHA): that is the
// ideal, and it means editing the project file's app
// targets and a user script phase — sandboxing differs per
// target here, Pods phases are in the same lists, git may
// be absent, and a failing phase breaks the very build it
// labels — on a machine with no Xcode to prove it fails
// soft even once. Recorded in docs/REBUILD.md as the
// upgrade to make when someone can build it once; until
// then the stamp above is manual, mandatory, and one line.

import Foundation

enum RebuildInfo {
    /// The channel name shown in the version label.
    nonisolated static let channel = "Rebuild"

    /// The current milestone tag (docs/REBUILD.md B.7).
    /// Bump per milestone — see the bump rule above.
    /// M11's code is complete; what remains is seeing the
    /// generated icon on a TV home screen (the PNGs are
    /// not in the repo), so the label says exactly that
    /// instead of still claiming M10.
    nonisolated static let milestone = "M11 (TV icon pending)"

    /// Which app-code commit this binary is — see the
    /// build-stamp rule in the file header. Bump in every
    /// commit that changes app code.
    nonisolated static let buildStamp = "2026.12.11.07.28.56"

    /// Debug or Release, from the compilation itself (Dec
    /// 11, 2026 01:47 EST: "I thought I turned off debug" -
    /// a freeze diagnosis had been leaning on Debug on the
    /// A8, and no record anywhere said which configuration
    /// was actually running. His scheme screenshot a minute
    /// later said Release). Every playback record carries
    /// this now, so the question is settled by the log and
    /// never by memory again.
    nonisolated static var configuration: String {
        #if DEBUG
        return "Debug"
        #else
        return "Release"
        #endif
    }

    /// The label the profile gate renders, e.g.
    /// "1.0 (1) · Rebuild M11 (TV icon pending) · build
    /// 2026.12.10.19.18.42": the bundle's short version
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
        return "\(short) (\(build)) · \(channel) \(milestone) · build \(buildStamp) · \(configuration)"
    }
}
