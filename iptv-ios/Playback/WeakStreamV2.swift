// WeakStreamV2.swift
//
// EXPERIMENTAL, disposable branch (Eric, Dec 11, 2026
// 17:24 EST: "Let's starts a branch we can try it if it
// doesn't work we can throw it away").
//
// The question: can the app tell a stream the hardware
// will struggle with, and do something honest about it?
// The AppleTV5,3 floor device (A8, 2 GB, no HEVC
// hardware decoder at any resolution) software-decodes
// HEVC on two old cores; the test stream freezing in VLC while
// the phone plays it fine is what that looks like from
// the couch. Nothing here transcodes or downsamples —
// decode is the cost and downscaling happens after
// decode. What exists:
//
// 1. Facts. What a stream actually is — codec, size,
//    frame rate, bitrate, HDR — learned cheaply: the
//    proxy already parses the HLS master it serves and
//    sniffs first segments, and a playing VLC media
//    reports its own tracks and statistics. Facts are
//    remembered per origin ON THIS DEVICE (origins are
//    keyed by URL hash, never the URL — panel addresses
//    carry credentials), and surface in the playback
//    record ("HEVC · 1080p · ~9 Mbps"). No catalog
//    probing, ever: a fact exists only because something
//    was actually played or served.
// 2. A ladder. While VLC plays, its statistics say how
//    many pictures it decoded vs lost. Sustained loss
//    escalates: framedrop at the video output, then the
//    avcodec deblocking filter skipped for non-reference
//    frames, then B-frame skipping, and finally a
//    last-resort step that decodes keyframes only.
//    Each step trades visible quality for decode
//    headroom.
// 3. Honesty about the mechanism: avcodec options are
//    read when a stream OPENS. The ladder can measure
//    mid-stream, but the step it earns applies from the
//    NEXT opening of that source (remembered per
//    origin), never by restarting a healthy play under
//    the viewer. The diagnostics say exactly that when
//    a level is earned. The level holds for the session
//    once earned — no flapping down and up.
// 4. Prevention where it is free: on a low-memory
//    device, an HLS master with several variants picks
//    a decodable rung (see HlsQualityV2.chooseWeakDevice
//    in LocalProxyServer.swift), and a channel whose
//    origins are KNOWN — H.264 on one, HEVC on another —
//    tries the H.264 one first on that device. Unknown
//    origins are never probed to find out.
//
// 5. A pre-roll when help is engaged (Eric,
//    Dec 21, 2026, this branch only): an opening that
//    starts at level 1 or higher sits on the loading
//    screen for a full 45 seconds of wall clock before
//    playback starts, downloading the whole time —
//    the media opens with :start-paused and a network
//    cache opened to at least the wait, so libvlc
//    pulls at full speed instead of filling a small
//    cache and idling. At 45 seconds the model calls
//    play() again and the stream plays with whatever
//    arrived; the gate is time, never a measured
//    amount of buffered content. On live, that is
//    also 45 seconds behind real time, by the same
//    arithmetic. Openings with no help engaged are
//    untouched: no wait, learned cache exactly.
//
// 6. A smaller picture when help is engaged
//    (Dec 21, 2026): an engaged opening's HLS
//    variant caps at 720p — H.264 at or under 720p
//    first, then any rung at or under 720p, then
//    the existing picks when no small rung exists
//    (HlsQualityV2.chooseEngaged, applied in the
//    proxy's master rewrite, Auto quality only —
//    a hand-picked quality is never overridden).
//    Single-variant masters have nothing to cap.
//
// The switch is Settings -> Playback -> "Smooth
// playback on weak streams": Auto (facts + ladder),
// On (ladder starts one level up), Off (none of this —
// no facts stored, no options added, no ranking).

import Foundation
import SwiftUI

// MARK: - Facts

/// What one origin's stream is known to be. Every field
/// is optional because every source of facts is partial:
/// a playlist may declare resolution but no codecs, a
/// sniff names the codec but not the size. An empty
/// string / zero means "not known", never a guess.
nonisolated struct StreamFactsV2: Codable, Equatable, Sendable {
    /// "HEVC", "H.264", "MPEG-2", "MPEG-4", or "".
    var codec: String = ""
    var width: Int = 0
    var height: Int = 0
    var fps: Double = 0
    /// Bits per second, from a variant's declared
    /// BANDWIDTH only — VLC's live input-bitrate figure
    /// has no trustworthy unit across kits, so it is
    /// never stored as a fact.
    var bitrateBps: Int = 0
    var hdr: Bool = false

    var isHevc: Bool { codec == "HEVC" }
    var isH264: Bool { codec == "H.264" }
    var isKnown: Bool {
        !codec.isEmpty || height > 0 || bitrateBps > 0 || hdr
    }

    /// New facts fill blanks; they never erase a known
    /// value with an unknown one.
    func merged(with newer: StreamFactsV2) -> StreamFactsV2 {
        StreamFactsV2(
            codec: newer.codec.isEmpty ? codec : newer.codec,
            width: newer.width > 0 ? newer.width : width,
            height: newer.height > 0 ? newer.height : height,
            fps: newer.fps > 0 ? newer.fps : fps,
            bitrateBps: newer.bitrateBps > 0 ? newer.bitrateBps : bitrateBps,
            hdr: hdr || newer.hdr)
    }

    /// "HEVC · 1080p · 60fps · ~9 Mbps · HDR" — only the
    /// parts that are known, in that order.
    var badge: String {
        var parts: [String] = []
        if !codec.isEmpty { parts.append(codec) }
        if height > 0 { parts.append("\(height)p") }
        if fps > 0 { parts.append("\(Int(fps.rounded()))fps") }
        if bitrateBps > 0 {
            parts.append("~\(max(1, Int((Double(bitrateBps) / 1_000_000).rounded()))) Mbps")
        }
        if hdr { parts.append("HDR") }
        return parts.joined(separator: " · ")
    }

    /// The codec kind a CODECS attribute names, or "".
    nonisolated static func codecKind(fromCodecs codecs: String?) -> String {
        let c = (codecs ?? "").lowercased()
        if c.contains("hvc1") || c.contains("hev1") || c.contains("h265") {
            return "HEVC"
        }
        if c.contains("avc1") || c.contains("h264") { return "H.264" }
        if c.contains("mp4v") { return "MPEG-4" }
        return ""
    }

    /// The codec kind a packed fourcc names, or "".
    nonisolated static func codecKind(fromFourcc fourcc: String) -> String {
        switch fourcc.lowercased() {
        case "hvc1", "hev1": return "HEVC"
        case "avc1": return "H.264"
        case "mpg2", "mp2v": return "MPEG-2"
        case "mp4v": return "MPEG-4"
        default: return ""
        }
    }
}

// MARK: - Store (device-local, by URL hash)

/// Facts and earned ladder levels, remembered per
/// origin on this device only — the right answer on
/// the A8 TV is the wrong one on the phone, so none of
/// this syncs (the OriginChoiceV2 lesson). Bounded like
/// OriginChoiceV2: past the cap, arbitrary old entries
/// go rather than tracking ages for a convenience.
nonisolated enum WeakStreamStoreV2 {
    nonisolated static let factsKey = "weakStream.facts.v1"
    nonisolated static let levelsKey = "weakStream.levels.v1"
    nonisolated static let cap = 300

    static func hash(_ url: String) -> String { SyncMergeV2.hash(url) }

    static func facts(
        forOrigin url: String,
        defaults: UserDefaults = .standard
    ) -> StreamFactsV2? {
        guard let raw = defaults.string(forKey: factsKey),
              let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode(
                [String: StreamFactsV2].self, from: data)
        else { return nil }
        return map[hash(url)]
    }

    static func remember(
        _ facts: StreamFactsV2, forOrigin url: String,
        defaults: UserDefaults = .standard
    ) {
        guard facts.isKnown else { return }
        var map = decodedFacts(defaults)
        let key = hash(url)
        map[key] = (map[key] ?? StreamFactsV2()).merged(with: facts)
        while map.count > cap, let victim = map.keys.first(where: { $0 != key }) {
            map[victim] = nil
        }
        if let data = try? JSONEncoder().encode(map),
           let raw = String(data: data, encoding: .utf8) {
            defaults.set(raw, forKey: factsKey)
        }
    }

    /// The ladder level the next opening of this origin
    /// should start at, earned by an earlier play.
    static func pendingLevel(
        forOrigin url: String,
        defaults: UserDefaults = .standard
    ) -> Int {
        (defaults.dictionary(forKey: levelsKey) as? [String: Int])?[hash(url)] ?? 0
    }

    static func setPendingLevel(
        _ level: Int, forOrigin url: String,
        defaults: UserDefaults = .standard
    ) {
        guard level > 0 else { return }
        var map = defaults.dictionary(forKey: levelsKey) as? [String: Int] ?? [:]
        let key = hash(url)
        map[key] = max(map[key] ?? 0, level)
        while map.count > cap, let victim = map.keys.first(where: { $0 != key }) {
            map[victim] = nil
        }
        defaults.set(map, forKey: levelsKey)
    }

    private static func decodedFacts(
        _ defaults: UserDefaults
    ) -> [String: StreamFactsV2] {
        guard let raw = defaults.string(forKey: factsKey),
              let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode(
                [String: StreamFactsV2].self, from: data)
        else { return [:] }
        return map
    }
}

// MARK: - Setting

nonisolated enum WeakStreamSettingsV2 {
    nonisolated static let modes = ["auto", "on", "off"]

    static func currentMode(
        defaults: UserDefaults = .standard
    ) -> String {
        let raw = defaults.string(forKey: AppSettingsKey.weakStreamMode) ?? "auto"
        return modes.contains(raw) ? raw : "auto"
    }

    static func isEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool { currentMode(defaults: defaults) != "off" }
}

// MARK: - Engagement (pure, shared with the proxy)

/// The level an origin's next opening starts at,
/// readable from anywhere — including the local
/// proxy, which picks the HLS variant at serve time
/// and cannot touch the MainActor VLC seam below.
/// Mirrors WeakStreamV2.startLevel exactly: off is
/// zero, On adds its head start, an earned level
/// holds.
nonisolated enum WeakStreamEngagementV2 {
    static func startLevel(
        originURL: String,
        defaults: UserDefaults = .standard
    ) -> Int {
        let mode = WeakStreamSettingsV2.currentMode(defaults: defaults)
        guard mode != "off" else { return 0 }
        let pending = WeakStreamStoreV2.pendingLevel(
            forOrigin: originURL, defaults: defaults)
        return max(pending, mode == "on" ? 1 : 0)
    }
}

// MARK: - The ladder (pure)

/// One statistics sample: how many pictures VLC
/// displayed and lost since the previous sample.
nonisolated struct WeakStreamSampleV2: Equatable, Sendable {
    var displayedDelta: Int
    var lostDelta: Int
    var seconds: Double

    /// Lost as a fraction of everything the video
    /// output was handed. Nil when the sample is too
    /// small to mean anything.
    var lostRatio: Double? {
        let total = displayedDelta + lostDelta
        guard total >= 30 else { return nil }
        return Double(lostDelta) / Double(total)
    }
}

/// The escalation decision, pure so the tests pin it.
/// Rules (session-hold: a level, once earned, is kept
/// until the play ends — de-escalating mid-stream
/// would flap, and the options cannot change mid-stream
/// anyway):
/// - a sample is "struggling" at >= 5% lost pictures;
/// - two struggling samples in a row earn one level
///   (samples are ~5s, so ~10s of sustained trouble);
/// - a clean sample (< 1% lost) resets the count, not
///   the level;
/// - the ladder tops out at level 4.
nonisolated struct WeakStreamLadderV2: Equatable, Sendable {
    static let maxLevel = 4
    static let struggleRatio = 0.05
    static let cleanRatio = 0.01
    static let samplesToEscalate = 2

    private(set) var level: Int
    private var consecutiveStruggles = 0

    init(mode: String) {
        // On starts one level up: Eric asked for the
        // help, don't make the stream prove it first.
        level = mode == "on" ? 1 : 0
    }

    /// Feed one sample; returns the new level when it
    /// changed, nil otherwise.
    mutating func note(_ sample: WeakStreamSampleV2) -> Int? {
        guard level < Self.maxLevel,
              let ratio = sample.lostRatio else { return nil }
        if ratio >= Self.struggleRatio {
            consecutiveStruggles += 1
            guard consecutiveStruggles >= Self.samplesToEscalate else { return nil }
            consecutiveStruggles = 0
            level += 1
            return level
        }
        if ratio < Self.cleanRatio { consecutiveStruggles = 0 }
        return nil
    }

    /// The exact media options per level, pinned by the
    /// tests. The avcodec numbers are libavcodec's
    /// AVDiscard values (8 = non-reference frames,
    /// 16 = B-frames, 32 = all), which is how VLC's
    /// avcodec module takes skiploopfilter / skip-frame.
    /// framedrop is the video output's own switch: drop
    /// at display to keep audio in sync instead of
    /// freezing. Level 4 is the decode-relief ceiling:
    /// skiploopfilter 48 is AVDiscard ALL (deblocking
    /// never runs) and skip-frame 32 is NONKEY (only
    /// keyframes are decoded at all) — one clear step
    /// past level 3 on both axes, and as far as this
    /// ladder goes: skip-frame ALL would decode
    /// nothing, which is a radio, not a picture.
    /// An option libvlc does not know is a
    /// console warning it ignores, never a failed
    /// opening — the same safety the decoding switch
    /// already relies on.
    nonisolated static func options(forLevel level: Int) -> [String] {
        switch level {
        case 1: return [":framedrop"]
        case 2: return [":framedrop", ":avcodec-skiploopfilter=8"]
        case 3: return [":framedrop", ":avcodec-skiploopfilter=32",
                        ":avcodec-skip-frame=16"]
        case 4: return [":framedrop", ":avcodec-skiploopfilter=48",
                        ":avcodec-skip-frame=32"]
        default: return []
        }
    }

    /// The pre-roll's length, in wall-clock seconds
    /// (Eric, Dec 21, 2026): an engaged opening waits
    /// this long on the loading screen, downloading,
    /// then plays with whatever arrived. The gate is
    /// time — no buffered-amount measurement, no
    /// bitrate translation.
    static let preRollSeconds = 45

    /// Whether this opening takes the pre-roll path:
    /// exactly the engaged openings (level 1 or
    /// higher — earned by an earlier play, or the On
    /// setting's head start).
    nonisolated static func preRollApplies(forLevel level: Int) -> Bool {
        level > 0
    }

    /// The network cache for an opening, in
    /// milliseconds. Level 0 returns the learned base
    /// untouched: a stream playing without help
    /// buffers exactly as it always did. An engaged
    /// opening gets at least the pre-roll window
    /// (45 s), so libvlc's cache cannot fill early
    /// and throttle the download during the wait; a
    /// learned base already larger than that stays.
    nonisolated static func cachingMilliseconds(
        base: Int, forLevel level: Int
    ) -> Int {
        guard preRollApplies(forLevel: level) else { return base }
        return max(base, preRollSeconds * 1000)
    }

    nonisolated static func describe(level: Int) -> String {
        switch level {
        case 1: return "frame dropping at the video output"
        case 2: return "frame dropping + deblocking skipped for non-reference frames"
        case 3: return "frame dropping + deblocking off + B-frames skipped"
        case 4: return "frame dropping + deblocking off for all frames + keyframes only (last resort)"
        default: return "no help engaged"
        }
    }
}

// MARK: - Origin ranking (pure)

/// Known-H.264 first, unknown in the middle, known-HEVC
/// last — relative order inside each class untouched,
/// and only ever run when both kinds are actually known
/// (an all-unknown or single-kind list comes back
/// exactly as it arrived).
nonisolated enum WeakStreamOriginRankV2 {
    static func ranked<T>(
        _ origins: [T], facts: (T) -> StreamFactsV2?
    ) -> [T] {
        let kinds = origins.map { facts($0)?.codec ?? "" }
        guard kinds.contains("H.264"), kinds.contains("HEVC")
        else { return origins }
        func rank(_ kind: String) -> Int {
            kind == "H.264" ? 0 : kind == "HEVC" ? 2 : 1
        }
        return origins.enumerated()
            .sorted { a, b in
                let ra = rank(kinds[a.offset]), rb = rank(kinds[b.offset])
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
    }
}

// MARK: - Settings section

/// Settings -> Playback, both platforms, beside
/// Decoding. Device-local, never synced, like the
/// decoding and buffer choices it sits with.
struct WeakStreamSettingsSectionV2: View {
    @AppStorage(AppSettingsKey.weakStreamMode) private var weakStreamMode: String = "auto"

    var body: some View {
        Section("Weak streams (experimental)") {
            Picker("Smooth playback on weak streams", selection: $weakStreamMode) {
                Text("Auto").tag("auto")
                Text("On").tag("on")
                Text("Off").tag("off")
            }
            Text("Experimental. When a stream's own numbers say this device is losing frames — an HEVC stream software-decoding on an older Apple TV is the usual case — VLC first drops frames to stay in sync, then skips some decoder work, trading picture quality for smoothness. A stream that opens with help engaged first waits 45 seconds on a loading screen while it buffers ahead, then plays with whatever arrived; on a live channel that also means watching about 45 seconds behind. The help is set when a stream opens, so a level earned during one play applies from the next time that source opens. Auto watches and reacts; On starts with frame dropping already on; Off turns all of it off, including remembering stream facts. Applies to VLC playback from the next stream you open.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

#if os(iOS) || os(tvOS)
#if os(tvOS)
import TVVLCKit
#else
import MobileVLCKit
#endif

// MARK: - Applying at open

enum WeakStreamV2 {
    /// The level a stream from this origin opens at:
    /// the higher of the level an earlier play earned
    /// and the On setting's head start. Zero when the
    /// experiment is off, and zero for an origin that
    /// has earned nothing under Auto. The player models
    /// ask this BEFORE setting network-caching, because
    /// an engaged opening widens the cache and takes
    /// the pre-roll (see WeakStreamLadderV2) and VLC
    /// reads the cache size at open like every option.
    @MainActor
    static func startLevel(originURL: String) -> Int {
        WeakStreamEngagementV2.startLevel(originURL: originURL)
    }

    /// Add the earned (or On-mode) level's options to a
    /// media about to open, and say what happened in one
    /// diagnostics line. Mode Off adds nothing and says
    /// so only by silence — the caller records this line
    /// only when it is non-empty.
    @MainActor
    static func apply(_ media: VLCMedia, originURL: String) -> String {
        let mode = WeakStreamSettingsV2.currentMode()
        guard mode != "off" else { return "" }
        let pending = WeakStreamStoreV2.pendingLevel(forOrigin: originURL)
        let start = max(pending, mode == "on" ? 1 : 0)
        var options = WeakStreamLadderV2.options(forLevel: start)
        // An engaged opening pre-rolls: :start-paused
        // asks libvlc to open and buffer without
        // presenting, while the model's own 45-second
        // countdown runs; the model calls play() when
        // the countdown ends. If a kit ever ignored
        // the option, the stream would simply play
        // behind the loading screen and the countdown
        // would end the same way — the wait is the
        // model's, not libvlc's.
        if WeakStreamLadderV2.preRollApplies(forLevel: start) {
            options.append(":start-paused")
        }
        for option in options { media.addOption(option) }
        let facts = WeakStreamStoreV2.facts(forOrigin: originURL)
        var line = "weak-stream mode \(mode), level \(start)"
            + " (\(WeakStreamLadderV2.describe(level: start)))"
        if pending > 0 { line += "; level earned by an earlier play of this source" }
        if start > 0 { line += "; pre-roll opening: 45s loading-screen wait, cache opened to at least 45s, media starts paused" }
        if let facts, facts.isKnown { line += "; known facts: \(facts.badge)" }
        line += options.isEmpty
            ? " - no options added"
            : " - options " + options.joined(separator: " ")
        return line
    }
}

// MARK: - The monitor

/// Watches one playing VLC media's statistics and
/// feeds the ladder. Owned by the player models like
/// AdaptiveBufferMonitorV2; polls on a task, never a
/// timer on the view. Facts from the playing media's
/// own tracks are stored once per play; escalation is
/// recorded through `onStep` and remembered as the
/// origin's pending level for its next opening.
@MainActor
final class WeakStreamMonitorV2 {
    private var task: Task<Void, Never>?
    private var ladder: WeakStreamLadderV2
    private var lastDisplayed = 0
    private var lastLost = 0
    private var factsStored = false
    private(set) var currentLevel: Int
    /// Totals for the diagnostics line and Eric's
    /// keep-or-throw-away judgement: pictures lost of
    /// pictures shown, and the highest level earned.
    private(set) var totalDisplayed = 0
    private(set) var totalLost = 0

    init(mode: String) {
        ladder = WeakStreamLadderV2(mode: mode)
        currentLevel = ladder.level
    }

    func start(
        player: VLCMediaPlayer, originURL: String,
        isPlaying: @escaping @MainActor () -> Bool,
        onStep: @escaping @MainActor (String) -> Void
    ) {
        stop()
        let mode = WeakStreamSettingsV2.currentMode()
        guard mode != "off" else { return }
        task = Task { [weak self, weak player] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, let player, isPlaying() else { continue }
                self.poll(player: player, originURL: originURL, onStep: onStep)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func poll(
        player: VLCMediaPlayer, originURL: String,
        onStep: @MainActor (String) -> Void
    ) {
        guard let stats = player.media?.statistics else { return }
        let displayed = Int(stats.displayedPictures)
        let lost = Int(stats.lostPictures)
        defer { lastDisplayed = displayed; lastLost = lost }
        guard displayed > 0 || lost > 0 else { return }

        if !factsStored {
            factsStored = true
            let facts = Self.facts(from: player)
            if facts.isKnown {
                WeakStreamStoreV2.remember(facts, forOrigin: originURL)
                onStep("Stream facts — \(facts.badge) (from the playing stream, remembered on this device)")
            }
        }

        let sample = WeakStreamSampleV2(
            displayedDelta: max(0, displayed - lastDisplayed),
            lostDelta: max(0, lost - lastLost),
            seconds: 5)
        totalDisplayed += sample.displayedDelta
        totalLost += sample.lostDelta
        if let newLevel = ladder.note(sample) {
            currentLevel = newLevel
            WeakStreamStoreV2.setPendingLevel(newLevel, forOrigin: originURL)
            onStep("Weak stream — \(totalLost) of \(totalDisplayed + totalLost) pictures lost so far; level \(newLevel) earned (\(WeakStreamLadderV2.describe(level: newLevel))). Decoder options are read when a stream opens, so this level applies from the NEXT opening of this source — this play keeps the level it started with.")
        }
    }

    /// Facts from the media actually playing: codec
    /// from its track list (the B1 probe's descriptors),
    /// size and frame rate from the player. Bitrate is
    /// deliberately not read here (see StreamFactsV2).
    private static func facts(from player: VLCMediaPlayer) -> StreamFactsV2 {
        var facts = StreamFactsV2()
        if let media = player.media {
            let tracks = VlcMediaProbe.descriptors(from: media)
            if let video = tracks.first(where: { $0.kind == .video }) {
                facts.codec = StreamFactsV2.codecKind(fromFourcc: video.fourcc)
            }
        }
        let size = player.videoSize
        if size.width > 0, size.height > 0 {
            facts.width = Int(size.width)
            facts.height = Int(size.height)
        }
        if player.framesPerSecond > 0 {
            facts.fps = Double(player.framesPerSecond)
        }
        return facts
    }

    /// One line for the end of a play: what the stream
    /// cost and what help it earned.
    var summaryLine: String? {
        guard totalDisplayed + totalLost > 0 else { return nil }
        return "weak-stream totals: \(totalLost) of \(totalDisplayed + totalLost) pictures lost"
            + (currentLevel > 0
                ? "; highest help level \(currentLevel) (\(WeakStreamLadderV2.describe(level: currentLevel)))"
                : "; no help earned")
    }
}
#endif
