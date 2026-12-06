// VodPlayerViewModel.swift
//
// In-app film playback — Checkpoint 4.
//
// The same shape as PlayerViewModel (Checkpoint 3): AVPlayer plays
// only proxy URLs, so the player never talks to a file host
// directly and each source's Referer / User-Agent is sent by the
// local proxy. A film's sources are tried in order (MP4 first —
// see VodParser) and the UI says plainly when a later source is
// what got it playing.
//
// On top of that, this view model records the playback position:
// a periodic observer saves a VodResume row about once a second,
// the player seeks to the saved position when the viewer picks
// Resume, and a film watched to within the last 10 seconds has its
// resume row deleted — it is finished, so it leaves Continue
// Watching. WEBM/OGV files are handed to the player like anything
// else and fail there honestly: the native player cannot decode
// them, and this build does not transcode on-device. The detail
// view badges those titles before anyone taps Play.

import AVFoundation
import Combine
import SwiftData
import Foundation

@MainActor
final class VodPlayerViewModel: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    /// Plain-language status, e.g. "Playing from an alternate source (2 of 3)".
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0

    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    private var filmKey = ""
    private var film: VodFilm?
    private var resumeFrom: Double?
    private var didSeekToResume = false
    private var cancellables: Set<AnyCancellable> = []
    private var failureObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var modelContext: ModelContext?

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    // MARK: - Playback

    /// Start playing a film's sources, in order. The first source
    /// the player accepts wins; failures fall through. Pass a saved
    /// position to resume from it, or nil to start from the beginning.
    /// Only sources from switched-on On Demand sources are tried:
    /// the switched-on slugs are read from the same SwiftData store
    /// the catalog reads, so a source the user switched off in
    /// Settings → On Demand sources is never played, even when it
    /// is the film's best-ranked source. Sources with no slug are
    /// rows stored before per-source slugs existed; there is no
    /// source to check them against, so they are always tried.
    func play(film: VodFilm, resumeFrom: Double?, context: ModelContext) async {
        stop()
        self.film = film
        self.filmKey = film.key
        self.resumeFrom = resumeFrom
        let enabledSlugs = enabledVodSlugs(from: context)
        let lockedSlugs = vpnLockedVodSlugs(from: context)
        let sources = (enabledSlugs.map { slugs in
            film.sources.filter { slugs.contains($0.playlistSlug) || $0.playlistSlug.isEmpty }
        } ?? film.sources)
        // VPN-only sources with no VPN detected are not tried at
        // all — a locked film is refused with a plain message below,
        // not played until a source fails. Sources with no slug are
        // rows stored before per-source slugs existed; there is no
        // playlist to check them against, so they are always tried.
        .filter { !lockedSlugs.contains($0.playlistSlug) }
        self.origins = sources.map {
            StreamOrigin(url: $0.url, referer: $0.referer, userAgent: $0.userAgent, authorization: $0.authorization)
        }
        self.modelContext = context
        originIndex = 0
        triedOrigins = 0
        didSeekToResume = false
        errorMessage = nil
        statusMessage = nil
        guard !origins.isEmpty else {
            // Every source is VPN-locked: say so plainly, instead
            // of the switched-off message.
            let allLocked = !film.sources.isEmpty && film.sources.allSatisfy { source in
                !source.playlistSlug.isEmpty && lockedSlugs.contains(source.playlistSlug)
            }
            errorMessage = allLocked
                ? VpnMonitor.vpnRestrictedMessage
                : (enabledSlugs != nil && !film.sources.isEmpty
                    ? "This title's sources are all switched off in Settings → On Demand sources."
                    : "This title has no playable file saved.")
            return
        }
        isLoading = true
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            errorMessage = "The local proxy couldn't start, so the film can't be relayed."
            return
        }
        await tryOrigin(at: 0)
    }

    /// Ids of the On Demand sources switched on, read from the
    /// SwiftData store: VOD playlist slugs plus Archive / API
    /// source ids (a film's sources carry the playlist slug or the
    /// source id). Profile-aware: the active profile's per-source
    /// map wins over each source's own switch. Nil only when the
    /// store can't be read at all — then every source is tried
    /// rather than failing the film for a store error.
    private func enabledVodSlugs(from context: ModelContext) -> Set<String>? {
        guard let playlists = try? context.fetch(FetchDescriptor<UserPlaylist>()) else { return nil }
        let archiveIds = (try? context.fetch(FetchDescriptor<OnDemandSource>())) ?? []
        let profiles = (try? context.fetch(FetchDescriptor<ViewingProfile>())) ?? []
        let profile = ProfileStore.activeProfile(profiles: profiles)
        return Set(playlists.filter {
            ProfileStore.isPlaylistEnabled($0, profile: profile) && $0.kind == .vod
        }.map(\.slug))
            .union(archiveIds.filter {
                ProfileStore.isSourceEnabled(id: $0.id, fallback: $0.isEnabled, profile: profile)
            }.map(\.id))
    }

    /// Slugs of the VOD playlists that are VPN-only while no VPN is
    /// detected. Empty when a VPN is detected, or when the store
    /// can't be read — then no source is locked out for a store
    /// error. Archive / API sources have no VPN-only flag, so their
    /// ids never appear here.
    private func vpnLockedVodSlugs(from context: ModelContext) -> Set<String> {
        guard !VpnMonitor.shared.isVpnDetected,
              let playlists = try? context.fetch(FetchDescriptor<UserPlaylist>())
        else { return [] }
        return Set(playlists.filter { $0.vpnOnly && $0.kind == .vod }.map(\.slug))
    }

    private func tryOrigin(at index: Int) async {
        originIndex = index
        triedOrigins = index + 1
        errorMessage = nil
        if index > 0 {
            statusMessage = "Source \(index + 1) of \(origins.count) didn't play — trying the next one…"
        }
        guard origins.indices.contains(index)
        else {
            isLoading = false
            errorMessage = "No more sources to try for this title."
            return
        }
        let origin = origins[index]
        let proxy = LocalProxyServer.shared
        if let sessionId {
            proxy.endSession(sessionId)
        }
        let session = proxy.createSession(origins: Array(origins[index...]))
        sessionId = session
        guard let url = proxy.playURL(sessionId: session) else {
            isLoading = false
            errorMessage = "The local proxy isn't running, so the film can't be relayed."
            return
        }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        self.player = player
        observe(item: item, player: player, origin: origin)
        player.play()
    }

    private func observe(item: AVPlayerItem, player: AVPlayer, origin: StreamOrigin) {
        cancellables.removeAll()
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
        }
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                Task { @MainActor in
                    switch status {
                    case .readyToPlay:
                        self.isLoading = false
                        self.isPlaying = true
                        if self.originIndex > 0 {
                            self.statusMessage = "Playing from an alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                        } else {
                            self.statusMessage = nil
                        }
                        self.seekToResumeIfNeeded()
                        self.startTimeObserver()
                    case .failed:
                        self.handleFailure(item.error)
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            }
            .store(in: &cancellables)
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            Task { @MainActor in
                self.handleFailure(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error ?? item.error)
            }
        }
    }

    /// Seek once, to the saved position, when playback is ready.
    /// A position within 10 seconds of the end is treated as
    /// finished and starts from the beginning instead.
    private func seekToResumeIfNeeded() {
        guard !didSeekToResume, let player, let resumeFrom,
              resumeFrom > 5 else { return }
        didSeekToResume = true
        let duration = player.currentItem?.duration.seconds ?? 0
        guard duration.isFinite, duration > 0, resumeFrom < duration - 10 else { return }
        player.seek(to: CMTime(seconds: resumeFrom, preferredTimescale: 600))
    }

    /// Save the position about once a second while playing.
    private func startTimeObserver() {
        guard let player, timeObserver == nil else { return }
        let interval = CMTime(seconds: 1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.saveResume() }
        }
    }

    private func handleFailure(_ error: Error?) {
        guard player != nil else { return }
        if originIndex + 1 < origins.count {
            let failed = origins[originIndex]
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failed.host)) didn't play — trying the next one…"
            Task { await tryOrigin(at: originIndex + 1) }
            return
        }
        isLoading = false
        isPlaying = false
        let detail = error?.localizedDescription ?? "The player rejected the stream."
        if origins.count > 1 {
            errorMessage = "None of this title's \(origins.count) sources played. Last error: \(detail)"
        } else if let film, film.isWebmOnly {
            errorMessage = "This title is only available as WEBM, which the iPhone can't play natively — and this app doesn't convert it on-device. \(detail)"
        } else {
            errorMessage = "This title couldn't play. \(detail)"
        }
    }

    /// Stop playback and end the proxy session. Saves the final
    /// position first, so closing the player keeps the resume point.
    func stop() {
        saveResume()
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
            self.failureObserver = nil
        }
        cancellables.removeAll()
        player?.pause()
        player = nil
        isPlaying = false
        isLoading = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    // MARK: - Resume

    /// Save the current position as a VodResume row. A position
    /// within 10 seconds of the end deletes the row: the film is
    /// finished. Nothing is saved before playback has really started.
    private func saveResume() {
        guard let context = modelContext, let film, let player,
              let item = player.currentItem, isPlaying
        else { return }
        let position = player.currentTime().seconds
        let duration = item.duration.seconds
        guard position.isFinite, position > 5 else { return }
        let key = film.key
        if duration.isFinite, duration > 0, position >= duration - 10 {
            if let existing = try? context.fetch(FetchDescriptor<VodResume>(
                predicate: #Predicate { $0.key == key }
            )).first {
                context.delete(existing)
                try? context.save()
            }
            return
        }
        let itemJSON = resumeItemJSON(for: film)
        if let existing = try? context.fetch(FetchDescriptor<VodResume>(
            predicate: #Predicate { $0.key == key }
        )).first {
            existing.positionSeconds = position
            existing.durationSeconds = duration.isFinite && duration > 0 ? duration : film.durationSec > 0 ? Double(film.durationSec) : 0
            existing.itemJSON = itemJSON
            existing.updatedAt = Date()
        } else {
            context.insert(VodResume(
                key: key,
                positionSeconds: position,
                durationSeconds: duration.isFinite && duration > 0 ? duration : film.durationSec > 0 ? Double(film.durationSec) : 0,
                itemJSON: itemJSON
            ))
        }
        try? context.save()
    }

    private func resumeItemJSON(for film: VodFilm) -> String {
        let item = VodResumeItem(
            title: film.title, year: film.year, posterURL: film.posterURL,
            durationSec: film.durationSec, group: film.group)
        guard let data = try? JSONEncoder().encode(item) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// (No shared helpers live here; the player logic mirrors
// PlayerViewModel without redeclaring its file-private helpers.)
