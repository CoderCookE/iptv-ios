// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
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
// sources are tried — the view model reads the switched-on slugs
// from SwiftData itself (see VodPlayerViewModel.play), so no
// caller has to pass them in.
// Mini-player: the view model is shared (ContentView owns it),
// so dismissing this sheet minimizes to the mini-player in On
// Demand instead of stopping — Close is "Minimize" now, and
// only Stop ends the session. Reopening the sheet for the film
// already playing does not restart it (see .task).

import SwiftUI
import SwiftData
import UIKit
import AVKit

struct VodPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let film: VodFilm
    /// Saved position to resume from, or nil to start from the beginning.
    let resumeFrom: Double?
    /// The source the user tapped in the film detail's sources
    /// section, tried first by the player. Nil = the film's
    /// ranked order (the ordinary Play / Resume buttons).
    var preferredSourceURL: String? = nil

    /// The shared film player (ContentView owns it): the same
    /// view model On Demand's mini-player reads, so the sheet
    /// and the bar are two views of one player and one session.
    @EnvironmentObject private var viewModel: VodPlayerViewModel
    /// The shared live player: starting a film ends a channel
    /// that is playing, so the two never play over each other.
    @EnvironmentObject private var livePlayer: PlayerViewModel
    @State private var stopped = false
    @State private var diagnosticsCopied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                Divider()
                statusArea
            }
            .navigationTitle(film.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    AirPlayButton()
                }
                ToolbarItem(placement: .cancellationAction) {
                    // Minimize, not stop: dismissing the sheet
                    // leaves the film playing under the
                    // mini-player in On Demand. Stop (below) is
                    // what ends the session.
                    Button("Minimize") {
                        dismiss()
                    }
                }
            }
            .task {
                // Only start playback when this is not the film
                // already playing: reopening the sheet from the
                // mini-player must resume the same session, not
                // restart the film. Starting a film ends a
                // channel that is playing.
                if viewModel.currentKey != film.key {
                    livePlayer.stop()
                    await viewModel.play(film: film, resumeFrom: resumeFrom, context: modelContext, preferredSourceURL: preferredSourceURL)
                }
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
                        await viewModel.play(film: film, resumeFrom: resumeFrom, context: modelContext, preferredSourceURL: preferredSourceURL)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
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
        VStack(alignment: .leading, spacing: 12) {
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
            // The per-play diagnostic record — title, steps, each
            // source tried with its result, the error chain, and the
            // proxy log for this attempt. Same shape as live
            // playback (PlayerView): the record is here, copyable,
            // instead of only in the proxy log in Settings.
            if let diagnostic = viewModel.diagnostic {
                DisclosureGroup("Details — what happened") {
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
    .environmentObject(PlayerViewModel())
    .environmentObject(VodPlayerViewModel())
    .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self], inMemory: true)
}

#endif // os(iOS)
