#if os(iOS) || os(tvOS)
// VlcPlayerModelsV2.swift
//
// The v2 VLC player models — Milestone 7 of the
// rebuild (docs/REBUILD.md B.5): ports of v1's
// VlcVodPlayerViewModel (film) and VlcLivePlayerViewModel
// (live) over v2 values, with the same seam changes as
// the AVPlayer models (see LivePlayerModelV2's header):
// play data arrives from PlaybackService with auth
// resolved at play time, no ModelContext reaches a
// model, and resume / recently-watched writes go back
// through the service.
//
// Everything A.7 validates about the VLC players is
// carried over unchanged: play() is called as a
// statement (MobileVLCKit 3.7's play() returns Void);
// the startup discipline is v1's shared VlcStartupPolicy
// (pre-play .stopped/.ended is a startup failure; a
// per-origin, generation-guarded 30s watchdog fails a
// stalled origin through the same path); EVERY player
// state change is a diagnostics step, media parse
// results are steps, and the record's proxy-log section
// stays current during the play; no addOption anywhere
// in the playing path. The B1 probe (VlcMediaProbe)
// runs once per origin once it is playing, advisory
// only: its verdict fills the sheet's "Native player
// handoff" line and a diagnostic step, and changes no
// playback behaviour. B2/B3 remain unbuilt (Eric's
// decision, Dec 9: deferred — to be tested last, after
// the milestones).
//
// Film resume parity: the position saves through
// PlaybackResumeV2's shared decisions at most every 5
// seconds while playing (v1's VLC cadence — its saves
// were the expensive main-context kind; the throttle
// is kept because the decision cadence is part of the
// parity contract), stop() and the ended state force
// the exact final save, and Resume seeks by media
// position fraction, as libvlc takes it.
//
// Through M9 the TV app kept v1's VlcLivePlayerViewModel;
// at M10 (the TV move) the gate widened to tvOS and the
// TV app plays through these models too, compiled against
// TVVLCKit there — the API surface the models use
// (VLCMediaPlayer / VLCMedia) is the same in both kits.

import Combine
import Foundation
#if os(tvOS)
import TVVLCKit
#else
import MobileVLCKit
#endif
import SwiftUI
import UIKit

/// libvlc teardown, never on the main thread (Eric,
/// Dec 11, 2026 00:33 EST: "coming out of VLC apps on
/// the Apple TV, causes some sort of hang"). Every model
/// called mediaPlayer.stop() synchronously in onDisappear,
/// delegate still attached: libvlc stop joins its input
/// and decoder threads and can block for seconds on a
/// network stream, worse on the A8, with state callbacks
/// landing in a model mid-teardown. Now the delegate and
/// drawable detach on main (no callback can reach dead
/// state, the view is free), the model forgets the player
/// at once, and stop itself runs on a background queue
/// that holds the player until libvlc is done - the UI
/// dismisses instantly, nothing leaks, and a new player
/// is a new object either way. Resume writes already ran
/// through the service actor, the buffer monitor and
/// watchdogs cancel before this, and the proxy session
/// retires asynchronously with its grace period, so stop
/// was the one synchronous wait left.
/// Decode, honestly (Dec 11, 2026, the test stream: fine on
/// iPhone, frozen-jumpy on the Apple TV). No option in
/// this app ever disabled hardware decoding, and VLC 3
/// activates VideoToolbox by default on both kits - so
/// the iPhone almost certainly hardware-decodes this
/// stream, and the AppleTV5,3 cannot if it is HEVC: the
/// A8 has no HEVC hardware decoder at any resolution,
/// so libvlc falls back to software on two 2015 cores,
/// beside our proxy, in Debug. Ten-second segments make
/// every stall a long one. Frame dropping is also a VLC
/// default; stated explicitly here on low-memory
/// devices with deinterlace off, because defaults in a
/// binary kit are not something to assume twice. This
/// makes software decode less bad, never smooth - the
/// real fix is native-first routing, and for HEVC on an
/// A8 there is no smooth player in this app.
/// Eric, Dec 11, 2026 00:42 EST: "alright lets try it" -
/// hardware decoding stated explicitly, with a Settings
/// switch so the test stream can be A/B'd on the TV without a
/// rebuild. Spelling, verified against libvlc source
/// rather than guessed: the videotoolbox module in VLC 3
/// (MobileVLCKit / TVVLCKit 3.7 in the Podfile) registers
/// add_bool("videotoolbox", ...) "Enable hardware
/// acceleration", and VideoLAN's own commit says "Use
/// --no-videotoolbox to disable hardware-accelerated video
/// decoding on macOS/iOS" - so :videotoolbox /
/// :no-videotoolbox as media options are the real switch,
/// not --avcodec-hw (a desktop avcodec option) and not a
/// --codec list, which would also steer audio decoders.
/// The module's capability is "video decoder" at 800,
/// above avcodec, which is why hardware was already the
/// default wherever the chip allows it; Auto now says so
/// out loud instead of trusting a binary kit's defaults.
/// Hardware adds :videotoolbox-hw-decoder-only ("Use
/// Hardware decoders only" in the same module) - that
/// exact name is read from the module descriptor, not
/// proven in this 3.7 build, and an option libvlc does
/// not know is a console warning it ignores, never a
/// failed opening, so the worst case is Hardware behaving
/// like Auto. None of this gives an A8 an HEVC decoder it
/// does not have: if the test stream is HEVC, all three settings
/// software-decode it on the AppleTV5,3, and the A/B
/// proving that is itself the answer. If it is H.264 and
/// Software is jumpy where Auto is smooth, hardware was
/// the story. The codec line in the proxy log (sniffed on
/// the segment the player actually requested) settles
/// which. Media options, so the switch applies from the
/// next opening - no relaunch.
enum VlcDecodeV2 {
    nonisolated static let modes = ["auto", "hardware", "software"]

    nonisolated static func currentMode(
        defaults: UserDefaults = .standard
    ) -> String {
        let raw = defaults.string(forKey: AppSettingsKey.decodeMode) ?? "auto"
        return modes.contains(raw) ? raw : "auto"
    }

    /// The exact media options, pure so the tests pin the
    /// spelling. Frame dropping stays on low-memory
    /// devices in every mode - it is about surviving a
    /// slow decode, not about which decoder runs.
    nonisolated static func options(mode: String, lowMemory: Bool) -> [String] {
        var options: [String]
        switch mode {
        case "software":
            options = [":no-videotoolbox"]
        case "hardware":
            options = [":videotoolbox", ":videotoolbox-hw-decoder-only"]
        default:
            options = [":videotoolbox"]
        }
        if lowMemory {
            options += [":skip-frames", ":drop-late-frames", ":deinterlace=0"]
        }
        return options
    }

    @MainActor
    static func apply(_ media: VLCMedia) -> String {
        let mode = currentMode()
        let lowMemory = BulkMemoryGuardV2.isLowMemory()
        let applied = options(mode: mode, lowMemory: lowMemory)
        for option in applied { media.addOption(option) }
        let meaning: String
        switch mode {
        case "software":
            meaning = "software decode forced (VideoToolbox off)"
        case "hardware":
            meaning = "VideoToolbox, hardware decoders only where the chip has one"
        default:
            meaning = "VideoToolbox where the chip allows (an A8 has no HEVC hardware), software otherwise"
        }
        return "VLC decoding \(mode): \(meaning)"
            + (lowMemory ? "; low-memory device, skip/drop late frames, deinterlace off" : "")
            + " - options " + applied.joined(separator: " ")
    }
}

/// Settings, Playback, both platforms: the A/B switch
/// beside Buffering. Device-local, never synced.
struct DecodingSettingsSectionV2: View {
    @AppStorage(AppSettingsKey.decodeMode) private var decodeMode: String = "auto"

    var body: some View {
        Section("Decoding") {
            Picker("VLC decoding", selection: $decodeMode) {
                Text("Auto").tag("auto")
                Text("Hardware").tag("hardware")
                Text("Software").tag("software")
            }
            Text("Auto and Hardware use the chip's own video decoder (VideoToolbox) where it has one; Software forces VLC to decode on the CPU. An older Apple TV's A8 chip has no HEVC hardware decoder at any resolution, so an HEVC stream software-decodes there under every setting and will look jumpy - a lower-bitrate or H.264 source is the real fix for those. The native player always hardware-decodes and is not affected. Applies from the next stream you open; the playback record names the setting and the exact options.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

enum VlcTeardownV2 {
    private final class Box: @unchecked Sendable {
        let player: VLCMediaPlayer
        init(_ player: VLCMediaPlayer) { self.player = player }
    }

    @MainActor
    static func stopOffMain(_ player: VLCMediaPlayer?) {
        guard let player else { return }
        player.delegate = nil
        player.media?.delegate = nil
        player.drawable = nil
        let box = Box(player)
        DispatchQueue.global(qos: .userInitiated).async {
            box.player.stop()
            box.player.media = nil
        }
    }
}

/// Player-state floods, coalesced (Eric, Dec 10, 2026
/// 23:11 EST: a playing 4K MKV produced hundreds of
/// "Player state — buffering" lines, dozens a second).
/// Each one used to append a diagnostics step, COPY the
/// proxy log into the record and publish the whole
/// diagnostic - CPU and SwiftUI rerenders for a state
/// that had not changed, and a log nobody could read.
/// Now: a change logs at once, repeats count silently,
/// and a summary lands when the state finally moves or
/// every ten seconds of repeats - with the playhead, so
/// "noisy delegate, time advancing" and "actually
/// stalled" are different lines, not a guess.
nonisolated struct PlayerStateCoalescerV2: Equatable {
    private(set) var lastState: String?
    private var repeats = 0
    private var repeatWindowStart: Date?
    static let summarySeconds: Double = 10

    /// Lines to log for this event, and whether the
    /// caller should process it at all (a repeat of the
    /// state already handled changes nothing).
    mutating func note(
        _ state: String, now: Date = Date(), playhead: Double? = nil
    ) -> (lines: [String], process: Bool) {
        if state != lastState {
            var lines: [String] = []
            if repeats > 0, let lastState {
                lines.append(summary(state: lastState, playhead: playhead))
            }
            lastState = state
            repeats = 0
            repeatWindowStart = nil
            lines.append(state)
            return (lines, true)
        }
        repeats += 1
        if repeatWindowStart == nil { repeatWindowStart = now }
        if let start = repeatWindowStart,
           now.timeIntervalSince(start) >= Self.summarySeconds {
            let line = summary(state: state, playhead: playhead)
            repeats = 0
            repeatWindowStart = now
            return ([line], false)
        }
        return ([], false)
    }

    private func summary(state: String, playhead: Double?) -> String {
        let head = playhead.map {
            ", playhead " + String(format: "%.0f", $0) + " s"
        } ?? ""
        return "\(state) repeated \(repeats) more times\(head) (coalesced)"
    }

    mutating func reset() { self = PlayerStateCoalescerV2() }
}

// MARK: - Film player model

@MainActor
final class VlcFilmPlayerModelV2: NSObject, ObservableObject {
    @Published private(set) var isLoading = false
    /// The weak-stream pre-roll's loading-screen
    /// line (experiment branch): non-nil only while
    /// an engaged opening is holding on the loading
    /// screen, buffering ahead of the first frame.
    @Published private(set) var preRollMessage: String?
    @Published private(set) var isPlaying = false
    /// Paused by the remote (M11c). Separate from
    /// isPlaying on purpose: isPlaying means "a session
    /// is under way" to the resume save, and a paused
    /// film must still save its exact exit point when
    /// Menu stops it.
    @Published private(set) var isPaused = false
    /// The playhead, about once a second (M11c, for the
    /// TV player's status line and its skips). 0 until
    /// libvlc reports a real time / length.
    @Published private(set) var positionSeconds: Double = 0
    @Published private(set) var durationSeconds: Double = 0
    /// Watched to the end (M11c): the TV player shows a
    /// finished screen with Play again / Back instead of
    /// a loading spinner over a film that is over. The
    /// status line still says "Finished." as it always
    /// has; this is the state a view can branch on
    /// without matching copy.
    @Published private(set) var isFinished = false
    /// Buffering AFTER first playback: the honest
    /// mid-film indicator, never the starting spinner.
    @Published private(set) var isBuffering = false
    private var stateCoalescer = PlayerStateCoalescerV2()
    /// Plain-language status, e.g. "Playing from an alternate source (2 of 3)".
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    /// The per-play diagnostic record (v1's
    /// PlayDiagnostic shape, carried over).
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?

    /// The B1 bridge probe's verdict for the origin now
    /// playing (see NativePlayerBridge.swift) — advisory:
    /// it fills the sheet's "Native player handoff" line
    /// and a diagnostic step, and changes no playback
    /// behaviour.
    @Published private(set) var bridgeVerdict: BridgeVerdict?
    private var probeTask: Task<Void, Never>?
    private var probedOriginIndex: Int?
    private var currentPlayURL: URL?

    private var mediaPlayer: VLCMediaPlayer?
    private weak var drawableView: UIView?
    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    /// The play data the current / last attempt runs on.
    private(set) var lastPlayData: FilmPlayDataV2?
    private var lastResumeFrom: Double?
    private var lastPreferredSourceURL: String?
    private var resumeFrom: Double?
    private var didSeekToResume = false
    private var lastResumeSave = Date.distantPast
    /// Set when play() is called before the surface view
    /// exists; attachDrawable then starts the play.
    private var pendingPlay = false
    /// True once the current origin has reached .playing
    /// — the startup-failure decision's memory.
    private var hasPlayed = false
    /// Bumped on every tryOrigin / stop, so a startup
    /// watchdog armed for an earlier origin can never
    /// fire against a later one.
    private var playGeneration = 0
    private var recovery = RecoveryIncidentV2()
    private var startupTask: Task<Void, Never>?
    private var bufferMonitor: AdaptiveBufferMonitorV2?
    private var weakMonitor: WeakStreamMonitorV2?

    /// The store seam: resume writes out (play data
    /// arrives ready-made).
    private let service: PlaybackService

    init(service: PlaybackService) {
        self.service = service
    }

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    // MARK: Surface

    /// The view VLC renders into. Called by the
    /// surface's UIViewRepresentable when the view is
    /// created (the sheets reuse v1's VlcVideoSurface).

    // MARK: Tracks

    func trackSnapshot() -> VlcTrackSnapshotV2 {
        VlcTracksV2.snapshot(mediaPlayer)
    }
    func selectAudioTrack(_ track: VlcTrackV2) {
        mediaPlayer?.currentAudioTrackIndex = track.id
        if let key = lastPlayData?.filmKey {
            VlcTrackMemoryV2.remember(filmKey: key, kind: "audio", name: track.name)
        }
        recordStep("Audio track", track.name)
    }
    func selectSubtitleTrack(_ track: VlcTrackV2) {
        mediaPlayer?.currentVideoSubTitleIndex = track.id
        if let key = lastPlayData?.filmKey {
            VlcTrackMemoryV2.remember(filmKey: key, kind: "subtitles", name: track.name)
        }
        recordStep("Subtitles", track.name)
    }
    /// Re-apply this film's remembered tracks once
    /// libvlc has had a beat to discover them.
    func applyRememberedTracksSoon() {
        guard let key = lastPlayData?.filmKey else { return }
        let audio = VlcTrackMemoryV2.remembered(filmKey: key, kind: "audio")
        let subs = VlcTrackMemoryV2.remembered(filmKey: key, kind: "subtitles")
        guard audio != nil || subs != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, self.isPlaying else { return }
            let snap = self.trackSnapshot()
            if let audio, let t = snap.audio.first(where: { $0.name == audio }),
               t.id != snap.currentAudio {
                self.mediaPlayer?.currentAudioTrackIndex = t.id
                self.recordStep("Audio track", "\(t.name) - remembered for this film")
            }
            if let subs, let t = snap.subtitles.first(where: { $0.name == subs }),
               t.id != snap.currentSubtitle {
                self.mediaPlayer?.currentVideoSubTitleIndex = t.id
                self.recordStep("Subtitles", "\(t.name) - remembered for this film")
            }
        }
    }

    func attachDrawable(_ view: UIView) {
        drawableView = view
        mediaPlayer?.drawable = view
        if pendingPlay {
            pendingPlay = false
            Task { await tryOrigin(at: originIndex) }
        }
    }

    // MARK: Playback

    /// Start playing a film's VLC-routed sources in try
    /// order (the tapped source first when one was
    /// named). The play data's sources are already
    /// filtered to switched-on / not VPN-locked by
    /// PlaybackService; this model keeps only the ones
    /// the routing table sends to VLC (the caller chose
    /// this player from PlaybackSessionV2's engine, so
    /// at least one exists on a real play).
    func play(
        data: FilmPlayDataV2,
        resumeFrom: Double?,
        preferredSourceURL: String? = nil
    ) async {
        stop()
        let generation = playGeneration
        lastPlayData = data
        lastResumeFrom = resumeFrom
        lastPreferredSourceURL = preferredSourceURL
        self.resumeFrom = resumeFrom
        let vlcSources = data.sources.filter { $0.engine == .vlc }
        origins = PlaybackSessionV2.ordered(
            vlcSources, preferredSourceURL: preferredSourceURL
        ).map(\.streamOrigin)
        originIndex = 0
        triedOrigins = 0
        didSeekToResume = false
        isPaused = false
        isFinished = false
        positionSeconds = 0
        durationSeconds = 0
        errorMessage = nil
        statusMessage = nil
        guard !origins.isEmpty else {
            errorMessage = "None of this title's VLC sources can be tried — they are switched off or need a VPN."
            currentDiagnostic = PlayDiagnostic(
                channelName: data.title, sessionId: "", startedAt: Date())
            recordStep("Play refused — no VLC source to try", errorMessage ?? "")
            finishDiagnostic(errorChain: errorMessage ?? "")
            return
        }
        isLoading = true
        currentDiagnostic = PlayDiagnostic(
            channelName: data.title, sessionId: "", startedAt: Date())
        recordStep("Play started (VLC)", "\(origins.count) VLC source\(origins.count == 1 ? "" : "s")")
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start")
            errorMessage = "The local proxy couldn't start, so the film can't be relayed."
            return
        }
        // Exit during the await wins: a retry the user
        // already left never starts behind the Guide.
        guard generation == playGeneration else { return }
        recordStep("Local proxy running", "")
        if drawableView == nil {
            pendingPlay = true
            return
        }
        await tryOrigin(at: 0)
    }

    /// Play again after a stop, with the last attempt's
    /// inputs (the sheet's Play again button).
    func replay() async {
        guard let data = lastPlayData else { return }
        await play(
            data: data, resumeFrom: lastResumeFrom,
            preferredSourceURL: lastPreferredSourceURL)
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
        isBuffering = false
        stateCoalescer.reset()
        playGeneration += 1
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawableView
        let media = VLCMedia(url: url)
        let monitor = AdaptiveBufferMonitorV2(urlString: origin.url, live: false)
        bufferMonitor?.stop()
        bufferMonitor = monitor
        let learnedCaching = AdaptiveBufferCenterV2.shared.vlcMilliseconds(key: monitor.key, live: false)
        // Experiment branch only: an engaged opening
        // takes the pre-roll — its cache opens to at
        // least the 45s wait and the media starts
        // paused (WeakStreamV2.apply adds :start-paused);
        // every other opening uses the learned value
        // exactly and starts at once.
        let startLevel = WeakStreamV2.startLevel(originURL: origin.url)
        let caching = WeakStreamLadderV2.cachingMilliseconds(
            base: learnedCaching,
            forLevel: startLevel)
        media.addOption(":network-caching=\(caching)")
        recordStep("Decode", VlcDecodeV2.apply(media))
        let weakLine = WeakStreamV2.apply(media, originURL: origin.url)
        if !weakLine.isEmpty { recordStep("Weak stream", weakLine) }
        recordStep("Buffer", "VLC cache \(caching / 1000)s of a \(Int(AdaptiveBufferCenterV2.shared.target(key: monitor.key, live: false).seconds))s learned target (capped below it) - \(AdaptiveBufferCenterV2.shared.target(key: monitor.key, live: false).note); VLC takes a new cache size from the next opening, not mid-film")
        monitor.start(
            playhead: { [weak self] in self?.mediaPlayer.map { Double($0.time.intValue) / 1000 } },
            intendedPlaying: { [weak self] in
                guard let self else { return false }
                return (self.isPlaying || self.isBuffering) && !self.isPaused
            },
            onStep: { [weak self] seconds in
                self?.recordStep(
                    "Buffer raised for next time",
                    "the picture froze mid-film; VLC's cache is a start-time option, so this host's bigger buffer (\(Int(seconds))s target) applies from the next opening")
            },
            onHardStall: { [weak self] frozen in
                self?.recoverFromHardStall(frozenSeconds: frozen)
            })
        media.delegate = self
        player.media = media
        mediaPlayer = player
        recordStep("VLC media", VlcDiagnosticsV2.line(
            proxyURL: url, cachingMilliseconds: caching,
            originURL: origin.url,
            drawableInWindow: drawableView?.window != nil,
            drawablePresent: drawableView != nil))
        if WeakStreamLadderV2.preRollApplies(forLevel: startLevel) {
            guard await preRollWait(generation: playGeneration) else { return }
        }
        player.play()
        // MobileVLCKit's play() returns nothing — a play
        // libvlc silently refuses produces no state
        // change and no error, which is exactly what the
        // startup watchdog below exists to catch.
        recordStep("Player start requested", "play() called — waiting for the playing state")
        startStartupWatchdog(generation: playGeneration)
        weakMonitor?.stop()
        let weak = WeakStreamMonitorV2(mode: WeakStreamSettingsV2.currentMode())
        weakMonitor = weak
        weak.start(player: player, originURL: origin.url,
                   isPlaying: { [weak self] in self?.isPlaying == true },
                   onStep: { [weak self] line in self?.recordStep("Weak stream", line) })
    }

    /// The weak-stream pre-roll (experiment branch):
    /// an engaged opening has opened with
    /// :start-paused and a widened cache, so during
    /// this wait libvlc is downloading without
    /// presenting. The gate is wall clock — the
    /// ladder's preRollSeconds — and when it ends the
    /// caller calls play(), which resumes the paused
    /// media with whatever the wait pulled in. The
    /// loading screen shows preRollMessage throughout.
    /// Leaving the player (stop(), or a failure moving
    /// to the next origin) bumps the generation, and
    /// the wait aborts instead of starting a player
    /// nobody is watching.
    private func preRollWait(generation: Int) async -> Bool {
        var remaining = WeakStreamLadderV2.preRollSeconds
        preRollMessage = "Preparing smooth playback\u{2026} buffering ahead \u{2014} starting in \(remaining)s"
        recordStep("Weak stream", "pre-roll: holding \(remaining)s on the loading screen while the stream buffers ahead")
        while remaining > 0 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard generation == playGeneration, mediaPlayer != nil else {
                preRollMessage = nil
                return false
            }
            remaining -= 1
            if remaining > 0 {
                preRollMessage = "Preparing smooth playback\u{2026} buffering ahead \u{2014} starting in \(remaining)s"
            }
        }
        preRollMessage = nil
        recordStep("Weak stream", "pre-roll over \u{2014} playing with whatever buffered")
        return true
    }

    /// Fail the current origin if it hasn't reached
    /// .playing within the policy's timeout (see
    /// VlcStartupPolicy). Armed per origin; the
    /// generation check and stop()'s cancel keep it from
    /// ever firing against a later origin or a stopped
    /// player.
    private func startStartupWatchdog(generation: Int) {
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(VlcStartupPolicy.timeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
            guard self.isLoading, !self.hasPlayed, self.mediaPlayer != nil else { return }
            self.recordStep("Startup timed out",
                            "stuck stage: \(BoundedStartV2.stage(entries: ProxyLog.shared.entries(since: self.currentDiagnostic?.startedAt ?? Date())).sentence), no playing state within \(Int(VlcStartupPolicy.timeoutSeconds))s — treating this source as failed")
            self.handleFailure()
        }
    }

    // MARK: Transport (M11c)



    /// Play / pause for the remote's Play/Pause button —
    /// the live VLC model's implementation, which the
    /// film model never had because the iPhone sheet
    /// offered no VLC transport. isPaused follows the
    /// player's own state callbacks as well, so a pause
    /// libvlc makes by itself is not misreported.
    func togglePlayPause() {
        guard let mediaPlayer else { return }
        if mediaPlayer.isPlaying {
            mediaPlayer.pause()
            isPaused = true
        } else {
            mediaPlayer.play()
            isPaused = false
        }
    }

    /// Skip by a signed number of seconds, clamped by
    /// TVFilmTransportLogic and applied as the fraction
    /// libvlc takes — the same path the resume seek
    /// uses, no new libvlc surface. No duration yet
    /// means no seek, never a guessed jump. The
    /// published playhead moves at once so the status
    /// line answers the remote before the next time
    /// callback lands.
    func seek(bySeconds delta: Double) {
        guard let mediaPlayer else { return }
        let position = Double(mediaPlayer.time.intValue) / 1000
        let duration = Double(mediaPlayer.media?.length.intValue ?? 0) / 1000
        guard let fraction = TVFilmTransportLogic.seekFraction(
                position: position, delta: delta, duration: duration),
              let target = TVFilmTransportLogic.seekTarget(
                position: position, delta: delta, duration: duration)
        else { return }
        mediaPlayer.position = fraction
        positionSeconds = target
        durationSeconds = duration
    }

    /// Scrub to an absolute place (the iPhone transport
    /// bar): the same clamped fraction seek the skips
    /// use, so proxy Range does the work exactly as it
    /// does for a resume.
    func seek(toSeconds target: Double) {
        seek(bySeconds: target - positionSeconds)
    }

    /// Stop playback and end the proxy session. Saves
    /// the final position first, so closing the player
    /// keeps the resume point — the same contract as
    /// the AVPlayer film player.
    func stop() {
        bufferMonitor?.stop()
        bufferMonitor = nil
        weakMonitor?.stop()
        weakMonitor = nil
        probeTask?.cancel()
        probeTask = nil
        probedOriginIndex = nil
        bridgeVerdict = nil
        currentPlayURL = nil
        playGeneration += 1
        startupTask?.cancel()
        startupTask = nil
        saveResume(force: true)
        VlcTeardownV2.stopOffMain(mediaPlayer)
        mediaPlayer = nil
        isPlaying = false
        isPaused = false
        isLoading = false
        preRollMessage = nil
        pendingPlay = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    // MARK: Bridge probe (B1)

    /// Probe the playing origin's stream for the
    /// native-player handoff verdict, once per origin
    /// (a fall-through to a new origin re-probes: the
    /// verdict describes the stream actually playing).
    /// Advisory only — it never affects playback, and a
    /// failed probe simply records its cannotBridge
    /// reason.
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

    /// Save the current position through the shared
    /// decision (PlaybackResumeV2), via the service.
    /// The periodic save runs at most every 5 seconds
    /// (v1's VLC cadence); stop() and the ended state
    /// force a final save, so the resume point a user
    /// actually leaves with is exact.
    private func saveResume(force: Bool = false) {
        guard let data = lastPlayData, let player = mediaPlayer, isPlaying
        else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastResumeSave) < 5 { return }
        let position = Double(player.time.intValue) / 1000
        let duration = Double(player.media?.length.intValue ?? 0) / 1000
        guard let write = PlaybackResumeV2.write(
            for: data, position: position, duration: duration) else { return }
        lastResumeSave = now
        let service = self.service
        Task { await write.perform(service) }
    }

    /// Publish the playhead about once a second:
    /// libvlc's time callbacks can arrive far faster
    /// than a status line needs, and every publish is a
    /// player-view render.
    private func publishPlayhead() {
        guard let player = mediaPlayer else { return }
        let position = Double(player.time.intValue) / 1000
        let duration = Double(player.media?.length.intValue ?? 0) / 1000
        if duration != durationSeconds { durationSeconds = duration }
        if abs(position - positionSeconds) >= 1 { positionSeconds = position }
    }

    /// Seek once, to the saved position, when playback
    /// is under way (libvlc seeks by fraction of the
    /// media length). A position within 10 seconds of
    /// the end is treated as finished and starts from
    /// the beginning instead — PlaybackResumeV2 decides.
    private func seekToResumeIfNeeded() {
        guard !didSeekToResume, let player = mediaPlayer else { return }
        let duration = Double(player.media?.length.intValue ?? 0) / 1000
        guard let target = PlaybackResumeV2.seekTarget(
            savedPosition: resumeFrom, duration: duration) else { return }
        didSeekToResume = true
        player.position = Float(target / duration)
    }

    // MARK: Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current, not just at finish: a play stuck in
        // its loading state is copied while still in
        // progress, and an unfinished record used to
        // show an empty proxy log even when requests had
        // arrived — which reads as "the player never
        // asked", the one thing the log exists to settle.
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
        LastDiagnosticsV2.publish(record)
    }


    /// Recovery (RecoveryPolicyV2): VLC's state may say
    /// playing over a still picture, so the frozen
    /// playhead decides. Fresh session same source at
    /// the playhead minus 3s, then the failure path.
    private func recoverFromHardStall(frozenSeconds: Double) {
        guard mediaPlayer != nil, origins.indices.contains(originIndex) else { return }
        let position = RecoveryIncidentV2.filmResumePosition(playhead: positionSeconds)
        resumeFrom = position
        didSeekToResume = false
        switch recovery.next(now: Date()) {
        case .freshSessionSameOrigin:
            recordStep("Recovery", "playhead frozen \(Int(frozenSeconds))s while VLC said playing - reconnecting to the same source at \(Int(position))s")
            statusMessage = "Reconnecting…"
            let index = originIndex
            VlcTeardownV2.stopOffMain(mediaPlayer)
            mediaPlayer = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.settleSeconds * 1_000_000_000))
                await self?.tryOrigin(at: index)
            }
        case .failOrigin:
            recordStep("Recovery", "frozen again after reconnecting - next source, same place")
            handleFailure()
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
        VlcTeardownV2.stopOffMain(mediaPlayer)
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
            ? "None of this title's \(origins.count) sources played in the VLC player. The Details below and the proxy log in Settings (Diagnostics on the TV, Playback on iPhone) say what the hosts answered."
            : "This title couldn't play in the VLC player. The Details below and the proxy log in Settings (Diagnostics on the TV, Playback on iPhone) say what the host answered."
    }
}

// MARK: - VLCMediaPlayerDelegate (film)

extension VlcFilmPlayerModelV2: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let player = aNotification.object as? VLCMediaPlayer
        let state = player?.state
        let identity = player.map(ObjectIdentifier.init)
        Task { @MainActor in
            // Only the player this opening owns: a stopped
            // player's late state, already in flight to the
            // main actor when stop() cleared its delegate,
            // must never error the channel that replaced it
            // (the Dec 11, 2026 instant-error audit).
            guard let state, let identity,
                  self.mediaPlayer.map(ObjectIdentifier.init) == identity
            else { return }
            let stateClass = VlcStartupPolicy.stateClass(of: state)
            // Every state CHANGE is a diagnostics step
            // (the "2 Guns" lesson); repeats coalesce
            // (PlayerStateCoalescerV2 - the film played
            // fine, the log was the casualty).
            let noted = self.stateCoalescer.note(
                stateClass.rawValue, playhead: self.positionSeconds)
            for line in noted.lines { self.recordStep("Player state", line) }
            guard noted.process else { return }
            switch state {
            case .playing:
                self.hasPlayed = true
                self.isBuffering = false
                self.startupTask?.cancel()
                self.startupTask = nil
                self.isLoading = false
                self.isPlaying = true
                self.isPaused = false
                self.recordStep("Player ready — playing (VLC)", "source \(self.originIndex + 1) of \(self.origins.count)")
                self.applyRememberedTracksSoon()
                self.finishDiagnostic(errorChain: "")
                if self.originIndex > 0 {
                    self.statusMessage = "Playing from an alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                    let notice = self.statusMessage ?? ""
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(TransientNoticeV2.seconds * 1_000_000_000))
                        if let self, TransientNoticeV2.shouldClear(current: self.statusMessage, shown: notice) {
                            self.statusMessage = nil
                        }
                    }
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
                // Watched to the end: the resume save
                // below deletes the row (position within
                // 10 seconds of the end), as in the
                // AVPlayer player.
                self.saveResume(force: true)
                self.isPlaying = false
                self.isLoading = false
                self.isFinished = true
                self.statusMessage = "Finished."
            case .error:
                self.handleFailure()
            case .opening, .buffering:
                // Only before first playback (Dec 10, 2026,
                // Eric: a "starting film" spinner over the
                // playing movie). VLC buffers again after the
                // resume seek and mid-film, and does not
                // promise another .playing to clear this -
                // so buffering after hasPlayed re-armed the
                // starting overlay over real video, forever.
                // A mid-film buffering indicator is its own
                // honest state, queued; it is not this one.
                if !self.hasPlayed { self.isLoading = true } else { self.isBuffering = true }
            case .stopped:
                if VlcStartupPolicy.isStartupFailure(stateClass, hasPlayed: self.hasPlayed) {
                    self.handleFailure()
                }
            case .paused:
                self.isPaused = true
            @unknown default:
                break
            }
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in
            // A pre-rolling opening sits at time zero:
            // its stray time callbacks must not clear
            // the loading screen the countdown owns.
            if self.isLoading, self.preRollMessage == nil { self.isLoading = false }
            if self.isBuffering { self.isBuffering = false }
            self.saveResume()
            self.seekToResumeIfNeeded()
            self.publishPlayhead()
        }
    }
}

// MARK: - VLCMediaDelegate (film)

extension VlcFilmPlayerModelV2: VLCMediaDelegate {
    /// Parse results are diagnostics steps too, so a
    /// media libvlc parsed but would not open is
    /// distinguishable from one it never looked at.
    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        let parsed = aMedia.isParsed
        Task { @MainActor in
            self.recordStep("Media parsed", parsed
                ? "libvlc finished parsing the media"
                : "parsing finished — media not marked parsed")
        }
    }
}

// MARK: - Live player model

@MainActor
final class VlcLivePlayerModelV2: NSObject, ObservableObject {
    @Published private(set) var isLoading = false
    /// The weak-stream pre-roll's loading-screen
    /// line (experiment branch): non-nil only while
    /// an engaged opening is holding on the loading
    /// screen, buffering ahead of the first frame.
    @Published private(set) var preRollMessage: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var triedOrigins: Int = 0
    @Published private(set) var isBuffering = false
    /// Terminal failures, the AVPlayer live model's
    /// counter mirrored, so a VLC opening can fall back
    /// the other way instead of dead-ending (Dec 11,
    /// 2026: instant VLC error, one origin, no next step).
    @Published private(set) var terminalStreamFailures = 0
    private var stateCoalescer = PlayerStateCoalescerV2()
    @Published private(set) var diagnostic: PlayDiagnostic?
    private var currentDiagnostic: PlayDiagnostic?

    /// The B1 bridge probe's verdict for the origin now
    /// playing — advisory, exactly as in the film model.
    @Published private(set) var bridgeVerdict: BridgeVerdict?
    private var probeTask: Task<Void, Never>?
    private var probedOriginIndex: Int?
    private var currentPlayURL: URL?

    private var mediaPlayer: VLCMediaPlayer?
    private weak var drawableView: UIView?
    private var origins: [StreamOrigin] = []
    private var originIndex = 0
    private var sessionId: String?
    /// The play data the current / last attempt runs on.
    private(set) var lastPlayData: ChannelPlayDataV2?
    private var pendingPlay = false
    /// True once the current origin has reached .playing
    /// — the startup-failure decision's memory.
    private var hasPlayed = false
    /// Bumped on every tryOrigin / stop (watchdog guard).
    private var playGeneration = 0
    private var recovery = RecoveryIncidentV2()
    private var startupTask: Task<Void, Never>?
    private var bufferMonitor: AdaptiveBufferMonitorV2?
    private var weakMonitor: WeakStreamMonitorV2?
    /// Set by whoever owns the fallback (the iOS centre,
    /// the TV player) BEFORE a retry or hand-off, and
    /// written into the next play's record. Without it
    /// the fallback was invisible by construction: a
    /// retry builds a fresh diagnostic, so the record
    /// Eric copied on Dec 11 could only ever show the
    /// last attempt and never that anything else was
    /// tried (Dec 11, 2026, Bear).
    var fallbackNoteForNextPlay: String?

    /// The store seam for the Recently Watched write.
    private let service: PlaybackService

    init(service: PlaybackService) {
        self.service = service
    }

    var originCount: Int { origins.count }
    var currentOriginNumber: Int { originIndex + 1 }

    /// The key of the channel this player is set to —
    /// the live AVPlayer model's currentKey contract, so
    /// the sheet can tell "reopened for the channel
    /// already playing" from a new channel. Active
    /// sessions only: lastPlayData survives stop() and
    /// terminal failure (Retry reads it), so naming it
    /// unconditionally made the TV player refuse to
    /// ever restart the same .ts channel after leaving
    /// or failing it (Dec 10 2026).
    var currentKey: String {
        (isPlaying || isLoading) ? (lastPlayData?.channelKey ?? "") : ""
    }

    func attachDrawable(_ view: UIView) {
        drawableView = view
        mediaPlayer?.drawable = view
        if pendingPlay {
            pendingPlay = false
            Task { await tryOrigin(at: originIndex) }
        }
    }

    // MARK: Tracks

    /// Live tracks: no per-channel memory (a channel's
    /// tracks change with the program - see
    /// VlcTrackMemoryV2), so a pick applies to this
    /// opening only and the record names it.
    func trackSnapshot() -> VlcTrackSnapshotV2 { VlcTracksV2.snapshot(mediaPlayer) }
    func selectAudioTrack(_ track: VlcTrackV2) {
        mediaPlayer?.currentAudioTrackIndex = track.id
        recordStep("Audio track", track.name)
    }
    func selectSubtitleTrack(_ track: VlcTrackV2) {
        mediaPlayer?.currentVideoSubTitleIndex = track.id
        recordStep("Subtitles", track.name)
    }

    /// Start playing a channel's origins, in order — the
    /// same contract as the live AVPlayer model,
    /// including the VPN-only refusal (the backstop
    /// behind the disabled Play button in the channel
    /// details; the play data carries the flag, the VPN
    /// state is the caller's).
    func play(data: ChannelPlayDataV2, vpnDetected: Bool) async {
        stop()
        let generation = playGeneration
        lastPlayData = data
        origins = data.origins
        originIndex = 0
        triedOrigins = 0
        errorMessage = nil
        statusMessage = nil
        if data.vpnOnly, !vpnDetected {
            errorMessage = VpnMonitor.vpnRestrictedMessage
            return
        }
        guard !origins.isEmpty else {
            errorMessage = "This channel has no stream address saved."
            return
        }
        isLoading = true
        currentDiagnostic = PlayDiagnostic(
            channelName: data.channelName, sessionId: "", startedAt: Date())
        recordStep("Play started (VLC)", "\(origins.count) origin\(origins.count == 1 ? "" : "s") - \(VlcDiagnosticsV2.routingLine(originURLs: origins.map(\.url)))")
        if let note = fallbackNoteForNextPlay {
            fallbackNoteForNextPlay = nil
            recordStep("Fallback", note)
        }
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            recordStep("Local proxy failed to start", "")
            finishDiagnostic(errorChain: "Local proxy couldn't start")
            errorMessage = "The local proxy couldn't start, so the stream can't be relayed."
            return
        }
        guard generation == playGeneration else { return }
        recordStep("Local proxy running", "")
        if drawableView == nil {
            pendingPlay = true
            return
        }
        await tryOrigin(at: 0)
    }

    /// Retry from the first origin with a fresh proxy
    /// session, against the VPN state as it is now.
    func retry(vpnDetected: Bool) async {
        guard let data = lastPlayData, !data.origins.isEmpty else { return }
        await play(data: data, vpnDetected: vpnDetected)
    }

    /// Stop playback and end the proxy session.
    func stop() {
        bufferMonitor?.stop()
        bufferMonitor = nil
        weakMonitor?.stop()
        weakMonitor = nil
        probeTask?.cancel()
        probeTask = nil
        probedOriginIndex = nil
        bridgeVerdict = nil
        currentPlayURL = nil
        playGeneration += 1
        startupTask?.cancel()
        startupTask = nil
        VlcTeardownV2.stopOffMain(mediaPlayer)
        mediaPlayer = nil
        isPlaying = false
        isLoading = false
        preRollMessage = nil
        pendingPlay = false
        if let sessionId {
            LocalProxyServer.shared.endSession(sessionId)
            self.sessionId = nil
        }
    }

    /// Play / pause for the remote's Play/Pause button —
    /// v1's VlcLivePlayerViewModel had this and the TV
    /// player view (its only caller) kept the habit at
    /// M10; the iOS sheets never offered it for VLC.
    /// Mirrors v1's implementation exactly.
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
        // A web page becomes a stream here, at play time,
        // or fails this origin plainly — the AVPlayer
        // live model's rule, mirrored (Dec 10, 2026): a
        // channel routed to VLC by a .ts first origin can
        // still fall through to a YouTube page, and it
        // resolves the same way. The generation guard
        // runs again after the wait, so a stop during
        // resolution starts no player.
        let generation = playGeneration
        let playable: StreamOrigin
        do {
            playable = try await LivePageResolverV2.playableOrigin(for: origin) { label, detail in
                self.recordStep(label, detail)
            }
        } catch {
            guard generation == playGeneration else { return }
            failCurrentOrigin(detail: error.localizedDescription)
            return
        }
        guard generation == playGeneration else { return }
        let proxy = LocalProxyServer.shared
        if let sessionId {
            proxy.endSession(sessionId)
        }
        var sessionOrigins = Array(origins[index...])
        sessionOrigins[0] = playable
        let session = proxy.createSession(origins: sessionOrigins)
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
        currentPlayURL = url
        hasPlayed = false
        isBuffering = false
        stateCoalescer.reset()
        playGeneration += 1
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawableView
        let media = VLCMedia(url: url)
        // 5s network cache (default 1s); the 30s startup
        // watchdog still has ample room.
        let monitor = AdaptiveBufferMonitorV2(urlString: playable.url, live: true)
        bufferMonitor?.stop()
        bufferMonitor = monitor
        let learnedCaching = AdaptiveBufferCenterV2.shared.vlcMilliseconds(key: monitor.key, live: true)
        // Experiment branch only, as in the film model:
        // an engaged opening takes the pre-roll — cache
        // opened to at least the 45s wait, media starts
        // paused; every other opening uses the learned
        // value exactly and starts at once.
        let startLevel = WeakStreamV2.startLevel(originURL: playable.url)
        let caching = WeakStreamLadderV2.cachingMilliseconds(
            base: learnedCaching,
            forLevel: startLevel)
        // The proxy ring and runway follow the learned
        // target in VLC too - they were only ever told in
        // the native player, so VLC prefetched to the
        // 25s default whatever this host had earned.
        proxy.setBufferTarget(
            seconds: AdaptiveBufferCenterV2.shared.target(key: monitor.key, live: true).seconds,
            sessionId: session)
        media.addOption(":network-caching=\(caching)")
        recordStep("Decode", VlcDecodeV2.apply(media))
        let weakLine = WeakStreamV2.apply(media, originURL: playable.url)
        if !weakLine.isEmpty { recordStep("Weak stream", weakLine) }
        recordStep("Buffer", "VLC cache \(caching / 1000)s of a \(Int(AdaptiveBufferCenterV2.shared.target(key: monitor.key, live: true).seconds))s learned target (VLC cache is capped below the target so starts stay quick) - \(AdaptiveBufferCenterV2.shared.target(key: monitor.key, live: true).note); VLC takes a new cache size from the next opening")
        monitor.start(
            playhead: { [weak self] in self?.mediaPlayer.map { Double($0.time.intValue) / 1000 } },
            intendedPlaying: { [weak self] in
                guard let self else { return false }
                return self.isPlaying || self.isBuffering
            },
            onStep: { [weak self] seconds in
                self?.recordStep(
                    "Buffer raised for next time",
                    "the picture froze mid-stream; VLC's cache is a start-time option, so this host's bigger buffer (\(Int(seconds))s target, 45s cap) applies from the next opening")
            },
            onHardStall: { [weak self] frozen in
                self?.recoverFromHardStall(frozenSeconds: frozen)
            })
        media.delegate = self
        player.media = media
        mediaPlayer = player
        recordStep("VLC media", VlcDiagnosticsV2.line(
            proxyURL: url, cachingMilliseconds: caching,
            originURL: playable.url,
            drawableInWindow: drawableView?.window != nil,
            drawablePresent: drawableView != nil)
            + " · fresh VLCMediaPlayer for this origin (never reused after an error), drawable set before media")
        if WeakStreamLadderV2.preRollApplies(forLevel: startLevel) {
            guard await preRollWait(generation: playGeneration) else { return }
        }
        player.play()
        recordStep("Player start requested", "play() called — waiting for the playing state")
        startStartupWatchdog(generation: playGeneration)
        weakMonitor?.stop()
        let weak = WeakStreamMonitorV2(mode: WeakStreamSettingsV2.currentMode())
        weakMonitor = weak
        weak.start(player: player, originURL: playable.url,
                   isPlaying: { [weak self] in self?.isPlaying == true },
                   onStep: { [weak self] line in self?.recordStep("Weak stream", line) })
    }

    /// The weak-stream pre-roll (experiment branch):
    /// an engaged opening has opened with
    /// :start-paused and a widened cache, so during
    /// this wait libvlc is downloading without
    /// presenting. The gate is wall clock — the
    /// ladder's preRollSeconds — and when it ends the
    /// caller calls play(), which resumes the paused
    /// media with whatever the wait pulled in. The
    /// loading screen shows preRollMessage throughout.
    /// Leaving the player (stop(), or a failure moving
    /// to the next origin) bumps the generation, and
    /// the wait aborts instead of starting a player
    /// nobody is watching.
    private func preRollWait(generation: Int) async -> Bool {
        var remaining = WeakStreamLadderV2.preRollSeconds
        preRollMessage = "Preparing smooth playback\u{2026} buffering ahead \u{2014} starting in \(remaining)s"
        recordStep("Weak stream", "pre-roll: holding \(remaining)s on the loading screen while the stream buffers ahead")
        while remaining > 0 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard generation == playGeneration, mediaPlayer != nil else {
                preRollMessage = nil
                return false
            }
            remaining -= 1
            if remaining > 0 {
                preRollMessage = "Preparing smooth playback\u{2026} buffering ahead \u{2014} starting in \(remaining)s"
            }
        }
        preRollMessage = nil
        recordStep("Weak stream", "pre-roll over \u{2014} playing with whatever buffered")
        return true
    }

    /// The film model's watchdog, mirrored (see
    /// VlcStartupPolicy): fail the origin if it hasn't
    /// reached .playing within the timeout.
    private func startStartupWatchdog(generation: Int) {
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(VlcStartupPolicy.timeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
            guard self.isLoading, !self.hasPlayed, self.mediaPlayer != nil else { return }
            self.recordStep("Startup timed out",
                            "stuck stage: \(BoundedStartV2.stage(entries: ProxyLog.shared.entries(since: self.currentDiagnostic?.startedAt ?? Date())).sentence), no playing state within \(Int(VlcStartupPolicy.timeoutSeconds))s — treating this origin as failed")
            self.handleFailure()
        }
    }

    /// Probe the playing origin's stream for the
    /// native-player handoff verdict, once per origin —
    /// the film model's contract, mirrored.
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

    /// The same Recently Watched row the AVPlayer live
    /// model writes when a channel starts playing,
    /// through the service.
    private func recordRecentlyWatched() {
        guard let data = lastPlayData, !data.channelKey.isEmpty else { return }
        let service = self.service
        Task {
            _ = await service.recordRecentlyWatched(
                key: data.channelKey, name: data.channelName)
        }
    }

    // MARK: Diagnostics

    private func recordStep(_ label: String, _ detail: String) {
        currentDiagnostic?.steps.append(DiagnosticStep(time: Date(), label: label, detail: detail))
        // Keep the published record's proxy-log section
        // current during the play (see the film model).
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
        LastDiagnosticsV2.publish(record)
    }


    func restartStream() {
        guard origins.indices.contains(originIndex) else { return }
        recovery = RecoveryIncidentV2()
        recordStep("Recovery", "restarted by hand - fresh session, same source")
        statusMessage = "Reconnecting…"
        let index = originIndex
        VlcTeardownV2.stopOffMain(mediaPlayer)
        mediaPlayer = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.settleSeconds * 1_000_000_000))
            await self?.tryOrigin(at: index)
        }
    }

    private func recoverFromHardStall(frozenSeconds: Double,
                                      alreadyDeferred: Bool = false) {
        guard mediaPlayer != nil, origins.indices.contains(originIndex) else { return }
        if let sessionId,
           let line = LocalProxyServer.shared.streamNumbersLine(sessionId: sessionId) {
            recordStep("Stream numbers", line)
        }
        if let sessionId,
           RecoveryPolicyV2.shouldDefer(
            secondsSinceUpstreamByte: LocalProxyServer.shared
                .secondsSinceUpstreamByte(sessionId: sessionId),
            alreadyDeferred: alreadyDeferred) {
            recordStep("Recovery", "frozen \(Int(frozenSeconds))s but upstream bytes arrived seconds ago - waiting \(Int(RecoveryPolicyV2.deferSeconds))s once instead of downloading the slow segment again")
            statusMessage = "Buffering…"
            let generation = playGeneration
            let head = mediaPlayer.map { Double($0.time.intValue) / 1000 } ?? 0
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.deferSeconds * 1_000_000_000))
                guard let self, generation == self.playGeneration,
                      let player = self.mediaPlayer else { return }
                if abs(Double(player.time.intValue) / 1000 - head) > 0.25 {
                    self.statusMessage = nil
                    self.recordStep("Recovery", "the slow segment landed and playback moved again - no reconnect needed")
                    return
                }
                self.recoverFromHardStall(
                    frozenSeconds: frozenSeconds + RecoveryPolicyV2.deferSeconds,
                    alreadyDeferred: true)
            }
            return
        }
        switch recovery.next(now: Date()) {
        case .freshSessionSameOrigin:
            recordStep("Recovery", "playhead frozen \(Int(frozenSeconds))s while VLC said playing - reconnecting to the same source with a fresh session")
            statusMessage = "Reconnecting…"
            let index = originIndex
            VlcTeardownV2.stopOffMain(mediaPlayer)
            mediaPlayer = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(RecoveryPolicyV2.settleSeconds * 1_000_000_000))
                await self?.tryOrigin(at: index)
            }
        case .failOrigin:
            recordStep("Recovery", "frozen again after reconnecting - this source is done for this incident")
            handleFailure()
        }
    }

    private func handleFailure() {
        guard mediaPlayer != nil else { return }
        failCurrentOrigin(detail: nil)
    }

    /// One origin failed — the VLC player rejected it
    /// (`detail` nil: libvlc gives no sentence of its
    /// own), or a web page could not become a stream and
    /// the resolver's plain sentence is the detail
    /// (Dec 10, 2026). Either way the next origin is
    /// tried, and the terminal error keeps the sentence
    /// when there is one.
    private func failCurrentOrigin(detail: String?) {
        startupTask?.cancel()
        startupTask = nil
        let failedHost = origins.indices.contains(originIndex) ? origins[originIndex].host : "(unknown host)"
        recordStep("Origin \(originIndex + 1) failed (VLC)",
                   detail.map { "\(failedHost) — \($0)" } ?? failedHost)
        currentDiagnostic?.originAttempts.append(
            DiagnosticOriginAttempt(index: originIndex, host: failedHost,
                                    result: "failed: \(detail ?? "VLC player error")"))
        VlcTeardownV2.stopOffMain(mediaPlayer)
        mediaPlayer = nil
        if originIndex + 1 < origins.count {
            statusMessage = "Source \(originIndex + 1) of \(origins.count) (\(failedHost)) didn't play — trying the next one…"
            Task { await tryOrigin(at: originIndex + 1) }
            return
        }
        isLoading = false
        isPlaying = false
        if let sessionId {
            recordStep("Proxy connections",
                       LocalProxyServer.shared.connectionReport(sessionId: sessionId))
        }
        finishDiagnostic(errorChain: detail ?? "VLC player error")
        terminalStreamFailures += 1
        if let detail {
            errorMessage = origins.count > 1
                ? "None of this channel's \(origins.count) sources played. Last error: \(detail)"
                : detail
        } else {
            errorMessage = origins.count > 1
                ? "None of this channel's \(origins.count) sources played in the VLC player. The Details below and the proxy log in Settings (Diagnostics on the TV, Playback on iPhone) say what the hosts answered."
                : "This channel couldn't play in the VLC player. The Details below and the proxy log in Settings (Diagnostics on the TV, Playback on iPhone) say what the host answered."
        }
    }
}

// MARK: - VLCMediaPlayerDelegate (live)

extension VlcLivePlayerModelV2: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let player = aNotification.object as? VLCMediaPlayer
        let state = player?.state
        let identity = player.map(ObjectIdentifier.init)
        Task { @MainActor in
            // Only the player this opening owns: a stopped
            // player's late state, already in flight to the
            // main actor when stop() cleared its delegate,
            // must never error the channel that replaced it
            // (the Dec 11, 2026 instant-error audit).
            guard let state, let identity,
                  self.mediaPlayer.map(ObjectIdentifier.init) == identity
            else { return }
            let stateClass = VlcStartupPolicy.stateClass(of: state)
            let noted = self.stateCoalescer.note(stateClass.rawValue)
            for line in noted.lines { self.recordStep("Player state", line) }
            guard noted.process else { return }
            switch state {
            case .playing:
                self.hasPlayed = true
                self.isBuffering = false
                self.startupTask?.cancel()
                self.startupTask = nil
                self.isLoading = false
                self.isPlaying = true
                self.recordStep("Player ready — playing (VLC)", "origin \(self.originIndex + 1) of \(self.origins.count)")
                self.finishDiagnostic(errorChain: "")
                if self.originIndex > 0 {
                    self.statusMessage = "Playing via alternate source (\(self.originIndex + 1) of \(self.origins.count)) — the earlier source\(self.originIndex == 1 ? "" : "s") didn't play."
                    let notice = self.statusMessage ?? ""
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(TransientNoticeV2.seconds * 1_000_000_000))
                        if let self, TransientNoticeV2.shouldClear(current: self.statusMessage, shown: notice) {
                            self.statusMessage = nil
                        }
                    }
                } else {
                    self.statusMessage = nil
                }
                self.recordRecentlyWatched()
                self.startBridgeProbeIfNeeded()
            case .error:
                self.handleFailure()
            case .opening, .buffering:
                // Only before first playback (Dec 10, 2026,
                // Eric: a "starting film" spinner over the
                // playing movie). VLC buffers again after the
                // resume seek and mid-film, and does not
                // promise another .playing to clear this -
                // so buffering after hasPlayed re-armed the
                // starting overlay over real video, forever.
                // A mid-film buffering indicator is its own
                // honest state, queued; it is not this one.
                if !self.hasPlayed { self.isLoading = true } else { self.isBuffering = true }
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

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in
            // Time advancing is playback, whatever the
            // state machine last said. A pre-rolling
            // opening sits at time zero, though: its
            // stray callbacks must not clear the loading
            // screen the countdown owns.
            if self.isLoading, self.preRollMessage == nil { self.isLoading = false }
            if self.isBuffering { self.isBuffering = false }
        }
    }
}

// MARK: - VLCMediaDelegate (live)

extension VlcLivePlayerModelV2: VLCMediaDelegate {
    /// Parse results are diagnostics steps too (see
    /// the film model's conformance).
    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        let parsed = aMedia.isParsed
        Task { @MainActor in
            self.recordStep("Media parsed", parsed
                ? "libvlc finished parsing the media"
                : "parsing finished — media not marked parsed")
        }
    }
}


// MARK: - The B1 bridge probe (moved from v1's
// NativePlayerBridge.swift at M10 — that file was
// the probe alone; the filename stayed historical)

enum BridgeTrackKind: Equatable {
    case video
    case audio
    case other
}

/// One track as the classifier sees it: its kind and its
/// codec fourcc as a normalised string ("h264", "avc1",
/// "vp09", "mp4a", "ac-3", … — lowercased, whitespace
/// trimmed; libvlc fourccs can carry a trailing space, e.g.
/// "dts ").
struct BridgeTrackDescriptor: Equatable {
    let kind: BridgeTrackKind
    let fourcc: String

    /// nonisolated: pure value construction/normalisation —
    /// the classification layer is deliberately isolation-free
    /// so the tests (and any background caller) can use it
    /// without an actor hop, under the project's default
    /// MainActor isolation.
    nonisolated init(kind: BridgeTrackKind, fourcc: String) {
        self.kind = kind
        self.fourcc = fourcc.lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// A fourcc packed in a UInt32 (the form
    /// VLCMediaTracksInformationCodec arrives in) as its
    /// four characters, big-endian — "avc1" is 0x61766331.
    nonisolated static func fourccString(from raw: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((raw >> 24) & 0xff), UInt8((raw >> 16) & 0xff),
            UInt8((raw >> 8) & 0xff), UInt8(raw & 0xff),
        ]
        let string = String(bytes.map { Character(UnicodeScalar($0)) })
        return string.lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// A display name for a fourcc — the names a person
    /// recognises, falling back to the fourcc itself.
    nonisolated static func displayName(forFourcc fourcc: String) -> String {
        switch fourcc {
        case "h264", "avc1", "avc2", "avc3", "avc4": return "H.264"
        case "hev1", "hvc1", "hevc", "h265": return "HEVC"
        case "vp09", "vp9": return "VP9"
        case "vp08": return "VP8"
        case "av01": return "AV1"
        case "mp4v": return "MPEG-4"
        case "mp4a", "aac": return "AAC"
        case "ac-3", "ac3": return "AC-3"
        case "eac3", "ec-3": return "E-AC-3"
        case "dts", "dtsc", "dtsh", "dtsl": return "DTS"
        case "mp3", "mpga", "mp2": return "MP3"
        case "opus": return "Opus"
        case "vorb": return "Vorbis"
        case "flac": return "FLAC"
        default: return fourcc.uppercased()
        }
    }
}

enum BridgeVerdict: Equatable {
    /// Video H.264/HEVC + audio AAC or absent: a remux is a
    /// pure repackage.
    case nativeCopy
    /// Video passes; the first audio track needs converting
    /// to AAC. The associated value is its display name.
    case audioTranscode(audioCodec: String)
    /// No bridge for this stream; the reason is plain
    /// language for the UI.
    case cannotBridge(reason: String)

    /// nonisolated: a pure function of the case — see
    /// BridgeTrackDescriptor.init for why the verdict layer
    /// is isolation-free.
    nonisolated var isAvailable: Bool {
        switch self {
        case .nativeCopy, .audioTranscode: return true
        case .cannotBridge: return false
        }
    }

    /// The line the VLC sheets show after "Native player
    /// handoff:".
    nonisolated var line: String {
        switch self {
        case .nativeCopy:
            return "Available (direct copy)"
        case .audioTranscode:
            return "Available (audio converted)"
        case .cannotBridge(let reason):
            return "Not available — \(reason)"
        }
    }
}

enum BridgeProbeClassifier {
    /// Video fourccs the native player decodes from a remux.
    private nonisolated static let nativeVideoFourccs: Set<String> = [
        "h264", "avc1", "avc2", "avc3", "avc4",
        "hev1", "hvc1", "hevc", "h265",
    ]
    /// Audio fourccs the native player takes as-is.
    private nonisolated static let nativeAudioFourccs: Set<String> = ["mp4a", "aac"]

    /// Classify a stream from its tracks. Rules:
    ///   - The FIRST video track decides the video verdict
    ///     (there is one in practice; if there were several,
    ///     the first is the one a player shows).
    ///   - The FIRST audio track decides the audio verdict:
    ///     it is the track VLC selects by default, so it is
    ///     the track a handoff would carry. A later AAC track
    ///     does not rescue an AC-3 first track.
    ///   - No video track → no handoff (there is nothing for
    ///     the native player's video pipeline to gain, and an
    ///     audio-only stream is not what the bridge is for).
    ///   - No audio track → the video verdict stands alone.
    ///   - Text/other tracks are ignored.
    nonisolated static func classify(_ tracks: [BridgeTrackDescriptor]) -> BridgeVerdict {
        guard let video = tracks.first(where: { $0.kind == .video }) else {
            return .cannotBridge(reason: "No video track in this stream")
        }
        guard nativeVideoFourccs.contains(video.fourcc) else {
            return .cannotBridge(reason:
                "Video is \(BridgeTrackDescriptor.displayName(forFourcc: video.fourcc)), which the native player can't decode")
        }
        guard let audio = tracks.first(where: { $0.kind == .audio }) else {
            return .nativeCopy
        }
        if nativeAudioFourccs.contains(audio.fourcc) {
            return .nativeCopy
        }
        return .audioTranscode(
            audioCodec: BridgeTrackDescriptor.displayName(forFourcc: audio.fourcc))
    }
}

/// Reads a stream's tracks WITHOUT playing it: parse the
/// media through MobileVLCKit and read tracksInformation
/// once parsing lands. Any failure — the parse failing,
/// timing out, or yielding no readable tracks — is a
/// .cannotBridge verdict with a plain reason, never a throw:
/// the handoff line is advisory, and a failed probe must
/// never disturb the VLC playback already under way.
enum VlcMediaProbe {
    static let timeoutSeconds: Double = 10

    static func probe(url: URL) async -> BridgeVerdict {
        let media = VLCMedia(url: url)
        // The real MobileVLCKit 3.7 Swift surface (Eric's
        // build, Dec 8 — two diagnostics on this one call):
        // the method's Swift name is parse(options:timeout:)
        // — there is no `withOptions` label — and
        // VLCMediaParsingOptions' cases keep their full C
        // names in the Swift interface (VLCMediaParseNetwork,
        // VLCMediaFetchNetwork), so there is no leading-dot
        // .fetchNetwork member for the compiler to infer.
        // The mask is therefore built from the documented
        // raw values: VLCMediaParseNetwork (0x01 — parse
        // media even if it's a network file) |
        // VLCMediaFetchNetwork (0x04 — fetch meta using
        // network resources). Track info comes from the
        // parse itself.
        _ = media.parse(
            options: VLCMediaParsingOptions(rawValue: 0x01 | 0x04),
            timeout: Int32(timeoutSeconds * 1000))
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if Task.isCancelled {
                media.parseStop()
                return .cannotBridge(reason: "Format check was cancelled")
            }
            switch media.parsedStatus {
            case .done:
                let tracks = descriptors(from: media)
                guard !tracks.isEmpty else {
                    return .cannotBridge(reason: "Couldn't read this stream's format")
                }
                return BridgeProbeClassifier.classify(tracks)
            case .failed, .timeout:
                return .cannotBridge(reason: "Couldn't read this stream's format")
            default:
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        media.parseStop()
        return .cannotBridge(reason: "Couldn't read this stream's format in time")
    }

    /// tracksInformation dictionaries → descriptors. Only
    /// video/audio tracks are carried over; the codec arrives
    /// as an NSNumber holding the packed fourcc.
    static func descriptors(from media: VLCMedia) -> [BridgeTrackDescriptor] {
        let infos = (media.tracksInformation as? [[String: Any]]) ?? []
        return infos.compactMap { info in
            guard let type = info[VLCMediaTracksInformationType] as? String else { return nil }
            let kind: BridgeTrackKind
            if type == VLCMediaTracksInformationTypeVideo {
                kind = .video
            } else if type == VLCMediaTracksInformationTypeAudio {
                kind = .audio
            } else {
                return nil
            }
            let raw = (info[VLCMediaTracksInformationCodec] as? NSNumber)?.uint32Value ?? 0
            return BridgeTrackDescriptor(
                kind: kind, fourcc: BridgeTrackDescriptor.fourccString(from: raw))
        }
    }
}

// MARK: - Startup policy + video surface (moved from
// v1's VlcPlayback.swift at M10)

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
    /// A8-class devices get honest time (software decode
    /// through the proxy in Debug is not a phone start).
    static var timeoutSeconds: TimeInterval {
        BulkMemoryGuardV2.isLowMemory() ? 60 : 30
    }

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

/// The surface VLC renders into: a plain black UIView the
/// view model registers as the player's drawable.
/// What libvlc was actually handed, one diagnostics
/// line (Dec 11, 2026 instant-error audit): the proxy
/// URL's shape with the session to its prefix, the one
/// option applied, the origin's extension (why this
/// engine), and whether a drawable existed and was in a
/// window when play() was called. libvlc gives no error
/// sentence of its own, so the construction has to be
/// in the record before the error is.
nonisolated enum VlcDiagnosticsV2 {
    static func line(
        proxyURL: URL, cachingMilliseconds: Int, originURL: String,
        drawableInWindow: Bool, drawablePresent: Bool
    ) -> String {
        let session = proxyURL.pathComponents.last ?? ""
        let ext = URL(string: originURL)?.pathExtension.lowercased() ?? ""
        let drawable = !drawablePresent ? "no drawable"
            : drawableInWindow ? "drawable in window" : "drawable NOT in a window"
        return "http://127.0.0.1:\(proxyURL.port ?? 0)/play/\(String(session.prefix(8)))…"
            + " (no extension by design: the session id is the path, libvlc probes what the proxy serves)"
            + " · :network-caching=\(cachingMilliseconds)"
            + " · origin .\(ext.isEmpty ? "(none)" : ext) · \(drawable)"
    }

    /// Why VLC has this channel, from the origin shapes
    /// alone (extensions only -- never a host, path or
    /// credential): routing sends a channel to VLC only
    /// when every origin is raw .ts, so anything else
    /// here arrived by fallback or a manual pick.
    static func routingLine(originURLs: [String]) -> String {
        let exts = originURLs.map {
            URL(string: $0)?.pathExtension.lowercased() ?? ""
        }
        let shapes = exts.map { $0.isEmpty ? "(no extension)" : ".\($0)" }
            .joined(separator: ", ")
        return !exts.isEmpty && exts.allSatisfy { $0 == "ts" }
            ? "every origin is raw .ts (\(shapes)), which the native player cannot decode, so routing chose VLC"
            : "origin shapes \(shapes) - not all raw .ts, so VLC has this by fallback or a manual source pick, not first routing"
    }
}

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

// MARK: - Audio and subtitle tracks

/// One VLC track as the picker shows it: libvlc's own
/// id and name (language and all, exactly as VLCKit
/// gives them -- inventing prettier names would lose
/// the forced/commentary distinctions panels encode).
nonisolated struct VlcTrackV2: Equatable, Identifiable, Sendable {
    var id: Int32
    var name: String
}

nonisolated struct VlcTrackSnapshotV2: Equatable, Sendable {
    var audio: [VlcTrackV2] = []
    var subtitles: [VlcTrackV2] = []
    var currentAudio: Int32 = -1
    var currentSubtitle: Int32 = -1
    /// A picker is worth opening only when there is a
    /// choice: more than one audio track, or any real
    /// subtitle track beside Off.
    var hasChoice: Bool {
        audio.count > 1 || subtitles.contains { $0.id != -1 }
    }
}

/// VLCKit track access, verified Dec 11, 2026 against
/// VideoLAN's published VLCMediaPlayer.h (the 3.x API
/// the Podfile's ~> 3.7 resolves; these properties have
/// been stable since 2.x): inside NS_ASSUME_NONNULL,
/// `@property (readwrite) int currentAudioTrackIndex`,
/// `NSArray *audioTrackNames / audioTrackIndexes`,
/// `int currentVideoSubTitleIndex` (that spelling),
/// `NSArray *videoSubTitlesNames / videoSubTitlesIndexes`.
/// Swift sees Int32 and untyped [Any] (NSNumber ids,
/// NSString names), so conversion is defensive and
/// pure below. libvlc's subtitle list normally carries
/// -1 ("Disable") itself; Off is added only when it
/// does not, and renamed plainly either way.
enum VlcTracksV2 {
    nonisolated static func tracks(
        names: [Any], indexes: [Any], subtitles: Bool
    ) -> [VlcTrackV2] {
        var out: [VlcTrackV2] = []
        for (position, raw) in indexes.enumerated() {
            guard let id = (raw as? NSNumber)?.int32Value else { continue }
            let name = position < names.count
                ? (names[position] as? String) ?? "" : ""
            out.append(VlcTrackV2(
                id: id,
                name: id == -1 && subtitles ? "Off"
                    : name.isEmpty ? "Track \(position + 1)" : name))
        }
        if subtitles, !out.isEmpty, !out.contains(where: { $0.id == -1 }) {
            out.insert(VlcTrackV2(id: -1, name: "Off"), at: 0)
        }
        return out
    }

    @MainActor
    static func snapshot(_ player: VLCMediaPlayer?) -> VlcTrackSnapshotV2 {
        guard let player else { return VlcTrackSnapshotV2() }
        return VlcTrackSnapshotV2(
            audio: tracks(names: player.audioTrackNames,
                          indexes: player.audioTrackIndexes, subtitles: false),
            subtitles: tracks(names: player.videoSubTitlesNames,
                              indexes: player.videoSubTitlesIndexes, subtitles: true),
            currentAudio: player.currentAudioTrackIndex,
            currentSubtitle: player.currentVideoSubTitleIndex)
    }
}

/// The picker itself, shared: read fresh when it opens
/// (tracks arrive after playback starts and can change),
/// current selection checked, a tap applies at once and
/// re-reads so the check is libvlc's answer, not hope.
/// Playback never stops for this view on either platform.
struct VlcTrackPickerV2: View {
    let load: @MainActor () -> VlcTrackSnapshotV2
    let selectAudio: @MainActor (VlcTrackV2) -> Void
    let selectSubtitle: @MainActor (VlcTrackV2) -> Void
    @State private var snapshot = VlcTrackSnapshotV2()

    var body: some View {
        List {
            if !snapshot.hasChoice {
                Section {
                    Text("This stream has one audio track and no subtitles, so there is nothing to choose. Tracks can also take a few seconds to appear after a stream starts.")
                        .foregroundStyle(.secondary)
                    Button("Check again") { snapshot = load() }
                }
            }
            if snapshot.audio.count > 1 {
                Section("Audio") {
                    ForEach(snapshot.audio) { track in
                        row(track, current: snapshot.currentAudio) {
                            selectAudio(track); snapshot = load()
                        }
                    }
                }
            }
            if snapshot.subtitles.contains(where: { $0.id != -1 }) {
                Section("Subtitles") {
                    ForEach(snapshot.subtitles) { track in
                        row(track, current: snapshot.currentSubtitle) {
                            selectSubtitle(track); snapshot = load()
                        }
                    }
                }
            }
        }
        .onAppear { snapshot = load() }
    }

    private func row(
        _ track: VlcTrackV2, current: Int32, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: track.id == current
                      ? "checkmark.circle.fill" : "circle")
                Text(track.name)
                Spacer()
            }
        }
    }
}

/// Per-film track memory: the chosen track NAME per film
/// and kind, device-local. Names, not libvlc ids -- ids
/// are a source's numbering and the same film from
/// another source renumbers; a name that no longer
/// exists simply does not apply. Live gets no memory:
/// a channel's tracks change with the program.
nonisolated enum VlcTrackMemoryV2 {
    private static let key = "vlcTrackNamesByFilmV2"
    static func remember(filmKey: String, kind: String, name: String) {
        guard !filmKey.isEmpty else { return }
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        all["\(kind)|\(filmKey)"] = name
        UserDefaults.standard.set(all, forKey: key)
    }
    static func remembered(filmKey: String, kind: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?["\(kind)|\(filmKey)"]
    }
}

#if os(tvOS)
/// The TV face of the track picker: the same solid
/// panel every TV menu gets (TVMenuPanelV2), over the
/// still-playing picture - never a sheet, never a stop.
/// Menu closes the panel only (the player underneath
/// also guards its own exit while this is up); Done is
/// there for a remote that would rather press than
/// back out. Focus lands on Done so the panel always
/// owns the remote the moment it appears, even when
/// the stream has nothing to choose and the picker is
/// one honest sentence plus Check again.
struct TVVlcTrackPanelV2: View {
    let load: @MainActor () -> VlcTrackSnapshotV2
    let selectAudio: @MainActor (VlcTrackV2) -> Void
    let selectSubtitle: @MainActor (VlcTrackV2) -> Void
    let onClose: () -> Void
    @FocusState private var doneFocused: Bool

    var body: some View {
        TVMenuPanelV2(width: 960) {
            VStack(alignment: .leading, spacing: 24) {
                Text("Audio & subtitles")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                VlcTrackPickerV2(
                    load: load,
                    selectAudio: selectAudio,
                    selectSubtitle: selectSubtitle)
                    .frame(height: 560)
                    .focusSection()
                Button("Done") { onClose() }
                    .focused($doneFocused)
            }
        }
        .onAppear { doneFocused = true }
        .onExitCommand { onClose() }
    }
}
#endif // os(tvOS)

#endif // os(iOS) || os(tvOS)
