//  TVImportedView.swift
//  Imported YouTube/Vimeo videos on Apple TV
//  (Dec 11, 2026). The list syncs already; this is the
//  TV surface. The resolver and routing are the shared
//  ones the phone uses, playback goes through the same
//  local proxy session, and the two things TV cannot do
//  are said plainly instead of faked: there is no
//  WebKit embed on tvOS, and a stream whose codecs need
//  VLC is named as such (the phone's VLC imported path
//  is not ported yet). Kids never see this rail.

import AVKit
import Combine
import Foundation
import SwiftData
import SwiftUI

struct TVImportedRailView: View {
    let playback: PlaybackService
    @Query(sort: \ImportedVideoV2.importedAt, order: .reverse)
    private var imported: [ImportedVideoV2]
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @State private var playing: ImportedVideoValueV2?

    private var values: [ImportedVideoValueV2] {
        let profile = ProfileStoreV2.activeProfile(profiles: profiles)
        return imported.map(ImportedVideoValueV2.init).filter {
            ImportedEnablementV2.isEnabled(
                explicit: profile?.settings.importedGroupEnabled[$0.groupKey],
                importedByProfileId: $0.importedByProfileId,
                profileId: profile?.id,
                isKids: profile?.settings.kind == .kids)
        }.prefix(30).map { $0 }
    }

    var body: some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("Imported videos").font(.title3.bold())
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 28) {
                        ForEach(values) { video in
                            Button { playing = video } label: {
                                VStack(alignment: .leading, spacing: 10) {
                                    AsyncImage(url: URL(string: video.posterURL)) { image in
                                        image.resizable().scaledToFill()
                                    } placeholder: {
                                        Rectangle().fill(.gray.opacity(0.3))
                                    }
                                    .frame(width: 320, height: 180)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    Text(video.title)
                                        .font(.callout)
                                        .lineLimit(2)
                                        .frame(width: 320, alignment: .leading)
                                    Text(video.platform == .youtube ? "YouTube" : "Vimeo")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(TVPosterButtonStyle())
                        }
                    }
                    .padding(.vertical, 12)
                }
                .focusSection()
            }
            .fullScreenCover(item: $playing) { video in
                TVImportedPlayerView(video: video, playback: playback)
            }
        }
    }
}

struct TVImportedPlayerView: View {
    let video: ImportedVideoValueV2
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: TVImportedPlayerModel

    init(video: ImportedVideoValueV2, playback: PlaybackService) {
        self.video = video
        _model = StateObject(wrappedValue: TVImportedPlayerModel(
            video: video, service: playback))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player = model.player {
                VideoPlayer(player: player).ignoresSafeArea()
            } else {
                VStack(spacing: 24) {
                    Text(video.title).font(.title2.bold())
                        .multilineTextAlignment(.center)
                    if model.isLoading {
                        ProgressView()
                        Text("Resolving the stream\u{2026}")
                            .foregroundStyle(.secondary)
                    }
                    if let message = model.message {
                        Text(message)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 900)
                        Button("Try again") {
                            Task { await model.start() }
                        }
                    }
                    Button("Back") { dismiss() }
                }
                .padding(60)
                .focusSection()
            }
        }
        .task { await model.start() }
        .onDisappear { model.stop() }
        .onExitCommand { dismiss() }
    }
}

/// The TV imported player with the phone's discipline
/// (Dec 11, 2026, Eric: "lets do that"): the current
/// profile's resume row read before resolving, a seek
/// when ready under PlaybackResumeV2's rules, throttled
/// writes while playing and a forced one on the way
/// out, the shared bounded start naming its stuck
/// stage, item failure surfaced instead of a black
/// screen, and a generous stall watchdog that saves
/// the place and offers Try again rather than spinning
/// forever. One origin, so every failure is a message
/// with a retry, never a fall-through.
@MainActor
final class TVImportedPlayerModel: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var message: String?
    @Published private(set) var isLoading = true

    private let video: ImportedVideoValueV2
    private let service: PlaybackService
    private var sessionId: String?
    private var resumeFrom: Double?
    private var didSeekToResume = false
    private var attemptId = 0
    private var cancellables: Set<AnyCancellable> = []
    private var failureObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var boundedStartTask: Task<Void, Never>?
    private var resumeWriteInFlight = false
    private var lastResumeSave = Date.distantPast
    private var lastProgressPosition = 0.0
    private var lastProgressAt = Date()

    init(video: ImportedVideoValueV2, service: PlaybackService) {
        self.video = video
        self.service = service
    }

    func start() async {
        teardown(savePosition: false)
        attemptId += 1
        let attempt = attemptId
        didSeekToResume = false
        isLoading = true
        message = nil
        resumeFrom = await service.resumePosition(forKey: video.key).positionSeconds
        guard attempt == attemptId else { return }
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            message = "The local proxy isn't running, so the video can't be relayed."
            return
        }
        do {
            let resolved = try await ImportedStreamResolverV2.resolve(video: video)
            guard attempt == attemptId else { return }
            guard ImportedPlaybackRoutingV2.engine(
                forMimeType: resolved.mimeType) == .avPlayer else {
                isLoading = false
                message = "This video resolved to codecs the native player can't decode (\(resolved.mimeType.isEmpty ? "no type declared" : resolved.mimeType)). It plays in VLC on the iPhone; the TV's imported VLC path isn't built yet."
                return
            }
            let proxy = LocalProxyServer.shared
            let session = proxy.createSession(
                origins: [StreamOrigin(url: resolved.url.absoluteString)])
            sessionId = session
            guard let playURL = proxy.playURL(sessionId: session) else {
                isLoading = false
                message = "The local proxy has no address for this session."
                return
            }
            let item = AVPlayerItem(url: playURL)
            let made = AVPlayer(playerItem: item)
            made.automaticallyWaitsToMinimizeStalling = true
            player = made
            observe(item: item, attempt: attempt)
            lastProgressAt = Date()
            lastProgressPosition = 0
            made.play()
            startBoundedStart(item: item, attempt: attempt)
        } catch {
            guard attempt == attemptId else { return }
            isLoading = false
            message = "The stream couldn't be resolved: \(ImportedVideoMetadataV2.describe(error)) There is no web embed on Apple TV, so this one is iPhone-only for now."
        }
    }

    private func observe(item: AVPlayerItem, attempt: Int) {
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                Task { @MainActor in
                    guard attempt == self.attemptId,
                          self.player?.currentItem === item else { return }
                    switch status {
                    case .readyToPlay:
                        self.boundedStartTask?.cancel()
                        self.isLoading = false
                        self.seekToResumeIfNeeded()
                        self.startTimeObserver(attempt: attempt)
                    case .failed:
                        self.fail("This video couldn't play. \(item.error?.localizedDescription ?? "The player gave no reason.")", attempt: attempt)
                    default:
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
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self.fail("Playback stopped partway. \(error?.localizedDescription ?? "") Your place was saved.", attempt: attempt)
            }
        }
    }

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
                let stage = BoundedStartV2.stage(entries: ProxyLog.shared.entries(
                    since: startedAt,
                    sessionTags: Set([self.sessionId.map { String($0.prefix(8)) }].compactMap { $0 })))
                guard BoundedStartV2.shouldFail(
                    stage: stage, checkpoint: checkpoint,
                    isLast: index == checkpoints.count - 1) else { continue }
                self.fail("The stream never started: \(stage.sentence), \(Int(checkpoint.at)) seconds after play.", attempt: attempt)
                return
            }
        }
    }

    private func seekToResumeIfNeeded() {
        guard !didSeekToResume, let player else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        guard let target = PlaybackResumeV2.seekTarget(
            savedPosition: resumeFrom, duration: duration) else { return }
        didSeekToResume = true
        lastProgressPosition = target
        lastProgressAt = Date()
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    private func startTimeObserver(attempt: Int) {
        guard let player, timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                guard attempt == self.attemptId else { return }
                self.tick(attempt: attempt)
            }
        }
    }

    private func tick(attempt: Int) {
        guard let player else { return }
        saveResumeTick()
        let position = player.currentTime().seconds
        guard position.isFinite else { return }
        if abs(position - lastProgressPosition) >= 0.5 {
            lastProgressPosition = position
            lastProgressAt = Date()
            return
        }
        if ImportedStallV2.isStalled(
            position: position, lastPosition: lastProgressPosition,
            secondsSinceProgress: Date().timeIntervalSince(lastProgressAt),
            intendedPlaying: player.timeControlStatus != .paused) {
            fail("The stream stalled for a full minute. Your place was saved; Try again resolves a fresh stream.", attempt: attempt)
        }
    }

    private func saveResumeTick(force: Bool = false) {
        guard let player else { return }
        let position = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds ?? 0
        guard position.isFinite else { return }
        if !force {
            guard Date().timeIntervalSince(lastResumeSave) >= 5,
                  !resumeWriteInFlight else { return }
        }
        let video = video
        let service = service
        switch PlaybackResumeV2.decision(
            position: position, duration: duration,
            fallbackDuration: Double(video.durationSec)) {
        case .none:
            return
        case .delete:
            lastResumeSave = Date()
            resumeWriteInFlight = true
            Task {
                _ = await service.deleteResume(forKey: video.key)
                self.resumeWriteInFlight = false
            }
        case .save(let durationSeconds):
            lastResumeSave = Date()
            resumeWriteInFlight = true
            Task {
                _ = await service.saveResume(
                    key: video.key, positionSeconds: position,
                    durationSeconds: durationSeconds, title: video.title,
                    year: 0, posterURL: video.posterURL,
                    group: video.platform.label)
                self.resumeWriteInFlight = false
            }
        }
    }

    private func fail(_ text: String, attempt: Int) {
        guard attempt == attemptId else { return }
        teardown(savePosition: true)
        attemptId += 1
        isLoading = false
        message = text
    }

    func stop() {
        teardown(savePosition: true)
        attemptId += 1
    }

    private func teardown(savePosition: Bool) {
        if savePosition { saveResumeTick(force: true) }
        boundedStartTask?.cancel()
        boundedStartTask = nil
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
        }
        failureObserver = nil
        cancellables.removeAll()
        player?.pause()
        player = nil
        if let sessionId { LocalProxyServer.shared.endSession(sessionId) }
        sessionId = nil
    }
}
