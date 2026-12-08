// tvOS: iPhone / iPad-only — compiled out on tvOS (see
// VlcPlayback.swift; MobileVLCKit has no pod in the TV
// target).
#if os(iOS)
// NativePlayerBridge.swift
//
// B1 of the VLC → AVPlayer remux bridge: the codec probe and
// the verdict. NO playback change in this milestone — nothing
// is remuxed yet; this file only answers the question "could
// this VLC-routed stream be handed to the native player, and
// what would it take?"
//
// The verdict lives here, alongside PlaybackRouting (the
// format → player table in Models.swift), so there is exactly
// one place that decides what can play where:
//
//   - .nativeCopy — the video is H.264/HEVC (the native
//     player decodes both) and the audio is AAC or absent:
//     a remux would only repackage, never re-encode.
//   - .audioTranscode(codec) — the video passes but the
//     (first) audio track is something the native player
//     won't take from a remux (AC-3, DTS, Opus, …): a bridge
//     would have to convert the audio to AAC.
//   - .cannotBridge(reason) — the video codec itself is one
//     the native player can't decode (VP9, AV1, MPEG-4, …),
//     there is no video track, or the probe couldn't read
//     the stream. The reason is plain language for the UI.
//
// The probe (VlcMediaProbe) reads track metadata through
// MobileVLCKit WITHOUT playing: it parses the media (the
// same proxy URL the VLC player is playing) and reads
// VLCMedia.tracksInformation. The classification itself is a
// pure function over track descriptors
// (BridgeProbeClassifier), so the whole matrix is testable
// without real media; the VLCKit-touching layer is a thin
// adapter that turns tracksInformation dictionaries into
// descriptors.
//
// The verdict surfaces in both VLC sheets as a "Native
// player handoff" line and as a step in the per-play
// diagnostic record.

import Foundation
import MobileVLCKit

// MARK: - Track descriptors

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

// MARK: - The verdict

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

// MARK: - Classification (pure)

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

// MARK: - The probe (MobileVLCKit)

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

#endif // os(iOS)
