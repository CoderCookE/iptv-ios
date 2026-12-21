// TVVlcPlayerView.swift
//
// The Apple TV VLC player — live .ts channels only;
// moved onto the v2 layer at M10 (docs/REBUILD.md B.7).
//
// TVPlayerView's shape, for the channels LivePlaybackRouting
// sends to VLC (their first origin is a raw .ts stream, which
// AVPlayer refuses outright): full-screen video from the
// shared VlcLivePlayerModelV2 (TVApp owns it), fed only by
// the local proxy — origins tried in order, a fresh proxy
// session per origin, Recently Watched written when playback
// starts. That is the iPhone VLC live player's behaviour,
// minus the iPhone-only parts: no sheet, no Stop button over
// the picture, no Copy diagnostics — the model still keeps
// the per-play diagnostic record, and this view surfaces the
// plain status and error, exactly as TVPlayerView does for
// AVPlayer plays.
//
// Transport is the remote: Play/Pause toggles pause
// (onPlayPauseCommand — the model gained v1's
// togglePlayPause at M10 for this), Menu leaves — and
// leaving stops playback: onDisappear ends the session,
// because there is no mini-player on TV to keep playing
// under. Starting this player stops the AVPlayer model and
// vice versa (see TVPlayerView), so the two never play over
// each other.
//
// A failed play shows the plain error with Retry, which starts
// a fresh proxy session from the first origin, same as iPhone.
// A VPN-only channel with no VPN detected is refused by the
// model with the plain VPN message (tvOS cannot detect a VPN
// at all — see VpnMonitor — so VPN-only sources stay locked on
// TV until that changes).
//
// Not compiled here (no Xcode); Swift verified by inspection only.

#if os(tvOS)
import Combine
import SwiftUI

struct TVVlcPlayerView: View {
    @Environment(\.dismiss) private var dismiss

    /// The shared VLC live player (TVApp owns it), and the
    /// shared AVPlayer live player: starting one stops the
    /// other, so the two never play over each other.
    @EnvironmentObject private var viewModel: VlcLivePlayerModelV2
    @EnvironmentObject private var avViewModel: LivePlayerModelV2

    /// The channel's play data, resolved by the Guide through
    /// PlaybackService (origins in rank order, auth resolved
    /// at play time, the playlist's VPN-only flag carried on
    /// the value).
    let data: ChannelPlayDataV2
    /// False when AVPlayer handed this channel here:
    /// the engines hand over once, never bounce.
    var allowFallback = true
    @State private var showDetails = false
    @State private var failureBaseline: Int?
    @State private var handedToAv = false
    @State private var hintShown = true
    @State private var hintWake = 0
    @State private var exiting = false
    @State private var showingTracks = false

    var body: some View {
        if handedToAv {
            TVPlayerView(data: data)
        } else {
            vlcBody
        }
    }

    private var vlcBody: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let error = viewModel.errorMessage, !viewModel.isPlaying {
                errorView(error)
            } else if viewModel.isPlaying || viewModel.isLoading {
                VlcVideoSurface { view in
                    viewModel.attachDrawable(view)
                }
                .ignoresSafeArea()
                // The weak-stream pre-roll (experiment):
                // the loading screen the countdown owns,
                // centred over the black surface.
                if let preRoll = viewModel.preRollMessage {
                    ProgressView(preRoll)
                        .tint(.white)
                        .foregroundStyle(.white)
                }
                // Status line over the picture's lower edge: the
                // remote owns transport, so this view adds no
                // buttons over the picture — Menu goes back (and
                // stops), Play/Pause toggles pause.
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
                        Text("Down: audio & subtitles · Up: restart stream · Menu: back")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.bottom, 32)
                            .transientOverlay(
                                shown: $hintShown, wake: hintWake,
                                pinned: viewModel.isLoading
                                    || viewModel.isBuffering
                                    || !viewModel.isPlaying)
                    }
                }
                .allowsHitTesting(false)
            } else {
                ProgressView("Loading \(data.channelName)…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
            if showingTracks {
                TVVlcTrackPanelV2(
                    load: { viewModel.trackSnapshot() },
                    selectAudio: { viewModel.selectAudioTrack($0) },
                    selectSubtitle: { viewModel.selectSubtitleTrack($0) },
                    onClose: { showingTracks = false })
            }
        }
        // The surface holds focus so the remote reaches
        // these; every press also wakes the hint for its
        // four seconds (TransientOverlayV2).
        // NOT focusable over the error screen (Eric,
        // Dec 11, 2026, force quit after a failed video):
        // the surface held focus and onMoveCommand ate
        // every remote move, so Retry, Details and Back
        // were unreachable behind it.
        .focusable((viewModel.errorMessage == nil || viewModel.isPlaying)
            && !showingTracks)
        .onExitCommand {
            if showingTracks {
                showingTracks = false
            } else {
                exiting = true
                viewModel.stop()
                dismiss()
            }
        }
        .onMoveCommand { direction in
            hintWake += 1
            if direction == .down, viewModel.isPlaying {
                showingTracks = true
            }
            if direction == .up, viewModel.isPlaying {
                viewModel.restartStream()
            }
        }
        .onTapGesture { hintWake += 1 }
        .onPlayPauseCommand {
            hintWake += 1
            viewModel.togglePlayPause()
        }
        .onChange(of: viewModel.isPlaying) { _, _ in hintWake += 1 }
        .onChange(of: viewModel.terminalStreamFailures) { _, count in
            // The iPhone contract on the TV (Dec 11, 2026):
            // one fresh VLC retry, then the native player,
            // then the error with its Details.
            guard allowFallback, !exiting, let failureBaseline else { return }
            switch LiveFallbackV2.step(
                terminalFailuresThisOpening: count - failureBaseline) {
            case .retrySamePlayer:
                viewModel.fallbackNoteForNextPlay =
                    "VLC failed every source once; this is the one fresh-session VLC retry (the proxy listener is health-checked first). If this fails too, the native player gets the same sources."
                Task {
                    await viewModel.retry(
                        vpnDetected: VpnMonitor.shared.isVpnDetected)
                }
            case .otherPlayer:
                avViewModel.fallbackNoteForNextPlay =
                    "VLC failed every source twice; the native player is the last engine tried. A truly raw .ts stream is a format it cannot decode, but panels often serve HLS behind a .ts address, so the try is honest."
                viewModel.stop()
                handedToAv = true
            case .showError:
                break
            }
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
                avViewModel.stop()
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
            Button("Details") { showDetails = true }
            Button("Back") { dismiss() }
        }
        .foregroundStyle(.white)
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
