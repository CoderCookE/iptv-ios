// SampleSeedService.swift
//
// The demo seed (recorded in docs/REBUILD.md, Dec 9,
// 2026): two sample sources so a fresh install has
// something to test with —
//
//   - one live playlist: the Free-TV project's
//     playlist (free-to-air channels; verified Dec 9,
//     2026: HTTP 200, 2,190 entries, broadcaster
//     streams grouped by country, no adult groups);
//   - one On Demand source: the Internet Archive's
//     feature_films collection (public-domain feature
//     films; verified the same day via the IA API —
//     the collection exists and holds ~30k items),
//     shaped exactly like the config file's ia-feature
//     entry, so it loads through the ordinary M6
//     ArchiveSourceService path.
//
// Two entry points over one insertion core:
//
//   - seedIfEmpty() — the launch path (ProfileGateView):
//     insert the samples ONLY when the store has no
//     playlists and no On Demand sources at all, so a
//     user's own setup is never seeded over. (Honest
//     edge, unchanged: a user who deletes EVERY source
//     returns to both-empty, and the next launch
//     re-seeds; the samples are labelled, and that
//     state is indistinguishable from a fresh install.)
//   - loadSamples() — the "Load sample sources" button
//     (the Guide / On Demand empty states and Settings'
//     add-source areas, Eric's pick Dec 9 over
//     launch-evaluation changes): PER-SAMPLE idempotent
//     insertion. Each sample is looked up independently
//     — the live playlist by its slug, the Archive
//     source by its id — and only the missing ones are
//     inserted; no other row is ever touched, so the
//     button works on a partially-set-up install where
//     the both-empty launch guard can never fire again
//     (one stray row of the user's own — a VOD playlist,
//     an Archive source — disables seedIfEmpty forever
//     while the live Guide still shows "no sources").
//     The result reports each sample's outcome so the
//     button can answer honestly instead of the launch
//     path's silent no-op.
//
// The seeded rows are ordinary PlaylistV2 /
// OnDemandSourceV2 rows — kind stamped, enabled,
// "Sample" in their names, no auth — and nothing
// downstream special-cases them: they load, disable,
// and delete through the same paths as any source.
// Uniqueness is the models' own (@Attribute(.unique)
// on PlaylistV2.slug and OnDemandSourceV2.id), so a
// duplicate insert cannot land twice.
//
// Caveat, recorded with the decision: the app's
// original posture was NO bundled sources (the App
// Store 5.2.3 shape — a generic player the user adds
// sources to). This seed is for testing convenience
// and gets revisited before any submission.

import Foundation
import SwiftData

/// The two sample definitions, as pure values, so the
/// tests pin exactly what a fresh install gets.
enum SampleSeedV2 {
    static let livePlaylistSlug = "sample-freetv"
    static let livePlaylistName = "Sample — Free-TV (free-to-air)"
    static let livePlaylistURL =
        "https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8"

    static let archiveSourceId = "sample-ia-feature-films"
    static let archiveSourceName = "Sample — Internet Archive Feature Films"
    static let archiveCollection = "feature_films"
}

/// What happened to ONE sample in a load pass.
enum SampleSeedOutcomeV2: Equatable, Sendable {
    /// This pass inserted the sample.
    case inserted
    /// The sample row already existed; untouched.
    case alreadyPresent
    /// The sample was missing but the save failed;
    /// nothing was written for it.
    case failed
}

/// What a per-sample load pass did — the button's
/// answer, per sample, never a silent aggregate.
struct SampleLoadResultV2: Equatable, Sendable {
    var livePlaylist: SampleSeedOutcomeV2
    var archiveSource: SampleSeedOutcomeV2
    var ranOnMainThread: Bool = false

    var insertedAny: Bool {
        livePlaylist == .inserted || archiveSource == .inserted
    }

    /// The one-line answer the views show after a tap,
    /// in the app's plain wording.
    var message: String {
        if livePlaylist == .failed || archiveSource == .failed {
            return "The sample sources couldn't be added. Try again."
        }
        if insertedAny { return "Samples added." }
        return "Samples already loaded."
    }
}

/// What a launch seed pass did.
struct SampleSeedResultV2: Equatable, Sendable {
    /// True when this pass inserted the two samples.
    var seeded: Bool = false
    var ranOnMainThread: Bool = false
}

actor SampleSeedService {
    private let container: ModelContainer
    let probe = ExecutorProbe()

    init(container: ModelContainer) {
        self.container = container
    }

    /// Insert the two samples when — and only when —
    /// the store has no playlists and no On Demand
    /// sources. The launch path; its semantics are
    /// unchanged by the button's arrival.
    func seedIfEmpty() async -> SampleSeedResultV2 {
        probe.record()
        var result = SampleSeedResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? false)
        let context = ModelContext(container)
        let playlistCount = (try? context.fetchCount(
            FetchDescriptor<PlaylistV2>())) ?? 0
        let sourceCount = (try? context.fetchCount(
            FetchDescriptor<OnDemandSourceV2>())) ?? 0
        guard playlistCount == 0, sourceCount == 0 else { return result }

        let load = insertMissingSamples()
        result.seeded = load.livePlaylist == .inserted
            && load.archiveSource == .inserted
        return result
    }

    /// The button's pass: insert whichever sample is
    /// missing, independently, and report each one's
    /// outcome. Safe to tap repeatedly and on any
    /// install, however it was set up.
    func loadSamples() async -> SampleLoadResultV2 {
        probe.record()
        return insertMissingSamples()
    }

    /// The shared insertion core: look each sample up
    /// by its unique key, insert only the missing ones,
    /// save once. A failed save rolls back and reports
    /// the attempted samples as failed — never a crash
    /// over a demo convenience, and never silent.
    private func insertMissingSamples() -> SampleLoadResultV2 {
        let context = ModelContext(container)
        var liveOutcome: SampleSeedOutcomeV2 = .alreadyPresent
        var archiveOutcome: SampleSeedOutcomeV2 = .alreadyPresent

        let liveSlug = SampleSeedV2.livePlaylistSlug
        let liveCount = (try? context.fetchCount(
            FetchDescriptor<PlaylistV2>(
                predicate: #Predicate { $0.slug == liveSlug }))) ?? 0
        if liveCount == 0 {
            context.insert(PlaylistV2(
                slug: SampleSeedV2.livePlaylistSlug,
                name: SampleSeedV2.livePlaylistName,
                url: SampleSeedV2.livePlaylistURL,
                kind: .live,
                isEnabled: true))
            liveOutcome = .inserted
        }

        let archiveId = SampleSeedV2.archiveSourceId
        let archiveCount = (try? context.fetchCount(
            FetchDescriptor<OnDemandSourceV2>(
                predicate: #Predicate { $0.id == archiveId }))) ?? 0
        if archiveCount == 0 {
            context.insert(OnDemandSourceV2(
                id: SampleSeedV2.archiveSourceId,
                type: .archive_collection,
                name: SampleSeedV2.archiveSourceName,
                isEnabled: true,
                mediaType: "movies",
                licenseFilter: "none",
                licenseFilterQuery: nil,
                notes: "",
                collection: SampleSeedV2.archiveCollection,
                kind: "feature",
                apiBaseUrl: nil))
            archiveOutcome = .inserted
        }

        if liveOutcome == .inserted || archiveOutcome == .inserted {
            do {
                try context.save()
            } catch {
                context.rollback()
                if liveOutcome == .inserted { liveOutcome = .failed }
                if archiveOutcome == .inserted { archiveOutcome = .failed }
            }
        }
        return SampleLoadResultV2(
            livePlaylist: liveOutcome,
            archiveSource: archiveOutcome,
            ranOnMainThread: probe.lastRunOnMainThread ?? false)
    }
}
