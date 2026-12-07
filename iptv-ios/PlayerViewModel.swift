// PlayerViewModel.swift
//
// Native playback — Checkpoint 3.
//
// AVPlayer plays only proxy URLs: the player never talks to a stream
// origin directly, so header-gated channels work and requests come
// from the user's own device/IP. When the player rejects a stream,
// the next origin is tried automatically and the UI says so plainly
// instead of stopping on the first failure.
//
// AirPlay: allowsExternalPlayback is on, so the player's own controls
// offer AirPlay, and PlayerView adds an explicit route picker.
//
// Reliability fix (every channel failing with "resource
// unavailable"): a failure is only acted on if it belongs to the
// current play attempt and the current item. Before this, a late
// failure from a superseded item — delivered through the status
// publisher's MainActor hop, or a second FailedToPlayToEndTime
// notification for the same failure — re-entered tryOrigin and
// ended the new attempt's proxy session out from under the new
// player, so the next request 410'd and read as "resource
// unavailable". Each attempt now has an id, and abandoning an
// attempt invalidates it.

import AVFoundation
import Combine
import SwiftData
import Foundation

@MainActor
final class PlayerViewModel: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    /// Plain-language status, e.g. "Playing via alternate source (2 of 3)".
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    /// The diagnostic record for the current / last play attempt —
    /// channel, session, steps, origins tried, error chain, failing
    /// URL, and the proxy log for the attempt. Shown in PlayerView
    /// under Details, with a Copy diagnostics button.
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?
    private var currentPlayURL: URL?
    /// Whether this channel's playlist is VPN-only, passed in by
    /// PlayerView. Stored so Retry re-checks it: a VPN that is
    /// still off reports the plain VPN message instead of starting
    /// a proxy session that would fail.
    private var vpnOnly = false
    /// Opt-in resume (imported YouTube / Vimeo videos only — see
    /// play's resume parameters). Nil for live channels, which
    /// never get a resume row. Stored so Retry resumes too.
    private var resumeKey: String?
    private var resumeItemJSON: String?
    private var resumeDurationSec: Double = 0
    private var resumeFrom: Double?
    private var didSeekToResume = false
    private var timeObserver: Any?

    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    private var channelKey = ""
    private var channelName = ""
    private var cancellables: Set<AnyCancellable> = []
    private var failureObserver: NSObjectProtocol?
    private var modelContext: ModelContext?
    /// Monotonic id of the current play attempt. Bumped whenever an
    /// attempt is abandoned (stop, retry, fall-through), so a late
    /// failure from a superseded item is ignored, not acted on.
    private var attemptId = 0

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    /// Title and key of the session the mini-player shows, if
    /// any. Set only once playback actually starts (after the
    /// VPN / no-origin guards), cleared by stop() — a failed
    /// play never leaves a title behind for the bar to show, and
    /// reopening the full player sheet for the same item can tell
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

    /// Start playing a channel's origins, in order. The first origin
    /// that the player accepts wins; failures fall through.
    /// A VPN-only channel with no VPN detected is refused here with
    /// a plain message — this is the backstop behind the disabled
    /// Play button in the channel details, so no path into the
    /// player can fail silently.
    /// Resume is opt-in, for imported videos only (see
    /// ImportedVideoPlayerView): pass the video's key as
    /// `resumeKey` and the position is saved about once a second
    /// as a VodResume row — the same row shape, cadence, and
    /// within-10-seconds-of-the-end deletion as library films
    /// (VodPlayerViewModel) — and playback seeks to `resumeFrom`
    /// when ready. Live channels pass nothing and never get a row.
    func play(channelName: String, channelKey: String, origins: [StreamOrigin],
              context: ModelContext, vpnOnly: Bool = false,
              resumeKey: String? = nil, resumeFrom: Double? = nil,
              resumeItemJSON: String? = nil, resumeDurationSec: Double = 0) async {
        stop()
        self.channelName = channelName
        self.channelKey = channelKey
        self.origins = origins
        self.modelContext = context
        self.vpnOnly = vpnOnly
        self.resumeKey = resumeKey
        self.resumeFrom = resumeFrom
        self.resumeItemJSON = resumeItemJSON
        self.resumeDurationSec = resumeDurationSec
        didSeekToResume = false
        originIndex = 0
        triedOrigins = 0
        errorMessage = nil
        statusMessage = nil
        if vpnOnly, !VpnMonitor.shared.isVpnDetected {
            errorMessage = VpnMonitor.vpnRestrictedMessage
            return
        }
        guard !origins.isEmpty else {
            errorMessage = "This channel has no stream address saved."
            return
        }
        isLoading = true
        // Start a fresh diagnostic record for this attempt.
        currentDiagnostic = PlayDiagnostic(channelName: channelName, sessionId: "",
                                           startedAt: Date())
        recordStep("Play started", "\(origins.count) origin\(origins.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start", failingURL: "")
            errorMessage = "The local proxy couldn't start, so the stream can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        // The attempt is really starting: this is the session
        // the mini-player shows until stop(). (Set here, not
        // earlier, so a proxy that fails to start leaves no
        // title behind — reopening the sheet must retry, not
        // take the failed attempt for a live one.)
        currentTitle = channelName
        currentKey = channelKey
        await tryOrigin(at: 0, attempt: attemptId)
    }

    /// Retry from the first origin with a fresh proxy session.
    /// This is what the Retry button in PlayerView calls.
    func retry() async {
        guard !channelName.isEmpty, !origins.isEmpty, let context = modelContext else { return }
        await play(channelName: channelName, channelKey: channelKey,
                   origins: origins, context: context, vpnOnly: vpnOnly,
                   resumeKey: resumeKey, resumeFrom: resumeFrom,
                   resumeItemJSON: resumeItemJSON, resumeDurationSec: resumeDurationSec)
    }

    private func tryOrigin(at index: Int, attempt: Int) async {
        // A fall-through scheduled before a retry/stop must not run:
        // only the current attempt may start a player.
        guard attempt == attemptId else { return }
        originIndex = index
        triedOrigins = index + 1
        errorMessage = nil
        if index > 0 {
            statusMessage = "Source \(index + 1) of \(origins.count) didn't play — trying the next one…"
        }
        guard let origin = origins[safe: index]
        else {
            isLoading = false
            errorMessage = "No more sources to try for this channel."
            return
        }
        let proxy = LocalProxyServer.shared
        if let sessionId {
            proxy.endSession(sessionId)
        }
        let session = proxy.createSession(origins: Array(origins[index...]))
        sessionId = session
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
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        self.player = player
        observe(item: item, player: player, origin: origin)
        player.play()
    }

    private func observe(item: AVPlayerItem, player: AVPlayer, origin: StreamOrigin) {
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
                        self.isLoading = false
                        self.isPlaying = true
                        self.recordStep("Player ready — playing", "origin \(self.originIndex + 1) of \(self.origins.count)")
                        self.finishDiagnostic(errorChain: "", failingURL: "")
                        if self.originIndex > 0 {
                            self.statusMessage = "Playing via alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                        } else {
                            self.statusMessage = nil
                        }
                        self.recordRecentlyWatched()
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
                self.handleFailure(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error ?? item.error,
                                   attempt: attempt, item: item)
            }
        }
    }

    /// A stream failed: try the next origin, or say so plainly when
    /// there isn't one. A failure that arrives after playback started
    /// (mid-stream) is treated the same way.
    ///
    /// Guard: only the current attempt's current item may fail the
    /// play. A late failure from a superseded item is ignored —
    /// acting on it used to end the new attempt's proxy session.
    private func handleFailure(_ error: Error?, attempt: Int, item: AVPlayerItem?) {
        guard attempt == attemptId, player?.currentItem === item, player != nil else { return }
        // Invalidate this attempt first, so a second notification
        // for the same failure can't re-enter tryOrigin.
        attemptId += 1
        let (chain, failingURL) = errorChainText(error)
        let failedHost = origins[safe: originIndex]?.host ?? "(unknown host)"
        recordStep("Origin \(originIndex + 1) failed", "\(failedHost) — \(chain.isEmpty ? (error?.localizedDescription ?? "no error") : chain)")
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
        isLoading = false
        isPlaying = false
        statusMessage = nil
        finishDiagnostic(errorChain: chain, failingURL: failingURL)
        var detail = describeFailure(error, failedHost: failedHost)
        // Surface a 414 plainly: the proxy log for this attempt
        // shows the origin answering 414 URI Too Long for the
        // variant/audio playlist (Pluto's stitcher URLs are ~2,415
        // characters), but the player only ever reports -1008 →
        // -16848, so without this the 414 is invisible in the
        // error line itself. The proxy retries a 414 once without
        // query parameters; this line means that retry failed too
        // (or the URL had no query to strip).
        if (currentDiagnostic?.proxyLog ?? []).contains(where: { $0.status == 414 }) {
            detail += " The stream host answered 414 URI Too Long for the variant/audio playlist — its address was too long for the host to accept."
        }
        if origins.count > 1 {
            errorMessage = "None of this channel's \(origins.count) sources played. Last error: \(detail)"
        } else {
            errorMessage = "This channel couldn't play. \(detail)"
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
    /// Note the second domain: AVPlayer surfaces the OSStatus here
    /// as NSOSStatusErrorDomain, not CoreMediaErrorDomain — an
    /// earlier build matched only CoreMediaErrorDomain, so the
    /// -16848 branch in describeFailure below never fired and every
    /// 502 read as the generic -1008 message instead.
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

    /// Plain-language failure, with the cause distinguished:
    /// the local proxy couldn't be reached, the proxy's session had
    /// ended, the origin timed out, or the stream couldn't be
    /// decoded. The underlying error codes are appended so a repeat
    /// can be diagnosed instead of guessed at. `failedHost` is the
    /// host of the origin that just failed, so the message names it
    /// instead of saying only "the stream host".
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
            // -16848 is a server error: HTTP 502 Bad Gateway
            // (Bitmovin's iOS system-error table). In this app that
            // means the local proxy answered 502 for the playlist or
            // a segment — the stream host didn't give it something
            // playable — and AVPlayer surfaces that as -1008 chained
            // to -16848. It is a proxy/upstream failure, not a decode
            // failure and not a session failure: the proxy log in
            // Settings → Tools shows which host answered what — and
            // since this fix, the proxy also logs the 502 decision
            // itself (which step, which host, why).
            // The domain matters: the chain Eric sees is
            // NSOSStatusErrorDomain -16848, and matching only
            // CoreMediaErrorDomain left this branch dead.
            let hostText = failedHost.map { " for \($0)" } ?? ""
            return "The local proxy answered with a server error (HTTP 502)\(hostText) — the stream host didn't give it a playable playlist or segment. Check the proxy log in Settings → Tools for what the host answered.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorResourceUnavailable }) {
            // -1008 means the player couldn't load the resource
            // through the proxy — it does NOT by itself mean the
            // play session had ended. An earlier build said that,
            // but the session was fine: the proxy was answering
            // AVPlayer's Range probe with a truncated 206, and the
            // player rejected the resource. Keep this generic so
            // the message never again blames the session for a
            // load failure it didn't cause.
            return "The player couldn't load this stream through the local proxy — the playlist or its first segments couldn't be read. Retry starts a fresh session.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorCannotConnectToHost }) {
            return "The player couldn't connect to the local proxy on this device. Retry starts a fresh session.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorTimedOut }) {
            return "The stream host took too long to answer.\(suffix)"
        }
        let detail = error?.localizedDescription ?? "The player rejected the stream."
        return "\(detail)\(suffix)"
    }

    /// Stop playback and end the proxy session. Called when the
    /// player closes and from the in-player Stop button. Saves the
    /// final position first, so closing the player keeps the
    /// resume point (imported videos only — see saveResume).
    func stop() {
        // Abandon the attempt: any failure still in flight for it
        // must be ignored, not acted on.
        attemptId += 1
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
    /// here only corrects the icon — the second tap pauses for
    /// real. The sheet's controls remain the source of truth
    /// while the sheet is open.)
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

    // MARK: - Resume (imported videos only)

    /// Seek once, to the saved position, when playback is ready.
    /// A position within 10 seconds of the end is treated as
    /// finished and starts from the beginning instead. No-op
    /// unless a resume was passed to play (live channels).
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
        guard resumeKey != nil, let player, timeObserver == nil else { return }
        let interval = CMTime(seconds: 1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.saveResume() }
        }
    }

    /// Save the current position as a VodResume row — the same
    /// row shape library films use, keyed by the video's key, so
    /// Continue Watching renders it the same way. A position
    /// within 10 seconds of the end deletes the row: the video is
    /// finished. Nothing is saved before playback has really
    /// started, and no stream URL is stored — only the video's
    /// key, title, and position (the item JSON is display data).
    private func saveResume() {
        guard let context = modelContext, let resumeKey, let player,
              let item = player.currentItem, isPlaying
        else { return }
        let position = player.currentTime().seconds
        let duration = item.duration.seconds
        guard position.isFinite, position > 5 else { return }
        if duration.isFinite, duration > 0, position >= duration - 10 {
            if let existing = try? context.fetch(FetchDescriptor<VodResume>(
                predicate: #Predicate { $0.key == resumeKey }
            )).first {
                context.delete(existing)
                try? context.save()
            }
            return
        }
        let durationSeconds = duration.isFinite && duration > 0 ? duration : resumeDurationSec
        if let existing = try? context.fetch(FetchDescriptor<VodResume>(
            predicate: #Predicate { $0.key == resumeKey }
        )).first {
            existing.positionSeconds = position
            existing.durationSeconds = durationSeconds
            existing.itemJSON = resumeItemJSON ?? ""
            existing.updatedAt = Date()
        } else {
            context.insert(VodResume(
                key: resumeKey,
                positionSeconds: position,
                durationSeconds: durationSeconds,
                itemJSON: resumeItemJSON ?? ""
            ))
        }
        try? context.save()
    }

    // MARK: - Recently watched

    private func recordRecentlyWatched() {
        guard let context = modelContext, !channelKey.isEmpty else { return }
        if let existing = try? context.fetch(FetchDescriptor<RecentlyWatched>(
            predicate: #Predicate { $0.key == channelKey }
        )).first {
            existing.watchedAt = Date()
            existing.name = channelName
        } else {
            context.insert(RecentlyWatched(key: channelKey, name: channelName))
        }
        try? context.save()
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
