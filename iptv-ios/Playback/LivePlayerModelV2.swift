#if os(iOS) || os(tvOS)
// LivePlayerModelV2.swift
//
// The v2 live AVPlayer model — Milestone 7 of the
// rebuild (docs/REBUILD.md B.5). A port of v1's
// PlayerViewModel (whose behaviour A.7 validates — do
// not redesign it) over v2 values:
//
//   - The play's inputs are a ChannelPlayDataV2 from
//     PlaybackService: origins as records with auth
//     already resolved at play time (B.8.2). No
//     ModelContext ever reaches this model; the one
//     store write (the Recently Watched row on a
//     successful start) goes back through the service.
//   - The attempt discipline is v1's, verbatim in
//     effect: a monotonic attempt id invalidates late
//     failures from superseded items, the player only
//     ever plays local proxy URLs, failures fall
//     through the origins in order, and Retry starts a
//     fresh session from the first origin.
//   - Diagnostics parity (B.5): the failure text and
//     the error-chain walk are the SHARED copies in
//     PlaybackDiagnosticsV2 (v1 carried them per
//     model), and recordStep keeps the record's
//     proxy-log section current DURING the play — the
//     VLC models' f3fb9f53 discipline, which v1's
//     AVPlayer models never got (the Dec 8 sweep's
//     flagged gap, closed here).
//
// Since Dec 10, 2026 an origin whose address is a web
// page is resolved before the proxy session is made
// (LivePageResolverV2 — Eric's "Resolve YouTube live
// channels to real streams"): a YouTube live page
// becomes its HLS manifest and plays through the proxy
// like any other origin, a page that cannot become a
// stream fails that origin in plain language and the
// channel's next origin is tried, exactly as a stream
// failure does.
//
// The mini-player contract is v1's: ContentView owns
// this model (through PlaybackCenterV2), the player
// sheet and the Guide's mini-player are two views of
// it, and currentTitle / currentKey are set only once
// a play is really starting — a refused or failed play
// leaves nothing behind for the bar to show.

import AVFoundation
import Combine
import Foundation

/// Is AVPlayer presenting this item as audio-only?
/// (Dec 10, 2026: the QuickTime logo over a channel
/// whose log said playing.) Ready, a grace period
/// elapsed, no playable video track and a zero
/// presentation size: whatever the cause - a disguised
/// segment type the proxy now corrects, HEVC in TS
/// with no CODECS declaration, a codec AVPlayer will
/// not pick up - the durable answer is the other
/// engine, not a logo. Pure, so the tests pin the
/// grace and the evidence; a radio channel takes the
/// same road and VLC plays it fine.
nonisolated enum AudioOnlyDetectionV2 {
    nonisolated static let graceSeconds: Double = 3
    static func isAudioOnly(
        hasPlayableVideoTrack: Bool,
        presentationWidth: Double,
        presentationHeight: Double,
        secondsSinceReady: Double
    ) -> Bool {
        secondsSinceReady >= graceSeconds
            && !hasPlayableVideoTrack
            && (presentationWidth <= 0 || presentationHeight <= 0)
    }
}

@MainActor
final class LivePlayerModelV2: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    /// Plain-language status, e.g. "Playing via alternate source (2 of 3)".
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    /// The diagnostic record for the current / last play
    /// attempt (v1's PlayDiagnostic shape, carried over).
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?
    private var currentPlayURL: URL?

    /// The play data the current / last attempt runs
    /// on — Retry and the mini-player's reopen both
    /// read it, so neither needs the store.
    private(set) var lastPlayData: ChannelPlayDataV2?
    /// Whether a VPN was detected when the last play
    /// started; Retry re-checks the refusal against the
    /// fresh value the centre passes, this is only the
    /// record that a play happened.
    private var lastVpnDetected = false

    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    private var cancellables: Set<AnyCancellable> = []
    private var failureObserver: NSObjectProtocol?
    /// Monotonic id of the current play attempt, as in
    /// v1: bumped whenever an attempt is abandoned, so a
    /// late failure from a superseded item is ignored.
    private var attemptId = 0
    private var recovery = RecoveryIncidentV2()
    private var boundedStartTask: Task<Void, Never>?
    private var bufferMonitor: AdaptiveBufferMonitorV2?
    /// Every proxy session this opening created (one per
    /// origin tried), so its diagnostics carry its own
    /// lines and no retired session's.
    private var sessionTagsThisOpening: Set<String> = []

    /// The store seam for the Recently Watched write.
    private let service: PlaybackService

    /// Set by the centre (iOS): AVPlayer presented the
    /// channel audio-only past the grace period, hand
    /// the same play data to VLC. Nil where no centre
    /// owns both engines (TV routes in its root view) -
    /// there the diagnostic names it and playback is
    /// left alone rather than erroring a playing stream.
    var onAudioOnly: ((ChannelPlayDataV2) -> Void)?

    /// Terminal stream failures, counted for the TV
    /// fallback (Dec 10, 2026: a live channel played
    /// ~30s on the real Apple TV, then CoreMedia
    /// -12312 dead-ended it). Only real stream
    /// failures count - a VPN refusal or a missing
    /// address is not something another player fixes.
    @Published private(set) var terminalStreamFailures = 0
    /// Audio-only presentations, so a view that owns
    /// both engines itself (TV) can hand off without
    /// the centre callback.
    @Published private(set) var audioOnlyEvents = 0
    /// The VLC model's contract, mirrored: the fallback
    /// owner sets this before a retry or hand-off so the
    /// next record says what was already tried (Dec 11,
    /// 2026 -- a fresh diagnostic per attempt made the
    /// fallback invisible in the copied log).
    var fallbackNoteForNextPlay: String?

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
    /// mini-player to show (v1's rule: a player exists
    /// or is starting, and no terminal error ended it).
    var isActive: Bool { (player != nil || isLoading) && errorMessage == nil }

    // MARK: - Playback

    /// Start playing a channel's origins, in order. The
    /// first origin the player accepts wins; failures
    /// fall through. A VPN-only channel with no VPN
    /// detected is refused here with the plain message —
    /// the backstop behind the disabled Play button in
    /// the channel details (the play data carries the
    /// playlist's flag; the VPN state is the caller's,
    /// read at tap time).
    func play(data: ChannelPlayDataV2, vpnDetected: Bool) async {
        stop()
        lastPlayData = data
        lastVpnDetected = vpnDetected
        origins = data.origins
        originIndex = 0
        triedOrigins = 0
        errorMessage = nil
        statusMessage = nil
        if data.vpnOnly, !vpnDetected {
            errorMessage = VpnMonitor.vpnRestrictedMessage
            return
        }
        guard !origins.isEmpty else {
            errorMessage = "This channel has no stream address saved."
            return
        }
        isLoading = true
        sessionTagsThisOpening = []
        currentDiagnostic = PlayDiagnostic(
            channelName: data.channelName, sessionId: "", startedAt: Date())
        recordStep("Play started", "\(origins.count) origin\(origins.count == 1 ? "" : "s")"
            + (data.manualOrigin
               ? " - manual choice: \(origins.first?.host ?? "?") first, picked by Eric"
               : " - last-worked origin first"))
        if let note = fallbackNoteForNextPlay {
            fallbackNoteForNextPlay = nil
            recordStep("Fallback", note)
        }
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start", failingURL: "")
            errorMessage = "The local proxy couldn't start, so the stream can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        // The attempt is really starting: this is the
        // session the mini-player shows until stop().
        currentTitle = data.channelName
        currentKey = data.channelKey
        await tryOrigin(at: 0, attempt: attemptId)
    }

    /// Retry from the first origin with a fresh proxy
    /// session, against the VPN state as it is NOW (the
    /// centre reads it fresh — a VPN connected since
    /// the refusal is honoured).
    func retry(vpnDetected: Bool) async {
        guard let data = lastPlayData, !data.origins.isEmpty else { return }
        await play(data: data, vpnDetected: vpnDetected)
    }

    private func tryOrigin(at index: Int, attempt: Int) async {
        // A fall-through scheduled before a retry/stop
        // must not run: only the current attempt may
        // start a player.
        guard attempt == attemptId else { return }
        originIndex = index
        triedOrigins = index + 1
        errorMessage = nil
        if index > 0 {
            statusMessage = "Source \(index + 1) of \(origins.count) didn't play — trying the next one…"
        }
        guard origins.indices.contains(index) else {
            isLoading = false
            errorMessage = "No more sources to try for this channel."
            return
        }
        let origin = origins[index]
        // A web page becomes a stream here, at play time,
        // or fails this origin plainly (LivePageResolverV2).
        // The attempt guard runs again after the wait: a
        // stop or retry during resolution must not have a
        // player started under it.
        let playable: StreamOrigin
        do {
            playable = try await LivePageResolverV2.playableOrigin(for: origin) { label, detail in
                self.recordStep(label, detail)
            }
        } catch {
            guard attempt == attemptId else { return }
            attemptId += 1
            failCurrentOrigin(detail: error.localizedDescription,
                              diagnosticChain: error.localizedDescription,
                              failingURL: "", singleOriginPrefix: false)
            return
        }
        guard attempt == attemptId else { return }
        let proxy = LocalProxyServer.shared
        if let sessionId {
            proxy.endSession(sessionId)
        }
        var sessionOrigins = Array(origins[index...])
        sessionOrigins[0] = playable
        let session = proxy.createSession(origins: sessionOrigins)
        sessionId = session
        sessionTagsThisOpening.insert(String(session.prefix(8)))
        currentDiagnostic?.sessionId = session
        recordStep("Trying origin \(index + 1) of \(origins.count)", "\(origin.host) — proxy session \(String(session.prefix(8)))")
        guard let url = proxy.playURL(sessionId: session) else {
            isLoading = false
            recordStep("Local proxy has no URL", "")
            finishDiagnostic(errorChain: "Local proxy isn't running", failingURL: "")
            errorMessage = "The local proxy isn't running, so the stream can't be relayed."
            return
        }
        currentPlayURL = url
        let item = AVPlayerItem(url: url)
        // Buffering (Eric, Dec 10 2026): hold ~20s ahead
        // so a brief upstream stall never reaches the
        // screen. automaticallyWaits stays ON - the
        // failure path keys on item .failed / failed-to-
        // end, never on waiting, so a buffering player
        // cannot look dead to the fallback. Cost: live
        // runs up to ~20s behind the edge. This does NOT
        // fix sequence rejection (-12312); the proxy's
        // edge pin and the VLC hand-off are that answer.
        let monitor = AdaptiveBufferMonitorV2(urlString: playable.url, live: true)
        bufferMonitor?.stop()
        bufferMonitor = monitor
        let buffer = AdaptiveBufferCenterV2.shared.target(key: monitor.key, live: true)
        item.preferredForwardBufferDuration = buffer.seconds
        proxy.setBufferTarget(seconds: buffer.seconds, sessionId: session)
        recordStep("Buffer", "\(Int(buffer.seconds))s ahead - \(buffer.note)")
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        self.player = player
        observe(item: item, player: player)
        monitor.start(
            playhead: { [weak player] in player?.currentTime().seconds },
            intendedPlaying: { [weak player] in
                player?.timeControlStatus != .paused
            },
            onStep: { [weak self, weak item] seconds in
                // AVPlayer takes the new target mid-session,
                // clamped to the window the panel publishes:
                // a 6-segment window cannot hold a 40s goal.
                let durations = LocalProxyServer.shared
                    .liveSegmentDurations(sessionId: session)
                let target = seconds
                let seconds = LiveWindowV2.clamped(
                    target: seconds, durations: durations)
                item?.preferredForwardBufferDuration = seconds
                LocalProxyServer.shared.setBufferTarget(
                    seconds: seconds, sessionId: session)
                self?.recordStep(
                    "Buffer raised",
                    "the picture froze mid-stream, so this host's target is \(Int(target))s and it now buffers \(Int(seconds))s ahead\(seconds < target ? " - the published window allows no more" : "") (\(LiveWindowV2.note(durations: durations)))")
                if let diagnostic = self?.diagnostic {
                    LastDiagnosticsV2.publish(diagnostic)
                }
            },
            onStall: { [weak self] stalls, minors in
                self?.recordStep(
                    "Stall",
                    "stall \(stalls) this session (\(minors) short freezes counted) - buffer learning is watching this host")
                self?.checkAudioAfterStall()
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
            let checkpoints = BoundedStartV2.deadlines(live: true)
            for (index, checkpoint) in checkpoints.enumerated() {
                let wait = checkpoint.at - Date().timeIntervalSince(startedAt)
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                }
                guard let self, !Task.isCancelled, attempt == self.attemptId,
                      self.player?.currentItem === item,
                      item.status != .readyToPlay else { return }
                let stage = BoundedStartV2.stage(entries: ProxyLog.shared.entries(since: startedAt, sessionTags: self.sessionTagsThisOpening))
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

    private func observe(item: AVPlayerItem, player: AVPlayer) {
        let attempt = attemptId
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
                        self.recordStep("Player ready — playing", "origin \(self.originIndex + 1) of \(self.origins.count)")
                        if self.origins.indices.contains(self.originIndex) {
                            OriginChoiceV2.remember(
                                channelKey: self.currentKey,
                                originURL: self.origins[self.originIndex].url)
                        }
                        self.finishDiagnostic(errorChain: "", failingURL: "")
                        if self.originIndex > 0 {
                            self.statusMessage = "Playing via alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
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
                        self.recordRecentlyWatched()
                        self.scheduleAudioOnlyCheck(item: item, attempt: attempt)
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
                self.handleFailure(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error ?? item.error,
                                   attempt: attempt, item: item)
            }
        }
    }

    /// Three seconds after ready, ask the item what it
    /// actually is. Audio-only by the pure rule: record
    /// why in the diagnostic (the next pasted log
    /// answers codec-vs-disguise by what VLC does with
    /// it) and hand the channel to the other engine.
    private func scheduleAudioOnlyCheck(item: AVPlayerItem, attempt: Int) {
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(AudioOnlyDetectionV2.graceSeconds * 1_000_000_000))
            guard attempt == self.attemptId, self.player?.currentItem === item,
                  item.status == .readyToPlay else { return }
            let hasVideo = item.tracks.contains {
                $0.assetTrack?.mediaType == .video && $0.isEnabled
            }
            let size = item.presentationSize
            guard AudioOnlyDetectionV2.isAudioOnly(
                hasPlayableVideoTrack: hasVideo,
                presentationWidth: size.width,
                presentationHeight: size.height,
                secondsSinceReady: AudioOnlyDetectionV2.graceSeconds)
            else { return }
            self.recordStep(
                "AVPlayer presented audio only",
                "no playable video track, presentation size \(Int(size.width))x\(Int(size.height)) after \(Int(AudioOnlyDetectionV2.graceSeconds))s - handing the channel to VLC")
            self.finishDiagnostic(errorChain: "", failingURL: "")
            self.audioOnlyEvents += 1
            if let onAudioOnly = self.onAudioOnly, let data = self.lastPlayData {
                onAudioOnly(data)
            }
        }
    }

    /// A stream failed: try the next origin, or say so
    /// plainly when there isn't one. Only the current
    /// attempt's current item may fail the play — a late
    /// failure from a superseded item is ignored (v1's
    /// guard; acting on it used to end the new attempt's
    /// proxy session out from under the new player).
    private func handleFailure(_ error: Error?, attempt: Int, item: AVPlayerItem?) {
        guard attempt == attemptId, player?.currentItem === item, player != nil else { return }
        // Invalidate this attempt first, so a second
        // notification for the same failure can't
        // re-enter tryOrigin.
        attemptId += 1
        let (chain, failingURL) = PlaybackFailureTextV2.errorChain(error, currentPlayURL: currentPlayURL)
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        // The record's proxy-log section current first:
        // the 414 check below reads it, and the last step
        // recorded predates the fetch that failed.
        if let startedAt = currentDiagnostic?.startedAt {
            currentDiagnostic?.proxyLog = ProxyLog.shared.entries(since: startedAt, sessionTags: sessionTagsThisOpening)
        }
        var detail = PlaybackFailureTextV2.describe(error, subject: .live, failedHost: failedHost,
            upstreamVerdict: ProxyLog.shared.lastFailureNote())
        // Surface a 414 plainly (v1's rule): the player
        // only ever reports -1008 → -16848 for it, so
        // without this the 414 in the attempt's proxy
        // log is invisible in the error line itself.
        if (currentDiagnostic?.proxyLog ?? []).contains(where: { $0.status == 414 }) {
            detail += PlaybackFailureTextV2.uriTooLongAddendum
        }
        failCurrentOrigin(
            detail: detail, diagnosticChain: chain, failingURL: failingURL,
            singleOriginPrefix: true,
            result: chain.isEmpty ? (error?.localizedDescription ?? "no error") : chain)
    }

    /// One origin failed — a stream the player rejected,
    /// or a web page that could not become a stream
    /// (Dec 10, 2026): record it, try the next origin,
    /// or end the play with the plain sentence. The
    /// attempt id is already bumped by the caller, so a
    /// second notification for the same failure cannot
    /// re-enter. `singleOriginPrefix` is false when the
    /// detail is already a whole sentence about this
    /// channel (the resolver's), which needs no "This
    /// channel couldn't play." in front of it.
    private func failCurrentOrigin(
        detail: String, diagnosticChain: String, failingURL: String,
        singleOriginPrefix: Bool, result: String? = nil
    ) {
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        let result = result ?? detail
        recordStep("Origin \(originIndex + 1) failed", "\(failedHost) — \(result)")
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost, result: "failed: \(result)"))
        if originIndex + 1 < origins.count {
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failedHost)) didn't play — trying the next one…"
            let nextIndex = originIndex + 1
            let nextAttempt = attemptId
            Task { await tryOrigin(at: nextIndex, attempt: nextAttempt) }
            return
        }
        isLoading = false
        isPlaying = false
        statusMessage = nil
        // Terminal: the dead player and its session go
        // away with the attempt. Keeping them left a
        // blank VideoPlayer with AVKit's error icon on
        // the TV, hiding this error and Retry entirely
        // (Dec 10 2026); clearing currentKey also lets
        // the same channel be opened again instead of
        // matching a session that no longer exists.
        // lastPlayData stays, so Retry still works.
        player?.pause()
        player = nil
        currentTitle = nil
        currentKey = ""
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
        finishDiagnostic(errorChain: diagnosticChain, failingURL: failingURL)
        // The likely cause, when the segment itself told us:
        // a generic "couldn't use" over an HEVC stream on an
        // A8 sends Eric debugging the network.
        var detail = detail
        if let codec = (currentDiagnostic?.proxyLog ?? [])
            .last(where: { $0.note.hasPrefix("segment codec:") })?.note {
            detail += " The segment itself is \(codec.dropFirst("segment codec: ".count))."
        }
        terminalStreamFailures += 1
        if origins.count > 1 {
            errorMessage = "None of this channel's \(origins.count) sources played. Last error: \(detail)"
        } else if singleOriginPrefix {
            errorMessage = "This channel couldn't play. \(detail)"
        } else {
            errorMessage = detail
        }
    }

    /// The view's fallback steps, in the same record: which
    /// engine was tried, in what order, is half the diagnosis
    /// when a channel plays on the phone and not the TV.
    func noteFallback(_ detail: String) {
        recordStep("Fallback", detail)
    }

    /// Recovery rung 1/2 (RecoveryPolicyV2): fresh
    /// session on the same origin first (tryOrigin ends
    /// the old session before creating the new one and
    /// re-resolves the original address, leaving a dead
    /// pinned edge behind), then the failure path.
    /// Manual restart (Eric, Dec 11, 2026, ABC back with
    /// no audio): one press, fresh session, same source.
    func restartStream() {
        guard origins.indices.contains(originIndex) else { return }
        recovery = RecoveryIncidentV2()
        recordStep("Recovery", "restarted by hand - fresh session, same source")
        attemptId += 1
        let attempt = attemptId
        let index = originIndex
        statusMessage = "Reconnecting…"
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.settleSeconds * 1_000_000_000))
            guard let self, attempt == self.attemptId else { return }
            await self.tryOrigin(at: index, attempt: attempt)
        }
    }

    /// After a stall, is there still an enabled audio
    /// track? Present-but-silent cannot be detected
    /// cheaply (metering false-positives on quiet scenes
    /// and costs the A8); vanished or disabled can, and
    /// a hard stall rebuilds either way.
    private func checkAudioAfterStall() {
        guard let item = player?.currentItem else { return }
        let audio = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
        recordStep("Audio check", "\(audio.count) audio track\(audio.count == 1 ? "" : "s"), \(audio.filter(\.isEnabled).count) enabled")
        if !audio.isEmpty, audio.allSatisfy({ !$0.isEnabled }) {
            recordStep("Recovery", "audio track disabled after the stall - reconnecting rather than trusting this item")
            restartStream()
        }
    }

    private func recoverFromHardStall(frozenSeconds: Double,
                                      alreadyDeferred: Bool = false) {
        guard player != nil, origins.indices.contains(originIndex) else { return }
        if let sessionId,
           let line = LocalProxyServer.shared.streamNumbersLine(sessionId: sessionId) {
            recordStep("Stream numbers", line)
        }
        if let sessionId,
           RecoveryPolicyV2.shouldDefer(
            secondsSinceUpstreamByte: LocalProxyServer.shared
                .secondsSinceUpstreamByte(sessionId: sessionId),
            alreadyDeferred: alreadyDeferred) {
            recordStep("Recovery", "frozen \(Int(frozenSeconds))s but upstream bytes arrived seconds ago - a slow segment, not a dead session, so waiting \(Int(RecoveryPolicyV2.deferSeconds))s once instead of downloading it again")
            statusMessage = "Buffering…"
            let attempt = attemptId
            let head = player?.currentTime().seconds ?? 0
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.deferSeconds * 1_000_000_000))
                guard let self, attempt == self.attemptId, let player = self.player
                else { return }
                if abs(player.currentTime().seconds - head) > 0.25 {
                    self.statusMessage = nil
                    self.recordStep("Recovery", "the slow segment landed and playback moved again - no reconnect needed")
                    return
                }
                self.recoverFromHardStall(
                    frozenSeconds: frozenSeconds + RecoveryPolicyV2.deferSeconds,
                    alreadyDeferred: true)
            }
            return
        }
        attemptId += 1
        let attempt = attemptId
        let index = originIndex
        switch recovery.next(now: Date()) {
        case .freshSessionSameOrigin:
            recordStep("Recovery", "playhead frozen \(Int(frozenSeconds))s while playing - reconnecting to the same source with a fresh session")
            statusMessage = "Reconnecting…"
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.settleSeconds * 1_000_000_000))
                guard let self, attempt == self.attemptId else { return }
                await self.tryOrigin(at: index, attempt: attempt)
            }
        case .failOrigin:
            recordStep("Recovery", "frozen again (\(Int(frozenSeconds))s) after reconnecting - this source is done for this incident")
            failCurrentOrigin(
                detail: "The stream froze and did not recover.",
                diagnosticChain: "hard stall after recovery",
                failingURL: "", singleOriginPrefix: true,
                result: "hard stall after recovery")
        }
    }

    // MARK: - Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current, not just at finish (the VLC models'
        // discipline, B.5 parity): a play stuck in its
        // loading state is copied while still in
        // progress, and the log is what settles whether
        // the player ever asked.
        if let startedAt = currentDiagnostic?.startedAt {
            currentDiagnostic?.proxyLog = ProxyLog.shared.entries(since: startedAt, sessionTags: sessionTagsThisOpening)
        }
        diagnostic = currentDiagnostic
    }

    /// Freeze the current diagnostic record with the
    /// proxy log for this attempt, and publish it.
    private func finishDiagnostic(errorChain: String, failingURL: String) {
        guard var record = currentDiagnostic else { return }
        record.errorChain = errorChain
        record.failingURL = failingURL
        record.proxyLog = ProxyLog.shared.entries(since: record.startedAt, sessionTags: sessionTagsThisOpening)
        currentDiagnostic = record
        diagnostic = record
        LastDiagnosticsV2.publish(record)
    }

    // MARK: - Stop / mini-player

    /// Stop playback and end the proxy session.
    func stop() {
        bufferMonitor?.stop()
        bufferMonitor = nil
        // Abandon the attempt: any failure still in
        // flight for it must be ignored, not acted on.
        attemptId += 1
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
    /// No new player, no new session.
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

    // MARK: - Recently watched

    /// The Recently Watched row a successful start
    /// records, written through the service (B.5: no
    /// player model touches a context).
    private func recordRecentlyWatched() {
        guard let data = lastPlayData, !data.channelKey.isEmpty else { return }
        let service = self.service
        Task {
            _ = await service.recordRecentlyWatched(
                key: data.channelKey, name: data.channelName)
        }
    }
}
#endif // os(iOS) || os(tvOS)

/// The bounded live fallback (Dec 10, 2026): a stream
/// AVPlayer dies on gets ONE fresh-session retry (a new
/// edge assignment fixes a bad one), then the other
/// player, then the plain error. Never a loop: the
/// count is per opening of the player, and the third
/// answer is final.
nonisolated enum LiveFallbackV2 {
    enum Step: Equatable { case retrySamePlayer, otherPlayer, showError }
    static func step(terminalFailuresThisOpening failures: Int) -> Step {
        switch failures {
        case ..<1: return .showError
        case 1: return .retrySamePlayer
        case 2: return .otherPlayer
        default: return .showError
        }
    }
}

/// Buffer defaults, one place (Dec 10, 2026). Fixed,
/// not a setting: the values are modest, the right
/// answer does not differ enough between couch and
/// phone to earn a knob (and a synced knob would be
/// wrong on one of them). Revisit if Eric feels the
/// live delay.
nonisolated enum PlaybackBufferV2 {
    static let liveSeconds: Double = 25
    static let vodSeconds: Double = 35
    /// VLC network caching, ms (libvlc default 1000).
    static let vlcLiveMilliseconds = 6_000
    /// Left at 8 s on purpose (Dec 10, 2026 23:11: the
    /// 4K MKV that reported buffering dozens of times a
    /// second PLAYED FINE - delegate noise, not a cache
    /// problem, and a bigger cache can mean a slower
    /// start for no gain Eric asked for).
    static let vlcVodMilliseconds = 10_000
    /// Proxy prefetch: newest live segment only, this
    /// many kept per session, none bigger than this.
    static let prefetchSegmentsPerSession = 4
    static let prefetchMaxSegmentBytes = 24 * 1024 * 1024
}

/// Bounded start (Dec 10, 2026, Web Young: session
/// created, then silence - and AVPlayer had NO startup
/// watchdog at all, so a hang with no failure event
/// engaged none of the fallback machinery, forever).
/// The stage is read off the proxy log, which is the
/// one witness that cannot be fooled: the player never
/// asked, it asked and no bytes came, or bytes came and
/// the player never became ready. Deadlines per stage,
/// then the timeout fails the origin EXACTLY as a
/// terminal failure does - next origin, then the
/// centre's fresh-session retry and other-engine
/// handoff, then the plain error. VLC already had its
/// 30 s watchdog; it now names the stage the same way.
nonisolated enum BoundedStartV2 {
    enum Stage: Equatable {
        case playerNeverAsked
        case noBytesArrived
        case bytesButNotReady

        var sentence: String {
            switch self {
            case .playerNeverAsked:
                return "the player never asked the local proxy for the stream"
            case .noBytesArrived:
                return "the player asked, but no stream bytes arrived"
            case .bytesButNotReady:
                return "stream bytes arrived, but the player never became ready"
            }
        }
    }

    /// Checkpoints, seconds from play(): a player that
    /// has not asked in 8 s is not going to; bytes get
    /// longer (a slow panel); readiness longest (a big
    /// film's first buffer). Live is tighter than film.
    /// Device-aware (Dec 10, 2026 23:49 EST, ABC New York
    /// fine on iPhone, failing every origin on the TV): the
    /// same 35s readiness budget on 2015 silicon in a Debug
    /// build, proxying 5 MB segments, can kill a slow but
    /// working start and manufacture the failure it then
    /// reports. Under 3 GB gets honest time; a dead stream
    /// still ends, just later, and the timeout names its
    /// stage and budget either way.
    static func deadlines(
        live: Bool, lowMemory: Bool = BulkMemoryGuardV2.isLowMemory()
    ) -> [(at: Double, failIf: Stage)] {
        if lowMemory {
            return live
                ? [(12, .playerNeverAsked), (30, .noBytesArrived),
                   (60, .bytesButNotReady)]
                : [(12, .playerNeverAsked), (40, .noBytesArrived),
                   (75, .bytesButNotReady)]
        }
        return live
            ? [(8, .playerNeverAsked), (20, .noBytesArrived),
               (35, .bytesButNotReady)]
            : [(8, .playerNeverAsked), (25, .noBytesArrived),
               (45, .bytesButNotReady)]
    }

    /// The stage, pure over log facts (tested). SESSION
    /// lines are the proxy talking to itself, not the
    /// player asking.
    static func stage(
        entries: [(method: String, bytes: Int, status: Int?)]
    ) -> Stage {
        let asks = entries.filter { $0.method != "SESSION" }
        if asks.isEmpty { return .playerNeverAsked }
        if asks.allSatisfy({ $0.bytes <= 0 }) { return .noBytesArrived }
        return .bytesButNotReady
    }

    @MainActor static func stage(entries: [ProxyLogEntry]) -> Stage {
        stage(entries: entries.map {
            (method: $0.method, bytes: $0.bytes, status: $0.status)
        })
    }

    /// Whether this checkpoint fails the attempt: the
    /// last checkpoint fails whatever stage it finds.
    static func shouldFail(
        stage: Stage, checkpoint: (at: Double, failIf: Stage),
        isLast: Bool
    ) -> Bool {
        isLast || stage == checkpoint.failIf
            || (checkpoint.failIf == .noBytesArrived && stage == .playerNeverAsked)
    }
}
