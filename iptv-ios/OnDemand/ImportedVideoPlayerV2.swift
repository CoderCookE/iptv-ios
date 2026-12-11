// ImportedVideoPlayerV2.swift
//
// Milestone 9 (M9e) of the rebuild (docs/REBUILD.md
// B.7): playback for an imported YouTube / Vimeo
// video, on the v2 playback rules (B.5):
//
//   - Resolve a direct stream fresh at play time
//     (ImportedStreamResolverV2 — the URL is never
//     stored; every Play and every Retry re-resolves).
//   - Route by the stream's mimeType codecs
//     (ImportedPlaybackRoutingV2): AVPlayer first;
//     VLC when a resolved stream exists but is
//     AVPlayer-incompatible; the privacy-enhanced
//     embed ONLY when resolution itself failed, and
//     only for YouTube (Vimeo has no embed fallback —
//     its resolve failure is shown plainly).
//   - Playback goes through the local proxy, like
//     every other v2 play: a one-origin proxy session,
//     a per-play PlayDiagnostic with every state
//     change a step, and resume on ResumePositionV2
//     under the video's yt|… / vimeo|… key — the same
//     rows Continue Watching reads, saved on the 5s
//     cadence with a force-save on stop, and deleted
//     within 10s of the end (PlaybackResumeV2's rules,
//     shared with the film models).
//   - No mini-player: v1's imported player had none,
//     and the imported sheet is not part of
//     PlaybackCenterV2's sessions. Close stops.
//
// The embed is v1's YouTubeEmbedView, ported: the
// Duck Player form (youtube-nocookie), a wrapper page
// with the app's bundle-id origin (the Error 153
// fix), IFrame-API error reporting with plain-
// language meanings, and a best-effort `start`
// position that the UI labels as best-effort.

#if os(iOS)
import AVKit
import Combine
import Foundation
import MobileVLCKit
import SwiftUI
import UIKit
import WebKit

// MARK: - The embed (YouTube only, last resort)

/// A YouTube privacy-enhanced embed for one video id.
/// Autoplays inline; the video id is validated to
/// YouTube's own alphabet ([A-Za-z0-9_-]) before it is
/// ever put in a URL.
///
/// `startAt` is a best-effort resume position, in
/// seconds: it is passed to the embed as its
/// documented `start` parameter, so the embed is asked
/// to begin there — but YouTube may still start from
/// the beginning, and position is NOT saved while the
/// embed is playing (there is no time source the app
/// polls). The caller says that plainly instead of
/// pretending the embed resumes exactly; the native
/// players are the ones that resume and save position.
struct YouTubeEmbedViewV2: View {
    let videoId: String
    var startAt: Double? = nil

    @State private var playerError: Int?

    var body: some View {
        if !Self.isValidVideoId(videoId) {
            ContentUnavailableView {
                Label("Can't play this video", systemImage: "exclamationmark.triangle")
            } description: {
                Text("This video has no valid YouTube video id saved.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        } else if let code = playerError {
            // The embed player itself reported a failure
            // (via the IFrame Player API onError). Say so
            // plainly instead of leaving YouTube's bare
            // error screen on display.
            VStack(spacing: 12) {
                Label("This video can't play in the embed.", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                    .foregroundStyle(.red)
                Text(Self.plainError(for: code))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    if let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Open in YouTube app", systemImage: "arrow.up.forward.app")
                }
                .font(.subheadline)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        } else {
            EmbedWebViewV2(videoId: videoId, startAt: startAt) { code in
                playerError = code
            }
            .background(Color.black)
        }
    }

    static func isValidVideoId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 20
            && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Plain-language meaning of a YouTube IFrame
    /// Player API onError code, per YouTube's IFrame
    /// Player API reference.
    static func plainError(for code: Int) -> String {
        switch code {
        case 153:
            return "YouTube couldn't verify this app as the embedder (Error 153) — it still didn't accept the app's origin for this video. Try opening it in the YouTube app instead."
        case 101, 150:
            return "The video's owner doesn't allow it to be played in an embedded player (Error \(code)). Try opening it in the YouTube app instead."
        case 100:
            return "YouTube couldn't find this video, or it's private (Error 100)."
        case 2:
            return "YouTube rejected this video id (Error 2)."
        case 5:
            return "The YouTube HTML5 player couldn't play this video (Error 5)."
        default:
            return "The YouTube player reported an error (Error \(code)). Try opening it in the YouTube app instead."
        }
    }

    /// The embedder origin YouTube uses to identify
    /// this app: https://<bundle id>. Derived from the
    /// app's own bundle identifier at runtime, so it
    /// stays correct if the bundle id ever changes;
    /// falls back to the known id.
    static var embedOrigin: String {
        let bundleId = Bundle.main.bundleIdentifier ?? "codercooke.iptv-ios"
        return "https://\(bundleId)"
    }
}

/// WKWebView wrapper that loads a small wrapper HTML
/// page — not the embed URL directly — so the YouTube
/// iframe is created from a page with a real origin.
/// That origin is sent as the HTTP Referer of the
/// iframe request, which is what YouTube requires
/// (Error 153 is the refusal when it is missing). The
/// wrapper uses the IFrame Player API and reports
/// player errors back via a script message handler.
/// No cookie or sign-in handling of any kind.
private struct EmbedWebViewV2: UIViewRepresentable {
    let videoId: String
    let startAt: Double?
    let onPlayerError: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPlayerError: onPlayerError)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var loadedVideoId: String?
        var loadedStartAt: Double?
        let onPlayerError: (Int) -> Void

        init(onPlayerError: @escaping (Int) -> Void) {
            self.onPlayerError = onPlayerError
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "ytPlayerError",
                  let code = message.body as? Int else { return }
            onPlayerError(code)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            // A navigation failure (e.g. no network) is
            // not a player error code; leave the
            // WebView's own state alone — the caller
            // still shows Retry / Open in YouTube app.
            // Do not invent a player error code.
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        // Autoplay inside the embed: no tap-to-play gate.
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(context.coordinator, name: "ytPlayerError")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.loadHTMLString(wrapperHTML, baseURL: URL(string: YouTubeEmbedViewV2.embedOrigin))
        context.coordinator.loadedVideoId = videoId
        context.coordinator.loadedStartAt = startAt
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Load once; SwiftUI re-renders must not restart
        // the video. A different video, or a different
        // requested start position, does reload — Play
        // again after Stop resumes from the newer saved
        // position.
        if context.coordinator.loadedVideoId != videoId
            || context.coordinator.loadedStartAt != startAt {
            webView.loadHTMLString(wrapperHTML, baseURL: URL(string: YouTubeEmbedViewV2.embedOrigin))
            context.coordinator.loadedVideoId = videoId
            context.coordinator.loadedStartAt = startAt
        }
    }

    /// Wrapper page: a full-viewport iframe for the
    /// privacy-enhanced embed, created from a page
    /// whose origin is this app's bundle id. The
    /// iframe's `origin` parameter matches that base
    /// URL, the player `host` stays the nocookie
    /// domain, and the IFrame Player API reports errors
    /// back to the app. `startAt` (when past 5 seconds)
    /// becomes the embed's `start` player parameter,
    /// asking it to begin at the saved position —
    /// best-effort only, per YouTubeEmbedViewV2's note
    /// above.
    private var wrapperHTML: String {
        let origin = YouTubeEmbedViewV2.embedOrigin
        let startParam = (startAt ?? 0) > 5 ? ", start: \(Int(startAt ?? 0))" : ""
        return """
        <!DOCTYPE html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>html,body{margin:0;padding:0;background:#000;height:100%;overflow:hidden}
        #player{position:absolute;top:0;left:0;width:100%;height:100%}</style></head>
        <body><div id="player"></div>
        <script src="https://www.youtube.com/iframe_api"></script>
        <script>
        var player;
        function onYouTubeIframeAPIReady() {
          player = new YT.Player('player', {
            host: 'https://www.youtube-nocookie.com',
            videoId: '\(videoId)',
            playerVars: { autoplay: 1, rel: 0, playsinline: 1, modestbranding: 1, origin: '\(origin)'\(startParam) },
            events: {
              onReady: function(e) { e.target.playVideo(); },
              onError: function(e) {
                window.webkit.messageHandlers.ytPlayerError.postMessage(e.data);
              }
            }
          });
        }
        </script></body></html>
        """
    }
}

// MARK: - The player model

/// One imported video's playback: resolve → route →
/// play through the proxy, with the diagnostic record
/// and resume discipline the other v2 models keep
/// (see the file header). Single-origin: there is no
/// fall-through list — the fall-through IS the chain
/// (AVPlayer → VLC → embed), decided once from the
/// resolved stream.
///
/// `NSObject` first, exactly as M7's VLC models
/// (`VlcFilmPlayerModelV2` / `VlcLivePlayerModelV2`):
/// this model IS the VLC player/media delegate (the
/// extensions at the bottom of the file), and those
/// protocols are `NSObjectProtocol`-bound — a plain
/// `ObservableObject` class cannot conform to them
/// (Eric's red build, Dec 10, 2026: "Cannot declare
/// conformance to 'NSObjectProtocol' in Swift"). The
/// init needs no explicit `super.init()` for the same
/// reason the M7 models' don't: every stored property
/// is set and `NSObject`'s designated init takes no
/// arguments. No `deinit` exists to reconcile.
@MainActor
final class ImportedPlayerModelV2: NSObject, ObservableObject {
    @Published private(set) var avPlayer: AVPlayer?
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var diagnostic: PlayDiagnostic?
    /// True when the YouTube embed fallback is showing
    /// instead of a native player. Only ever set for
    /// YouTube, only after resolution itself failed —
    /// never for Vimeo, never for a stream that
    /// resolved but wouldn't play (that is an honest
    /// error with a Retry).
    @Published private(set) var useEmbed = false
    /// Why the embed is showing: the resolve failure's
    /// own wording, stated plainly in the sheet.
    @Published private(set) var embedReason: String?
    /// The engine the resolved stream routed to.
    @Published private(set) var engine: ImportedPlaybackEngineV2?
    /// The saved position this play started from, if
    /// any — the embed's best-effort start parameter,
    /// and the native players' seek target.
    @Published private(set) var resumeFrom: Double?

    private var currentDiagnostic: PlayDiagnostic?
    private var currentPlayURL: URL?
    private var video: ImportedVideoValueV2?
    private var sessionId: String?
    /// Monotonic attempt id (the other models' rule):
    /// bumped whenever an attempt is abandoned or a
    /// failure is acted on, so a late notification from
    /// a superseded attempt can't re-enter.
    private var attemptId = 0
    private var cancellables: Set<AnyCancellable> = []
    private var failureObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var resumeWriteInFlight = false
    private var lastResumeSave = Date.distantPast
    private var didSeekToResume = false

    private var vlcPlayer: VLCMediaPlayer?
    private weak var drawableView: UIView?
    private var vlcWatchdog: Task<Void, Never>?
    private var vlcGeneration = 0
    private var vlcHasPlayed = false
    private var stateCoalescer = PlayerStateCoalescerV2()
    private var didSeekVlcResume = false

    /// The startup watchdog's budget for VLC (the film
    /// model's VlcStartupPolicy value): a play() libvlc
    /// silently refuses produces no state change, which
    /// only a watchdog catches.
    private static let vlcStartupTimeoutSeconds = 30.0

    /// The store seam: resume reads and writes only.
    private let service: PlaybackService

    init(service: PlaybackService) {
        self.service = service
    }

    /// A VLC state's name for the diagnostic record.
    private static func vlcStateName(_ state: VLCMediaPlayerState) -> String {
        switch state {
        case .opening: return "opening"
        case .buffering: return "buffering"
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopped: return "stopped"
        case .ended: return "ended"
        case .error: return "error"
        @unknown default: return "unknown"
        }
    }

    /// True while the VLC engine is the live one (the
    /// sheet renders its surface instead of VideoPlayer).
    var isVlcActive: Bool { engine == .vlc && vlcPlayer != nil }

    /// The view VLC renders into. Called by the
    /// surface's onMake when the view is created (the
    /// sheets reuse v1's VlcVideoSurface, as the film
    /// sheets do).
    func attachDrawable(_ view: UIView) {
        drawableView = view
        vlcPlayer?.drawable = view
    }

    // MARK: Play

    /// Resolve a fresh direct stream, then play it
    /// through the local proxy. For YouTube, a resolve
    /// failure falls back to the privacy-enhanced
    /// embed instead of stopping — the native chain is
    /// always tried first, and Retry re-resolves first
    /// too. Vimeo has no embed fallback: a resolve
    /// failure there is shown plainly.
    func play(video: ImportedVideoValueV2) async {
        stop()
        self.video = video
        attemptId += 1
        let attempt = attemptId
        useEmbed = false
        embedReason = nil
        errorMessage = nil
        statusMessage = nil
        engine = nil
        didSeekToResume = false
        didSeekVlcResume = false
        vlcHasPlayed = false
        isLoading = true
        currentDiagnostic = PlayDiagnostic(
            channelName: video.title, sessionId: "", startedAt: Date())
        recordStep("Play started", "\(video.platform.label) — resolving a fresh stream")
        let resume = await service.resumePosition(forKey: video.key)
        guard attempt == attemptId else { return }
        resumeFrom = resume.positionSeconds
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start", failingURL: "")
            errorMessage = "The local proxy couldn't start, so the video can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        do {
            let resolved = try await ImportedStreamResolverV2.resolve(video: video)
            guard attempt == attemptId else { return }
            recordStep(
                "Resolved direct stream",
                "\(resolved.url.host ?? "") — \(resolved.mimeType.isEmpty ? "no mimeType declared" : resolved.mimeType)")
            let routed = ImportedPlaybackRoutingV2.engine(forMimeType: resolved.mimeType)
            engine = routed
            recordStep(
                "Routed to \(routed == .avPlayer ? "AVPlayer" : "VLC")",
                routed == .avPlayer
                    ? "the stream's codecs are AVPlayer-compatible"
                    : "the stream resolved but its codecs are not AVPlayer-compatible")
            switch routed {
            case .avPlayer:
                startAVPlayer(url: resolved.url, attempt: attempt)
            case .vlc:
                startVLC(url: resolved.url, attempt: attempt)
            }
        } catch {
            guard attempt == attemptId else { return }
            isLoading = false
            let message = error.localizedDescription
            recordStep("Resolve failed", message)
            finishDiagnostic(errorChain: message, failingURL: video.watchURL)
            if video.platform == .youtube {
                // B.5's last resort: the embed, only
                // when resolution itself failed.
                useEmbed = true
                embedReason = message
                if let watchURL = URL(string: video.watchURL) {
                    ProxyLog.shared.appendUpstream(
                        method: "PLAY", url: watchURL, status: nil, bytes: 0,
                        note: "YouTube embed fallback — native resolve failed: \(message)")
                }
            } else {
                errorMessage = message
            }
        }
    }

    /// Play again after a stop or a failure, with the
    /// same video (the sheet's Play again / Retry).
    /// Re-resolves fresh — the same stream link is
    /// never retried.
    func replay() async {
        guard let video else { return }
        await play(video: video)
    }

    // MARK: AVPlayer engine

    private func startAVPlayer(url: URL, attempt: Int) {
        let proxy = LocalProxyServer.shared
        if let sessionId { proxy.endSession(sessionId) }
        let session = proxy.createSession(origins: [StreamOrigin(url: url.absoluteString)])
        sessionId = session
        currentDiagnostic?.sessionId = session
        recordStep("Trying the resolved stream", "\(url.host ?? "") — proxy session \(String(session.prefix(8)))")
        guard let playURL = proxy.playURL(sessionId: session) else {
            isLoading = false
            recordStep("Local proxy has no URL", "")
            finishDiagnostic(errorChain: "Local proxy isn't running", failingURL: "")
            errorMessage = "The local proxy isn't running, so the video can't be relayed."
            return
        }
        currentPlayURL = playURL
        let item = AVPlayerItem(url: playURL)
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        avPlayer = player
        observe(item: item, player: player, attempt: attempt)
        player.play()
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
                        self.isLoading = false
                        self.isPlaying = true
                        self.recordStep("Player ready — playing", "AVPlayer")
                        self.finishDiagnostic(errorChain: "", failingURL: "")
                        self.seekToResumeIfNeeded()
                        self.startTimeObserver()
                    case .failed:
                        self.handleAVFailure(item.error, attempt: attempt, item: item)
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
                self.handleAVFailure(
                    note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error ?? item.error,
                    attempt: attempt, item: item)
            }
        }
    }

    private func handleAVFailure(_ error: Error?, attempt: Int, item: AVPlayerItem?) {
        guard attempt == attemptId, avPlayer != nil, avPlayer?.currentItem === item else { return }
        attemptId += 1
        let (chain, failingURL) = PlaybackFailureTextV2.errorChain(error, currentPlayURL: currentPlayURL)
        recordStep("Stream failed", chain.isEmpty ? (error?.localizedDescription ?? "no error") : chain)
        finishDiagnostic(errorChain: chain, failingURL: failingURL)
        isLoading = false
        isPlaying = false
        errorMessage = "This video couldn't play. \(PlaybackFailureTextV2.describe(error, subject: .film, failedHost: currentPlayURL?.host))"
    }

    private func seekToResumeIfNeeded() {
        guard !didSeekToResume, let player = avPlayer else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        guard let target = PlaybackResumeV2.seekTarget(
            savedPosition: resumeFrom, duration: duration) else { return }
        didSeekToResume = true
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    private func startTimeObserver() {
        guard let player = avPlayer else { return }
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.saveResumeTick() }
        }
    }

    // MARK: VLC engine

    private func startVLC(url: URL, attempt: Int) {
        let proxy = LocalProxyServer.shared
        if let sessionId { proxy.endSession(sessionId) }
        let session = proxy.createSession(origins: [StreamOrigin(url: url.absoluteString)])
        sessionId = session
        currentDiagnostic?.sessionId = session
        recordStep("Trying the resolved stream", "\(url.host ?? "") — proxy session \(String(session.prefix(8)))")
        guard let playURL = proxy.playURL(sessionId: session) else {
            isLoading = false
            recordStep("Local proxy has no URL", "")
            finishDiagnostic(errorChain: "Local proxy isn't running", failingURL: "")
            errorMessage = "The local proxy isn't running, so the video can't be relayed."
            return
        }
        currentPlayURL = playURL
        vlcHasPlayed = false
        vlcGeneration += 1
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawableView
        let media = VLCMedia(url: playURL)
        // The same decoding choice as live and films
        // (Settings, Playback) - one switch, every VLC
        // opening in the app.
        recordStep("Decode", VlcDecodeV2.apply(media))
        media.delegate = self
        player.media = media
        vlcPlayer = player
        player.play()
        // MobileVLCKit's play() returns nothing — a play
        // libvlc silently refuses produces no state
        // change and no error, which is exactly what the
        // startup watchdog exists to catch.
        recordStep("Player start requested", "play() called — waiting for the playing state")
        startVlcWatchdog(generation: vlcGeneration)
    }

    private func startVlcWatchdog(generation: Int) {
        vlcWatchdog?.cancel()
        vlcWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.vlcStartupTimeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.vlcGeneration == generation else { return }
            guard self.isLoading, !self.vlcHasPlayed, self.vlcPlayer != nil else { return }
            self.recordStep("Startup timed out",
                            "no playing state within \(Int(Self.vlcStartupTimeoutSeconds))s — treating the stream as failed")
            self.handleVLCFailure()
        }
    }

    private func handleVLCFailure() {
        vlcWatchdog?.cancel()
        vlcWatchdog = nil
        recordStep("Stream failed", "VLC could not play the resolved stream")
        finishDiagnostic(errorChain: "VLC could not play the resolved stream", failingURL: currentPlayURL?.absoluteString ?? "")
        isLoading = false
        isPlaying = false
        errorMessage = "This video couldn't play — VLC couldn't open the resolved stream either. The details below record what happened."
    }

    private func seekToVlcResumeIfNeeded() {
        guard !didSeekVlcResume, let player = vlcPlayer else { return }
        let duration = Double(player.media?.length.intValue ?? 0) / 1000
        guard let target = PlaybackResumeV2.seekTarget(
            savedPosition: resumeFrom, duration: duration) else { return }
        didSeekVlcResume = true
        player.position = Float(target / duration)
    }

    // MARK: Resume (both engines)

    /// One position report → at most one throttled
    /// write, through PlaybackResumeV2's decision (the
    /// film models' rules: nothing before 5s, the row
    /// deleted within 10s of the end).
    private func saveResumeTick(force: Bool = false) {
        guard let video else { return }
        let position: Double
        let duration: Double
        if let player = avPlayer {
            position = player.currentTime().seconds
            duration = player.currentItem?.duration.seconds ?? 0
        } else if let player = vlcPlayer {
            position = Double(player.time.intValue) / 1000
            duration = Double(player.media?.length.intValue ?? 0) / 1000
        } else {
            return
        }
        guard position.isFinite else { return }
        if !force {
            guard Date().timeIntervalSince(lastResumeSave) >= 5 else { return }
            guard !resumeWriteInFlight else { return }
        }
        switch PlaybackResumeV2.decision(
            position: position, duration: duration,
            fallbackDuration: Double(video.durationSec)) {
        case .none:
            return
        case .delete:
            lastResumeSave = Date()
            resumeWriteInFlight = true
            let key = video.key
            Task {
                _ = await service.deleteResume(forKey: key)
                resumeWriteInFlight = false
            }
        case .save(let durationSeconds):
            lastResumeSave = Date()
            resumeWriteInFlight = true
            Task {
                _ = await service.saveResume(
                    key: video.key, positionSeconds: position,
                    durationSeconds: durationSeconds,
                    title: video.title, year: 0,
                    posterURL: video.posterURL, group: video.platform.label)
                resumeWriteInFlight = false
            }
        }
    }

    // MARK: Stop / pause

    /// Stop playback and end the proxy session. Saves
    /// the final position first, so closing the player
    /// keeps the resume point — the other models'
    /// contract.
    func stop() {
        attemptId += 1
        saveResumeTick(force: true)
        vlcWatchdog?.cancel()
        vlcWatchdog = nil
        vlcGeneration += 1
        if let timeObserver, let player = avPlayer {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
            self.failureObserver = nil
        }
        cancellables.removeAll()
        avPlayer?.pause()
        avPlayer = nil
        VlcTeardownV2.stopOffMain(vlcPlayer)
        vlcPlayer = nil
        isPlaying = false
        isLoading = false
        useEmbed = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    /// Pause / resume whichever engine is live.
    func togglePlayPause() {
        if let player = avPlayer {
            if isPlaying {
                player.pause()
                isPlaying = false
            } else {
                player.play()
                isPlaying = true
            }
        } else if let player = vlcPlayer {
            if isPlaying {
                player.pause()
                isPlaying = false
            } else {
                player.play()
                isPlaying = true
            }
        }
    }

    // MARK: Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current during the play (the other models'
        // B.5 parity rule).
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
}

// MARK: - VLC delegates

extension ImportedPlayerModelV2: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let state = (aNotification.object as? VLCMediaPlayer)?.state
        Task { @MainActor in
            guard let state else { return }
            let noted = self.stateCoalescer.note(Self.vlcStateName(state))
            for line in noted.lines { self.recordStep("Player state", line) }
            guard noted.process else { return }
            switch state {
            case .playing:
                self.vlcHasPlayed = true
                self.vlcWatchdog?.cancel()
                self.vlcWatchdog = nil
                self.isLoading = false
                self.isPlaying = true
                self.recordStep("Player ready — playing (VLC)", "")
                self.finishDiagnostic(errorChain: "", failingURL: "")
                self.seekToVlcResumeIfNeeded()
            case .ended:
                if !self.vlcHasPlayed {
                    // Ended before it ever played: a
                    // failed open, not a finished video.
                    self.handleVLCFailure()
                    break
                }
                self.saveResumeTick(force: true)
                self.isPlaying = false
                self.isLoading = false
                self.statusMessage = "Finished."
            case .error:
                self.handleVLCFailure()
            case .opening, .buffering:
                // Not over playing video (the film models'
                // Dec 10 spinner fix, same class here).
                if !self.vlcHasPlayed { self.isLoading = true }
            case .stopped:
                if !self.vlcHasPlayed, self.isLoading {
                    self.handleVLCFailure()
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
            self.saveResumeTick()
            self.seekToVlcResumeIfNeeded()
        }
    }
}

extension ImportedPlayerModelV2: VLCMediaDelegate {
    /// Parse results are diagnostics steps too (the
    /// film models' rule), so a media libvlc parsed but
    /// would not open is distinguishable from one it
    /// never looked at.
    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        let parsed = aMedia.isParsed
        Task { @MainActor in
            self.recordStep("Media parsed", parsed
                ? "libvlc finished parsing the media"
                : "parsing finished — media not marked parsed")
        }
    }
}

// MARK: - The player sheet

/// The imported video's player sheet — v1's
/// ImportedVideoPlayerView on the v2 model: the same
/// shape as the other player sheets (title, surface,
/// status, Details, Stop), with the embed fallback's
/// plain-language notices where v1 put them. VLC
/// plays get no AirPlay button (VLC can't AirPlay its
/// video — the film VLC sheet's honesty, kept).
struct ImportedVideoPlayerViewV2: View {
    @Environment(\.dismiss) private var dismiss

    let video: ImportedVideoValueV2

    @StateObject private var model: ImportedPlayerModelV2
    @State private var stopped = false
    @State private var diagnosticsCopied = false

    init(video: ImportedVideoValueV2, service: PlaybackService) {
        self.video = video
        _model = StateObject(wrappedValue: ImportedPlayerModelV2(service: service))
    }

    var body: some View {
        PlayerFullScreenV2(
            title: video.title, closeLabel: "Close",
            showsAirPlay: model.engine != .vlc,
            banner: model.errorMessage ?? model.statusMessage,
            onClose: { model.stop(); dismiss() }
        ) {
            playerArea
        } controls: {
            EmptyView()
        } status: {
            statusArea
        }
        .task { await model.play(video: video) }
        .onDisappear { model.stop() }
    }

    // MARK: Player area

    @ViewBuilder
    private var playerArea: some View {
        if model.useEmbed {
            YouTubeEmbedViewV2(videoId: video.videoId, startAt: model.resumeFrom)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        } else if stopped {
            ContentUnavailableView {
                Label("Stopped", systemImage: "stop.circle")
            } description: {
                Text("Playback is stopped. The stream is no longer relayed.")
            } actions: {
                Button("Play again") {
                    stopped = false
                    Task { await model.replay() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        } else if model.isVlcActive {
            VlcVideoSurface { view in model.attachDrawable(view) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        } else if let player = model.avPlayer {
            VideoPlayer(player: player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        } else {
            ProgressView(model.engine == nil ? "Resolving stream…" : "Starting video…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .foregroundStyle(.white)
        }
    }

    // MARK: Status / controls

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.useEmbed {
                Label("Playing via YouTube embed — the native player couldn't get a stream for this video.", systemImage: "play.rectangle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let embedReason = model.embedReason {
                    Text(embedReason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let resumeFrom = model.resumeFrom,
                   let label = OnDemandFormatV2.durationLabel(seconds: Int(resumeFrom)) {
                    Text("Resume in the embed is best-effort: the saved position (\(label)) was requested, but the embed may still start from the beginning — and position isn't saved while playing in the embed, so the native player resumes from here next time.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    if let url = URL(string: video.watchURL) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Open in YouTube app", systemImage: "arrow.up.forward.app")
                }
                .font(.subheadline)
            }
            if let status = model.statusMessage {
                Label(status, systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button {
                    stopped = false
                    Task { await model.replay() }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Text("Retry resolves a fresh stream — direct stream links expire, so the same link is never retried.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // The per-play diagnostic record, in the same
            // shape as the other player sheets: steps, the
            // error chain, and the proxy log for this
            // attempt. Shown whenever a record exists.
            if let diagnostic = model.diagnostic {
                DisclosureGroup("Details — what happened") {
                    CopyDiagnosticsButtonV2(text: diagnostic.text)
                    ScrollView {
                        Text(diagnostic.text)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 220)
                    Button {
                        UIPasteboard.general.string = diagnostic.text
                        diagnosticsCopied = true
                    } label: {
                        Label(diagnosticsCopied ? "Copied" : "Copy diagnostics", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                }
                .font(.subheadline)
            }
            if (model.isPlaying || model.useEmbed), !stopped {
                Button(role: .destructive) {
                    model.stop()
                    stopped = true
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.isLoading, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}
#endif // os(iOS)
