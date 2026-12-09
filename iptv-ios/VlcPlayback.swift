// tvOS: the film player (V1) stays iPhone / iPad-only — its
// sections below are guarded os(iOS). The live player (V2)
// compiles on tvOS too, against TVVLCKit (see Podfile), and
// TVVlcPlayerView in the TV target is its screen there. The
// routing tables themselves (PlaybackRouting /
// LivePlaybackRouting) are platform-free and live in
// Models.swift / StreamOrigin.swift.
#if os(iOS) || os(tvOS)
// VlcPlayback.swift
//
// The VLC player — MobileVLCKit — for the formats AVPlayer
// can't decode: MKV, TS, AVI, MPG/MPEG and WEBM film sources
// (V1), and live .ts channels (V2, below the film player).
//
// Same shape as the AVPlayer players, deliberately:
//   - The player only ever plays LOCAL PROXY URLs, never an
//     upstream URL, so each source's Referer / User-Agent /
//     Authorization is sent by the local proxy and every play
//     lands in the proxy log and the per-play diagnostic
//     record (PlayDiagnostics), exactly as AVPlayer plays do.
//   - Sources are tried in order and the UI says plainly when
//     a later source is what got it playing.
//   - Film resume parity with VodPlayerViewModel: the
//     position is saved to the same VodResume rows about once
//     a second while playing, Resume seeks to the saved
//     position, a film watched to within the last 10 seconds
//     has its row deleted, and Stop saves the final position
//     first.
//
// The honest limits, stated in the sheets themselves: VLC
// playback has no mini-player (closing the sheet stops the
// film) and no AirPlay video (the VLC renderer can't hand
// its video to AirPlay the way AVPlayer can).
//
// On tvOS the same live view model drives TVVlcPlayerView
// (in the iptv-tv target): full-screen, remote transport,
// Menu leaves and stops. The B1 bridge probe stays iOS-only
// — the native-player handoff it advises is an iOS question;
// on TV, VLC is simply the player for these channels.

import Combine
import SwiftUI
import SwiftData
import UIKit
#if os(iOS)
import MobileVLCKit
#elseif os(tvOS)
import TVVLCKit
#endif

// MARK: - Startup failure policy (both VLC players)

/// The player states, mirrored as a plain enum so the
/// startup-failure decision is testable without VLCKit types.
enum VlcPlayerStateClass: String {
    case opening, buffering, playing, paused, stopped, ended, error, unknown
}

/// When a VLC play counts as failed at startup. The Dec 8
/// "2 Guns" diagnostics are the reason this exists: the play
/// recorded "Trying source", the player never reached
/// .playing, no .error ever arrived, and the sheet sat in
/// its loading state forever — the old delegate treated
/// .stopped / .ended as no-ops, ignored play()'s return
/// value, and had no timeout, so a silent startup failure
/// had no path to the fall-through logic at all. The rules:
/// - MobileVLCKit's play() returns nothing, so a silently
///   refused play can only be caught by the timeout below.
/// - .stopped or .ended before the first .playing is a
///   failed open (libvlc reports some failed opens as a
///   stop, not an error).
/// - If neither .playing nor a failure arrives within
///   `timeoutSeconds` of play(), the origin is failed by
///   the watchdog and the next one is tried.
enum VlcStartupPolicy {
    /// Long enough for a cold Xtream panel to answer through
    /// the local proxy; short enough that a dead source
    /// doesn't strand the sheet. A state change of any kind
    /// doesn't reset it — only .playing cancels it — because
    /// .opening / .buffering are exactly the states a stalled
    /// open sits in.
    static let timeoutSeconds: TimeInterval = 30

    static func isStartupFailure(_ state: VlcPlayerStateClass, hasPlayed: Bool) -> Bool {
        !hasPlayed && (state == .stopped || state == .ended)
    }

    static func stateClass(of state: VLCMediaPlayerState) -> VlcPlayerStateClass {
        switch state {
        case .opening: return .opening
        case .buffering: return .buffering
        case .playing: return .playing
        case .paused: return .paused
        case .stopped: return .stopped
        case .ended: return .ended
        case .error: return .error
        @unknown default: return .unknown
        }
    }
}

// MARK: - Film player view model

#if os(iOS)
@MainActor
final class VlcVodPlayerViewModel: NSObject, ObservableObject {
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    /// Plain-language status, e.g. "Playing from an alternate source (2 of 3)".
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    /// The per-play diagnostic record, same shape as the
    /// AVPlayer players' (see PlayDiagnostics).
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?

    /// The B1 bridge probe's verdict for the origin now
    /// playing (see NativePlayerBridge.swift) — advisory in
    /// this milestone: it fills the sheet's "Native player
    /// handoff" line and a diagnostic step, and changes no
    /// playback behaviour.
    @Published private(set) var bridgeVerdict: BridgeVerdict?
    private var probeTask: Task<Void, Never>?
    private var probedOriginIndex: Int?
    private var currentPlayURL: URL?

    private var mediaPlayer: VLCMediaPlayer?
    private weak var drawableView: UIView?
    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    private var film: VodFilm?
    private var resumeFrom: Double?
    private var didSeekToResume = false
    private var modelContext: ModelContext?
    private var lastResumeSave = Date.distantPast
    /// Set when play() is called before the surface view
    /// exists; attachDrawable then starts the play.
    private var pendingPlay = false
    /// True once the current origin has reached .playing —
    /// the startup-failure decision's memory (a .stopped
    /// after playing is a normal end; before it, a failure).
    private var hasPlayed = false
    /// Bumped on every tryOrigin / stop, so a startup
    /// watchdog armed for an earlier origin can never fire
    /// against a later one.
    private var playGeneration = 0
    private var startupTask: Task<Void, Never>?

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    // MARK: Surface

    /// The view VLC renders into. Called by the surface's
    /// UIViewRepresentable when the view is created.
    func attachDrawable(_ view: UIView) {
        drawableView = view
        mediaPlayer?.drawable = view
        if pendingPlay {
            pendingPlay = false
            Task { await tryOrigin(at: originIndex) }
        }
    }

    // MARK: Playback

    /// Start playing a film's VLC-routed sources, in order
    /// (the tapped source first when one was named). Mirrors
    /// VodPlayerViewModel.play's source filtering: only
    /// sources from switched-on On Demand sources, never a
    /// VPN-locked source, and only sources that route to VLC
    /// — the caller (FilmDetailView) chose this player from
    /// PlaybackRouting.sessionEngine, so at least one exists.
    func play(film: VodFilm, resumeFrom: Double?, context: ModelContext, preferredSourceURL: String? = nil) async {
        stop()
        self.film = film
        self.resumeFrom = resumeFrom
        self.modelContext = context
        let enabledSlugs = enabledVodSlugs(from: context)
        let lockedSlugs = vpnLockedVodSlugs(from: context)
        var sources = film.sources.filter { $0.playbackEngine == .vlc }
        sources = sources.filter { source in
            if let enabledSlugs, !source.playlistSlug.isEmpty, !enabledSlugs.contains(source.playlistSlug) {
                return false
            }
            return !lockedSlugs.contains(source.playlistSlug)
        }
        if let preferredSourceURL,
           let index = sources.firstIndex(where: { $0.url == preferredSourceURL }) {
            let preferred = sources.remove(at: index)
            sources.insert(preferred, at: 0)
        }
        self.origins = sources.map {
            StreamOrigin(url: $0.url, referer: $0.referer, userAgent: $0.userAgent, authorization: $0.authorization)
        }
        originIndex = 0
        triedOrigins = 0
        didSeekToResume = false
        errorMessage = nil
        statusMessage = nil
        guard !origins.isEmpty else {
            errorMessage = "None of this title's VLC sources can be tried — they are switched off or need a VPN."
            currentDiagnostic = PlayDiagnostic(channelName: film.title, sessionId: "", startedAt: Date())
            recordStep("Play refused — no VLC source to try", errorMessage ?? "")
            finishDiagnostic(errorChain: errorMessage ?? "")
            return
        }
        isLoading = true
        currentDiagnostic = PlayDiagnostic(channelName: film.title, sessionId: "", startedAt: Date())
        recordStep("Play started (VLC)", "\(sources.count) VLC source\(sources.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start")
            errorMessage = "The local proxy couldn't start, so the film can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        if drawableView == nil {
            pendingPlay = true
            return
        }
        await tryOrigin(at: 0)
    }

    private func tryOrigin(at index: Int) async {
        originIndex = index
        triedOrigins = index + 1
        errorMessage = nil
        if index > 0 {
            statusMessage = "Source \(index + 1) of \(origins.count) didn't play — trying the next one…"
        }
        guard origins.indices.contains(index) else {
            isLoading = false
            errorMessage = "No more sources to try for this title."
            return
        }
        let origin = origins[index]
        let proxy = LocalProxyServer.shared
        if let sessionId {
            proxy.endSession(sessionId)
        }
        let session = proxy.createSession(origins: Array(origins[index...]))
        sessionId = session
        currentDiagnostic?.sessionId = session
        recordStep("Trying source \(index + 1) of \(origins.count)", "\(origin.host) — proxy session \(String(session.prefix(8)))")
        guard let url = proxy.playURL(sessionId: session) else {
            isLoading = false
            recordStep("Local proxy has no URL", "")
            finishDiagnostic(errorChain: "Local proxy isn't running")
            errorMessage = "The local proxy isn't running, so the film can't be relayed."
            return
        }
        currentPlayURL = url
        hasPlayed = false
        playGeneration += 1
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawableView
        let media = VLCMedia(url: url)
        media.delegate = self
        player.media = media
        mediaPlayer = player
        player.play()
        // MobileVLCKit's play() returns nothing — a play
        // libvlc silently refuses produces no state change
        // and no error, which is exactly what the startup
        // watchdog below exists to catch.
        recordStep("Player start requested", "play() called — waiting for the playing state")
        startStartupWatchdog(generation: playGeneration)
    }

    /// Fail the current origin if it hasn't reached
    /// .playing within the policy's timeout (see
    /// VlcStartupPolicy). Armed per origin; the generation
    /// check and stop()'s cancel keep it from ever firing
    /// against a later origin or a stopped player.
    private func startStartupWatchdog(generation: Int) {
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(VlcStartupPolicy.timeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
            guard self.isLoading, !self.hasPlayed, self.mediaPlayer != nil else { return }
            self.recordStep("Startup timed out",
                            "no playing state within \(Int(VlcStartupPolicy.timeoutSeconds))s — treating this source as failed")
            self.handleFailure()
        }
    }

    /// Stop playback and end the proxy session. Saves the
    /// final position first, so closing the player keeps the
    /// resume point — the same contract as the AVPlayer film
    /// player.
    func stop() {
        probeTask?.cancel()
        probeTask = nil
        probedOriginIndex = nil
        bridgeVerdict = nil
        currentPlayURL = nil
        playGeneration += 1
        startupTask?.cancel()
        startupTask = nil
        saveResume(force: true)
        mediaPlayer?.stop()
        mediaPlayer?.delegate = nil
        mediaPlayer = nil
        isPlaying = false
        isLoading = false
        pendingPlay = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    // MARK: Bridge probe (B1)

    /// Probe the playing origin's stream for the native-
    /// player handoff verdict, once per origin (a fall-through
    /// to a new origin re-probes: the verdict describes the
    /// stream actually playing). Advisory only — the result
    /// fills the sheet's handoff line and a diagnostic step;
    /// it never affects playback, and a failed probe simply
    /// records its cannotBridge reason.
    private func startBridgeProbeIfNeeded() {
        guard probedOriginIndex != originIndex, let url = currentPlayURL else { return }
        probedOriginIndex = originIndex
        bridgeVerdict = nil
        probeTask?.cancel()
        let probedIndex = originIndex
        probeTask = Task { [weak self] in
            let verdict = await VlcMediaProbe.probe(url: url)
            guard let self, !Task.isCancelled, self.originIndex == probedIndex else { return }
            self.bridgeVerdict = verdict
            self.recordStep("Native player handoff", verdict.line)
        }
    }

    // MARK: Resume

    /// Save the current position as a VodResume row — the
    /// same contract as VodPlayerViewModel.saveResume,
    /// nothing before playback has really started or in the
    /// first 5 seconds, and a position within 10 seconds of
    /// the end deletes the row instead (the film is
    /// finished). One difference, deliberate (Dec 8 VLC CPU
    /// audit): the periodic save runs at most every 5
    /// seconds, not every second. This context is the view's
    /// MAIN context, so every save is a full SQLite commit
    /// plus SwiftData change propagation on the main thread,
    /// once a second for the whole playback, competing with
    /// the player's rendering — the AVPlayer player pays the
    /// same cost, but there it is the only cost; here it
    /// stacks on VLC's decode. stop() and the ended state
    /// force a final save, so the resume point a user
    /// actually leaves with is exact; the periodic save only
    /// bounds what a crash or kill can lose, to 5 seconds.
    private func saveResume(force: Bool = false) {
        guard let context = modelContext, let film, let player = mediaPlayer, isPlaying
        else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastResumeSave) < 5 { return }
        let position = Double(player.time.intValue) / 1000
        guard position.isFinite, position > 5 else { return }
        lastResumeSave = now
        let mediaDuration = Double(player.media?.length.intValue ?? 0) / 1000
        let duration = mediaDuration > 0 ? mediaDuration
            : (film.durationSec > 0 ? Double(film.durationSec) : 0)
        let key = film.key
        if duration > 0, position >= duration - 10 {
            if let existing = try? context.fetch(FetchDescriptor<VodResume>(
                predicate: #Predicate { $0.key == key }
            )).first {
                context.delete(existing)
                try? context.save()
            }
            return
        }
        let itemJSON = resumeItemJSON(for: film)
        if let existing = try? context.fetch(FetchDescriptor<VodResume>(
            predicate: #Predicate { $0.key == key }
        )).first {
            existing.positionSeconds = position
            existing.durationSeconds = duration
            existing.itemJSON = itemJSON
            existing.updatedAt = Date()
        } else {
            context.insert(VodResume(
                key: key, positionSeconds: position,
                durationSeconds: duration, itemJSON: itemJSON))
        }
        try? context.save()
    }

    private func resumeItemJSON(for film: VodFilm) -> String {
        let item = VodResumeItem(
            title: film.title, year: film.year, posterURL: film.posterURL,
            durationSec: film.durationSec, group: film.group)
        guard let data = try? JSONEncoder().encode(item) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Seek once, to the saved position, when playback is
    /// under way. A position within 10 seconds of the end is
    /// treated as finished and starts from the beginning
    /// instead — the same rule as the AVPlayer film player.
    private func seekToResumeIfNeeded() {
        guard !didSeekToResume, let player = mediaPlayer, let resumeFrom, resumeFrom > 5
        else { return }
        let duration = Double(player.media?.length.intValue ?? 0) / 1000
        guard duration > 0, resumeFrom < duration - 10 else { return }
        didSeekToResume = true
        player.position = Float(resumeFrom / duration)
    }

    // MARK: Source filtering (mirrors VodPlayerViewModel)

    /// Ids of the On Demand sources switched on, read from
    /// the SwiftData store — same rule as VodPlayerViewModel:
    /// profile-aware, VOD playlists plus Archive / API source
    /// ids. Nil only when the store can't be read at all —
    /// then every source is tried rather than failing the
    /// film for a store error.
    private func enabledVodSlugs(from context: ModelContext) -> Set<String>? {
        guard let playlists = try? context.fetch(FetchDescriptor<UserPlaylist>()) else { return nil }
        let archiveIds = (try? context.fetch(FetchDescriptor<OnDemandSource>())) ?? []
        let profiles = (try? context.fetch(FetchDescriptor<ViewingProfile>())) ?? []
        let profile = ProfileStore.activeProfile(profiles: profiles)
        return Set(playlists.filter {
            ProfileStore.isPlaylistEnabled($0, profile: profile) && $0.kind.isVod
        }.map(\.slug))
            .union(archiveIds.filter {
                ProfileStore.isSourceEnabled(id: $0.id, fallback: $0.isEnabled, profile: profile)
            }.map(\.id))
    }

    /// Slugs of the VOD playlists that are VPN-only while no
    /// VPN is detected — same rule as VodPlayerViewModel.
    private func vpnLockedVodSlugs(from context: ModelContext) -> Set<String> {
        guard !VpnMonitor.shared.isVpnDetected,
              let playlists = try? context.fetch(FetchDescriptor<UserPlaylist>())
        else { return [] }
        return Set(playlists.filter { $0.vpnOnly && $0.kind.isVod }.map(\.slug))
    }

    // MARK: Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current, not just at finish: a play stuck in its
        // loading state is copied while still in progress,
        // and an unfinished record used to show an empty
        // proxy log even when requests had arrived — which
        // reads as "the player never asked", the one thing
        // the log exists to settle.
        if let startedAt = currentDiagnostic?.startedAt {
            currentDiagnostic?.proxyLog = ProxyLog.shared.entries(since: startedAt)
        }
        diagnostic = currentDiagnostic
    }

    private func finishDiagnostic(errorChain: String) {
        guard var record = currentDiagnostic else { return }
        record.errorChain = errorChain
        record.proxyLog = ProxyLog.shared.entries(since: record.startedAt)
        currentDiagnostic = record
        diagnostic = record
    }
}

// MARK: - VLCMediaPlayerDelegate

extension VlcVodPlayerViewModel: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let state = (aNotification.object as? VLCMediaPlayer)?.state
        Task { @MainActor in
            guard let state else { return }
            let stateClass = VlcStartupPolicy.stateClass(of: state)
            // Every state change is a diagnostics step: the
            // "2 Guns" record had NO step after "Trying
            // source", which left "no event fired" and "an
            // unlogged event fired" indistinguishable.
            self.recordStep("Player state", stateClass.rawValue)
            switch state {
            case .playing:
                self.hasPlayed = true
                self.startupTask?.cancel()
                self.startupTask = nil
                self.isLoading = false
                self.isPlaying = true
                self.recordStep("Player ready — playing (VLC)", "source \(self.originIndex + 1) of \(self.origins.count)")
                self.finishDiagnostic(errorChain: "")
                if self.originIndex > 0 {
                    self.statusMessage = "Playing from an alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                } else {
                    self.statusMessage = nil
                }
                self.seekToResumeIfNeeded()
                self.startBridgeProbeIfNeeded()
            case .ended:
                if VlcStartupPolicy.isStartupFailure(stateClass, hasPlayed: self.hasPlayed) {
                    // Ended before it ever played: a failed
                    // open, not a finished film.
                    self.handleFailure()
                    break
                }
                // Watched to the end: the resume save below
                // deletes the row (position within 10 seconds
                // of the end), as in the AVPlayer player.
                self.saveResume(force: true)
                self.isPlaying = false
                self.isLoading = false
                self.statusMessage = "Finished."
            case .error:
                self.handleFailure()
            case .opening, .buffering:
                self.isLoading = true
            case .stopped:
                if VlcStartupPolicy.isStartupFailure(stateClass, hasPlayed: self.hasPlayed) {
                    self.handleFailure()
                }
            case .paused:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in
            self.saveResume()
            self.seekToResumeIfNeeded()
        }
    }

    private func handleFailure() {
        guard mediaPlayer != nil else { return }
        startupTask?.cancel()
        startupTask = nil
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        recordStep("Source \(originIndex + 1) failed (VLC)", failedHost)
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost, result: "failed: VLC player error"))
        mediaPlayer?.stop()
        mediaPlayer = nil
        if originIndex + 1 < origins.count {
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failedHost)) didn't play — trying the next one…"
            Task { await tryOrigin(at: originIndex + 1) }
            return
        }
        isLoading = false
        isPlaying = false
        finishDiagnostic(errorChain: "VLC player error")
        errorMessage = origins.count > 1
            ? "None of this title's \(origins.count) sources played in the VLC player. The Details below and the proxy log in Settings → Tools say what the hosts answered."
            : "This title couldn't play in the VLC player. The Details below and the proxy log in Settings → Tools say what the host answered."
    }
}

// MARK: - VLCMediaDelegate (film player)

extension VlcVodPlayerViewModel: VLCMediaDelegate {
    /// Parse results are diagnostics steps too, so a media
    /// libvlc parsed but would not open is distinguishable
    /// from one it never looked at.
    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        let parsed = aMedia.isParsed
        Task { @MainActor in
            self.recordStep("Media parsed", parsed
                ? "libvlc finished parsing the media"
                : "parsing finished — media not marked parsed")
        }
    }
}

#endif // os(iOS) — film player view model

// MARK: - Film player view

/// The surface VLC renders into: a plain black UIView the
/// view model registers as the player's drawable.
struct VlcVideoSurface: UIViewRepresentable {
    let onMake: (UIView) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        onMake(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// The VLC film player sheet — the same shape as
/// VodPlayerView (title, surface, status, Details, Stop), so
/// a film plays the same way whichever engine it routed to.
/// The differences are the honest limits, stated in the
/// sheet: no AirPlay button (VLC can't AirPlay its video),
/// and Close stops playback instead of minimizing (VLC
/// playback has no mini-player).
#if os(iOS)
struct VlcPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let film: VodFilm
    let resumeFrom: Double?
    var preferredSourceURL: String? = nil

    @StateObject private var viewModel = VlcVodPlayerViewModel()
    /// The shared AVPlayer film / live players: starting a
    /// VLC film ends either of those, so two never play over
    /// each other (same rule as VodPlayerView).
    @EnvironmentObject private var avVodPlayer: VodPlayerViewModel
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
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        viewModel.stop()
                        dismiss()
                    }
                }
            }
            .task {
                avVodPlayer.stop()
                livePlayer.stop()
                await viewModel.play(film: film, resumeFrom: resumeFrom, context: modelContext, preferredSourceURL: preferredSourceURL)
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
                    Task {
                        await viewModel.play(film: film, resumeFrom: resumeFrom, context: modelContext, preferredSourceURL: preferredSourceURL)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .foregroundStyle(.white)
        } else {
            ZStack {
                VlcVideoSurface { view in
                    viewModel.attachDrawable(view)
                }
                if viewModel.isLoading {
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
            Text("This title plays in the VLC player. VLC playback can't be sent to AirPlay, and there's no mini-player for it — closing this sheet stops the film. Your place is saved either way.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let verdict = viewModel.bridgeVerdict {
                Label("Native player handoff: \(verdict.line)", systemImage: "airplayvideo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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

#endif // os(iOS) — film player view

// MARK: - Live channel player (V2)

/// The VLC live player view model — PlayerViewModel's shape
/// (origins tried in order through the local proxy, a fresh
/// proxy session per origin, the same diagnostic record),
/// for the channels that route here: their first origin is
/// a .ts stream, which AVPlayer refuses outright. No resume
/// (live), no mini-player, no AirPlay video — the same
/// stated limits as the VLC film player.
@MainActor
final class VlcLivePlayerViewModel: NSObject, ObservableObject {
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?

#if os(iOS)
    /// The B1 bridge probe's verdict for the origin now
    /// playing (see NativePlayerBridge.swift) — advisory in
    /// this milestone, exactly as in the film player. iOS
    /// only: the handoff it advises doesn't exist on tvOS.
    @Published private(set) var bridgeVerdict: BridgeVerdict?
    private var probeTask: Task<Void, Never>?
    private var probedOriginIndex: Int?
    private var currentPlayURL: URL?
#endif

    private var mediaPlayer: VLCMediaPlayer?
    private weak var drawableView: UIView?
    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    private var channelName = ""
    private var channelKey = ""
    private var vpnOnly = false
    private var modelContext: ModelContext?
    private var pendingPlay = false
    /// True once the current origin has reached .playing —
    /// the startup-failure decision's memory (a .stopped
    /// after playing is a normal end; before it, a failure).
    private var hasPlayed = false
    /// Bumped on every tryOrigin / stop, so a startup
    /// watchdog armed for an earlier origin can never fire
    /// against a later one.
    private var playGeneration = 0
    private var startupTask: Task<Void, Never>?

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    func attachDrawable(_ view: UIView) {
        drawableView = view
        mediaPlayer?.drawable = view
        if pendingPlay {
            pendingPlay = false
            Task { await tryOrigin(at: originIndex) }
        }
    }

    /// Start playing a channel's origins, in order — the
    /// same contract as PlayerViewModel.play, including the
    /// VPN-only refusal (the backstop behind the disabled
    /// Play button in the channel details).
    func play(channelName: String, channelKey: String, origins: [StreamOrigin],
              context: ModelContext, vpnOnly: Bool = false) async {
        stop()
        self.channelName = channelName
        self.channelKey = channelKey
        self.origins = origins
        self.modelContext = context
        self.vpnOnly = vpnOnly
        originIndex = 0
        triedOrigins = 0
        errorMessage = nil
        statusMessage = nil
        if vpnOnly, !VpnMonitor.shared.isVpnDetected {
            errorMessage = VpnMonitor.vpnRestrictedMessage
            return
        }
        guard !origins.isEmpty else {
            errorMessage = "This channel has no stream address saved."
            return
        }
        isLoading = true
        currentDiagnostic = PlayDiagnostic(channelName: channelName, sessionId: "", startedAt: Date())
        recordStep("Play started (VLC)", "\(origins.count) origin\(origins.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start")
            errorMessage = "The local proxy couldn't start, so the stream can't be relayed."
            return
        }
        recordStep("Local proxy running", "")
        if drawableView == nil {
            pendingPlay = true
            return
        }
        await tryOrigin(at: 0)
    }

    /// Retry from the first origin with a fresh proxy
    /// session — what the Retry button calls.
    func retry() async {
        guard !channelName.isEmpty, !origins.isEmpty, let context = modelContext else { return }
        await play(channelName: channelName, channelKey: channelKey,
                   origins: origins, context: context, vpnOnly: vpnOnly)
    }

    /// The key of the channel this player is set to —
    /// PlayerViewModel.currentKey's contract, so the TV
    /// players can tell "reopened for the channel already
    /// playing" (resume the session) from a new channel.
    var currentKey: String { channelKey }

    /// Play / pause toggle for the Siri Remote's Play/Pause
    /// button (the TV player's onPlayPauseCommand). Pausing
    /// live holds the position; VLC rejoins per the stream.
    func togglePlayPause() {
        guard let mediaPlayer else { return }
        if mediaPlayer.isPlaying {
            mediaPlayer.pause()
        } else {
            mediaPlayer.play()
        }
    }

    private func tryOrigin(at index: Int) async {
        originIndex = index
        triedOrigins = index + 1
        errorMessage = nil
        if index > 0 {
            statusMessage = "Source \(index + 1) of \(origins.count) didn't play — trying the next one…"
        }
        guard origins.indices.contains(index) else {
            isLoading = false
            errorMessage = "No more sources to try for this channel."
            return
        }
        let origin = origins[index]
        let proxy = LocalProxyServer.shared
        if let sessionId {
            proxy.endSession(sessionId)
        }
        let session = proxy.createSession(origins: Array(origins[index...]))
        sessionId = session
        currentDiagnostic?.sessionId = session
        recordStep("Trying origin \(index + 1) of \(origins.count)", "\(origin.host) — proxy session \(String(session.prefix(8)))")
        guard let url = proxy.playURL(sessionId: session) else {
            isLoading = false
            recordStep("Local proxy has no URL", "")
            finishDiagnostic(errorChain: "Local proxy isn't running")
            errorMessage = "The local proxy isn't running, so the stream can't be relayed."
            return
        }
#if os(iOS)
        currentPlayURL = url
#endif
        hasPlayed = false
        playGeneration += 1
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawableView
        let media = VLCMedia(url: url)
        media.delegate = self
        player.media = media
        mediaPlayer = player
        player.play()
        // MobileVLCKit's play() returns nothing — a play
        // libvlc silently refuses produces no state change
        // and no error, which is exactly what the startup
        // watchdog below exists to catch.
        recordStep("Player start requested", "play() called — waiting for the playing state")
        startStartupWatchdog(generation: playGeneration)
    }

    /// The film player's watchdog, mirrored (see
    /// VlcStartupPolicy): fail the origin if it hasn't
    /// reached .playing within the timeout.
    private func startStartupWatchdog(generation: Int) {
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(VlcStartupPolicy.timeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
            guard self.isLoading, !self.hasPlayed, self.mediaPlayer != nil else { return }
            self.recordStep("Startup timed out",
                            "no playing state within \(Int(VlcStartupPolicy.timeoutSeconds))s — treating this origin as failed")
            self.handleFailure()
        }
    }

    /// Stop playback and end the proxy session.
    func stop() {
#if os(iOS)
        probeTask?.cancel()
        probeTask = nil
        probedOriginIndex = nil
        bridgeVerdict = nil
        currentPlayURL = nil
#endif
        playGeneration += 1
        startupTask?.cancel()
        startupTask = nil
        mediaPlayer?.stop()
        mediaPlayer?.delegate = nil
        mediaPlayer = nil
        isPlaying = false
        isLoading = false
        pendingPlay = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    /// Probe the playing origin's stream for the native-
    /// player handoff verdict, once per origin — the film
    /// player's contract, mirrored (see
    /// VlcVodPlayerViewModel.startBridgeProbeIfNeeded).
    /// iOS only, like the probe itself.
#if os(iOS)
    private func startBridgeProbeIfNeeded() {
        guard probedOriginIndex != originIndex, let url = currentPlayURL else { return }
        probedOriginIndex = originIndex
        bridgeVerdict = nil
        probeTask?.cancel()
        let probedIndex = originIndex
        probeTask = Task { [weak self] in
            let verdict = await VlcMediaProbe.probe(url: url)
            guard let self, !Task.isCancelled, self.originIndex == probedIndex else { return }
            self.bridgeVerdict = verdict
            self.recordStep("Native player handoff", verdict.line)
        }
    }
#endif

    /// The same Recently Watched row the AVPlayer live
    /// player writes when a channel starts playing.
    private func recordRecentlyWatched() {
        guard let context = modelContext, !channelKey.isEmpty else { return }
        if let existing = try? context.fetch(FetchDescriptor<RecentlyWatched>(
            predicate: #Predicate { $0.key == channelKey }
        )).first {
            existing.watchedAt = Date()
            existing.name = channelName
        } else {
            context.insert(RecentlyWatched(key: channelKey, name: channelName))
        }
        try? context.save()
    }

    // MARK: Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current, not just at finish: a play stuck in its
        // loading state is copied while still in progress,
        // and an unfinished record used to show an empty
        // proxy log even when requests had arrived — which
        // reads as "the player never asked", the one thing
        // the log exists to settle.
        if let startedAt = currentDiagnostic?.startedAt {
            currentDiagnostic?.proxyLog = ProxyLog.shared.entries(since: startedAt)
        }
        diagnostic = currentDiagnostic
    }

    private func finishDiagnostic(errorChain: String) {
        guard var record = currentDiagnostic else { return }
        record.errorChain = errorChain
        record.proxyLog = ProxyLog.shared.entries(since: record.startedAt)
        currentDiagnostic = record
        diagnostic = record
    }
}

extension VlcLivePlayerViewModel: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let state = (aNotification.object as? VLCMediaPlayer)?.state
        Task { @MainActor in
            guard let state else { return }
            let stateClass = VlcStartupPolicy.stateClass(of: state)
            // Every state change is a diagnostics step, as
            // in the film player: an unlogged state is a
            // failure mode that can't be told apart from
            // silence.
            self.recordStep("Player state", stateClass.rawValue)
            switch state {
            case .playing:
                self.hasPlayed = true
                self.startupTask?.cancel()
                self.startupTask = nil
                self.isLoading = false
                self.isPlaying = true
                self.recordStep("Player ready — playing (VLC)", "origin \(self.originIndex + 1) of \(self.origins.count)")
                self.finishDiagnostic(errorChain: "")
                if self.originIndex > 0 {
                    self.statusMessage = "Playing via alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                } else {
                    self.statusMessage = nil
                }
                self.recordRecentlyWatched()
#if os(iOS)
                self.startBridgeProbeIfNeeded()
#endif
            case .error:
                self.handleFailure()
            case .opening, .buffering:
                self.isLoading = true
            case .stopped, .ended:
                if VlcStartupPolicy.isStartupFailure(stateClass, hasPlayed: self.hasPlayed) {
                    self.handleFailure()
                }
            case .paused:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {}

    private func handleFailure() {
        guard mediaPlayer != nil else { return }
        startupTask?.cancel()
        startupTask = nil
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        recordStep("Origin \(originIndex + 1) failed (VLC)", failedHost)
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost, result: "failed: VLC player error"))
        mediaPlayer?.stop()
        mediaPlayer = nil
        if originIndex + 1 < origins.count {
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failedHost)) didn't play — trying the next one…"
            Task { await tryOrigin(at: originIndex + 1) }
            return
        }
        isLoading = false
        isPlaying = false
        finishDiagnostic(errorChain: "VLC player error")
        errorMessage = origins.count > 1
            ? "None of this channel's \(origins.count) sources played in the VLC player. The Details below and the proxy log in Settings → Tools say what the hosts answered."
            : "This channel couldn't play in the VLC player. The Details below and the proxy log in Settings → Tools say what the host answered."
    }
}

// MARK: - VLCMediaDelegate (live player)

extension VlcLivePlayerViewModel: VLCMediaDelegate {
    /// Parse results are diagnostics steps too (see the
    /// film player's conformance).
    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        let parsed = aMedia.isParsed
        Task { @MainActor in
            self.recordStep("Media parsed", parsed
                ? "libvlc finished parsing the media"
                : "parsing finished — media not marked parsed")
        }
    }
}

/// The VLC live player sheet — PlayerView's shape (title,
/// surface, status, Details, Retry, Stop). Close stops the
/// stream: VLC playback has no mini-player and no AirPlay
/// video, as the sheet says. iOS only — the TV screen for
/// this view model is TVVlcPlayerView (iptv-tv target).
#if os(iOS)
struct VlcLivePlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let channel: GuideChannel
    let vpnOnly: Bool

    @StateObject private var viewModel = VlcLivePlayerViewModel()
    /// The shared AVPlayer players: starting a VLC channel
    /// ends either of those, so two never play over each
    /// other (same rule as PlayerView).
    @EnvironmentObject private var avLivePlayer: PlayerViewModel
    @EnvironmentObject private var vodPlayer: VodPlayerViewModel
    @State private var stopped = false
    @State private var diagnosticsCopied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                Divider()
                statusArea
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        viewModel.stop()
                        dismiss()
                    }
                }
            }
            .task {
                avLivePlayer.stop()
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
        } else {
            ZStack {
                VlcVideoSurface { view in
                    viewModel.attachDrawable(view)
                }
                if viewModel.isLoading {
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
            Text("This channel plays in the VLC player (its stream is a raw .ts file, which the native player can't decode). VLC playback can't be sent to AirPlay, and there's no mini-player for it — closing this sheet stops the stream.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let verdict = viewModel.bridgeVerdict {
                Label("Native player handoff: \(verdict.line)", systemImage: "airplayvideo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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

#endif // os(iOS) — live player sheet

#endif // os(iOS) || os(tvOS)
