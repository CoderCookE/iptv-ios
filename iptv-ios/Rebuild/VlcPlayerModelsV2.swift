#if os(iOS)
// VlcPlayerModelsV2.swift
//
// The v2 VLC player models — Milestone 7 of the
// rebuild (docs/REBUILD.md B.5): ports of v1's
// VlcVodPlayerViewModel (film) and VlcLivePlayerViewModel
// (live) over v2 values, with the same seam changes as
// the AVPlayer models (see LivePlayerModelV2's header):
// play data arrives from PlaybackService with auth
// resolved at play time, no ModelContext reaches a
// model, and resume / recently-watched writes go back
// through the service.
//
// Everything A.7 validates about the VLC players is
// carried over unchanged: play() is called as a
// statement (MobileVLCKit 3.7's play() returns Void);
// the startup discipline is v1's shared VlcStartupPolicy
// (pre-play .stopped/.ended is a startup failure; a
// per-origin, generation-guarded 30s watchdog fails a
// stalled origin through the same path); EVERY player
// state change is a diagnostics step, media parse
// results are steps, and the record's proxy-log section
// stays current during the play; no addOption anywhere
// in the playing path. The B1 probe (VlcMediaProbe)
// runs once per origin once it is playing, advisory
// only: its verdict fills the sheet's "Native player
// handoff" line and a diagnostic step, and changes no
// playback behaviour. B2/B3 remain unbuilt (Eric's
// decision, Dec 9: deferred — to be tested last, after
// the milestones).
//
// Film resume parity: the position saves through
// PlaybackResumeV2's shared decisions at most every 5
// seconds while playing (v1's VLC cadence — its saves
// were the expensive main-context kind; the throttle
// is kept because the decision cadence is part of the
// parity contract), stop() and the ended state force
// the exact final save, and Resume seeks by media
// position fraction, as libvlc takes it.
//
// The TV app keeps v1's VlcLivePlayerViewModel (it is
// compiled for tvOS against TVVLCKit); these models
// are the iOS app's v2 layer only.

import Combine
import Foundation
import MobileVLCKit
import UIKit

// MARK: - Film player model

@MainActor
final class VlcFilmPlayerModelV2: NSObject, ObservableObject {
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    /// Plain-language status, e.g. "Playing from an alternate source (2 of 3)".
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    /// The per-play diagnostic record (v1's
    /// PlayDiagnostic shape, carried over).
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?

    /// The B1 bridge probe's verdict for the origin now
    /// playing (see NativePlayerBridge.swift) — advisory:
    /// it fills the sheet's "Native player handoff" line
    /// and a diagnostic step, and changes no playback
    /// behaviour.
    @Published private(set) var bridgeVerdict: BridgeVerdict?
    private var probeTask: Task<Void, Never>?
    private var probedOriginIndex: Int?
    private var currentPlayURL: URL?

    private var mediaPlayer: VLCMediaPlayer?
    private weak var drawableView: UIView?
    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    /// The play data the current / last attempt runs on.
    private(set) var lastPlayData: FilmPlayDataV2?
    private var lastResumeFrom: Double?
    private var lastPreferredSourceURL: String?
    private var resumeFrom: Double?
    private var didSeekToResume = false
    private var lastResumeSave = Date.distantPast
    /// Set when play() is called before the surface view
    /// exists; attachDrawable then starts the play.
    private var pendingPlay = false
    /// True once the current origin has reached .playing
    /// — the startup-failure decision's memory.
    private var hasPlayed = false
    /// Bumped on every tryOrigin / stop, so a startup
    /// watchdog armed for an earlier origin can never
    /// fire against a later one.
    private var playGeneration = 0
    private var startupTask: Task<Void, Never>?

    /// The store seam: resume writes out (play data
    /// arrives ready-made).
    private let service: PlaybackService

    init(service: PlaybackService) {
        self.service = service
    }

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    // MARK: Surface

    /// The view VLC renders into. Called by the
    /// surface's UIViewRepresentable when the view is
    /// created (the sheets reuse v1's VlcVideoSurface).
    func attachDrawable(_ view: UIView) {
        drawableView = view
        mediaPlayer?.drawable = view
        if pendingPlay {
            pendingPlay = false
            Task { await tryOrigin(at: originIndex) }
        }
    }

    // MARK: Playback

    /// Start playing a film's VLC-routed sources in try
    /// order (the tapped source first when one was
    /// named). The play data's sources are already
    /// filtered to switched-on / not VPN-locked by
    /// PlaybackService; this model keeps only the ones
    /// the routing table sends to VLC (the caller chose
    /// this player from PlaybackSessionV2's engine, so
    /// at least one exists on a real play).
    func play(
        data: FilmPlayDataV2,
        resumeFrom: Double?,
        preferredSourceURL: String? = nil
    ) async {
        stop()
        lastPlayData = data
        lastResumeFrom = resumeFrom
        lastPreferredSourceURL = preferredSourceURL
        self.resumeFrom = resumeFrom
        let vlcSources = data.sources.filter { $0.engine == .vlc }
        origins = PlaybackSessionV2.ordered(
            vlcSources, preferredSourceURL: preferredSourceURL
        ).map(\.streamOrigin)
        originIndex = 0
        triedOrigins = 0
        didSeekToResume = false
        errorMessage = nil
        statusMessage = nil
        guard !origins.isEmpty else {
            errorMessage = "None of this title's VLC sources can be tried — they are switched off or need a VPN."
            currentDiagnostic = PlayDiagnostic(
                channelName: data.title, sessionId: "", startedAt: Date())
            recordStep("Play refused — no VLC source to try", errorMessage ?? "")
            finishDiagnostic(errorChain: errorMessage ?? "")
            return
        }
        isLoading = true
        currentDiagnostic = PlayDiagnostic(
            channelName: data.title, sessionId: "", startedAt: Date())
        recordStep("Play started (VLC)", "\(origins.count) VLC source\(origins.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start")
            errorMessage = "The local proxy couldn't start, so the film can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        if drawableView == nil {
            pendingPlay = true
            return
        }
        await tryOrigin(at: 0)
    }

    /// Play again after a stop, with the last attempt's
    /// inputs (the sheet's Play again button).
    func replay() async {
        guard let data = lastPlayData else { return }
        await play(
            data: data, resumeFrom: lastResumeFrom,
            preferredSourceURL: lastPreferredSourceURL)
    }

    private func tryOrigin(at index: Int) async {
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
            finishDiagnostic(errorChain: "Local proxy isn't running")
            errorMessage = "The local proxy isn't running, so the film can't be relayed."
            return
        }
        currentPlayURL = url
        hasPlayed = false
        playGeneration += 1
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawableView
        let media = VLCMedia(url: url)
        media.delegate = self
        player.media = media
        mediaPlayer = player
        player.play()
        // MobileVLCKit's play() returns nothing — a play
        // libvlc silently refuses produces no state
        // change and no error, which is exactly what the
        // startup watchdog below exists to catch.
        recordStep("Player start requested", "play() called — waiting for the playing state")
        startStartupWatchdog(generation: playGeneration)
    }

    /// Fail the current origin if it hasn't reached
    /// .playing within the policy's timeout (see
    /// VlcStartupPolicy). Armed per origin; the
    /// generation check and stop()'s cancel keep it from
    /// ever firing against a later origin or a stopped
    /// player.
    private func startStartupWatchdog(generation: Int) {
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(VlcStartupPolicy.timeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
            guard self.isLoading, !self.hasPlayed, self.mediaPlayer != nil else { return }
            self.recordStep("Startup timed out",
                            "no playing state within \(Int(VlcStartupPolicy.timeoutSeconds))s — treating this source as failed")
            self.handleFailure()
        }
    }

    /// Stop playback and end the proxy session. Saves
    /// the final position first, so closing the player
    /// keeps the resume point — the same contract as
    /// the AVPlayer film player.
    func stop() {
        probeTask?.cancel()
        probeTask = nil
        probedOriginIndex = nil
        bridgeVerdict = nil
        currentPlayURL = nil
        playGeneration += 1
        startupTask?.cancel()
        startupTask = nil
        saveResume(force: true)
        mediaPlayer?.stop()
        mediaPlayer?.delegate = nil
        mediaPlayer = nil
        isPlaying = false
        isLoading = false
        pendingPlay = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    // MARK: Bridge probe (B1)

    /// Probe the playing origin's stream for the
    /// native-player handoff verdict, once per origin
    /// (a fall-through to a new origin re-probes: the
    /// verdict describes the stream actually playing).
    /// Advisory only — it never affects playback, and a
    /// failed probe simply records its cannotBridge
    /// reason.
    private func startBridgeProbeIfNeeded() {
        guard probedOriginIndex != originIndex, let url = currentPlayURL else { return }
        probedOriginIndex = originIndex
        bridgeVerdict = nil
        probeTask?.cancel()
        let probedIndex = originIndex
        probeTask = Task { [weak self] in
            let verdict = await VlcMediaProbe.probe(url: url)
            guard let self, !Task.isCancelled, self.originIndex == probedIndex else { return }
            self.bridgeVerdict = verdict
            self.recordStep("Native player handoff", verdict.line)
        }
    }

    // MARK: Resume

    /// Save the current position through the shared
    /// decision (PlaybackResumeV2), via the service.
    /// The periodic save runs at most every 5 seconds
    /// (v1's VLC cadence); stop() and the ended state
    /// force a final save, so the resume point a user
    /// actually leaves with is exact.
    private func saveResume(force: Bool = false) {
        guard let data = lastPlayData, let player = mediaPlayer, isPlaying
        else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastResumeSave) < 5 { return }
        let position = Double(player.time.intValue) / 1000
        let duration = Double(player.media?.length.intValue ?? 0) / 1000
        guard let write = PlaybackResumeV2.write(
            for: data, position: position, duration: duration) else { return }
        lastResumeSave = now
        let service = self.service
        Task { await write.perform(service) }
    }

    /// Seek once, to the saved position, when playback
    /// is under way (libvlc seeks by fraction of the
    /// media length). A position within 10 seconds of
    /// the end is treated as finished and starts from
    /// the beginning instead — PlaybackResumeV2 decides.
    private func seekToResumeIfNeeded() {
        guard !didSeekToResume, let player = mediaPlayer else { return }
        let duration = Double(player.media?.length.intValue ?? 0) / 1000
        guard let target = PlaybackResumeV2.seekTarget(
            savedPosition: resumeFrom, duration: duration) else { return }
        didSeekToResume = true
        player.position = Float(target / duration)
    }

    // MARK: Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current, not just at finish: a play stuck in
        // its loading state is copied while still in
        // progress, and an unfinished record used to
        // show an empty proxy log even when requests had
        // arrived — which reads as "the player never
        // asked", the one thing the log exists to settle.
        if let startedAt = currentDiagnostic?.startedAt {
            currentDiagnostic?.proxyLog = ProxyLog.shared.entries(since: startedAt)
        }
        diagnostic = currentDiagnostic
    }

    private func finishDiagnostic(errorChain: String) {
        guard var record = currentDiagnostic else { return }
        record.errorChain = errorChain
        record.proxyLog = ProxyLog.shared.entries(since: record.startedAt)
        currentDiagnostic = record
        diagnostic = record
    }

    private func handleFailure() {
        guard mediaPlayer != nil else { return }
        startupTask?.cancel()
        startupTask = nil
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        recordStep("Source \(originIndex + 1) failed (VLC)", failedHost)
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost, result: "failed: VLC player error"))
        mediaPlayer?.stop()
        mediaPlayer = nil
        if originIndex + 1 < origins.count {
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failedHost)) didn't play — trying the next one…"
            Task { await tryOrigin(at: originIndex + 1) }
            return
        }
        isLoading = false
        isPlaying = false
        finishDiagnostic(errorChain: "VLC player error")
        errorMessage = origins.count > 1
            ? "None of this title's \(origins.count) sources played in the VLC player. The Details below and the proxy log in Settings → Tools say what the hosts answered."
            : "This title couldn't play in the VLC player. The Details below and the proxy log in Settings → Tools say what the host answered."
    }
}

// MARK: - VLCMediaPlayerDelegate (film)

extension VlcFilmPlayerModelV2: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let state = (aNotification.object as? VLCMediaPlayer)?.state
        Task { @MainActor in
            guard let state else { return }
            let stateClass = VlcStartupPolicy.stateClass(of: state)
            // Every state change is a diagnostics step:
            // the "2 Guns" record had NO step after
            // "Trying source", which left "no event
            // fired" and "an unlogged event fired"
            // indistinguishable.
            self.recordStep("Player state", stateClass.rawValue)
            switch state {
            case .playing:
                self.hasPlayed = true
                self.startupTask?.cancel()
                self.startupTask = nil
                self.isLoading = false
                self.isPlaying = true
                self.recordStep("Player ready — playing (VLC)", "source \(self.originIndex + 1) of \(self.origins.count)")
                self.finishDiagnostic(errorChain: "")
                if self.originIndex > 0 {
                    self.statusMessage = "Playing from an alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                } else {
                    self.statusMessage = nil
                }
                self.seekToResumeIfNeeded()
                self.startBridgeProbeIfNeeded()
            case .ended:
                if VlcStartupPolicy.isStartupFailure(stateClass, hasPlayed: self.hasPlayed) {
                    // Ended before it ever played: a failed
                    // open, not a finished film.
                    self.handleFailure()
                    break
                }
                // Watched to the end: the resume save
                // below deletes the row (position within
                // 10 seconds of the end), as in the
                // AVPlayer player.
                self.saveResume(force: true)
                self.isPlaying = false
                self.isLoading = false
                self.statusMessage = "Finished."
            case .error:
                self.handleFailure()
            case .opening, .buffering:
                self.isLoading = true
            case .stopped:
                if VlcStartupPolicy.isStartupFailure(stateClass, hasPlayed: self.hasPlayed) {
                    self.handleFailure()
                }
            case .paused:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in
            self.saveResume()
            self.seekToResumeIfNeeded()
        }
    }
}

// MARK: - VLCMediaDelegate (film)

extension VlcFilmPlayerModelV2: VLCMediaDelegate {
    /// Parse results are diagnostics steps too, so a
    /// media libvlc parsed but would not open is
    /// distinguishable from one it never looked at.
    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        let parsed = aMedia.isParsed
        Task { @MainActor in
            self.recordStep("Media parsed", parsed
                ? "libvlc finished parsing the media"
                : "parsing finished — media not marked parsed")
        }
    }
}

// MARK: - Live player model

@MainActor
final class VlcLivePlayerModelV2: NSObject, ObservableObject {
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?

    /// The B1 bridge probe's verdict for the origin now
    /// playing — advisory, exactly as in the film model.
    @Published private(set) var bridgeVerdict: BridgeVerdict?
    private var probeTask: Task<Void, Never>?
    private var probedOriginIndex: Int?
    private var currentPlayURL: URL?

    private var mediaPlayer: VLCMediaPlayer?
    private weak var drawableView: UIView?
    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    /// The play data the current / last attempt runs on.
    private(set) var lastPlayData: ChannelPlayDataV2?
    private var pendingPlay = false
    /// True once the current origin has reached .playing
    /// — the startup-failure decision's memory.
    private var hasPlayed = false
    /// Bumped on every tryOrigin / stop (watchdog guard).
    private var playGeneration = 0
    private var startupTask: Task<Void, Never>?

    /// The store seam for the Recently Watched write.
    private let service: PlaybackService

    init(service: PlaybackService) {
        self.service = service
    }

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    /// The key of the channel this player is set to —
    /// the live AVPlayer model's currentKey contract, so
    /// the sheet can tell "reopened for the channel
    /// already playing" from a new channel.
    var currentKey: String { lastPlayData?.channelKey ?? "" }

    func attachDrawable(_ view: UIView) {
        drawableView = view
        mediaPlayer?.drawable = view
        if pendingPlay {
            pendingPlay = false
            Task { await tryOrigin(at: originIndex) }
        }
    }

    /// Start playing a channel's origins, in order — the
    /// same contract as the live AVPlayer model,
    /// including the VPN-only refusal (the backstop
    /// behind the disabled Play button in the channel
    /// details; the play data carries the flag, the VPN
    /// state is the caller's).
    func play(data: ChannelPlayDataV2, vpnDetected: Bool) async {
        stop()
        lastPlayData = data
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
        currentDiagnostic = PlayDiagnostic(
            channelName: data.channelName, sessionId: "", startedAt: Date())
        recordStep("Play started (VLC)", "\(origins.count) origin\(origins.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start")
            errorMessage = "The local proxy couldn't start, so the stream can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        if drawableView == nil {
            pendingPlay = true
            return
        }
        await tryOrigin(at: 0)
    }

    /// Retry from the first origin with a fresh proxy
    /// session, against the VPN state as it is now.
    func retry(vpnDetected: Bool) async {
        guard let data = lastPlayData, !data.origins.isEmpty else { return }
        await play(data: data, vpnDetected: vpnDetected)
    }

    /// Stop playback and end the proxy session.
    func stop() {
        probeTask?.cancel()
        probeTask = nil
        probedOriginIndex = nil
        bridgeVerdict = nil
        currentPlayURL = nil
        playGeneration += 1
        startupTask?.cancel()
        startupTask = nil
        mediaPlayer?.stop()
        mediaPlayer?.delegate = nil
        mediaPlayer = nil
        isPlaying = false
        isLoading = false
        pendingPlay = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    private func tryOrigin(at index: Int) async {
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
            finishDiagnostic(errorChain: "Local proxy isn't running")
            errorMessage = "The local proxy isn't running, so the stream can't be relayed."
            return
        }
        currentPlayURL = url
        hasPlayed = false
        playGeneration += 1
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawableView
        let media = VLCMedia(url: url)
        media.delegate = self
        player.media = media
        mediaPlayer = player
        player.play()
        recordStep("Player start requested", "play() called — waiting for the playing state")
        startStartupWatchdog(generation: playGeneration)
    }

    /// The film model's watchdog, mirrored (see
    /// VlcStartupPolicy): fail the origin if it hasn't
    /// reached .playing within the timeout.
    private func startStartupWatchdog(generation: Int) {
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(VlcStartupPolicy.timeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
            guard self.isLoading, !self.hasPlayed, self.mediaPlayer != nil else { return }
            self.recordStep("Startup timed out",
                            "no playing state within \(Int(VlcStartupPolicy.timeoutSeconds))s — treating this origin as failed")
            self.handleFailure()
        }
    }

    /// Probe the playing origin's stream for the
    /// native-player handoff verdict, once per origin —
    /// the film model's contract, mirrored.
    private func startBridgeProbeIfNeeded() {
        guard probedOriginIndex != originIndex, let url = currentPlayURL else { return }
        probedOriginIndex = originIndex
        bridgeVerdict = nil
        probeTask?.cancel()
        let probedIndex = originIndex
        probeTask = Task { [weak self] in
            let verdict = await VlcMediaProbe.probe(url: url)
            guard let self, !Task.isCancelled, self.originIndex == probedIndex else { return }
            self.bridgeVerdict = verdict
            self.recordStep("Native player handoff", verdict.line)
        }
    }

    /// The same Recently Watched row the AVPlayer live
    /// model writes when a channel starts playing,
    /// through the service.
    private func recordRecentlyWatched() {
        guard let data = lastPlayData, !data.channelKey.isEmpty else { return }
        let service = self.service
        Task {
            _ = await service.recordRecentlyWatched(
                key: data.channelKey, name: data.channelName)
        }
    }

    // MARK: Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current during the play (see the film model).
        if let startedAt = currentDiagnostic?.startedAt {
            currentDiagnostic?.proxyLog = ProxyLog.shared.entries(since: startedAt)
        }
        diagnostic = currentDiagnostic
    }

    private func finishDiagnostic(errorChain: String) {
        guard var record = currentDiagnostic else { return }
        record.errorChain = errorChain
        record.proxyLog = ProxyLog.shared.entries(since: record.startedAt)
        currentDiagnostic = record
        diagnostic = record
    }

    private func handleFailure() {
        guard mediaPlayer != nil else { return }
        startupTask?.cancel()
        startupTask = nil
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        recordStep("Origin \(originIndex + 1) failed (VLC)", failedHost)
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost, result: "failed: VLC player error"))
        mediaPlayer?.stop()
        mediaPlayer = nil
        if originIndex + 1 < origins.count {
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failedHost)) didn't play — trying the next one…"
            Task { await tryOrigin(at: originIndex + 1) }
            return
        }
        isLoading = false
        isPlaying = false
        finishDiagnostic(errorChain: "VLC player error")
        errorMessage = origins.count > 1
            ? "None of this channel's \(origins.count) sources played in the VLC player. The Details below and the proxy log in Settings → Tools say what the hosts answered."
            : "This channel couldn't play in the VLC player. The Details below and the proxy log in Settings → Tools say what the host answered."
    }
}

// MARK: - VLCMediaPlayerDelegate (live)

extension VlcLivePlayerModelV2: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let state = (aNotification.object as? VLCMediaPlayer)?.state
        Task { @MainActor in
            guard let state else { return }
            let stateClass = VlcStartupPolicy.stateClass(of: state)
            // Every state change is a diagnostics step,
            // as in the film model.
            self.recordStep("Player state", stateClass.rawValue)
            switch state {
            case .playing:
                self.hasPlayed = true
                self.startupTask?.cancel()
                self.startupTask = nil
                self.isLoading = false
                self.isPlaying = true
                self.recordStep("Player ready — playing (VLC)", "origin \(self.originIndex + 1) of \(self.origins.count)")
                self.finishDiagnostic(errorChain: "")
                if self.originIndex > 0 {
                    self.statusMessage = "Playing via alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                } else {
                    self.statusMessage = nil
                }
                self.recordRecentlyWatched()
                self.startBridgeProbeIfNeeded()
            case .error:
                self.handleFailure()
            case .opening, .buffering:
                self.isLoading = true
            case .stopped, .ended:
                if VlcStartupPolicy.isStartupFailure(stateClass, hasPlayed: self.hasPlayed) {
                    self.handleFailure()
                }
            case .paused:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {}
}

// MARK: - VLCMediaDelegate (live)

extension VlcLivePlayerModelV2: VLCMediaDelegate {
    /// Parse results are diagnostics steps too (see
    /// the film model's conformance).
    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        let parsed = aMedia.isParsed
        Task { @MainActor in
            self.recordStep("Media parsed", parsed
                ? "libvlc finished parsing the media"
                : "parsing finished — media not marked parsed")
        }
    }
}
#endif // os(iOS)
