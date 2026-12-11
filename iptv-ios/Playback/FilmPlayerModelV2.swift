#if os(iOS) || os(tvOS)
// FilmPlayerModelV2.swift
//
// The v2 film AVPlayer model — Milestone 7 of the
// rebuild (docs/REBUILD.md B.5). A port of v1's
// VodPlayerViewModel over v2 values, with the same
// three seam changes as the live model (see
// LivePlayerModelV2's header): play data arrives as a
// FilmPlayDataV2 from PlaybackService (sources already
// filtered to switched-on / not VPN-locked, auth
// resolved at play time), resume reads and writes go
// back through the service, and the diagnostics use
// the shared failure text + the live proxy-log
// discipline.
//
// Session shape, as in v1: this model runs when the
// film's session engine is AVPlayer (the first
// playable source in try order routes native — see
// PlaybackSessionV2); it tries the film's sources in
// try order through the proxy and falls through on
// failure. Resume parity (A.7): a periodic observer
// saves the position, Resume seeks to the saved
// position when the item is ready, stop() force-saves
// the exact exit point, and a position within 10
// seconds of the end deletes the row — the decisions
// themselves are PlaybackResumeV2's, shared with the
// VLC film model.
//
// M11c un-gated this model for tvOS, verified by
// inspection rather than assumed: AVFoundation /
// Combine / Foundation only, no UIKit, no sheet or
// mini-player TYPES (currentTitle/currentKey/isActive
// are plain values the iPhone mini-player reads; the
// TV simply never shows one), and every AVPlayer call
// here — allowsExternalPlayback included — is one the
// already-shared LivePlayerModelV2 makes on tvOS
// today. AirPlay needs no TV code: the native player
// owns its own controls there. Two refusal lines lost
// their iPhone-only wording in the same pass.

import AVFoundation
import Combine
import Foundation

@MainActor
final class FilmPlayerModelV2: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    /// Plain-language status, e.g. "Playing from an alternate source (2 of 3)".
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    /// The diagnostic record for the current / last play
    /// attempt (v1's PlayDiagnostic shape, carried over).
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?
    private var currentPlayURL: URL?

    /// The play data the current / last attempt runs
    /// on — Play again and the sheet's source line read
    /// it, so neither needs the store.
    private(set) var lastPlayData: FilmPlayDataV2?
    private var lastResumeFrom: Double?
    private var lastPreferredSourceURL: String?
    private var lastEnabledSetProvided = true

    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    private var resumeFrom: Double?
    private var didSeekToResume = false
    private var cancellables: Set<AnyCancellable> = []
    private var failureObserver: NSObjectProtocol?
    private var timeObserver: Any?
    /// Monotonic id of the current play attempt, as in
    /// the live model (and v1's PlayerViewModel): bumped
    /// whenever an attempt is abandoned or a failure is
    /// acted on, so a second notification for the same
    /// failure — or a late one from a superseded item —
    /// can't re-enter the fall-through. v1's film model
    /// guarded only `player != nil` here; the attempt
    /// discipline is A.7's rule for the player layer,
    /// applied to both v2 AVPlayer models.
    private var attemptId = 0
    private var recovery = RecoveryIncidentV2()
    private var boundedStartTask: Task<Void, Never>?
    private var bufferMonitor: AdaptiveBufferMonitorV2?
    /// A resume write is in flight to the service; the
    /// periodic observer skips a tick rather than
    /// piling writes up behind a slow store.
    private var resumeWriteInFlight = false

    /// The store seam: play data in, resume writes out.
    private let service: PlaybackService

    init(service: PlaybackService) {
        self.service = service
    }

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    /// Title and key of the session the mini-player
    /// shows, if any (v1's contract: set only once
    /// playback actually starts, cleared by stop()).
    @Published private(set) var currentTitle: String?
    private(set) var currentKey = ""

    /// True while a session is live enough for the
    /// mini-player to show (v1's rule).
    var isActive: Bool { (player != nil || isLoading) && errorMessage == nil }

    // MARK: - Playback

    /// Start playing a film's sources in try order (the
    /// tapped source first when one was named — the
    /// ordering is PlaybackSessionV2's). Pass a saved
    /// position to resume from it, or nil to start from
    /// the beginning. An empty source list is a refusal,
    /// worded by WHY it is empty (the play data knows:
    /// every source VPN-locked, every source switched
    /// off, or no playable file saved at all) — and the
    /// refusal is recorded in the diagnostic, as in v1.
    /// `enabledSetProvided` says whether the caller
    /// passed a real enabled set to the play-data fetch
    /// (a nil set means the store couldn't be read and
    /// every source was tried — then "switched off"
    /// can't be the reason).
    func play(
        data: FilmPlayDataV2,
        resumeFrom: Double?,
        preferredSourceURL: String? = nil,
        enabledSetProvided: Bool
    ) async {
        stop()
        lastPlayData = data
        lastResumeFrom = resumeFrom
        lastPreferredSourceURL = preferredSourceURL
        lastEnabledSetProvided = enabledSetProvided
        self.resumeFrom = resumeFrom
        origins = PlaybackSessionV2.ordered(
            data.sources, preferredSourceURL: preferredSourceURL
        ).map(\.streamOrigin)
        originIndex = 0
        triedOrigins = 0
        didSeekToResume = false
        errorMessage = nil
        statusMessage = nil
        guard !origins.isEmpty else {
            errorMessage = data.allSourcesVpnLocked
                ? VpnMonitor.vpnRestrictedMessage
                : (enabledSetProvided && data.storedSourceCount > 0
                    ? "This title's sources are all switched off for this profile."
                    : "This title has no playable file saved.")
            currentDiagnostic = PlayDiagnostic(
                channelName: data.title, sessionId: "", startedAt: Date())
            recordStep("Play refused — no source to try", errorMessage ?? "")
            finishDiagnostic(errorChain: errorMessage ?? "", failingURL: "")
            return
        }
        isLoading = true
        currentDiagnostic = PlayDiagnostic(
            channelName: data.title, sessionId: "", startedAt: Date())
        recordStep("Play started", "\(origins.count) source\(origins.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start", failingURL: "")
            errorMessage = "The local proxy couldn't start, so the film can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        // Playback is really starting: this is the
        // session the mini-player shows until stop().
        currentTitle = data.title
        currentKey = data.filmKey
        await tryOrigin(at: 0, attempt: attemptId)
    }

    /// Play again after a stop, with the last attempt's
    /// inputs (the sheet's Play again button).
    func replay() async {
        guard let data = lastPlayData else { return }
        await play(
            data: data, resumeFrom: lastResumeFrom,
            preferredSourceURL: lastPreferredSourceURL,
            enabledSetProvided: lastEnabledSetProvided)
    }

    private func tryOrigin(at index: Int, attempt: Int) async {
        // Only the current attempt may start a player
        // (a fall-through scheduled before a stop/retry
        // must not run).
        guard attempt == attemptId else { return }
        originIndex = index
        triedOrigins = index + 1
        errorMessage = nil
        if index > 0 {
            statusMessage = "Source \(index + 1) of \(origins.count) didn't play — trying the next one…"
        }
        guard origins.indices.contains(index) else {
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
        let monitor = AdaptiveBufferMonitorV2(urlString: origin.url, live: false)
        bufferMonitor?.stop()
        bufferMonitor = monitor
        let buffer = AdaptiveBufferCenterV2.shared.target(key: monitor.key, live: false)
        item.preferredForwardBufferDuration = buffer.seconds
        proxy.setBufferTarget(seconds: buffer.seconds, sessionId: session)
        recordStep("Buffer", "\(Int(buffer.seconds))s ahead - \(buffer.note)")
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        self.player = player
        observe(item: item, player: player, attempt: attempt)
        monitor.start(
            playhead: { [weak player] in player?.currentTime().seconds },
            intendedPlaying: { [weak player] in
                player?.timeControlStatus != .paused
            },
            onStep: { [weak self, weak item] seconds in
                item?.preferredForwardBufferDuration = seconds
                self?.recordStep(
                    "Buffer raised",
                    "the picture froze mid-film, so this host now buffers \(Int(seconds))s ahead")
            },
            onHardStall: { [weak self] frozen in
                self?.recoverFromHardStall(frozenSeconds: frozen)
            })
        player.play()
        startBoundedStart(item: item, attempt: attemptId)
    }


    /// Bounded start (BoundedStartV2): checkpoints off
    /// the proxy log, the stuck stage named in the
    /// diagnostics, and a timeout that fails this origin
    /// through handleFailure - the same path, fallback
    /// included, as a terminal player error.
    private func startBoundedStart(item: AVPlayerItem, attempt: Int) {
        boundedStartTask?.cancel()
        let startedAt = Date()
        boundedStartTask = Task { @MainActor [weak self] in
            let checkpoints = BoundedStartV2.deadlines(live: false)
            for (index, checkpoint) in checkpoints.enumerated() {
                let wait = checkpoint.at - Date().timeIntervalSince(startedAt)
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                }
                guard let self, !Task.isCancelled, attempt == self.attemptId,
                      self.player?.currentItem === item,
                      item.status != .readyToPlay else { return }
                let stage = BoundedStartV2.stage(entries: ProxyLog.shared.entries(since: startedAt, sessionTags: Set([self.sessionId.map { String($0.prefix(8)) }].compactMap { $0 })))
                guard BoundedStartV2.shouldFail(
                    stage: stage, checkpoint: checkpoint,
                    isLast: index == checkpoints.count - 1) else { continue }
                self.recordStep(
                    "Startup timed out",
                    "stuck stage: \(stage.sentence), \(Int(checkpoint.at))s after play - treating this source as failed")
                self.handleFailure(
                    NSError(domain: "BoundedStart", code: -1001, userInfo: [
                        NSLocalizedDescriptionKey:
                            "The stream never started: \(stage.sentence)."]),
                    attempt: attempt, item: item)
                return
            }
        }
    }

    private func observe(item: AVPlayerItem, player: AVPlayer, attempt: Int) {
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
                        self.boundedStartTask?.cancel()
                        self.isLoading = false
                        self.isPlaying = true
                        self.recordStep("Player ready — playing", "source \(self.originIndex + 1) of \(self.origins.count)")
                        self.finishDiagnostic(errorChain: "", failingURL: "")
                        if self.originIndex > 0 {
                            self.statusMessage = "Playing from an alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                            let notice = self.statusMessage ?? ""
                            Task { @MainActor [weak self] in
                                try? await Task.sleep(nanoseconds: UInt64(TransientNoticeV2.seconds * 1_000_000_000))
                                if let self, TransientNoticeV2.shouldClear(current: self.statusMessage, shown: notice) {
                                    self.statusMessage = nil
                                }
                            }
                        } else {
                            self.statusMessage = nil
                        }
                        self.seekToResumeIfNeeded()
                        self.startTimeObserver()
                    case .failed:
                        self.handleFailure(item.error, attempt: attempt, item: item)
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
                self.handleFailure(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error ?? item.error, attempt: attempt, item: item)
            }
        }
    }

    private func handleFailure(_ error: Error?, attempt: Int, item: AVPlayerItem?) {
        // Only the current attempt's current item may
        // fail the play (see the attemptId note at its
        // declaration).
        guard attempt == attemptId, player != nil, player?.currentItem === item else { return }
        // Invalidate this attempt first, so a second
        // notification for the same failure can't
        // re-enter tryOrigin.
        attemptId += 1
        let (chain, failingURL) = PlaybackFailureTextV2.errorChain(error, currentPlayURL: currentPlayURL)
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        recordStep("Source \(originIndex + 1) failed", "\(failedHost) — \(chain.isEmpty ? (error?.localizedDescription ?? "no error") : chain)")
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost, result: "failed: \(chain.isEmpty ? (error?.localizedDescription ?? "no error") : chain)"))
        if originIndex + 1 < origins.count {
            let failed = origins[originIndex]
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failed.host)) didn't play — trying the next one…"
            let nextIndex = originIndex + 1
            let nextAttempt = attemptId
            Task { await tryOrigin(at: nextIndex, attempt: nextAttempt) }
            return
        }
        // A mid-play terminal failure keeps the exit
        // point: save before isPlaying drops.
        saveResumeNow()
        isLoading = false
        isPlaying = false
        statusMessage = nil
        // Terminal: clear the dead player + session, as
        // the live model does — a failed item left on
        // screen hides the plain error behind a blank
        // VideoPlayer (Apple TV, Dec 10 2026).
        // lastPlayData stays, so replay still works.
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        player?.pause()
        player = nil
        currentTitle = nil
        currentKey = ""
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
        finishDiagnostic(errorChain: chain, failingURL: failingURL)
        var detail = PlaybackFailureTextV2.describe(error, subject: .film, failedHost: failedHost,
            upstreamVerdict: ProxyLog.shared.lastFailureNote())
        if (currentDiagnostic?.proxyLog ?? []).contains(where: { $0.status == 414 }) {
            detail += PlaybackFailureTextV2.uriTooLongAddendum
        }
        if origins.count > 1 {
            errorMessage = "None of this title's \(origins.count) sources played. Last error: \(detail)"
        } else if let data = lastPlayData, data.isWebmOnly {
            errorMessage = "This title is only available as WEBM, which this device can't play natively — and this app doesn't convert it on-device. \(detail)"
        } else {
            errorMessage = "This title couldn't play. \(detail)"
        }
    }

    /// Recovery (RecoveryPolicyV2), film: the playhead
    /// minus 3s rides every rung, so recovery never
    /// restarts the film or records position 0.
    private func recoverFromHardStall(frozenSeconds: Double) {
        guard let player, origins.indices.contains(originIndex) else { return }
        let position = RecoveryIncidentV2.filmResumePosition(
            playhead: player.currentTime().seconds)
        resumeFrom = position
        didSeekToResume = false
        switch recovery.next(now: Date()) {
        case .freshSessionSameOrigin:
            attemptId += 1
            let attempt = attemptId
            let index = originIndex
            recordStep("Recovery", "playhead frozen \(Int(frozenSeconds))s - reconnecting to the same source at \(Int(position))s")
            statusMessage = "Reconnecting…"
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.settleSeconds * 1_000_000_000))
                guard let self, attempt == self.attemptId else { return }
                await self.tryOrigin(at: index, attempt: attempt)
            }
        case .failOrigin:
            recordStep("Recovery", "frozen again after reconnecting - next source, same place (\(Int(position))s)")
            handleFailure(nil, attempt: attemptId, item: player.currentItem)
        }
    }

    // MARK: - Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current during the play (B.5 parity — see
        // LivePlayerModelV2).
        if let startedAt = currentDiagnostic?.startedAt {
            currentDiagnostic?.proxyLog = ProxyLog.shared.entries(since: startedAt)
        }
        diagnostic = currentDiagnostic
    }

    private func finishDiagnostic(errorChain: String, failingURL: String) {
        guard var record = currentDiagnostic else { return }
        record.errorChain = errorChain
        record.failingURL = failingURL
        record.proxyLog = ProxyLog.shared.entries(since: record.startedAt)
        currentDiagnostic = record
        diagnostic = record
        LastDiagnosticsV2.publish(record)
    }

    // MARK: - Stop / mini-player

    /// Stop playback and end the proxy session. Saves
    /// the final position first (the values are captured
    /// before teardown, so the exit point is exact even
    /// though the write lands through the service).
    func stop() {
        bufferMonitor?.stop()
        bufferMonitor = nil
        // Abandon the attempt: any failure still in
        // flight for it must be ignored, not acted on.
        attemptId += 1
        saveResumeNow()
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

    /// Pause / resume the same AVPlayer the full player
    /// sheet is showing — the mini-player's play/pause.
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

    /// Seek once, to the saved position, when playback
    /// is ready (PlaybackResumeV2 decides whether the
    /// position is one worth seeking to).
    private func seekToResumeIfNeeded() {
        guard !didSeekToResume, let player else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        guard let target = PlaybackResumeV2.seekTarget(
            savedPosition: resumeFrom, duration: duration) else { return }
        didSeekToResume = true
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    /// Save the position about once a second while
    /// playing (v1's cadence for this model).
    private func startTimeObserver() {
        guard let player, timeObserver == nil else { return }
        let interval = CMTime(seconds: 1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.saveResumeTick() }
        }
    }

    /// One periodic save: decide from the current
    /// position and write through the service. Skips
    /// while an earlier write is still in flight — the
    /// next tick reports a newer position anyway.
    private func saveResumeTick() {
        guard !resumeWriteInFlight else { return }
        guard let write = resumeWrite() else { return }
        resumeWriteInFlight = true
        let service = self.service
        Task {
            await write.perform(service)
            self.resumeWriteInFlight = false
        }
    }

    /// The final save on stop: same decision, no
    /// in-flight skip — the exit point is the one save
    /// that must not be dropped.
    private func saveResumeNow() {
        guard let write = resumeWrite() else { return }
        let service = self.service
        Task { await write.perform(service) }
    }

    /// The pending resume write for the player's
    /// current position, or nil when the position
    /// decides .none (PlaybackResumeV2 builds it — the
    /// same builder the VLC film model uses). Captures
    /// values only — safe to build during stop(),
    /// before teardown.
    private func resumeWrite() -> ResumeWriteV2? {
        guard let data = lastPlayData, let player,
              let item = player.currentItem, isPlaying else { return nil }
        return PlaybackResumeV2.write(
            for: data,
            position: player.currentTime().seconds,
            duration: item.duration.seconds)
    }
}

#endif // os(iOS) || os(tvOS)
