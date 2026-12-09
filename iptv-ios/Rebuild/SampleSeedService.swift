// SampleSeedService.swift
//
// The demo seed (recorded in docs/REBUILD.md, Dec 9,
// 2026): on a v2 store with NO playlists and NO On
// Demand sources at all, insert two sample sources so
// a fresh install has something to test with —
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
// The rules are the point: seed ONLY when both tables
// are empty (a user's own setup is never seeded over,
// and deleting the samples never brings them back —
// the tables are no longer both empty once anything
// was ever added... with one honest edge: a user who
// deletes EVERY source returns to both-empty, and the
// next launch re-seeds; the samples are labelled, and
// that state is indistinguishable from a fresh
// install). The seeded rows are ordinary PlaylistV2 /
// OnDemandSourceV2 rows — kind stamped, enabled,
// "Sample" in their names, no auth — and nothing
// downstream special-cases them: they load, disable,
// and delete through the same paths as any source.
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

/// What a seed pass did.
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
    /// sources. Idempotent by construction: after a
    /// seed, both tables are non-empty, so a second
    /// call is a no-op.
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

        context.insert(PlaylistV2(
            slug: SampleSeedV2.livePlaylistSlug,
            name: SampleSeedV2.livePlaylistName,
            url: SampleSeedV2.livePlaylistURL,
            kind: .live,
            isEnabled: true))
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
        do {
            try context.save()
            result.seeded = true
        } catch {
            // A failed save leaves the store unseeded;
            // the next launch retries. Never crash the
            // gate over a demo convenience.
            context.rollback()
        }
        return result
    }
}
