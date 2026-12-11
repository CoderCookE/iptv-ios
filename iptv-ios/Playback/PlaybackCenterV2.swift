#if os(iOS)
// PlaybackCenterV2.swift
//
// The v2 playback centre — Milestone 7 of the rebuild
// (docs/REBUILD.md B.5). ContentView owns exactly one,
// built on the v2 container; it owns the one
// PlaybackService and the four player models (live /
// film × AVPlayer / VLC), and it is the only place
// that decides WHICH model a play goes to:
//
//   - a channel routes by LivePlaybackRouting over its
//     play data's origins (the first origin decides);
//   - a film routes by PlaybackSessionV2's engine over
//     its play-ready sources (the first playable source
//     in try order decides);
//   - starting a play stops the other models, so two
//     players never play over each other (v1 enforced
//     this in each sheet's .task; here it is structural
//     — there is one door);
//   - reopening the sheet for the AVPlayer session
//     already playing (the mini-player's tap) presents
//     the sheet WITHOUT restarting the model — the
//     sheet and the bar are two views of one player and
//     one proxy session, as in v1.
//
// The sheets themselves are presented from here
// (activeSheet, hosted by PlaybackSheetHostV2 at the
// app shell), so a Play tap in a detail sheet — itself
// presented from a tab — stacks the player over it,
// the way v1's detail-presented players stacked.

import Combine
import Foundation
import SwiftData

/// Which player sheet is up, with the play data it
/// renders. The data rides along so a sheet never has
/// to re-read the store to draw its title / sources.
enum PlaybackSheetV2: Identifiable {
    /// The tap, on screen before the store answers
    /// (Dec 11, 2026 zombie presentation, PlayRequestGateV2).
    case opening(PlayOpeningV2)
    case liveAVPlayer(ChannelPlayDataV2)
    case liveVLC(ChannelPlayDataV2)
    case filmAVPlayer(FilmPlayDataV2)
    case filmVLC(FilmPlayDataV2)

    var id: String {
        switch self {
        case .opening(let opening): return opening.id
        case .liveAVPlayer(let data): return "live-av|\(data.channelKey)"
        case .liveVLC(let data): return "live-vlc|\(data.channelKey)"
        case .filmAVPlayer(let data): return "film-av|\(data.filmKey)"
        case .filmVLC(let data): return "film-vlc|\(data.filmKey)"
        }
    }
}

/// What the mini-player slot needs from a player
/// model (v1's MiniPlayerView contract): the two
/// AVPlayer models conform; the VLC models never
/// appear in a mini-player (no mini-player for VLC —
/// closing its sheet stops the play, as its sheet
/// says).
protocol MiniPlayerControlling: ObservableObject {
    var currentTitle: String? { get }
    var currentKey: String { get }
    var isPlaying: Bool { get }
    var isLoading: Bool { get }
    var isActive: Bool { get }
    func togglePlayPause()
    func stop()
}

extension LivePlayerModelV2: MiniPlayerControlling {}
extension FilmPlayerModelV2: MiniPlayerControlling {}

@MainActor
final class PlaybackCenterV2: ObservableObject {
    /// The store seam every model shares.
    let service: PlaybackService
    let livePlayer: LivePlayerModelV2
    let filmPlayer: FilmPlayerModelV2
    let vlcFilmPlayer: VlcFilmPlayerModelV2
    let vlcLivePlayer: VlcLivePlayerModelV2

    /// The player sheet currently presented, if any.
    @Published var activeSheet: PlaybackSheetV2?

    /// Bounded live fallback state (LiveFallbackV2), the
    /// iPhone half TV already had: failures counted from
    /// this opening's baseline, one fresh-session retry,
    /// then VLC, never a loop. Eric, Dec 10, 2026: an
    /// iOS channel died CoreMedia -12971 in 3 seconds
    /// and dead-ended, because only TVPlayerView listened
    /// for terminal failures and iOS had the audio-only
    /// hand-off alone.
    private var liveFailureBaseline: Int?
    private var liveFallbackData: ChannelPlayDataV2?
    /// The VLC-first opening's own baseline (Dec 11,
    /// 2026): set only when routing chose VLC, cleared
    /// by every hand-off, so the two engines can hand a
    /// channel over once and never bounce it.
    private var vlcFailureBaseline: Int?
    private var vlcFallbackData: ChannelPlayDataV2?
    private var cancellables: Set<AnyCancellable> = []
    /// The shared pending-play gate (PlayRequestGateV2).
    /// This centre had no generation at all before
    /// Dec 11, 2026: two taps raced and the slower
    /// store fetch won the sheet.
    private var gate = PlayRequestGateV2()

    /// The user left a pending play (Cancel on the
    /// opening shell). Only the shell goes; a player
    /// already standing is not this call's to close.
    func cancelPendingPlay() {
        gate.cancelPending()
        if case .opening = activeSheet { activeSheet = nil }
    }

    private func shellStanding(_ token: Int) -> Bool {
        guard gate.isCurrent(token),
              case .opening(let opening) = activeSheet
        else { return false }
        return opening.token == token
    }

    init(container: ModelContainer) {
        let service = PlaybackService(container: container)
        self.service = service
        livePlayer = LivePlayerModelV2(service: service)
        filmPlayer = FilmPlayerModelV2(service: service)
        vlcFilmPlayer = VlcFilmPlayerModelV2(service: service)
        vlcLivePlayer = VlcLivePlayerModelV2(service: service)
        // The QuickTime-logo road (Dec 10): AVPlayer
        // ready but audio-only past the grace period
        // hands the same channel to VLC, sheet and all.
        livePlayer.onAudioOnly = { [weak self] data in
            guard let self else { return }
            self.livePlayer.stop()
            self.activeSheet = .liveVLC(data)
            let vpnDetected = VpnMonitor.shared.isVpnDetected
            Task { await self.vlcLivePlayer.play(data: data, vpnDetected: vpnDetected) }
        }
        livePlayer.$terminalStreamFailures
            .dropFirst()
            .sink { [weak self] count in
                Task { @MainActor in
                    self?.liveTerminalFailure(count: count)
                }
            }
            .store(in: &cancellables)
        vlcLivePlayer.$terminalStreamFailures
            .dropFirst()
            .sink { [weak self] count in
                Task { @MainActor in
                    self?.vlcTerminalFailure(count: count)
                }
            }
            .store(in: &cancellables)
    }

    /// A VLC-first channel that terminally failed (Eric,
    /// Dec 11, 2026 00:13 EST: opening, buffering, error
    /// in the same second, one origin, dead end). The
    /// same bounded contract as AVPlayer's: one
    /// fresh-session VLC retry, then the native player,
    /// then the error. A raw .ts is the format AVPlayer
    /// refuses outright, so the native try will often
    /// refuse too - but panels serve HLS and redirects
    /// behind .ts addresses often enough that the try is
    /// honest, and its diagnostics name the stage either
    /// way. No baseline is set for that try: it is the
    /// last engine, never a loop back.
    private func vlcTerminalFailure(count: Int) {
        guard let baseline = vlcFailureBaseline,
              let data = vlcFallbackData,
              vlcLivePlayer.lastPlayData?.channelKey == data.channelKey
        else { return }
        switch LiveFallbackV2.step(
            terminalFailuresThisOpening: count - baseline) {
        case .retrySamePlayer:
            vlcLivePlayer.fallbackNoteForNextPlay =
                "VLC failed every source once; this is the one fresh-session VLC retry (the proxy listener is health-checked and restarted first if it died). If this fails too, the native player gets the same sources."
            let vpnDetected = VpnMonitor.shared.isVpnDetected
            Task { await vlcLivePlayer.retry(vpnDetected: vpnDetected) }
        case .otherPlayer:
            vlcFailureBaseline = nil
            vlcFallbackData = nil
            livePlayer.fallbackNoteForNextPlay =
                "VLC failed every source twice (the opening and one fresh-session retry); the native player is the last engine tried. A truly raw .ts stream is a format it cannot decode, but panels often serve HLS or a redirect behind a .ts address, so the try is honest - and if it refuses, that is why nothing else follows. No remuxer exists in the app to offer."
            vlcLivePlayer.stop()
            activeSheet = .liveAVPlayer(data)
            let vpnDetected = VpnMonitor.shared.isVpnDetected
            Task { await livePlayer.play(data: data, vpnDetected: vpnDetected) }
        case .showError:
            break
        }
    }

    /// One terminal AVPlayer failure for the channel this
    /// opening is about. A failure for a channel Eric has
    /// already left is not this opening's to act on.
    private func liveTerminalFailure(count: Int) {
        guard let baseline = liveFailureBaseline,
              let data = liveFallbackData,
              livePlayer.lastPlayData?.channelKey == data.channelKey
        else { return }
        switch LiveFallbackV2.step(
            terminalFailuresThisOpening: count - baseline) {
        case .retrySamePlayer:
            livePlayer.fallbackNoteForNextPlay =
                "The native player failed every source once; this is the one fresh-session retry. If this fails too, VLC gets the same sources."
            let vpnDetected = VpnMonitor.shared.isVpnDetected
            Task { await livePlayer.retry(vpnDetected: vpnDetected) }
        case .otherPlayer:
            liveFailureBaseline = nil
            liveFallbackData = nil
            vlcLivePlayer.fallbackNoteForNextPlay =
                "The native player failed every source twice (the opening and one fresh-session retry); VLC is the last engine tried."
            livePlayer.stop()
            activeSheet = .liveVLC(data)
            let vpnDetected = VpnMonitor.shared.isVpnDetected
            Task { await vlcLivePlayer.play(data: data, vpnDetected: vpnDetected) }
        case .showError:
            break
        }
    }

    // MARK: - Channels

    /// Play a channel by key: fetch its play data, then
    /// route it. The detail sheet's Play button calls
    /// this; the fetch is the service's one indexed
    /// origins read (B.5).
    func playChannel(channelKey: String, name: String = "") async {
        let token = gate.begin()
        activeSheet = .opening(PlayOpeningV2(token: token, title: name))
        let data = await service.channelPlayData(channelKey: channelKey)
        // Cancelled, superseded, or the shell dismissed
        // under us: present nothing, ever.
        guard shellStanding(token) else { return }
        gate.finish(token)
        startChannel(data: data)
    }

    /// Route a channel's play data to its engine's
    /// model and present that model's sheet. Reopening
    /// the channel the AVPlayer model is already
    /// playing only presents the sheet (see the header).
    func startChannel(data: ChannelPlayDataV2) {
        gate.cancelPending()
        let engine = LivePlaybackRouting.engine(forOrigins: data.origins)
        if engine == .avPlayer, livePlayer.isActive,
           livePlayer.currentKey == data.channelKey {
            activeSheet = .liveAVPlayer(data)
            return
        }
        filmPlayer.stop()
        vlcFilmPlayer.stop()
        let vpnDetected = VpnMonitor.shared.isVpnDetected
        switch engine {
        case .avPlayer:
            vlcLivePlayer.stop()
            vlcFailureBaseline = nil
            vlcFallbackData = nil
            liveFailureBaseline = livePlayer.terminalStreamFailures
            liveFallbackData = data
            activeSheet = .liveAVPlayer(data)
            Task { await livePlayer.play(data: data, vpnDetected: vpnDetected) }
        case .vlc:
            liveFailureBaseline = nil
            liveFallbackData = nil
            vlcFailureBaseline = vlcLivePlayer.terminalStreamFailures
            vlcFallbackData = data
            livePlayer.stop()
            activeSheet = .liveVLC(data)
            Task { await vlcLivePlayer.play(data: data, vpnDetected: vpnDetected) }
        }
    }

    /// The mini-player's tap on a live session: present
    /// the sheet for the session already playing,
    /// without restarting it.
    func reopenLive() {
        guard livePlayer.isActive, let data = livePlayer.lastPlayData else { return }
        activeSheet = .liveAVPlayer(data)
    }

    // MARK: - Films

    /// Play a film by key: fetch its play data under
    /// the caller's enabled set (the On Demand tab's
    /// filter set — nil tries every source), then route
    /// it. `resumeFrom` is the saved position for a
    /// Resume tap, nil for an ordinary Play.
    func playFilm(
        filmKey: String,
        enabledSourceIds: Set<String>?,
        resumeFrom: Double?,
        preferredSourceURL: String? = nil,
        title: String = ""
    ) async {
        let token = gate.begin()
        activeSheet = .opening(PlayOpeningV2(token: token, title: title))
        let data = await service.filmPlayData(
            filmKey: filmKey,
            enabledSourceIds: enabledSourceIds,
            vpnDetected: VpnMonitor.shared.isVpnDetected)
        guard shellStanding(token) else { return }
        gate.finish(token)
        startFilm(
            data: data, resumeFrom: resumeFrom,
            preferredSourceURL: preferredSourceURL,
            enabledSetProvided: enabledSourceIds != nil)
    }

    /// Route a film's play data by the session engine
    /// and present the sheet. A film nothing routes to
    /// (no playable source at all) still presents the
    /// AVPlayer film sheet: its model's refusal wording
    /// — VPN-locked, switched off, or no playable file,
    /// from the play data — is the honest answer, and
    /// the sheet is where v1 showed it.
    func startFilm(
        data: FilmPlayDataV2,
        resumeFrom: Double?,
        preferredSourceURL: String?,
        enabledSetProvided: Bool
    ) {
        gate.cancelPending()
        let engine = PlaybackSessionV2.engine(
            sources: data.sources, preferredSourceURL: preferredSourceURL)
        if engine == .avPlayer, filmPlayer.isActive,
           filmPlayer.currentKey == data.filmKey {
            activeSheet = .filmAVPlayer(data)
            return
        }
        livePlayer.stop()
        vlcLivePlayer.stop()
        switch engine {
        case .vlc:
            filmPlayer.stop()
            activeSheet = .filmVLC(data)
            Task {
                await vlcFilmPlayer.play(
                    data: data, resumeFrom: resumeFrom,
                    preferredSourceURL: preferredSourceURL)
            }
        case .avPlayer, nil:
            vlcFilmPlayer.stop()
            activeSheet = .filmAVPlayer(data)
            Task {
                await filmPlayer.play(
                    data: data, resumeFrom: resumeFrom,
                    preferredSourceURL: preferredSourceURL,
                    enabledSetProvided: enabledSetProvided)
            }
        }
    }

    /// The mini-player's tap on a film session: present
    /// the sheet for the session already playing.
    func reopenFilm() {
        guard filmPlayer.isActive, let data = filmPlayer.lastPlayData else { return }
        activeSheet = .filmAVPlayer(data)
    }
}
#endif // os(iOS)
