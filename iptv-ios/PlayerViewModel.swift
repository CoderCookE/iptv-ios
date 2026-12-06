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

    // MARK: - Playback

    /// Start playing a channel's origins, in order. The first origin
    /// that the player accepts wins; failures fall through.
    func play(channelName: String, channelKey: String, origins: [StreamOrigin],
              context: ModelContext) async {
        stop()
        self.channelName = channelName
        self.channelKey = channelKey
        self.origins = origins
        self.modelContext = context
        originIndex = 0
        triedOrigins = 0
        errorMessage = nil
        statusMessage = nil
        guard !origins.isEmpty else {
            errorMessage = "This channel has no stream address saved."
            return
        }
        isLoading = true
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            errorMessage = "The local proxy couldn't start, so the stream can't be relayed."
            return
        }
        await tryOrigin(at: 0, attempt: attemptId)
    }

    /// Retry from the first origin with a fresh proxy session.
    /// This is what the Retry button in PlayerView calls.
    func retry() async {
        guard !channelName.isEmpty, !origins.isEmpty, let context = modelContext else { return }
        await play(channelName: channelName, channelKey: channelKey,
                   origins: origins, context: context)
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
        guard let url = proxy.playURL(sessionId: session) else {
            isLoading = false
            errorMessage = "The local proxy isn't running, so the stream can't be relayed."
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
                        if self.originIndex > 0 {
                            self.statusMessage = "Playing via alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                        } else {
                            self.statusMessage = nil
                        }
                        self.recordRecentlyWatched()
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
        let detail = describeFailure(error)
        if origins.count > 1 {
            errorMessage = "None of this channel's \(origins.count) sources played. Last error: \(detail)"
        } else {
            errorMessage = "This channel couldn't play. \(detail)"
        }
    }

    /// Plain-language failure, with the cause distinguished:
    /// the local proxy couldn't be reached, the proxy's session had
    /// ended, the origin timed out, or the stream couldn't be
    /// decoded. The underlying error codes are appended so a repeat
    /// can be diagnosed instead of guessed at.
    private func describeFailure(_ error: Error?) -> String {
        var chain: [(domain: String, code: Int)] = []
        var current: Error? = error
        while let nsError = current as NSError?, chain.count < 5 {
            chain.append((nsError.domain, nsError.code))
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
        }
        let codes = chain.map { "\($0.domain) \($0.code)" }.joined(separator: " → ")
        let suffix = codes.isEmpty ? "" : " (\(codes))"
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
    /// player closes and from the in-player Stop button.
    func stop() {
        // Abandon the attempt: any failure still in flight for it
        // must be ignored, not acted on.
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
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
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
