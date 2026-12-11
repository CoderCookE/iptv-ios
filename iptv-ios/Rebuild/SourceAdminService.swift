// SourceAdminService.swift
//
// Catalog cleanup for source deletion — Milestone 6 of
// the rebuild (docs/REBUILD.md B.7, B.3 inventory).
//
// Deleting a playlist or an Archive / API source drops
// its catalog data with it: v1 did that on the view's
// main context (PlaylistLoader.deleteChannels /
// deleteFilms), which is exactly the shape B.3/B.4 ban
// at catalog scale — a playlist can hold 100k channels
// and tens of thousands of film sources, and deleting
// them is store work, not view work. So the purge lives
// in an actor with its own context, batched saves, and a
// probe on every result.
//
// The survival rule is v1's, kept: a film that keeps a
// source from another playlist or source survives (its
// source record for the deleted source is dropped); a
// film whose last source goes is deleted with it. The
// survivor's stored roll-ups are NOT recomputed here —
// the primary / playability / kind values are ingest-
// computed, and the next refresh of any surviving source
// (or the post-entry dedupe) recomputes them; deleting a
// source must not silently rewrite another source's
// films. (Flagged against B.2 in the M6 report: v1's
// deleteFilms behaved the same way.)
//
// The user-scale half of a deletion — the PlaylistV2 /
// OnDemandSourceV2 row itself and the Keychain secret —
// stays with the caller on its own context (B.3.3); this
// service owns only the catalog-scale cascade.

import Foundation
import SwiftData

/// What one purge removed. `ranOnMainThread` is the B.3
/// probe: recorded inside the actor, asserted false by
/// SourceAdminProbeTests from a @MainActor suite.
struct SourcePurgeReport: Equatable, Sendable {
    var channelsRemoved: Int = 0
    var originsRemoved: Int = 0
    var filmSourcesRemoved: Int = 0
    var filmsRemoved: Int = 0
    var programmesRemoved: Int = 0
    var ranOnMainThread: Bool = false
}

/// Stored channel counts per playlist slug (M11a): what a
/// sources list renders beside each row. A counted fetch
/// per slug — user-scale slugs, catalog-scale rows never
/// materialised. The TV Sources sheet used to `@Query`
/// every ChannelV2 and count in the view body, the exact
/// B.3/B.4 shape this replaces. A slug with no channels
/// (or no playlist) counts 0 and is still present, so a
/// row never has to guess whether a missing key means
/// "none" or "not counted yet" — not counted yet is the
/// caller holding no result at all.
struct SourceChannelCounts: Equatable, Sendable {
    var countsBySlug: [String: Int] = [:]
    var ranOnMainThread: Bool = false
}

actor SourceAdminService {
    private let container: ModelContainer
    let probe = ExecutorProbe()

    /// Rows deleted per save batch — large enough that a
    /// 100k-channel purge is a few hundred saves, small
    /// enough that each save stays a beat, not a hang.
    private static let batchSize = 500

    private let checkpoints: IngestCheckpointStoreV2

    init(container: ModelContainer,
         checkpoints: IngestCheckpointStoreV2? = nil) {
        self.container = container
        self.checkpoints = checkpoints ?? .default(for: container)
    }

    /// Drop everything one playlist stored: its channels
    /// and their origins, and its film sources (with the
    /// films that lose their last source). The PlaylistV2
    /// row itself is the caller's to delete.
    func purgePlaylist(slug: String) async -> SourcePurgeReport {
        probe.record()
        // Clear catalog and Remove both land here: the
        // checkpoint (kept payload included) goes first, so
        // nothing can resume a load into a catalog that was
        // just deliberately emptied.
        checkpoints.clear(slug: slug)
        var report = SourcePurgeReport(ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)

        // Channels + origins. Origins are fetched by
        // channel key in chunks: the key list itself can
        // be 100k long, and a predicate array that size is
        // not a fetch, it's a memory event.
        let channels = (try? context.fetch(FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.playlistSlug == slug }))) ?? []
        let channelKeys = channels.map(\.key)
        let guideIds = Array(Set(channels.map(\.tvgKey).filter { !$0.isEmpty }))
        for start in stride(from: 0, to: channelKeys.count, by: Self.batchSize) {
            let chunk = Array(channelKeys[start..<min(start + Self.batchSize, channelKeys.count)])
            let origins = (try? context.fetch(FetchDescriptor<ChannelOriginV2>(
                predicate: #Predicate { chunk.contains($0.channelKey) }))) ?? []
            for origin in origins {
                context.delete(origin)
            }
            report.originsRemoved += origins.count
            try? context.save()
        }
        for start in stride(from: 0, to: channels.count, by: Self.batchSize) {
            for channel in channels[start..<min(start + Self.batchSize, channels.count)] {
                context.delete(channel)
            }
            report.channelsRemoved += min(Self.batchSize, channels.count - start)
            try? context.save()
        }

        // Guide data (M11d — the cascade's missing half;
        // the confirmation always promised it went).
        // Programmes are keyed by guide channel id, which
        // playlists SHARE: a programme goes only when no
        // surviving channel still uses its id, the film
        // survival rule in guide clothes.
        for id in guideIds {
            let surviving = (try? context.fetchCount(FetchDescriptor<ChannelV2>(
                predicate: #Predicate { $0.tvgKey == id }))) ?? 0
            guard surviving == 0 else { continue }
            let programmes = (try? context.fetch(FetchDescriptor<ProgrammeV2>(
                predicate: #Predicate { $0.channelId == id }))) ?? []
            for programme in programmes { context.delete(programme) }
            report.programmesRemoved += programmes.count
            if report.programmesRemoved % Self.batchSize < programmes.count {
                try? context.save()
            }
        }
        try? context.save()

        let films = purgeFilmSources(slug: slug, context: context)
        report.filmSourcesRemoved = films.sourcesRemoved
        report.filmsRemoved = films.filmsRemoved
        return report
    }

    /// Stored channels per playlist slug, one
    /// `fetchCount` per slug (an indexed COUNT — no row
    /// is fetched, however large the playlist). Duplicate
    /// slugs collapse; unknown slugs count 0.
    func channelCounts(slugs: [String]) async -> SourceChannelCounts {
        probe.record()
        var result = SourceChannelCounts(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        for slug in Set(slugs) {
            result.countsBySlug[slug] = (try? context.fetchCount(
                FetchDescriptor<ChannelV2>(
                    predicate: #Predicate { $0.playlistSlug == slug }))) ?? 0
        }
        return result
    }

    /// Drop one source's film sources (an Archive / API
    /// source deletion — those sources store no channels).
    /// Films that lose their last source are deleted; the
    /// OnDemandSourceV2 row itself is the caller's.
    func purgeFilmSources(slug: String) async -> SourcePurgeReport {
        probe.record()
        var report = SourcePurgeReport(ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        let films = purgeFilmSources(slug: slug, context: context)
        report.filmSourcesRemoved = films.sourcesRemoved
        report.filmsRemoved = films.filmsRemoved
        return report
    }

    /// The film half of a purge, on the caller's context
    /// (this actor's own): drop the slug's FilmSourceV2
    /// records, then delete each film left with no sources
    /// at all. One indexed fetch per affected film checks
    /// survival — the affected set is the deleted source's
    /// own size, never the whole catalog.
    private func purgeFilmSources(slug: String, context: ModelContext) -> (sourcesRemoved: Int, filmsRemoved: Int) {
        let rows = (try? context.fetch(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.sourceSlug == slug }))) ?? []
        let filmKeys = Array(Set(rows.map(\.filmKey))).sorted()
        var sourcesRemoved = 0
        for start in stride(from: 0, to: rows.count, by: Self.batchSize) {
            for row in rows[start..<min(start + Self.batchSize, rows.count)] {
                context.delete(row)
            }
            sourcesRemoved += min(Self.batchSize, rows.count - start)
            try? context.save()
        }
        var filmsRemoved = 0
        for key in filmKeys {
            let remaining = (try? context.fetchCount(FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { $0.filmKey == key }))) ?? 0
            guard remaining == 0 else { continue }
            let films = (try? context.fetch(FetchDescriptor<FilmV2>(
                predicate: #Predicate { $0.key == key }))) ?? []
            for film in films {
                SeriesGroupingStateV2.noteAffectedShows([film.showKey])
                context.delete(film)
                filmsRemoved += 1
            }
        }
        if filmsRemoved > 0 {
            try? context.save()
        }
        return (sourcesRemoved, filmsRemoved)
    }
}
