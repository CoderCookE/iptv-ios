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
//
// Diagnostics: the same per-play record as live playback
// (PlayDiagnostics) — steps, sources tried, error chain, failing
// URL, proxy log for the attempt — published for the Details
// section in VodPlayerView, with a Copy diagnostics button.
// Only hosts and paths are ever logged, never a full upstream
// URL or a credential.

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
    /// The diagnostic record for the current / last play attempt —
    /// title, session, steps, sources tried, error chain, failing
    /// URL, and the proxy log for the attempt. Same shape as live
    /// playback (PlayerViewModel), shown in VodPlayerView under
    /// Details, with a Copy diagnostics button.
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?
    private var currentPlayURL: URL?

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

    /// Title and key of the session the mini-player shows, if
    /// any. Set only once playback actually starts (after the
    /// no-playable-source guard), cleared by stop() — a failed
    /// play never leaves a title behind for the bar to show, and
    /// reopening the full player sheet for the same film can tell
    /// it is already playing and must not restart it.
    @Published private(set) var currentTitle: String?
    private(set) var currentKey = ""

    /// True while a session is live enough for the mini-player
    /// to show: a player exists (or one is starting) and no
    /// terminal error has ended the attempt. A failed play keeps
    /// its dead player assigned, so the error message — not the
    /// player's presence — is what hides the bar.
    var isActive: Bool { (player != nil || isLoading) && errorMessage == nil }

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
    func play(film: VodFilm, resumeFrom: Double?, context: ModelContext, preferredSourceURL: String? = nil) async {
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
        // A per-source Play (the film detail's sources section)
        // names the source the user tapped: try it FIRST, then
        // the film's ranked order as usual. An unknown or
        // filtered-out URL changes nothing.
        var orderedSources = sources
        if let preferredSourceURL,
           let preferredIndex = orderedSources.firstIndex(where: { $0.url == preferredSourceURL }) {
            let preferred = orderedSources.remove(at: preferredIndex)
            orderedSources.insert(preferred, at: 0)
        }
        self.origins = orderedSources.map {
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
            currentDiagnostic = PlayDiagnostic(channelName: film.title, sessionId: "",
                                               startedAt: Date())
            recordStep("Play refused — no source to try", errorMessage ?? "")
            finishDiagnostic(errorChain: errorMessage ?? "", failingURL: "")
            return
        }
        isLoading = true
        // Start a fresh diagnostic record for this attempt.
        currentDiagnostic = PlayDiagnostic(channelName: film.title, sessionId: "",
                                           startedAt: Date())
        recordStep("Play started", "\(sources.count) source\(sources.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start", failingURL: "")
            errorMessage = "The local proxy couldn't start, so the film can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        // Playback is really starting: this is the session the
        // mini-player shows until stop().
        currentTitle = film.title
        currentKey = film.key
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
            ProfileStore.isPlaylistEnabled($0, profile: profile) && $0.kind.isVod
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
        return Set(playlists.filter { $0.vpnOnly && $0.kind.isVod }.map(\.slug))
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
        currentDiagnostic?.sessionId = session
        recordStep("Trying source \(index + 1) of \(origins.count)", "\(origin.host) — proxy session \(String(session.prefix(8)))")
        guard let url = proxy.playURL(sessionId: session) else {
            isLoading = false
            recordStep("Local proxy has no URL", "")
            finishDiagnostic(errorChain: "Local proxy isn't running", failingURL: "")
            errorMessage = "The local proxy isn't running, so the film can't be relayed."
            return
        }
        currentPlayURL = url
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
                        self.recordStep("Player ready — playing", "source \(self.originIndex + 1) of \(self.origins.count)")
                        self.finishDiagnostic(errorChain: "", failingURL: "")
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
        let (chain, failingURL) = errorChainText(error)
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        recordStep("Source \(originIndex + 1) failed", "\(failedHost) — \(chain.isEmpty ? (error?.localizedDescription ?? "no error") : chain)")
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost, result: "failed: \(chain.isEmpty ? (error?.localizedDescription ?? "no error") : chain)"))
        if originIndex + 1 < origins.count {
            let failed = origins[originIndex]
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failed.host)) didn't play — trying the next one…"
            Task { await tryOrigin(at: originIndex + 1) }
            return
        }
        isLoading = false
        isPlaying = false
        finishDiagnostic(errorChain: chain, failingURL: failingURL)
        var detail = describeFailure(error, failedHost: failedHost)
        // Surface a 414 plainly, as live playback does: the proxy
        // log for this attempt shows the host answering 414 URI
        // Too Long, but the player only ever reports -1008 →
        // -16848, so without this the 414 is invisible in the
        // error line itself.
        if (currentDiagnostic?.proxyLog ?? []).contains(where: { $0.status == 414 }) {
            detail += " The stream host answered 414 URI Too Long for the variant/audio playlist — its address was too long for the host to accept."
        }
        if origins.count > 1 {
            errorMessage = "None of this title's \(origins.count) sources played. Last error: \(detail)"
        } else if let film, film.isWebmOnly {
            errorMessage = "This title is only available as WEBM, which the iPhone can't play natively — and this app doesn't convert it on-device. \(detail)"
        } else {
            errorMessage = "This title couldn't play. \(detail)"
        }
    }

    // MARK: - Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        diagnostic = currentDiagnostic
    }

    /// Freeze the current diagnostic record with the proxy log for
    /// this attempt, and publish it for the Details view.
    private func finishDiagnostic(errorChain: String, failingURL: String) {
        guard var record = currentDiagnostic else { return }
        record.errorChain = errorChain
        record.failingURL = failingURL
        record.proxyLog = ProxyLog.shared.entries(since: record.startedAt)
        currentDiagnostic = record
        diagnostic = record
    }

    /// The full error chain as one string ("NSURLErrorDomain -1008 →
    /// NSOSStatusErrorDomain -16848"), plus the URL the player was
    /// loading when it failed (a local proxy URL, never upstream).
    /// Same as PlayerViewModel: the second domain arrives as
    /// NSOSStatusErrorDomain, not CoreMediaErrorDomain.
    private func errorChainText(_ error: Error?) -> (chain: String, failingURL: String) {
        var chain: [(domain: String, code: Int)] = []
        var current: Error? = error
        while let nsError = current as NSError?, chain.count < 6 {
            chain.append((nsError.domain, nsError.code))
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
        }
        let chainText = chain.map { "\($0.domain) \($0.code)" }.joined(separator: " → ")
        var failing = ""
        if let nsError = error as NSError? {
            if let url = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String {
                failing = url
            } else if let url = nsError.userInfo["NSErrorFailingURLStringKey"] as? String {
                failing = url
            }
        }
        if failing.isEmpty, let url = currentPlayURL {
            failing = url.absoluteString
        }
        return (chainText, failing)
    }

    /// Plain-language failure, with the cause distinguished —
    /// same branches as PlayerViewModel (live playback): the
    /// local proxy answering 502, the player unable to load the
    /// stream through the proxy, no connection to the proxy, or
    /// the file host timing out. The underlying error codes are
    /// appended so a repeat can be diagnosed instead of guessed
    /// at. `failedHost` is the host of the source that just
    /// failed, so the message names it.
    private func describeFailure(_ error: Error?, failedHost: String? = nil) -> String {
        var chain: [(domain: String, code: Int)] = []
        var current: Error? = error
        while let nsError = current as NSError?, chain.count < 5 {
            chain.append((nsError.domain, nsError.code))
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
        }
        let codes = chain.map { "\($0.domain) \($0.code)" }.joined(separator: " → ")
        let suffix = codes.isEmpty ? "" : " (\(codes))"
        if chain.contains(where: { ($0.domain == "NSOSStatusErrorDomain" || $0.domain == "CoreMediaErrorDomain") && $0.code == -16848 }) {
            // -16848 is a server error: HTTP 502 Bad Gateway. In
            // this app that means the local proxy answered 502 for
            // the file or a segment — the file host didn't give it
            // something playable — and AVPlayer surfaces that as
            // -1008 chained to -16848. It is a proxy/upstream
            // failure, not a decode failure.
            let hostText = failedHost.map { " for \($0)" } ?? ""
            return "The local proxy answered with a server error (HTTP 502)\(hostText) — the file host didn't give it a playable file or segment. Check the proxy log in Settings → Tools for what the host answered.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorResourceUnavailable }) {
            // -1008 means the player couldn't load the resource
            // through the proxy — it does NOT by itself mean the
            // play session had ended.
            return "The player couldn't load this film through the local proxy — the file or its first segments couldn't be read. Retry starts a fresh session.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorCannotConnectToHost }) {
            return "The player couldn't connect to the local proxy on this device. Retry starts a fresh session.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorTimedOut }) {
            return "The file host took too long to answer.\(suffix)"
        }
        let detail = error?.localizedDescription ?? "The player rejected the stream."
        return "\(detail)\(suffix)"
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
        currentTitle = nil
        currentKey = ""
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    // MARK: - Mini-player

    /// Pause / resume the same AVPlayer the full player sheet is
    /// showing — the mini-player's play/pause. No new player, no
    /// new session: it only pauses or resumes the current item
    /// and keeps isPlaying in step, so the mini-player's icon
    /// stays true. (Pausing from the sheet's own native controls
    /// does not update isPlaying, so after that the first tap
    /// here only corrects the icon. The sheet's controls remain
    /// the source of truth while the sheet is open.)
    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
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
