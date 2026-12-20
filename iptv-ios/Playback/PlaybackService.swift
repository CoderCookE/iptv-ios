// PlaybackService.swift
//
// The store side of playback — Milestone 7 of the
// rebuild (docs/REBUILD.md B.7, B.5). Everything the
// player models need from the v2 store, read and
// written here, in one actor, as values:
//
//   - a channel's origins are ONE indexed
//     ChannelOriginV2 fetch by channelKey (B.1/B.5) —
//     no JSON decode on any play path (A.4);
//   - a film's sources are ONE indexed FilmSourceV2
//     fetch by filmKey, already filtered the way v1's
//     player models filtered them (switched-on sources
//     only, VPN-locked sources excluded while no VPN is
//     detected) and already carrying each source's
//     routing verdict from the ONE table
//     (PlaybackRouting, A.7);
//   - AUTH RESOLVES AT PLAY TIME (B.5/B.8.2): catalog
//     rows carry no credential material, so each origin
//     / source leaves here with the Authorization header
//     built from its playlist's kind + username and the
//     Keychain secret for its slug. The header rides the
//     StreamOrigin value into the proxy session exactly
//     as in v1; it is never stored and never logged
//     (the proxy log records host + path only);
//   - resume positions and recently-watched rows are
//     written here too (ResumePositionV2 with its scalar
//     display fields, B.8.9 — no itemJSON blob), so no
//     player model ever touches a ModelContext.
//
// The enabled-source set is the caller's input, not
// computed here: it is a profile question, and the v2
// pattern (FilmCatalogService) is that the view layer
// computes it through the profile seam and passes it
// in. Nil means "the caller could not read the set" —
// then every source is tried rather than failing the
// film for a store error (v1's rule, kept). The
// VPN-locked set IS computed here: it is a plain read
// of PlaylistV2.vpnOnly against the caller-supplied
// VPN state, no profile involved.

import Foundation
import SwiftData

/// One film source, play-ready: the record's fields plus
/// the play-time-resolved Authorization header and the
/// routing table's verdict for it.
struct FilmPlaySourceV2: Equatable, Sendable {
    var url: String
    var format: String
    var sourceSlug: String
    var referer: String
    var userAgent: String
    var authorization: String
    /// PlaybackRouting's verdict (nil = no player in the
    /// app can play this source).
    var engine: PlaybackEngine?

    /// The proxy-session origin for this source.
    var streamOrigin: StreamOrigin {
        StreamOrigin(url: url, referer: referer,
                     userAgent: userAgent, authorization: authorization)
    }
}

/// Everything a live play needs, as values.
struct ChannelPlayDataV2: Equatable, Sendable {
    var channelKey: String = ""
    var channelName: String = ""
    var playlistSlug: String = ""
    /// The channel's playlist is VPN-only (the player
    /// models refuse with the plain VPN message when no
    /// VPN is detected — v1's backstop rule).
    var vpnOnly: Bool = false
    /// Origins in rank order, auth resolved.
    var origins: [StreamOrigin] = []
    /// Eric picked the first origin himself (Play from...).
    var manualOrigin: Bool = false
    var ranOnMainThread: Bool = false
}

/// Everything a film play needs, as values.
struct FilmPlayDataV2: Equatable, Sendable {
    var filmKey: String = ""
    var title: String = ""
    var year: Int = 0
    var group: String = ""
    var durationSec: Int = 0
    var posterURL: String = ""
    var isWebmOnly: Bool = false
    /// The sources to try, in stored rank order:
    /// switched-on and not VPN-locked, auth resolved.
    var sources: [FilmPlaySourceV2] = []
    /// How many sources the film has stored, before any
    /// filtering — the refusal messages distinguish "no
    /// playable file saved" from "all switched off".
    var storedSourceCount: Int = 0
    /// Every stored source belongs to a VPN-locked
    /// playlist (v1's allLocked rule, for the plain VPN
    /// refusal message).
    var allSourcesVpnLocked: Bool = false
    var ranOnMainThread: Bool = false
}

/// A saved resume position read back.
struct ResumeReadResultV2: Equatable, Sendable {
    var positionSeconds: Double?
    var durationSeconds: Double = 0
    var ranOnMainThread: Bool = false
}

/// A store write's only result: the probe.
struct PlaybackWriteResultV2: Equatable, Sendable {
    var ranOnMainThread: Bool = false
}

actor PlaybackService {
    private let container: ModelContainer
    let probe = ExecutorProbe()

    init(container: ModelContainer) {
        self.container = container
    }

    // MARK: - Channel play data

    /// One channel's play data: the row, its origins by
    /// indexed fetch in rank order, the playlist's
    /// VPN-only flag, and the playlist's Authorization
    /// header resolved onto every origin (a channel's
    /// origins all belong to its one playlist).
    func channelPlayData(channelKey: String) async -> ChannelPlayDataV2 {
        probe.record()
        var result = ChannelPlayDataV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        let key = channelKey
        guard let channel = (try? context.fetch(FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.key == key })))?.first
        else { return result }
        result.channelKey = channel.key
        result.channelName = channel.name
        result.playlistSlug = channel.playlistSlug
        let authorization = authorizationHeader(
            forSlug: channel.playlistSlug, in: context)
        let playlistRow = playlist(forSlug: channel.playlistSlug, in: context)
        result.vpnOnly = playlistRow?.vpnOnly ?? false
        // Manual header overrides resolve here, at play
        // time, like auth: the stored origins keep what the
        // playlist file said, so clearing an override needs
        // no re-ingest. A YouTube page origin resolved later
        // (LivePageResolverV2) drops these headers with the
        // rest of the origin's — the resolved manifest keeps
        // the proxy's YouTube header set by contract.
        let overrides = playlistRow?.headerOverrides ?? .none
        let origins = (try? context.fetch(FetchDescriptor<ChannelOriginV2>(
            predicate: #Predicate { $0.channelKey == key },
            sortBy: [SortDescriptor(\.rank)]))) ?? []
        result.origins = origins.map { origin in
            let headers = overrides.resolved(
                playlistReferer: origin.referer, playlistUserAgent: origin.userAgent)
            return StreamOrigin(url: origin.url, referer: headers.referer,
                                userAgent: headers.userAgent, authorization: authorization)
        }
        // Last worked on this device first (OriginChoiceV2).
        result.origins = OriginChoiceV2.ordered(
            result.origins,
            firstHash: OriginChoiceV2.rememberedHash(channelKey: channel.key))
        // Weak-stream experiment (Dec 11, 2026): on a
        // low-memory device, when this channel's origins
        // are KNOWN to include both an H.264 and an HEVC
        // copy, the H.264 copy goes first - the A8 has
        // no HEVC hardware decoder. The remembered
        // last-worked origin keeps its place at the head
        // (it earned it by playing), the rest are ranked
        // behind it; a manual pick is never re-ranked.
        // Unknown origins are not probed to find out.
        if !result.manualOrigin,
           WeakStreamSettingsV2.isEnabled(),
           BulkMemoryGuardV2.isLowMemory() {
            let head = result.origins.first
            let tail = WeakStreamOriginRankV2.ranked(
                Array(result.origins.dropFirst())
            ) { WeakStreamStoreV2.facts(forOrigin: $0.url) }
            result.origins = (head.map { [$0] } ?? []) + tail
        }
        return result
    }

    // MARK: - Film play data

    /// One film's play data. `enabledSourceIds` is the
    /// caller's profile-enabled source set (playlist
    /// slugs + Archive / API source ids); nil tries every
    /// source. Sources on VPN-only playlists are excluded
    /// while `vpnDetected` is false (Archive / API
    /// sources have no VPN-only flag and are never
    /// locked). Sources with an empty slug are rows with
    /// no source to check against — always tried (v1's
    /// rule).
    func filmPlayData(
        filmKey: String,
        enabledSourceIds: Set<String>?,
        vpnDetected: Bool
    ) async -> FilmPlayDataV2 {
        probe.record()
        var result = FilmPlayDataV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        let key = filmKey
        guard let film = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.key == key })))?.first
        else { return result }
        result.filmKey = film.key
        result.title = film.title
        result.year = film.year
        result.group = film.group
        result.durationSec = film.durationSec
        result.posterURL = film.posterURL
        result.isWebmOnly = film.isWebmOnly

        let stored = (try? context.fetch(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.filmKey == key },
            sortBy: [SortDescriptor(\.rank)]))) ?? []
        result.storedSourceCount = stored.count

        // The VPN-locked set: VOD playlists flagged
        // vpnOnly, while no VPN is detected.
        var lockedSlugs: Set<String> = []
        if !vpnDetected {
            let playlists = (try? context.fetch(FetchDescriptor<PlaylistV2>())) ?? []
            lockedSlugs = Set(playlists.filter { $0.vpnOnly && $0.kind.isVod }.map(\.slug))
        }
        result.allSourcesVpnLocked = !stored.isEmpty && stored.allSatisfy {
            !$0.sourceSlug.isEmpty && lockedSlugs.contains($0.sourceSlug)
        }

        // Auth and the manual header overrides are resolved
        // once per distinct slug, not once per source. Each
        // source gets ITS OWN playlist's overrides — a film's
        // sources can span playlists, and an Archive / API
        // slug names no playlist, so it keeps its stored
        // headers untouched.
        var headerBySlug: [String: (authorization: String, overrides: PlaylistHeaderOverrides)] = [:]
        result.sources = stored.compactMap { source in
            if let enabledSourceIds, !source.sourceSlug.isEmpty,
               !enabledSourceIds.contains(source.sourceSlug) {
                return nil
            }
            if lockedSlugs.contains(source.sourceSlug) { return nil }
            let resolved: (authorization: String, overrides: PlaylistHeaderOverrides)
            if let cached = headerBySlug[source.sourceSlug] {
                resolved = cached
            } else {
                resolved = (
                    authorization: authorizationHeader(forSlug: source.sourceSlug, in: context),
                    overrides: playlist(forSlug: source.sourceSlug, in: context)?.headerOverrides ?? .none)
                headerBySlug[source.sourceSlug] = resolved
            }
            let headers = resolved.overrides.resolved(
                playlistReferer: source.referer, playlistUserAgent: source.userAgent)
            return FilmPlaySourceV2(
                url: source.url,
                format: source.format,
                sourceSlug: source.sourceSlug,
                referer: headers.referer,
                userAgent: headers.userAgent,
                authorization: resolved.authorization,
                engine: PlaybackRouting.engine(format: source.format, url: source.url))
        }
        return result
    }

    // MARK: - Resume + recently watched (writes)

    // Each history call names its profile, defaulting to
    // the active one, and reads it ONCE: the id is shared
    // UserDefaults, and re-reading it per row let a
    // profile switch (or a parallel test suite holding an
    // id there, Dec 11, 2026 CI) split one call across
    // two profiles.

    /// The saved position for a film key, if any.
    func resumePosition(
        forKey contentKey: String,
        profileId: String = HistoryProfileV2.currentId()
    ) async -> ResumeReadResultV2 {
        let key = HistoryProfileV2.key(profileId: profileId, contentKey: contentKey)
        probe.record()
        var result = ResumeReadResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        let row = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.key == key })))?.first
        result.positionSeconds = row?.positionSeconds
        result.durationSeconds = row?.durationSeconds ?? 0
        return result
    }

    /// Upsert a resume position, with the Continue
    /// Watching display record as scalar fields on the
    /// row (B.8.9).
    func saveResume(
        key contentKey: String,
        positionSeconds: Double,
        durationSeconds: Double,
        title: String,
        year: Int,
        posterURL: String,
        group: String,
        profileId: String = HistoryProfileV2.currentId()
    ) async -> PlaybackWriteResultV2 {
        let key = HistoryProfileV2.key(profileId: profileId, contentKey: contentKey)
        probe.record()
        let result = PlaybackWriteResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        // Never recorded at all (Dec 19, 2026): an adult
        // film under a profile whose Hide adult content
        // in Recently Watched is on leaves no resume row
        // and does not move one already there. (Writes
        // here are the active profile's - the callers
        // pass its id - so the applied mirror is the
        // profile's own switch.)
        guard AdultRecentsGuardV2.shouldRecordFilm(
            group: group, hideAdult: AdultRecentsGuardV2.isEnabled())
        else { return result }
        let context = ModelContext(container)
        if let existing = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.key == key })))?.first {
            existing.positionSeconds = positionSeconds
            existing.durationSeconds = durationSeconds
            existing.title = title
            existing.year = year
            existing.posterURL = posterURL
            existing.group = group
            existing.updatedAt = Date()
        } else {
            context.insert(ResumePositionV2(
                key: contentKey,
                positionSeconds: positionSeconds,
                durationSeconds: durationSeconds,
                title: title,
                year: year,
                posterURL: posterURL,
                group: group, profileId: profileId))
        }
        try? context.save()
        return result
    }

    /// Delete a resume row (the film is finished — a
    /// position within 10 seconds of the end, decided by
    /// the player models, A.7).
    func deleteResume(
        forKey contentKey: String,
        profileId: String = HistoryProfileV2.currentId()
    ) async -> PlaybackWriteResultV2 {
        let key = HistoryProfileV2.key(profileId: profileId, contentKey: contentKey)
        probe.record()
        let result = PlaybackWriteResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        if let existing = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
            predicate: #Predicate { $0.key == key })))?.first {
            context.delete(existing)
            try? context.save()
            // A finished episode queues the next one for
            // THIS profile (Dec 10, 2026): Continue
            // Watching is at show level, position zero is
            // "up next", and an existing place in the next
            // episode is never overwritten.
            if SeriesGroupingStateV2.isReady(),
               let next = await SeriesGroupingService(container: container)
                   .nextEpisode(afterFilmKey: contentKey) {
                let nextKey = HistoryProfileV2.key(
                    profileId: profileId, contentKey: next.key)
                let held = (try? context.fetch(FetchDescriptor<ResumePositionV2>(
                    predicate: #Predicate { $0.key == nextKey })))?.first
                if held == nil,
                   AdultRecentsGuardV2.shouldRecordFilm(
                       group: next.group,
                       hideAdult: AdultRecentsGuardV2.isEnabled()) {
                    context.insert(ResumePositionV2(
                        key: next.key, positionSeconds: 0,
                        durationSeconds: Double(next.durationSec),
                        title: next.title, year: next.year,
                        posterURL: next.posterURL, group: next.group,
                        profileId: profileId))
                    try? context.save()
                }
            }
        }
        return result
    }

    /// Upsert the recently-watched row a live play
    /// records when it starts playing (v1's rule).
    func recordRecentlyWatched(
        key contentKey: String, name: String,
        profileId: String = HistoryProfileV2.currentId()
    ) async -> PlaybackWriteResultV2 {
        let key = HistoryProfileV2.key(profileId: profileId, contentKey: contentKey)
        probe.record()
        let result = PlaybackWriteResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        // Never recorded at all (Dec 19, 2026): an adult
        // channel under a profile whose Hide adult
        // content in Recently Watched is on leaves no
        // row and does not bump one already there. A
        // channel missing from this device's catalog
        // cannot be classified, so it records as before.
        if AdultRecentsGuardV2.isEnabled(),
           let channel = (try? context.fetch(FetchDescriptor<ChannelV2>(
               predicate: #Predicate { $0.key == contentKey })))?.first,
           !AdultRecentsGuardV2.shouldRecordChannel(
               categoryKeys: channel.categoryKeys, hideAdult: true) {
            return result
        }
        if let existing = (try? context.fetch(FetchDescriptor<RecentlyWatchedV2>(
            predicate: #Predicate { $0.key == key })))?.first {
            existing.watchedAt = Date()
            existing.name = name
        } else {
            context.insert(RecentlyWatchedV2(
                key: contentKey, name: name, profileId: profileId))
        }
        try? context.save()
        // The 30-per-profile cap, trimmed at the write so
        // no surface ever has to wonder (RecentlyViewedV2).
        let mine = ((try? context.fetch(FetchDescriptor<RecentlyWatchedV2>())) ?? [])
            .filter { $0.profileId == profileId }
        let trim = Set(RecentlyViewedV2.keysToTrim(
            mine.map { (key: $0.contentKey, watchedAt: $0.watchedAt) }))
        if !trim.isEmpty {
            for row in mine where trim.contains(row.contentKey) {
                context.delete(row)
            }
            try? context.save()
        }
        CatalogInvalidationV2.shared.bump()
        return result
    }

    // MARK: - Auth (play-time resolution, B.8.2)

    private func playlist(forSlug slug: String, in context: ModelContext) -> PlaylistV2? {
        guard !slug.isEmpty else { return nil }
        return (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first
    }

    /// The Authorization header for one source slug:
    /// the playlist's kind + username and the Keychain
    /// secret, built in memory for this play. "" when
    /// the slug names no playlist (Archive / API source),
    /// the playlist has no auth, or no secret is saved.
    private func authorizationHeader(forSlug slug: String, in context: ModelContext) -> String {
        guard let playlist = playlist(forSlug: slug, in: context) else { return "" }
        return KeychainHelper.authorizationHeader(
            kind: playlist.authKind,
            username: playlist.authUsername,
            secret: KeychainHelper.playlistSecret(forSlug: slug)) ?? ""
    }
}
