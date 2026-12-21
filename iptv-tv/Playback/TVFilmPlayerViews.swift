// TVFilmPlayerViews.swift
//
// The Apple TV film players — M11c of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan). The live
// players' shape, for films, with the same honest
// contract: a terminal error wins over any player
// object, the diagnostic's failure summary goes on the
// screen itself (a photo of it is a complete failure
// report — there is no copy button on a remote), Retry
// starts a fresh session from the first source, and
// Menu/back leaves — and leaving stops, which is where
// the models force-save the exact exit point. No
// mini-player on TV, so no session outlives its cover.
//
// Transport is each engine's honest best:
//   - Native (AVKit VideoPlayer): the system player
//     owns it — scrubbing, skip, play/pause, subtitles
//     and audio selection are tvOS's own, exactly as a
//     TV film player should behave. This view adds no
//     controls over it, only the alternate-source
//     status line when there is one. Resume is the
//     model's seek when the item is ready.
//   - VLC (mkv/ts/webm and friends): libvlc has no
//     system transport to borrow, so the remote is
//     wired directly — Play/Pause toggles, left/right
//     skip thirty seconds (clamped, no seek while the
//     duration is unknown), and a status line carries
//     the playhead. No scrub bar is pretended: a
//     focusable slider over a VLC surface is a focus
//     trap with a progress bar painted on it.
//
// Starting either film player stops the other three
// models (TVApp owns all four), as the live pair
// already stop each other.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import AVKit

/// The film players' shared error screen: the plain
/// error, the diagnostic chain, Retry and Back — the
/// live players' error view, once, for both engines.
struct TVFilmErrorView: View {
    @Environment(\.dismiss) private var dismiss
    let error: String
    let diagnostic: PlayDiagnostic?
    let onRetry: () -> Void
    @State private var showDetails = false

    var body: some View {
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
            Button("Retry") { onRetry() }
                .buttonStyle(.borderedProminent)
            Button("Details") { showDetails = true }
            Button("Back") { dismiss() }
        }
        .foregroundStyle(.white)
        .sheet(isPresented: $showDetails) {
            NavigationStack {
                DiagnosticsTextViewV2(
                    title: "Playback details",
                    text: diagnostic?.text
                        ?? "No diagnostic record for this attempt.")
            }
        }
    }
}

// MARK: - Native film player

struct TVFilmPlayerView: View {
    @EnvironmentObject private var viewModel: FilmPlayerModelV2
    @EnvironmentObject private var vlcFilmPlayer: VlcFilmPlayerModelV2
    @EnvironmentObject private var livePlayer: LivePlayerModelV2
    @EnvironmentObject private var vlcLivePlayer: VlcLivePlayerModelV2

    /// The resolved play (TVRootView's presenter): values
    /// only, the view never touches the store.
    let play: TVFilmPlay

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // A terminal error wins over any player object
            // (AvPlayerSurfaceV2 — the Dec 10 blank-player
            // lesson, same as the live player).
            if AvPlayerSurfaceV2.decide(
                errorMessage: viewModel.errorMessage,
                hasPlayer: viewModel.player != nil) == .error,
               let error = viewModel.errorMessage {
                TVFilmErrorView(error: error, diagnostic: viewModel.diagnostic) {
                    Task { await viewModel.replay() }
                }
            } else if let player = viewModel.player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
                // Only a real status (an alternate source
                // playing, a fall-through in progress) goes
                // over the picture; the system transport
                // needs no hint line under it.
                if let status = viewModel.statusMessage {
                    VStack {
                        Spacer()
                        Text(status)
                            .font(.callout)
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(Color.black.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .padding(.bottom, 48)
                    }
                    .allowsHitTesting(false)
                }
            } else {
                ProgressView("Loading \(play.data.title)…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
        }
        .task {
            // Every presentation is a fresh play (the
            // cover's token says so): Play means from the
            // beginning, Resume means the saved place,
            // and no session survives a dismissal to be
            // resumed by accident.
            vlcFilmPlayer.stop()
            livePlayer.stop()
            vlcLivePlayer.stop()
            await viewModel.play(
                data: play.data,
                resumeFrom: play.resumeFrom,
                preferredSourceURL: play.preferredSourceURL,
                enabledSetProvided: true)
        }
        .onDisappear {
            // Leaving stops — and stop() force-saves the
            // exact exit point first (or deletes the row
            // within ten seconds of the end).
            viewModel.stop()
        }
    }
}

// MARK: - VLC film player

struct TVVlcFilmPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var viewModel: VlcFilmPlayerModelV2
    @EnvironmentObject private var filmPlayer: FilmPlayerModelV2
    @EnvironmentObject private var livePlayer: LivePlayerModelV2
    @EnvironmentObject private var vlcLivePlayer: VlcLivePlayerModelV2

    let play: TVFilmPlay
    @State private var transportShown = true
    @State private var transportWake = 0
    @State private var showingTracks = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let error = viewModel.errorMessage, !viewModel.isPlaying {
                TVFilmErrorView(error: error, diagnostic: viewModel.diagnostic) {
                    Task { await viewModel.replay() }
                }
            } else if viewModel.isFinished {
                finishedView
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
                transportLine
            } else {
                ProgressView("Loading \(play.data.title)…")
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
        // The surface itself holds focus so the remote's
        // left/right reach onMoveCommand; there is
        // nothing else focusable over a playing film, so
        // there is no trap to fall into — Menu still
        // dismisses the cover, as it does everywhere.
        // The error and finished screens own the remote
        // (Dec 11, 2026, the VLC live force-quit): a
        // focusable surface eating moves over buttons is
        // a trap, whatever the comment above once said.
        .focusable((viewModel.errorMessage == nil || viewModel.isPlaying)
            && !viewModel.isFinished && !showingTracks)
        .onExitCommand {
            // Menu closes the track panel first, playback
            // untouched; only a second Menu leaves.
            if showingTracks {
                showingTracks = false
            } else {
                viewModel.stop()
                dismiss()
            }
        }
        .onMoveCommand { direction in
            transportWake += 1
            switch direction {
            case .left:
                viewModel.seek(bySeconds: -TVFilmTransportLogic.skipSeconds)
            case .right:
                viewModel.seek(bySeconds: TVFilmTransportLogic.skipSeconds)
            case .down:
                if viewModel.isPlaying { showingTracks = true }
            default:
                break
            }
        }
        .onTapGesture { transportWake += 1 }
        .onPlayPauseCommand {
            transportWake += 1
            viewModel.togglePlayPause()
        }
        .onChange(of: viewModel.isPlaying) { _, _ in transportWake += 1 }
        .task {
            filmPlayer.stop()
            livePlayer.stop()
            vlcLivePlayer.stop()
            await viewModel.play(
                data: play.data,
                resumeFrom: play.resumeFrom,
                preferredSourceURL: play.preferredSourceURL)
        }
        .onDisappear {
            viewModel.stop()
        }
    }

    /// Title, playhead and the remote's contract, over
    /// the picture's lower edge. VLC has no system
    /// transport to summon, so the line IS the
    /// transport's face - but a face, not furniture
    /// (Eric, Dec 11, 2026, the pinned-hint sweep): up
    /// at the start, on every remote press, and while
    /// paused, loading, buffering or carrying a status;
    /// four seconds into clean playback the film gets
    /// the whole screen, and any press brings it back.
    private var transportLine: some View {
        VStack {
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 16) {
                    Image(systemName: viewModel.isPaused
                        ? "pause.fill" : "play.fill")
                    Text(play.data.title)
                        .font(.title3)
                        .bold()
                        .lineLimit(1)
                    if let progress = TVFilmTransportLogic.progressLabel(
                        position: viewModel.positionSeconds,
                        duration: viewModel.durationSeconds) {
                        Text(progress)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    Spacer(minLength: 0)
                }
                if viewModel.durationSeconds > 0 {
                    ProgressView(
                        value: min(viewModel.positionSeconds,
                                   viewModel.durationSeconds),
                        total: viewModel.durationSeconds)
                        .tint(.white)
                }
                Text(viewModel.statusMessage
                    ?? "Left / right skip 30 seconds · Down for audio & subtitles · Play/Pause pauses · Menu stops and saves your place")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(20)
            .background(Color.black.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 48)
            .padding(.bottom, 36)
        }
        .transientOverlay(
            shown: $transportShown, wake: transportWake,
            pinned: viewModel.isPaused || viewModel.isLoading
                || viewModel.isBuffering
                || viewModel.statusMessage != nil)
        .allowsHitTesting(false)
    }

    private var finishedView: some View {
        ContentUnavailableView {
            Label("Finished", systemImage: "checkmark.circle")
        } description: {
            Text(play.data.title)
        } actions: {
            Button("Play again") {
                // From the beginning, not replay(): the
                // last attempt's resume point is a place
                // in a film the user just finished.
                Task {
                    await viewModel.play(
                        data: play.data, resumeFrom: nil,
                        preferredSourceURL: play.preferredSourceURL)
                }
            }
            .buttonStyle(.borderedProminent)
            Button("Back") { dismiss() }
        }
        .foregroundStyle(.white)
    }
}
#endif // os(tvOS)
