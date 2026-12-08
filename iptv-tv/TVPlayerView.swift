// TVPlayerView.swift
//
// The Apple TV player — Checkpoint 8 (Apple TV), first slice.
//
// AVKit's VideoPlayer over the shared PlayerViewModel's AVPlayer,
// fed only by the local proxy — the same playback path as the
// iPhone's PlayerView, minus the iPhone-only parts: no share
// sheet, no AirPlay route-picker button (the player's own
// controls offer AirPlay), no copy-diagnostics button, no
// mini-player, and no Stop button over the picture — the player
// owns transport, so Menu (or Back) is how you leave, and
// leaving stops playback: onDisappear ends the session, because
// there is no mini-player on TV yet to keep playing under.
//
// Channels routed to VLC (first origin a .ts stream —
// LivePlaybackRouting) open TVVlcPlayerView instead; the
// Guide picks between the two, and each player view stops
// the other engine's player when it starts.
//
// A failed play shows the plain error with Retry, which starts a
// fresh proxy session from the first origin, same as iPhone.
// A VPN-only channel with no VPN detected is refused by the view
// model with the plain VPN message (tvOS cannot detect a VPN at
// all — see VpnMonitor — so VPN-only sources stay locked on TV
// until that changes).
//
// Not compiled here (no Xcode); Swift verified by inspection only.

#if os(tvOS)
import SwiftUI
import SwiftData
import AVKit

struct TVPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]

    /// The shared live player (TVApp owns it): the same view model
    /// the Guide reads, so the Guide and the player never run two
    /// sessions at once.
    @EnvironmentObject private var viewModel: PlayerViewModel

    /// The shared VLC live player (TVApp owns it): starting an
    /// AVPlayer channel stops it, and TVVlcPlayerView stops this
    /// one the same way, so the two engines never play over
    /// each other.
    @EnvironmentObject private var vlcViewModel: VlcLivePlayerViewModel

    let channel: GuideChannel

    /// Whether this channel's playlist is VPN-only — looked up
    /// here so the view model can refuse the play with a plain
    /// message when no VPN is detected.
    private var vpnOnly: Bool {
        playlists.first(where: { $0.slug == channel.playlistSlug })?.vpnOnly ?? false
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player = viewModel.player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
                // Status line over the picture's lower edge: the
                // player itself owns transport, so this view adds
                // no buttons over it — Menu goes back (and stops).
                VStack {
                    Spacer()
                    if let status = viewModel.statusMessage {
                        Text(status)
                            .font(.callout)
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(Color.black.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .padding(.bottom, 32)
                    } else {
                        Text("Press Menu to stop and go back")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.bottom, 32)
                    }
                }
            } else if let error = viewModel.errorMessage {
                errorView(error)
            } else {
                ProgressView("Loading \(channel.name)…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
        }
        .task {
            // Only start playback when this is not the channel
            // already playing: reopening the player for the same
            // channel must resume the same session, not restart
            // the stream.
            if viewModel.currentKey != channel.key {
                vlcViewModel.stop()
                await viewModel.play(
                    channelName: channel.name,
                    channelKey: channel.key,
                    origins: channel.origins,
                    context: modelContext,
                    vpnOnly: vpnOnly)
            }
        }
        .onDisappear {
            // Leaving the player ends the session: there is no
            // mini-player on TV yet to keep it playing under.
            viewModel.stop()
        }
    }

    // MARK: - Error state

    private func errorView(_ error: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't play", systemImage: "exclamationmark.triangle")
        } description: {
            Text(error)
        } actions: {
            Button("Retry") {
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
            Button("Back") { dismiss() }
        }
        .foregroundStyle(.white)
    }
}
#endif // os(tvOS)
