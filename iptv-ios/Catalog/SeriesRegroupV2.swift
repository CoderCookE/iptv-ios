// SeriesRegroupV2.swift
//
// The manual regroup (Eric, Dec 11, 2026 07:36 EST: "I
// can run the regroup manually"). Identity version 2
// reads Season 1 Episode 4, 1x04 and bare Episode N
// behind a separator (ShowIdentityV2.swift), but new
// rules alone only help new ingests - the catalog Eric
// has was stamped under version 1, and a row stamped
// markerless stays markerless until something re-reads
// it. This is that something, and it is a button, not a
// launch surprise: nothing here ever runs on its own,
// so a poison page can never loop at launch and Eric
// picks when his TV spends the time.
//
// Ungrouped rows only, deliberately. A full re-stamp
// could move rows BETWEEN shows under rules that were
// not in force when their card, counts and Continue
// Watching were built, and the only rows version 2 can
// newly help are the ones version 1 left with no show.
// Rows already grouped are not re-read, not re-keyed,
// not touched - which is also what makes the pass safe
// to cancel, crash in, or run twice. Nothing is keyed
// by show here: approvals, resume places, history and
// favorites all hang off the film key, which this pass
// never changes, and a newly grouped episode simply
// stops being its own card (or becomes its new show's
// card, when it is the first row of that show seen).
//
// The pass itself lives on SeriesGroupingService
// (SeriesGroupingV2.swift), because it must use the
// same page bookkeeping, bulk gate and playback pause
// as the backfill - a second engine would be a second
// set of ways to drift. This file is the persisted
// state, the centre the button drives, and the words.

import Combine
import Foundation
import SwiftData
import SwiftUI

/// One regroup run's numbers, persisted per page so a
/// cancel, a crash or a kill resumes with its counts,
/// not from zero. Counts are the pass's own, never
/// estimated; `remaining` is a fresh count at the end,
/// so a load that landed beside the pass is in it
/// honestly rather than arithmetic pretending otherwise.
nonisolated struct SeriesRegroupStatusV2: Equatable, Sendable {
    var version = 0
    /// Ungrouped TV titles when this run started.
    var before = 0
    var checked = 0
    /// Rows the new rules moved into a show.
    var grouped = 0
    var newShows = 0
    /// Grouped rows whose show already existed.
    var joinedExisting = 0
    /// Titles too malformed to parse, left as cards.
    var skipped = 0
    var remaining: Int?
    var finished = false
    var errorMessage: String?

    var isCurrentVersion: Bool { version == ShowIdentityV2.version }

    /// The counts as one plain sentence, shared by the
    /// running, stopped and done lines so they can never
    /// disagree about what a number means.
    var countsLine: String {
        var parts = ["\(grouped.formatted()) grouped"]
        if newShows > 0 {
            parts.append("\(newShows.formatted()) new shows")
        }
        if joinedExisting > 0 {
            parts.append("\(joinedExisting.formatted()) joined shows already here")
        }
        return parts.joined(separator: ", ")
    }
}

/// The persisted state: per device, like the catalog.
/// Nothing here syncs - the other device has its own
/// catalog and its own button.
nonisolated enum SeriesRegroupStateV2 {
    private static let prefix = "seriesRegroup.v1."

    static func stored(
        defaults: UserDefaults = .standard
    ) -> SeriesRegroupStatusV2? {
        let version = defaults.integer(forKey: prefix + "version")
        guard version > 0 else { return nil }
        let remaining = defaults.integer(forKey: prefix + "remaining")
        return SeriesRegroupStatusV2(
            version: version,
            before: defaults.integer(forKey: prefix + "before"),
            checked: defaults.integer(forKey: prefix + "checked"),
            grouped: defaults.integer(forKey: prefix + "grouped"),
            newShows: defaults.integer(forKey: prefix + "newShows"),
            joinedExisting: defaults.integer(forKey: prefix + "joined"),
            skipped: defaults.integer(forKey: prefix + "skipped"),
            remaining: remaining < 0 ? nil : remaining,
            finished: defaults.bool(forKey: prefix + "finished"),
            errorMessage: defaults.string(forKey: prefix + "error"))
    }

    static func save(_ status: SeriesRegroupStatusV2,
                     defaults: UserDefaults = .standard) {
        defaults.set(status.version, forKey: prefix + "version")
        defaults.set(status.before, forKey: prefix + "before")
        defaults.set(status.checked, forKey: prefix + "checked")
        defaults.set(status.grouped, forKey: prefix + "grouped")
        defaults.set(status.newShows, forKey: prefix + "newShows")
        defaults.set(status.joinedExisting, forKey: prefix + "joined")
        defaults.set(status.skipped, forKey: prefix + "skipped")
        defaults.set(status.remaining ?? -1, forKey: prefix + "remaining")
        defaults.set(status.finished, forKey: prefix + "finished")
        if let error = status.errorMessage {
            defaults.set(error, forKey: prefix + "error")
        } else {
            defaults.removeObject(forKey: prefix + "error")
        }
    }

    /// The sweep's place in title order, the backfill's
    /// own mechanism with its own keys: persisted after
    /// every saved page, so resuming never re-walks the
    /// titles already checked.
    static func cursor(defaults: UserDefaults = .standard)
        -> (title: String, key: String)? {
        guard let title = defaults.string(forKey: prefix + "cursorTitle"),
              let key = defaults.string(forKey: prefix + "cursorKey")
        else { return nil }
        return (title, key)
    }

    static func saveCursor(title: String, key: String,
                           defaults: UserDefaults = .standard) {
        defaults.set(title, forKey: prefix + "cursorTitle")
        defaults.set(key, forKey: prefix + "cursorKey")
    }

    static func clearCursor(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + "cursorTitle")
        defaults.removeObject(forKey: prefix + "cursorKey")
    }

    /// A run of the current rules stopped partway and
    /// can pick up. A checkpoint from older rules is not
    /// one: its cursor already walked past titles the
    /// new rules might read, so only a fresh run is
    /// offered then.
    static func hasCheckpoint(defaults: UserDefaults = .standard) -> Bool {
        guard let status = stored(defaults: defaults),
              status.isCurrentVersion, !status.finished
        else { return false }
        return cursor(defaults: defaults) != nil
    }
}

/// The one regroup run for the app. Started only by the
/// button below; the work is the grouping actor's, this
/// centre only publishes and owns the cancel.
@MainActor
final class SeriesRegroupCenterV2: ObservableObject {
    static let shared = SeriesRegroupCenterV2()
    @Published private(set) var status = SeriesRegroupStateV2.stored()
    @Published private(set) var isRunning = false
    /// Cancel pressed; the page in flight finishes its
    /// save first, so the checkpoint is always whole.
    @Published private(set) var isStopping = false
    /// Moves when a run ends, so the section re-counts
    /// the ungrouped number beside the button instead of
    /// quoting the one from before the run.
    @Published private(set) var completionCount = 0
    private var task: Task<Void, Never>?

    func start(container: ModelContainer, fresh: Bool) {
        guard task == nil else { return }
        isRunning = true
        isStopping = false
        // The shared centre outlives the run by design.
        task = Task(priority: .utility) {
            let service = SeriesGroupingService(container: container)
            self.status = await service.regroupUngrouped(fresh: fresh) { update in
                self.status = update
            }
            self.isRunning = false
            self.isStopping = false
            self.task = nil
            self.completionCount += 1
            // Cards moved: every cached surface looks
            // again, and the grouping line re-reads the
            // counts the pass just refreshed.
            CatalogInvalidationV2.shared.bump()
            SeriesGroupingCenterV2.shared.refreshStatus()
        }
    }

    /// Stop after the page in flight. The checkpoint and
    /// every row already grouped stay; picking it up is
    /// the same button.
    func cancel() {
        guard task != nil else { return }
        isStopping = true
        task?.cancel()
    }

    func refresh() {
        if !isRunning { status = SeriesRegroupStateV2.stored() }
    }
}

/// The regroup's half of Settings -> Data -> Series
/// grouping, one view both platforms render inside that
/// section: what the new rules are, the button, live
/// counts, Cancel, and what is left when it is done.
/// Every state is a real button or plain text beside
/// one, so the TV remote always has somewhere to land.
struct SeriesRegroupSettingsV2: View {
    let container: ModelContainer
    let groupingEnabled: Bool
    @ObservedObject private var center = SeriesRegroupCenterV2.shared
    @ObservedObject private var grouping = SeriesGroupingCenterV2.shared
    @State private var confirmingFresh = false

    var body: some View {
        Group {
            Text(line)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if center.isRunning {
                Button(center.isStopping ? "Stopping…" : "Cancel regrouping") {
                    center.cancel()
                }
                .disabled(center.isStopping)
            } else if canRun {
                if SeriesRegroupStateV2.hasCheckpoint() {
                    Button("Pick up regrouping where it stopped") {
                        center.start(container: container, fresh: false)
                    }
                    Button("Start regrouping over") {
                        confirmingFresh = true
                    }
                } else {
                    Button(buttonTitle) {
                        confirmingFresh = true
                    }
                }
            }
        }
        .confirmationDialog(
            "Regroup ungrouped titles?",
            isPresented: $confirmingFresh
        ) {
            Button("Regroup") {
                center.start(container: container, fresh: true)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Only TV titles with no show yet are re-read, under the new rules: Season 1 Episode 4, 1x04, and Episode 5 after a dash. Shows you already have are not touched, and favorites, resume places, history and kids approvals all stay. It runs in the background at half speed, stands down while something plays on this device, and you can cancel and pick it up later. On a big catalog it may take a while.")
        }
        .onAppear { center.refresh() }
    }

    private var canRun: Bool {
        groupingEnabled && grouping.status.ready
            && !grouping.isRunning && !BulkWorkPauseV2.isSafeModePaused
    }

    private var buttonTitle: String {
        if let status = center.status, status.finished, status.isCurrentVersion {
            return "Regroup ungrouped titles again"
        }
        return "Regroup ungrouped titles"
    }

    private var line: String {
        if center.isRunning {
            guard let status = center.status, status.before > 0 else {
                return "Regrouping ungrouped titles…"
            }
            let percent = min(100, status.checked * 100 / max(1, status.before))
            return "Regrouping: \(percent)% (\(status.checked.formatted()) of \(status.before.formatted()) ungrouped titles checked), \(status.countsLine). Half speed in the background, standing down while something plays; cancelling keeps everything grouped so far."
        }
        if !groupingEnabled {
            return "Regrouping waits for the switch above: with grouping off there are no shows to group into."
        }
        if BulkWorkPauseV2.isSafeModePaused {
            return "Regrouping waits for background work to be resumed - safe mode is holding every catalog pass, this one included."
        }
        if !grouping.status.ready {
            return "Regrouping comes after the first grouping finishes: it re-reads only the titles that pass left with no show."
        }
        if grouping.isRunning {
            return "Regrouping waits for the grouping pass running now; one catalog pass at a time."
        }
        guard let status = center.status else {
            return "The grouping rules learned new shapes - Season 1 Episode 4, 1x04, and Episode 5 after a dash. New loads use them already; regrouping re-reads the titles already here that have no show, when you say so. Nothing runs on its own."
        }
        if !status.isCurrentVersion {
            return "The grouping rules changed since the last regroup, so there may be more to find. Regrouping re-reads only the titles with no show."
        }
        if let error = status.errorMessage, !status.finished {
            return "Regrouping stopped: \(error) \(status.countsLine.capitalizedFirst) so far, and picking it up resumes where it stopped."
        }
        if status.finished {
            var text = "Regrouped: \(status.before.formatted()) ungrouped titles checked, \(status.countsLine)"
            if let remaining = status.remaining {
                text += ", \(remaining.formatted()) still their own card (specials, loose listings, shapes the rules refuse to guess at)"
            }
            text += ". Running it again only re-reads what is still ungrouped, so it is safe after a big load."
            return text
        }
        return "Regrouping stopped partway: \(status.checked.formatted()) of \(status.before.formatted()) checked, \(status.countsLine). Everything grouped so far is kept."
    }
}

private extension String {
    nonisolated var capitalizedFirst: String {
        prefix(1).uppercased() + dropFirst()
    }
}
