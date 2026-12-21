#if os(iOS)
// PlayerSheetsV2.swift
//
// The v2 player sheets — Milestone 7 of the rebuild
// (docs/REBUILD.md B.5): ports of v1's PlayerView,
// VodPlayerView, VlcPlayerView and VlcLivePlayerView
// over the v2 models. The shapes are v1's — title,
// player area, status, Details, Stop — with the v1
// behaviours kept:
//
//   - AVPlayer sheets: AirPlay offered by the player's
//     own controls and an explicit route picker; Close
//     is "Minimize" (the session lives on under the
//     mini-player); Stop ends the session and the sheet
//     stays open with Play again; a failed play shows
//     Retry, which starts a fresh session from the
//     first origin.
//   - VLC sheets: the honest limits stated in the
//     sheet — no AirPlay video, no mini-player, Close
//     stops the play — plus the B1 "Native player
//     handoff" line once the probe lands.
//   - Every sheet shows the per-play diagnostic record
//     under "Details — what happened" with Copy
//     diagnostics (one shared view below, so the four
//     sheets can't drift on it).
//
// Playback itself is started by PlaybackCenterV2, not
// by these views: a sheet is a view of its model, and
// reopening one for the session already playing must
// not restart it (the mini-player's tap depends on
// that split).

import AVKit
import SwiftUI
import UIKit

/// Hosts the centre's active player sheet. ContentView
/// puts one of these behind the tab shell once the
/// centre exists; the sheet stacks over whatever the
/// tabs present (a detail sheet included), as v1's
/// detail-presented players stacked.
struct PlaybackSheetHostV2: View {
    @ObservedObject var center: PlaybackCenterV2

    var body: some View {
        Color.clear
            // Full screen, not a sheet (Eric, Dec 10: "the
            // video in the iOS version doesn't play full
            // screen"): a sheet is a form sheet on iPad and
            // a card with a status column under the video
            // on iPhone. Session ownership is unchanged —
            // the centre starts playback, this only presents.
            .fullScreenCover(item: $center.activeSheet) { sheet in
                switch sheet {
                case .opening(let opening):
                    PlayOpeningSheetV2(opening: opening) {
                        center.cancelPendingPlay()
                    }
                case .liveAVPlayer(let data):
                    LivePlayerSheetV2(center: center, data: data)
                case .liveVLC(let data):
                    VlcLivePlayerSheetV2(center: center, data: data)
                case .filmAVPlayer(let data):
                    FilmPlayerSheetV2(center: center, data: data)
                case .filmVLC(let data):
                    VlcFilmPlayerSheetV2(center: center, data: data)
                }
            }
    }
}

/// The opening shell (Dec 11, 2026): the tap on
/// screen while the store resolves origins and auth,
/// with a Cancel that retires the request - a slow
/// fetch can never pop a player in after it.
private struct PlayOpeningSheetV2: View {
    let opening: PlayOpeningV2
    let onCancel: () -> Void

    var body: some View {
        // Solid black like the player it becomes (Eric,
        // Dec 11, 2026, the transparent TV shell; the
        // phone shell had the same missing background).
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 20) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text(opening.title.isEmpty
                     ? "Opening…" : "Opening \(opening.title)…")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Button("Cancel", role: .cancel) { onCancel() }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
            .padding(32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The shared Details block: the diagnostic record as
/// monospaced text, plus Copy diagnostics.
private struct PlaybackDetailsV2: View {
    let diagnostic: PlayDiagnostic
    @State private var copied = false

    var body: some View {
        DisclosureGroup("Details — what happened") {
            CopyDiagnosticsButtonV2(text: diagnostic.text)
            ScrollView {
                Text(diagnostic.text)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 220)
            Button {
                UIPasteboard.general.string = diagnostic.text
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy diagnostics", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
        }
        .font(.subheadline)
    }
}

/// The "Source X of Y — tried Z" caption, shared by
/// the sheets whose models track attempts.
private struct SourceCountV2: View {
    let current: Int
    let total: Int
    let tried: Int

    var body: some View {
        Text("Source \(current) of \(total) — tried \(tried)")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}


/// The full-screen player chrome, one shape for all four
/// engines: video edge to edge on black, a top bar
/// (close/minimize, title, AirPlay where it exists,
/// Details), an error/status banner when there is one,
/// and everything that used to eat the column under the
/// video — diagnostics, source count, Stop, Retry —
/// behind the Details button, reachable without leaving
/// playback. On iPhone the scene is asked for landscape
/// on the way in and portrait on the way out (the app
/// already allows both); iPad keeps whatever orientation
/// it is in, full screen either way.
struct PlayerFullScreenV2<Content: View, Controls: View, Status: View>: View {
    let title: String
    let closeLabel: String
    let showsAirPlay: Bool
    var banner: String?
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let status: () -> Status
    @State private var showingDetails = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            Group {
                VStack(spacing: 0) {
                    HStack(spacing: 16) {
                        Button(closeLabel) { onClose() }
                            .font(.subheadline.weight(.semibold))
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        controls()
                        if showsAirPlay { AirPlayButton().frame(width: 36, height: 36) }
                        Button {
                            showingDetails = true
                        } label: {
                            Image(systemName: "info.circle")
                        }
                        .accessibilityLabel("Playback details")
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.55))
                    Spacer()
                    if let banner {
                        Text(banner)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.black.opacity(0.65))
                    }
                }
            }
        }
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                ScrollView { status() }
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingDetails = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        .onAppear { requestOrientation(landscape: true) }
        .onDisappear { requestOrientation(landscape: false) }
    }

    private func requestOrientation(landscape: Bool) {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first
        else { return }
        scene.requestGeometryUpdate(
            .iOS(interfaceOrientations: landscape ? .landscape : .portrait))
    }
}

// MARK: - Live AVPlayer sheet

struct LivePlayerSheetV2: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var center: PlaybackCenterV2
    @ObservedObject var model: LivePlayerModelV2
    let data: ChannelPlayDataV2
    @State private var stopped = false
    @State private var showingSources = false

    init(center: PlaybackCenterV2, data: ChannelPlayDataV2) {
        self.center = center
        self._model = ObservedObject(wrappedValue: center.livePlayer)
        self.data = data
    }

    var body: some View {
        PlayerFullScreenV2(
            title: data.channelName, closeLabel: "Minimize",
            showsAirPlay: true,
            banner: model.errorMessage ?? model.statusMessage,
            onClose: { dismiss() }
        ) {
            playerArea
        } controls: {
            Button("Restart") { model.restartStream() }
                .font(.subheadline.weight(.semibold))
        } status: {
            statusArea
        }
    }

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
                    center.startChannel(data: data)
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
        } else if AvPlayerSurfaceV2.decide(
            errorMessage: model.errorMessage,
            hasPlayer: model.player != nil) == .error {
            // Terminal error wins over a dead player
            // (AvPlayerSurfaceV2); the plain error, Retry
            // and Details are in the status area below.
            ContentUnavailableView {
                Label("Couldn't play", systemImage: "exclamationmark.triangle")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
        } else if let player = model.player {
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

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status = model.statusMessage {
                Label(status, systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button {
                    stopped = false
                    Task { await model.retry(vpnDetected: VpnMonitor.shared.isVpnDetected) }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                if data.origins.count > 1 {
                    Button {
                        showingSources = true
                    } label: {
                        Label("Try another source", systemImage: "list.bullet")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            if let diagnostic = model.diagnostic {
                PlaybackDetailsV2(diagnostic: diagnostic)
            }
            if model.originCount > 1 {
                SourceCountV2(
                    current: model.currentOriginNumber,
                    total: model.originCount, tried: model.triedOrigins)
            }
            if model.isPlaying, !stopped {
                Button(role: .destructive) {
                    model.stop()
                    stopped = true
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.isLoading, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
        .sheet(isPresented: $showingSources) {
            NavigationStack {
                OriginPickerV2(data: data, diagnostic: model.diagnostic) { chosen in
                    stopped = false
                    center.startChannel(data: chosen)
                }
            }
        }
    }
}

// MARK: - Film AVPlayer sheet

struct FilmPlayerSheetV2: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var center: PlaybackCenterV2
    @ObservedObject var model: FilmPlayerModelV2
    let data: FilmPlayDataV2
    @State private var stopped = false

    init(center: PlaybackCenterV2, data: FilmPlayDataV2) {
        self.center = center
        self._model = ObservedObject(wrappedValue: center.filmPlayer)
        self.data = data
    }

    var body: some View {
        PlayerFullScreenV2(
            title: data.title, closeLabel: "Minimize",
            showsAirPlay: true,
            banner: model.errorMessage ?? model.statusMessage,
            onClose: { dismiss() }
        ) {
            playerArea
        } controls: {
            EmptyView()
        } status: {
            statusArea
        }
    }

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
                    Task { await model.replay() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
        } else if AvPlayerSurfaceV2.decide(
            errorMessage: model.errorMessage,
            hasPlayer: model.player != nil) == .error {
            // Terminal error wins over a dead player
            // (AvPlayerSurfaceV2); the plain error, Retry
            // and Details are in the status area below.
            ContentUnavailableView {
                Label("Couldn't play", systemImage: "exclamationmark.triangle")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
        } else if let player = model.player {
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

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status = model.statusMessage {
                Label(status, systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            if let diagnostic = model.diagnostic {
                PlaybackDetailsV2(diagnostic: diagnostic)
            }
            if model.originCount > 1 {
                SourceCountV2(
                    current: model.currentOriginNumber,
                    total: model.originCount, tried: model.triedOrigins)
            }
            if model.isPlaying, !stopped {
                Button(role: .destructive) {
                    model.stop()
                    stopped = true
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.isLoading, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}

/// The VLC film transport (Eric, Dec 10, 2026 23:11
/// EST: "why doesn't this Film have any controls?" -
/// the video played fine; the sheet offered one small
/// play/pause icon in the top bar and nothing else, no
/// scrub, no skips, no time, while the model had seek
/// and a playhead all along for the TV). Always on
/// screen at the bottom, like the TV's transport line:
/// VLC has no system controls to summon with a tap, so
/// hiding these behind one would just move the bug.
/// Scrubbing seeks on release through the same clamped
/// fraction seek as the skips - proxy Range does the
/// work, exactly as a resume does. Audio and subtitle
/// tracks are NOT here: libvlc track selection is its
/// own slice, named in the queue rather than faked.
struct VlcTransportBarV2: View {
    @ObservedObject var model: VlcFilmPlayerModelV2
    @State private var scrubbing: Double?

    private func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    var body: some View {
        VStack(spacing: 6) {
            if model.isBuffering {
                Label("Buffering…", systemImage: "hourglass")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.65), in: Capsule())
            }
            HStack(spacing: 22) {
                Button { model.seek(bySeconds: -10) } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title3)
                }
                .accessibilityLabel("Back 10 seconds")
                Button { model.togglePlayPause() } label: {
                    Image(systemName: model.isPaused || !model.isPlaying
                        ? "play.fill" : "pause.fill")
                        .font(.title)
                }
                .accessibilityLabel(model.isPaused ? "Play" : "Pause")
                Button { model.seek(bySeconds: 10) } label: {
                    Image(systemName: "goforward.10")
                        .font(.title3)
                }
                .accessibilityLabel("Forward 10 seconds")
                Text(clock(scrubbing ?? model.positionSeconds))
                    .font(.caption.monospacedDigit())
                Slider(
                    value: Binding(
                        get: { scrubbing ?? min(model.positionSeconds,
                                                max(model.durationSeconds, 1)) },
                        set: { scrubbing = $0 }),
                    in: 0...max(model.durationSeconds, 1)
                ) { editing in
                    if !editing, let target = scrubbing {
                        model.seek(toSeconds: target)
                        scrubbing = nil
                    }
                }
                .disabled(model.durationSeconds <= 0)
                Text(model.durationSeconds > 0
                    ? clock(model.durationSeconds) : "--:--")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }
}

// MARK: - VLC film sheet

struct VlcFilmPlayerSheetV2: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var center: PlaybackCenterV2
    @ObservedObject var model: VlcFilmPlayerModelV2
    let data: FilmPlayDataV2
    @State private var showingTracks = false
    @State private var stopped = false

    init(center: PlaybackCenterV2, data: FilmPlayDataV2) {
        self.center = center
        self._model = ObservedObject(wrappedValue: center.vlcFilmPlayer)
        self.data = data
    }

    var body: some View {
        PlayerFullScreenV2(
            title: data.title, closeLabel: "Close",
            showsAirPlay: false,
            banner: model.errorMessage ?? model.statusMessage,
            onClose: { model.stop(); dismiss() }
        ) {
            playerArea
        } controls: {
            Button { model.togglePlayPause() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
            Button("Tracks") { showingTracks = true }
                .font(.subheadline.weight(.semibold))
        } status: {
            statusArea
        }
        .sheet(isPresented: $showingTracks) {
            NavigationStack {
                VlcTrackPickerV2(
                    load: { model.trackSnapshot() },
                    selectAudio: { model.selectAudioTrack($0) },
                    selectSubtitle: { model.selectSubtitleTrack($0) })
                .navigationTitle("Audio & subtitles")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingTracks = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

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
                    Task { await model.replay() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
        } else {
            ZStack {
                VlcVideoSurface { view in
                    model.attachDrawable(view)
                }
                if model.isLoading {
                    ProgressView(model.preRollMessage ?? "Starting film…")
                        .foregroundStyle(.white)
                }
                VStack {
                    Spacer()
                    VlcTransportBarV2(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        }
    }

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status = model.statusMessage {
                Label(status, systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            Text("This title plays in the VLC player. VLC playback can't be sent to AirPlay, and there's no mini-player for it — closing this sheet stops the film. Your place is saved either way.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let verdict = model.bridgeVerdict {
                Label("Native player handoff: \(verdict.line)", systemImage: "airplayvideo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let diagnostic = model.diagnostic {
                PlaybackDetailsV2(diagnostic: diagnostic)
            }
            if model.originCount > 1 {
                SourceCountV2(
                    current: model.currentOriginNumber,
                    total: model.originCount, tried: model.triedOrigins)
            }
            if model.isPlaying, !stopped {
                Button(role: .destructive) {
                    model.stop()
                    stopped = true
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.isLoading, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}

// MARK: - VLC live sheet

struct VlcLivePlayerSheetV2: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var center: PlaybackCenterV2
    @ObservedObject var model: VlcLivePlayerModelV2
    let data: ChannelPlayDataV2
    @State private var showingTracks = false
    @State private var stopped = false

    init(center: PlaybackCenterV2, data: ChannelPlayDataV2) {
        self.center = center
        self._model = ObservedObject(wrappedValue: center.vlcLivePlayer)
        self.data = data
    }

    var body: some View {
        PlayerFullScreenV2(
            title: data.channelName, closeLabel: "Close",
            showsAirPlay: false,
            banner: model.errorMessage ?? model.statusMessage,
            onClose: { model.stop(); dismiss() }
        ) {
            playerArea
        } controls: {
            Button { model.togglePlayPause() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
            Button("Tracks") { showingTracks = true }
                .font(.subheadline.weight(.semibold))
        } status: {
            statusArea
        }
        .sheet(isPresented: $showingTracks) {
            NavigationStack {
                VlcTrackPickerV2(
                    load: { model.trackSnapshot() },
                    selectAudio: { model.selectAudioTrack($0) },
                    selectSubtitle: { model.selectSubtitleTrack($0) })
                .navigationTitle("Audio & subtitles")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingTracks = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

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
                    center.startChannel(data: data)
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
        } else {
            ZStack {
                VlcVideoSurface { view in
                    model.attachDrawable(view)
                }
                if model.isLoading {
                    ProgressView(model.preRollMessage ?? "Starting stream…")
                        .foregroundStyle(.white)
                }
                // Live has no scrub, but it has controls:
                // pause where a thumb expects it, and the
                // buffering truth (Dec 10, 2026).
                VStack {
                    Spacer()
                    HStack(spacing: 18) {
                        Button { model.togglePlayPause() } label: {
                            Image(systemName: model.isPlaying
                                ? "pause.fill" : "play.fill")
                                .font(.title)
                        }
                        .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
                        if model.isBuffering {
                            Label("Buffering…", systemImage: "hourglass")
                                .font(.caption.weight(.semibold))
                        }
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.65),
                                in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        }
    }

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status = model.statusMessage {
                Label(status, systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button {
                    stopped = false
                    Task { await model.retry(vpnDetected: VpnMonitor.shared.isVpnDetected) }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            Text("This channel plays in the VLC player (its stream is a raw .ts file, which the native player can't decode). VLC playback can't be sent to AirPlay, and there's no mini-player for it — closing this sheet stops the stream.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let verdict = model.bridgeVerdict {
                Label("Native player handoff: \(verdict.line)", systemImage: "airplayvideo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let diagnostic = model.diagnostic {
                PlaybackDetailsV2(diagnostic: diagnostic)
            }
            if model.originCount > 1 {
                SourceCountV2(
                    current: model.currentOriginNumber,
                    total: model.originCount, tried: model.triedOrigins)
            }
            if model.isPlaying, !stopped {
                Button(role: .destructive) {
                    model.stop()
                    stopped = true
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.isLoading, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}

// MARK: - Mini-player slot

/// The mini-player's fixed-height slot, pinned at the
/// bottom of the Guide (live) and On Demand (film)
/// while an AVPlayer session is active — v1's shape
/// (MiniPlayerView): the slot is always exactly
/// miniPlayerHeight tall while it exists, and its
/// appearance / disappearance is animated, so starting
/// or stopping playback slides the list instead of
/// jumping it. A new session always starts expanded.
///
/// One v1 behaviour is NOT re-wired yet: scroll
/// collapse (the bar hiding on scroll down). v1's grid
/// fed the collapse from its scroll-offset callback;
/// the v2 grid (GuideGridViewV2, M4) exposes no offset
/// feed, and adding one touches its Equatable gate —
/// a grid change, not a player change. The collapse
/// binding is the parent's to drive (v1's shape: the
/// host owned the @State), so when the grid grows the
/// feed, the wiring is the parent's scroll handler
/// writing the binding — nothing here changes.
struct MiniPlayerSlotV2<Model: MiniPlayerControlling>: View {
    @ObservedObject var model: Model
    @Binding var collapsed: Bool
    let onOpenPlayer: () -> Void

    var body: some View {
        Group {
            if model.isActive, let title = model.currentTitle {
                MiniPlayerView(
                    title: title,
                    isPlaying: model.isPlaying,
                    isLoading: model.isLoading,
                    onTogglePlayPause: { model.togglePlayPause() },
                    onStop: { model.stop() },
                    onOpenPlayer: onOpenPlayer
                )
                .frame(height: miniPlayerHeight)
                .opacity(collapsed ? 0 : 1)
                .offset(y: collapsed ? miniPlayerHeight : 0)
                .allowsHitTesting(!collapsed)
                .clipped()
                .animation(.easeOut(duration: 0.2), value: collapsed)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.isActive)
        .onChange(of: model.isActive) { _, isActive in
            // A new session starts expanded: a bar
            // collapsed by scrolling the previous
            // session must not come back hidden.
            if isActive { collapsed = false }
        }
    }
}

// MARK: - AirPlay route picker (moved from v1's
// PlayerView.swift at M10)

/// The system AirPlay / output route picker, as a SwiftUI view.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        AVRoutePickerView()
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

#endif // os(iOS)
