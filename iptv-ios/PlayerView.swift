// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// PlayerView.swift
//
// The native player — Checkpoint 3.
//
// AVKit's VideoPlayer over AVPlayer, fed only by the local proxy.
// AirPlay is offered two ways: the player's own controls (external
// playback is on) and an explicit route picker in the toolbar.
// Stop ends playback and the proxy session; the sheet stays open
// with a Play again button so a stop is never a dead end. A failed
// play shows a Retry button that starts a fresh proxy session from
// the first origin (the old view had no way to retry without
// closing and reopening the channel).
// Mini-player: the view model is shared (ContentView owns it),
// so dismissing this sheet minimizes to the mini-player in the
// Guide instead of stopping — Close is "Minimize" now, and only
// Stop ends the session. Reopening the sheet for the channel
// already playing does not restart it (see .task).

import SwiftUI
import SwiftData
import UIKit
import AVKit

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]

    let channel: GuideChannel

    /// The shared live player (ContentView owns it): the same
    /// view model the Guide's mini-player reads, so the sheet
    /// and the bar are two views of one player and one session.
    @EnvironmentObject private var viewModel: PlayerViewModel
    /// The shared film player: starting a channel ends a film
    /// that is playing, so the two never play over each other.
    @EnvironmentObject private var vodPlayer: VodPlayerViewModel
    @State private var stopped = false
    @State private var diagnosticsCopied = false

    /// Whether this channel's playlist is VPN-only — looked up
    /// here so the view model can refuse the play with a plain
    /// message when no VPN is detected.
    private var vpnOnly: Bool {
        playlists.first(where: { $0.slug == channel.playlistSlug })?.vpnOnly ?? false
    }

    var body: some View {
        // One routing decision (LivePlaybackRouting): a
        // channel whose first origin is a .ts stream opens
        // the VLC live player — AVPlayer refuses raw
        // transport streams outright. Every other channel
        // opens the AVPlayer player below, with its AirPlay
        // and mini-player.
        if LivePlaybackRouting.engine(forOrigins: channel.origins) == .vlc {
            VlcLivePlayerView(channel: channel, vpnOnly: vpnOnly)
        } else {
            avPlayerBody
        }
    }

    private var avPlayerBody: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                Divider()
                statusArea
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    AirPlayButton()
                }
                ToolbarItem(placement: .cancellationAction) {
                    // Minimize, not stop: dismissing the sheet
                    // leaves the stream playing under the
                    // mini-player in the Guide. Stop (below) is
                    // what ends the session.
                    Button("Minimize") {
                        dismiss()
                    }
                }
            }
            .task {
                // Only start playback when this is not the
                // channel already playing: reopening the sheet
                // from the mini-player must resume the same
                // session, not restart the stream. Starting a
                // different channel ends a film that is playing.
                if viewModel.currentKey != channel.key {
                    vodPlayer.stop()
                    await viewModel.play(
                        channelName: channel.name,
                        channelKey: channel.key,
                        origins: channel.origins,
                        context: modelContext,
                        vpnOnly: vpnOnly)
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
                Text("Playback is stopped. The stream is no longer relayed.")
            } actions: {
                Button("Play again") {
                    stopped = false
                    Task {
                        await viewModel.play(
                            channelName: channel.name,
                            channelKey: channel.key,
                            origins: channel.origins,
                            context: modelContext,
                            vpnOnly: vpnOnly)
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
            ProgressView("Starting stream…")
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
                Button {
                    stopped = false
                    Task { await viewModel.retry() }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            // The per-play diagnostic record — channel, steps, each
            // origin tried with its result, the error chain, and the
            // proxy log for this attempt. It used to be built in the
            // view model but shown nowhere, so a -1008 → -16848
            // failure could only be diagnosed from the proxy log in
            // Settings; now the record itself is here, copyable.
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

/// The system AirPlay / output route picker, as a SwiftUI view.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        AVRoutePickerView()
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

#Preview {
    PlayerView(channel: GuideChannel(
        key: "preview|abc",
        playlistSlug: "preview",
        name: "Preview Channel",
        streamURL: "https://example.com/stream.m3u8"
    ))
    .environmentObject(PlayerViewModel())
    .environmentObject(VodPlayerViewModel())
    .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self], inMemory: true)
}

#endif // os(iOS)
