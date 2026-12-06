// VodPlayerView.swift
//
// The native film player — Checkpoint 4.
//
// AVKit's VideoPlayer over AVPlayer, fed only by the local proxy,
// as in PlayerView. AirPlay is offered two ways: the player's own
// controls and an explicit route picker in the toolbar. Stop ends
// playback and the proxy session, after the view model has saved
// the resume position; the sheet stays open with a Play again
// button so a stop is never a dead end. When the film comes from
// the On Demand catalog, only sources from switched-on On Demand
// sources are tried (see VodPlayerViewModel.play).

import SwiftUI
import SwiftData
import AVKit

struct VodPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let film: VodFilm
    /// Saved position to resume from, or nil to start from the beginning.
    let resumeFrom: Double?
    /// Slugs of the switched-on On Demand sources, when the film
    /// comes from the On Demand catalog: only those sources are
    /// tried at play time. Nil tries every source.
    let enabledPlaylistSlugs: Set<String>? = nil

    @StateObject private var viewModel = VodPlayerViewModel()
    @State private var stopped = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                statusArea
            }
            .navigationTitle(film.title)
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
            .task {
                await viewModel.play(film: film, resumeFrom: resumeFrom, context: modelContext, enabledPlaylistSlugs: enabledPlaylistSlugs)
            }
            .onDisappear {
                viewModel.stop()
            }
        }
    }

    // MARK: - Player

    @ViewBuilder
    private var playerArea: some View {
        if stopped {
            ContentUnavailableView {
                Label("Stopped", systemImage: "stop.circle")
            } description: {
                Text("Playback is stopped. The film is no longer relayed.")
            } actions: {
                Button("Play again") {
                    stopped = false
                    Task {
                        await viewModel.play(film: film, resumeFrom: resumeFrom, context: modelContext, enabledPlaylistSlugs: enabledPlaylistSlugs)
                    }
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
            ProgressView("Starting film…")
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
            if let error = viewModel.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            if viewModel.originCount > 1 {
                Text("Source \(viewModel.currentOriginNumber) of \(viewModel.originCount) — tried \(viewModel.triedOrigins)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
            if viewModel.isLoading, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}

#Preview {
    VodPlayerView(
        film: VodFilm(
            key: "vod|preview film|2020",
            title: "Preview Film",
            year: 2020,
            group: "Drama",
            durationSec: 5400,
            fileURL: "https://example.com/film.mp4",
            format: "mp4"
        ),
        resumeFrom: nil
    )
    .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self], inMemory: true)
}
