// ImportedVideoPlayerView.swift
//
// Playback for an imported YouTube / Vimeo video — Checkpoint 7.
//
// Play never uses an embed or a browser: the video is resolved to a
// direct stream at play time (ImportedVideoService — Vimeo's player
// config, YouTube's player API), and that stream is played by the
// same PlayerViewModel as a channel, so it goes through the local
// proxy with AirPlay, origin fall-through (there is only one origin
// here), Stop, Retry, and the per-play diagnostic record. The
// resolved URL is never stored — direct stream URLs expire, so
// every Play (and every Retry) re-resolves fresh.
//
// Where a platform won't give this device a stream, the resolving
// step fails first and the error is shown plainly, with a Retry
// button — the player is never handed a watch page to choke on.

import SwiftUI
import SwiftData
import AVKit
import UIKit

struct ImportedVideoPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let video: ImportedVideo

    @StateObject private var viewModel = PlayerViewModel()
    @State private var stopped = false
    @State private var isResolving = false
    @State private var resolveError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                statusArea
            }
            .navigationTitle(video.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    AirPlayButton()
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        viewModel.stop()
                        dismiss()
                    }
                }
            }
            .task { await startPlay() }
            .onDisappear { viewModel.stop() }
        }
    }

    // MARK: - Play

    /// Resolve a fresh direct stream, then play it through the
    /// local proxy like any other stream. A resolve failure is
    /// shown plainly and never reaches the player.
    private func startPlay() async {
        stopped = false
        resolveError = nil
        isResolving = true
        defer { isResolving = false }
        let streamURL: URL
        do {
            streamURL = try await ImportedVideoService.resolveStream(video: video)
        } catch {
            resolveError = error.localizedDescription
            return
        }
        await viewModel.play(
            channelName: video.title,
            channelKey: video.key,
            origins: [StreamOrigin(url: streamURL.absoluteString)],
            context: modelContext)
    }

    // MARK: - Player

    @ViewBuilder
    private var playerArea: some View {
        if stopped {
            ContentUnavailableView {
                Label("Stopped", systemImage: "stop.circle")
            } description: {
                Text("Playback is stopped. The stream is no longer relayed.")
            } actions: {
                Button("Play again") {
                    Task { await startPlay() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        } else if let player = viewModel.player {
            VideoPlayer(player: player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        } else {
            ProgressView(isResolving ? "Resolving stream…" : "Starting video…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .foregroundStyle(.white)
        }
    }

    // MARK: - Status / controls

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let status = viewModel.statusMessage {
                Label(status, systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = resolveError ?? viewModel.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button {
                    Task { await startPlay() }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Text("Retry resolves a fresh stream — direct stream links expire, so the same link is never retried.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let diagnostic = viewModel.diagnostic, viewModel.errorMessage != nil {
                DisclosureGroup("Details — what happened") {
                    Text(diagnostic.text)
                        .font(.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Copy diagnostics") {
                        UIPasteboard.general.string = diagnostic.text
                    }
                    .font(.subheadline)
                }
            }
            if viewModel.isPlaying, !stopped {
                Button(role: .destructive) {
                    viewModel.stop()
                    stopped = true
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if viewModel.isLoading || isResolving, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}

#Preview {
    ImportedVideoPlayerView(video: ImportedVideo(
        platform: .youtube, videoId: "dQw4w9WgXcQ", title: "Preview Video",
        watchURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"))
    .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self], inMemory: true)
}
