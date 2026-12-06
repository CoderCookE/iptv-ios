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
        await tryOrigin(at: 0)
    }

    private func tryOrigin(at index: Int) async {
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

    /// A stream failed: try the next origin, or say so plainly when
    /// there isn't one. A failure that arrives after playback started
    /// (mid-stream) is treated the same way.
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
            errorMessage = "None of this channel's \(origins.count) sources played. Last error: \(detail)"
        } else {
            errorMessage = "This channel couldn't play. \(detail)"
        }
    }

    /// Stop playback and end the proxy session. Called when the
    /// player closes and from the in-player Stop button.
    func stop() {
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
