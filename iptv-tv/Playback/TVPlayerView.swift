// TVPlayerView.swift
//
// The Apple TV player — Checkpoint 8 (Apple TV), first slice;
// moved onto the v2 layer at M10 (docs/REBUILD.md B.7).
//
// AVKit's VideoPlayer over the shared LivePlayerModelV2's
// AVPlayer, fed only by the local proxy — the same playback
// path as the iPhone's player, minus the iPhone-only parts:
// no share sheet, no AirPlay route-picker button (the player's
// own controls offer AirPlay), no copy-diagnostics button, no
// mini-player, and no Stop button over the picture — the player
// owns transport, so Menu (or Back) is how you leave, and
// leaving stops playback: onDisappear ends the session, because
// there is no mini-player on TV yet to keep playing under.
//
// Channels routed to VLC (first origin a .ts stream —
// LivePlaybackRouting) open TVVlcPlayerView instead; the
// Guide picks between the two from the channel's play data,
// and each player view stops the other engine's model when
// it starts.
//
// A failed play shows the plain error with Retry, which starts
// a fresh proxy session from the first origin, same as iPhone.
// A VPN-only channel with no VPN detected is refused by the
// model with the plain VPN message (tvOS cannot detect a VPN
// at all — see VpnMonitor — so VPN-only sources stay locked on
// TV until that changes). The refusal is the model's, from the
// play data's vpnOnly flag — the view no longer looks the
// playlist up itself.
//
// Not compiled here (no Xcode); Swift verified by inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import AVKit

struct TVPlayerView: View {
    @Environment(\.dismiss) private var dismiss

    /// The shared live player (TVApp owns it): the same model
    /// the Guide reads, so the Guide and the player never run
    /// two sessions at once.
    @EnvironmentObject private var viewModel: LivePlayerModelV2

    /// The shared VLC live player (TVApp owns it): starting an
    /// AVPlayer channel stops it, and TVVlcPlayerView stops this
    /// one the same way, so the two engines never play over
    /// each other.
    @EnvironmentObject private var vlcViewModel: VlcLivePlayerModelV2

    /// The channel's play data, resolved by the Guide through
    /// PlaybackService (origins in rank order, auth resolved
    /// at play time, the playlist's VPN-only flag carried on
    /// the value).
    let data: ChannelPlayDataV2

    /// Bounded fallback state for this opening
    /// (LiveFallbackV2): failures counted from the
    /// baseline at open, one fresh retry, then VLC on
    /// the box, never a loop.
    @State private var failureBaseline: Int?
    @State private var handedToVlc = false
    @State private var fallbackNote: String?
    @State private var showDetails = false
    @State private var showingSources = false
    @State private var overrideData: ChannelPlayDataV2?
    /// The Menu hint's four seconds (TransientOverlayV2).
    @State private var hintShown = true
    @State private var hintWake = 0
    private var activeData: ChannelPlayDataV2 { overrideData ?? data }

    var body: some View {
        if handedToVlc {
            TVVlcPlayerView(data: data, allowFallback: false)
        } else {
            avBody
        }
    }

    private var avBody: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // A terminal error wins over any player object
            // (AvPlayerSurfaceV2): a failed item on screen
            // is a blank player with a red icon, and the
            // plain error + Retry must be what shows.
            if AvPlayerSurfaceV2.decide(
                errorMessage: viewModel.errorMessage,
                hasPlayer: viewModel.player != nil) == .error,
               let error = viewModel.errorMessage {
                errorView(error)
            } else if let player = viewModel.player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
                // Status line over the picture's lower edge: the
                // player itself owns transport, so this view adds
                // no buttons over it — Menu goes back (and stops).
                VStack {
                    Spacer()
                    if let status = fallbackNote ?? viewModel.statusMessage {
                        Text(status)
                            .font(.callout)
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(Color.black.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .padding(.bottom, 32)
                    } else {
                        // A hint, not furniture: up when the
                        // stream starts and when the player
                        // changes state (play, pause,
                        // buffering - the remote presses
                        // AVKit lets us see; a swipe that
                        // only summons AVKit's own chrome is
                        // not observable, and stealing the
                        // remote from the system transport to
                        // catch it would break the transport),
                        // gone after four seconds of picture.
                        Text("Up: restart stream · Menu: stop and go back")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.bottom, 32)
                            .transientOverlay(
                                shown: $hintShown, wake: hintWake,
                                pinned: viewModel.isLoading)
                    }
                }
                .allowsHitTesting(false)
                .onReceive(player.publisher(
                    for: \.timeControlStatus)) { _ in
                    hintWake += 1
                }
            } else {
                ProgressView("Loading \(data.channelName)…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
        }
        .onMoveCommand { direction in
            // AVKit owns most of the remote; up is the one
            // direction we ask for, for Restart stream.
            // Unproven against AVKit focus on a device --
            // the hard-stall rebuild does not depend on it.
            if direction == .up, viewModel.isPlaying {
                viewModel.restartStream()
            }
        }
        .onChange(of: viewModel.terminalStreamFailures) { _, count in
            guard let failureBaseline else { return }
            switch LiveFallbackV2.step(
                terminalFailuresThisOpening: count - failureBaseline) {
            case .retrySamePlayer:
                viewModel.noteFallback("AVPlayer failed every source; one fresh-session AVPlayer retry")
                fallbackNote = "The stream sent something this player couldn't use — trying again with a fresh session…"
                Task {
                    await viewModel.retry(
                        vpnDetected: VpnMonitor.shared.isVpnDetected)
                }
            case .otherPlayer:
                viewModel.noteFallback("AVPlayer failed twice; handing the same sources to VLC on this TV")
                fallbackNote = nil
                viewModel.stop()
                handedToVlc = true
            case .showError:
                fallbackNote = nil
            }
        }
        .onChange(of: viewModel.isPlaying) { _, playing in
            // The fallback note named a retry; a stream
            // playing again is that retry over. Nothing
            // cleared it before, so "trying again" could
            // sit over a healthy picture for the session.
            if playing { fallbackNote = nil }
            hintWake += 1
        }
        .onChange(of: viewModel.audioOnlyEvents) { _, _ in
            // Sound with no picture: VLC's job, on the box.
            viewModel.stop()
            handedToVlc = true
        }
        .task {
            if failureBaseline == nil {
                failureBaseline = viewModel.terminalStreamFailures
            }
            // Only start playback when this is not the channel
            // already playing: reopening the player for the same
            // channel must resume the same session, not restart
            // the stream.
            if viewModel.currentKey != data.channelKey {
                vlcViewModel.stop()
                await viewModel.play(
                    data: data,
                    vpnDetected: VpnMonitor.shared.isVpnDetected)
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
            VStack(alignment: .leading, spacing: 16) {
                Text(error)
                // No copy button on a remote: the error
                // chain and the proxy's last lines go on
                // the screen itself, so a photo of this
                // screen is a complete failure report.
                Text("Details has the full record here, and it is also on your iPhone under Settings, Data, From Apple TV, ready to copy.")
                    .font(.callout).foregroundStyle(.white.opacity(0.75))
            }
            .frame(maxWidth: 1400, alignment: .leading)
        } actions: {
            Button("Retry") {
                Task {
                    await viewModel.retry(
                        vpnDetected: VpnMonitor.shared.isVpnDetected)
                }
            }
            .buttonStyle(.borderedProminent)
            if activeData.origins.count > 1 {
                Button("Try another source") { showingSources = true }
            }
            Button("Details") { showDetails = true }
            Button("Back") { dismiss() }
        }
        .foregroundStyle(.white)
        .fullScreenCover(isPresented: $showingSources) {
                OriginPickerV2(data: activeData, diagnostic: viewModel.diagnostic) { chosen in
                    overrideData = chosen
                    failureBaseline = viewModel.terminalStreamFailures
                    handedToVlc = false
                    Task {
                        await viewModel.play(
                            data: chosen,
                            vpnDetected: VpnMonitor.shared.isVpnDetected)
                    }
                }
        }
        .sheet(isPresented: $showDetails) {
            NavigationStack {
                DiagnosticsTextViewV2(
                    title: "Playback details",
                    text: viewModel.diagnostic?.text
                        ?? "No diagnostic record for this attempt.")
            }
        }
    }
}
#endif // os(tvOS)
