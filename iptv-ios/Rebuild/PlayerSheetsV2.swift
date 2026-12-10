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
            .sheet(item: $center.activeSheet) { sheet in
                switch sheet {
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

/// The shared Details block: the diagnostic record as
/// monospaced text, plus Copy diagnostics.
private struct PlaybackDetailsV2: View {
    let diagnostic: PlayDiagnostic
    @State private var copied = false

    var body: some View {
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

// MARK: - Live AVPlayer sheet

struct LivePlayerSheetV2: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var center: PlaybackCenterV2
    @ObservedObject var model: LivePlayerModelV2
    let data: ChannelPlayDataV2
    @State private var stopped = false

    init(center: PlaybackCenterV2, data: ChannelPlayDataV2) {
        self.center = center
        self._model = ObservedObject(wrappedValue: center.livePlayer)
        self.data = data
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                Divider()
                statusArea
            }
            .navigationTitle(data.channelName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    AirPlayButton()
                }
                ToolbarItem(placement: .cancellationAction) {
                    // Minimize, not stop: dismissing the
                    // sheet leaves the stream playing under
                    // the mini-player in the Guide. Stop
                    // (below) is what ends the session.
                    Button("Minimize") { dismiss() }
                }
            }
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
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                Divider()
                statusArea
            }
            .navigationTitle(data.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    AirPlayButton()
                }
                ToolbarItem(placement: .cancellationAction) {
                    // Minimize, not stop (see the live
                    // sheet): Stop ends the session.
                    Button("Minimize") { dismiss() }
                }
            }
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

// MARK: - VLC film sheet

struct VlcFilmPlayerSheetV2: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var center: PlaybackCenterV2
    @ObservedObject var model: VlcFilmPlayerModelV2
    let data: FilmPlayDataV2
    @State private var stopped = false

    init(center: PlaybackCenterV2, data: FilmPlayDataV2) {
        self.center = center
        self._model = ObservedObject(wrappedValue: center.vlcFilmPlayer)
        self.data = data
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                Divider()
                statusArea
            }
            .navigationTitle(data.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        model.stop()
                        dismiss()
                    }
                }
            }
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
                    ProgressView("Starting film…")
                        .foregroundStyle(.white)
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
    @State private var stopped = false

    init(center: PlaybackCenterV2, data: ChannelPlayDataV2) {
        self.center = center
        self._model = ObservedObject(wrappedValue: center.vlcLivePlayer)
        self.data = data
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                Divider()
                statusArea
            }
            .navigationTitle(data.channelName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        model.stop()
                        dismiss()
                    }
                }
            }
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
                    ProgressView("Starting stream…")
                        .foregroundStyle(.white)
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
