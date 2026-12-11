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

/// The sample definitions, as pure values, so the
/// tests pin exactly what a fresh install gets.
enum SampleSeedV2 {
    static let livePlaylistSlug = "sample-freetv"
    static let livePlaylistName = "Sample — Free-TV (free-to-air)"
    static let livePlaylistURL =
        "https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8"

    /// Pluto TV US (Eric's pick, Dec 10, 2026): the same
    /// source his web app carries (config/playlists.json,
    /// "plutous") — the BuddyChewChew app-m3u-generator's
    /// US playlist, regenerated Dec 7, 2026 and verified
    /// Dec 10: HTTP 200, 458 entries, 22 ordinary groups
    /// (no adult), every channel a jmp2.uk redirector
    /// address, so no session parameters are baked into
    /// the playlist to expire — the stitcher session is
    /// minted by the redirect at play time. The guide is
    /// the playlist's own url-tvg (i.mjh.nz PlutoTV US
    /// XMLTV, gzip — EpgParsing gunzips it; verified live
    /// the same day). No header overrides are preset: the
    /// playlist supplies none, and Eric's web proxy played
    /// these exact addresses Dec 6, 2026 sending no manual
    /// Referer / User-Agent (every master, variant, key,
    /// and segment 200). Channel fetches could NOT be
    /// re-verified from the build VM on Dec 10 — jmp2.uk
    /// times out to that datacenter network and 403s the
    /// web crawler — so the first on-device play is the
    /// channel check, exactly as the proxy's Pluto fixes
    /// (414 query-strip retry, CODECS sniff, muxed-variant
    /// direct serve, redirect base URL) were proven there.
    /// Opt-in only: never launch-seeded, never part of the
    /// all-or-nothing loadSamples() button.
    static let plutoPlaylistSlug = "sample-pluto"
    static let plutoPlaylistName = "Sample — Pluto TV US"
    static let plutoPlaylistURL =
        "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/plutotv_us.m3u"
    static let plutoEpgURL =
        "https://github.com/matthuisman/i.mjh.nz/raw/master/PlutoTV/us.xml.gz"
    static let plutoEpgLabel = "Pluto TV US guide"

    static let archiveSourceId = "sample-ia-feature-films"
    static let archiveSourceName = "Sample — Internet Archive Feature Films"
    static let archiveCollection = "feature_films"
}

/// One loadable sample — the sample LIST Eric asked for
/// (Dec 10, 2026), replacing "all samples or nothing" as
/// the only shape: Settings (iPhone) and Sources (TV) show
/// one row per sample with its own Load button and its own
/// honest outcome, on any install, so a new sample is
/// reachable without emptying the store first. The empty
/// states keep their one-tap buttons, and the launch seed
/// is unchanged (Free-TV + Archive only).
enum SampleSourceV2: String, CaseIterable, Equatable, Hashable, Sendable {
    case freeTV
    case pluto
    case archiveFilms

    var label: String {
        switch self {
        case .freeTV: return "Free-TV (free-to-air)"
        case .pluto: return "Pluto TV US"
        case .archiveFilms: return "Internet Archive feature films"
        }
    }

    var detail: String {
        switch self {
        case .freeTV: return "Live TV · free-to-air channels grouped by country"
        case .pluto: return "Live TV · US FAST channels with a guide; ads are part of the streams"
        case .archiveFilms: return "On Demand · public-domain feature films"
        }
    }

    /// The live samples (the TV's list — On Demand is M11).
    static let liveSamples: [SampleSourceV2] = [.freeTV, .pluto]

    /// The playlist slug for a live sample, nil for the
    /// Archive source.
    var playlistSlug: String? {
        switch self {
        case .freeTV: return SampleSeedV2.livePlaylistSlug
        case .pluto: return SampleSeedV2.plutoPlaylistSlug
        case .archiveFilms: return nil
        }
    }

    func message(for outcome: SampleSeedOutcomeV2) -> String {
        switch outcome {
        case .inserted: return "\(label) added."
        case .alreadyPresent: return "\(label) is already loaded."
        case .failed: return "\(label) couldn't be added. Try again."
        }
    }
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

        let load = insertMissing([.freeTV, .archiveFilms])
        result.seeded = load[.freeTV] == .inserted
            && load[.archiveFilms] == .inserted
        return result
    }

    /// The empty-state button's pass: insert whichever of
    /// the original two samples is missing, independently,
    /// and report each one's outcome. Pluto is deliberately
    /// NOT in this pass — it is an opt-in row in the sample
    /// list, not something a one-tap "samples" button adds
    /// unasked. Safe to tap repeatedly and on any install,
    /// however it was set up.
    func loadSamples() async -> SampleLoadResultV2 {
        probe.record()
        let outcomes = insertMissing([.freeTV, .archiveFilms])
        return SampleLoadResultV2(
            livePlaylist: outcomes[.freeTV] ?? .failed,
            archiveSource: outcomes[.archiveFilms] ?? .failed,
            ranOnMainThread: probe.lastRunOnMainThread ?? false)
    }

    /// One sample-list row's pass: insert that sample if
    /// it is missing, touch nothing else, and say which
    /// happened.
    func loadSample(_ sample: SampleSourceV2) async -> SampleSeedOutcomeV2 {
        probe.record()
        return insertMissing([sample])[sample] ?? .failed
    }

    /// One catalogue row's pass (M11d): insert that
    /// source if it is missing — by slug, by address, or
    /// by known id, so a config-imported copy is never
    /// duplicated — and touch nothing else.
    func loadCatalogue(_ entry: SampleCatalogueEntryV2) async -> SampleSeedOutcomeV2 {
        probe.record()
        let context = ModelContext(container)
        if let knownId = entry.knownSourceId {
            let ids = Set(((try? context.fetch(FetchDescriptor<OnDemandSourceV2>())) ?? [])
                .map(\.id))
            if entry.isPresent(playlistSlugs: [], playlistURLs: [], sourceIds: ids) {
                return .alreadyPresent
            }
            guard let known = KnownOnDemandSources.entry(for: knownId) else {
                return .failed
            }
            context.insert(SettingsViewLogicV2.makeSourceV2(from: known))
        } else {
            let rows = (try? context.fetch(FetchDescriptor<PlaylistV2>())) ?? []
            if entry.isPresent(playlistSlugs: Set(rows.map(\.slug)),
                               playlistURLs: Set(rows.map(\.url)),
                               sourceIds: []) {
                return .alreadyPresent
            }
            let row = PlaylistV2(
                slug: entry.slug, name: entry.name, url: entry.url,
                kind: PlaylistKind(rawValue: entry.kindRaw) ?? .live,
                isEnabled: true, country: entry.country,
                category: entry.category, epgURL: entry.epgURL,
                epgLabel: entry.epgLabel)
            // A sample is an add like any other: on for
            // the profile that asked (SourceEnablementV2).
            // The fresh-install seed's adder is the Default
            // the gate just ensured.
            row.addedByProfileId = SourceEnablementV2.currentProfileId()
            context.insert(row)
        }
        do {
            try context.save()
            return .inserted
        } catch {
            context.rollback()
            return .failed
        }
    }

    /// The shared insertion core: look each requested
    /// sample up by its unique key, insert only the missing
    /// ones, save once. A failed save rolls back and reports
    /// the attempted samples as failed — never a crash
    /// over a demo convenience, and never silent.
    private func insertMissing(
        _ samples: [SampleSourceV2]
    ) -> [SampleSourceV2: SampleSeedOutcomeV2] {
        let context = ModelContext(container)
        var outcomes: [SampleSourceV2: SampleSeedOutcomeV2] = [:]

        for sample in samples {
            switch sample {
            case .freeTV, .pluto:
                let slug = sample.playlistSlug ?? ""
                let count = (try? context.fetchCount(
                    FetchDescriptor<PlaylistV2>(
                        predicate: #Predicate { $0.slug == slug }))) ?? 0
                if count == 0 {
                    let row = (sample == .pluto
                        ? PlaylistV2(
                            slug: SampleSeedV2.plutoPlaylistSlug,
                            name: SampleSeedV2.plutoPlaylistName,
                            url: SampleSeedV2.plutoPlaylistURL,
                            kind: .live,
                            isEnabled: true,
                            country: "us",
                            epgURL: SampleSeedV2.plutoEpgURL,
                            epgLabel: SampleSeedV2.plutoEpgLabel)
                        : PlaylistV2(
                            slug: SampleSeedV2.livePlaylistSlug,
                            name: SampleSeedV2.livePlaylistName,
                            url: SampleSeedV2.livePlaylistURL,
                            kind: .live,
                            isEnabled: true))
                    row.addedByProfileId = SourceEnablementV2.currentProfileId()
                    context.insert(row)
                    outcomes[sample] = .inserted
                } else {
                    outcomes[sample] = .alreadyPresent
                }
            case .archiveFilms:
                let archiveId = SampleSeedV2.archiveSourceId
                let count = (try? context.fetchCount(
                    FetchDescriptor<OnDemandSourceV2>(
                        predicate: #Predicate { $0.id == archiveId }))) ?? 0
                if count == 0 {
                    let row = OnDemandSourceV2(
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
                        apiBaseUrl: nil)
                    row.addedByProfileId = SourceEnablementV2.currentProfileId()
                    context.insert(row)
                    outcomes[sample] = .inserted
                } else {
                    outcomes[sample] = .alreadyPresent
                }
            }
        }

        if outcomes.values.contains(.inserted) {
            do {
                try context.save()
            } catch {
                context.rollback()
                for (sample, outcome) in outcomes where outcome == .inserted {
                    outcomes[sample] = .failed
                }
            }
        }
        return outcomes
    }
}
