#if os(iOS)
import Testing
import Foundation
@testable import iptv_ios

/// The B1 bridge suite: the codec → handoff verdict matrix.
/// The classifier is a pure function over track descriptors,
/// so every case here is fabricated tracks — no real media,
/// no MobileVLCKit. (The VLCKit-touching probe is a thin
/// adapter over this; what it can get wrong is the API call,
/// which Eric's build checks, not the rules, which these
/// pin.)
struct NativePlayerBridgeTests {

    private func v(_ fourcc: String) -> BridgeTrackDescriptor {
        BridgeTrackDescriptor(kind: .video, fourcc: fourcc)
    }
    private func a(_ fourcc: String) -> BridgeTrackDescriptor {
        BridgeTrackDescriptor(kind: .audio, fourcc: fourcc)
    }
    private func t(_ fourcc: String) -> BridgeTrackDescriptor {
        BridgeTrackDescriptor(kind: .other, fourcc: fourcc)
    }

    // MARK: - Direct copy

    @Test func h264PlusAacIsDirectCopy() {
        #expect(BridgeProbeClassifier.classify([v("h264"), a("mp4a")]) == .nativeCopy)
        #expect(BridgeProbeClassifier.classify([v("avc1"), a("mp4a")]) == .nativeCopy)
    }

    @Test func hevcPlusAacIsDirectCopy() {
        #expect(BridgeProbeClassifier.classify([v("hev1"), a("mp4a")]) == .nativeCopy)
        #expect(BridgeProbeClassifier.classify([v("hvc1"), a("mp4a")]) == .nativeCopy)
    }

    @Test func noAudioTrackIsDirectCopy() {
        #expect(BridgeProbeClassifier.classify([v("h264")]) == .nativeCopy)
        #expect(BridgeProbeClassifier.classify([v("hev1"), t("subt")]) == .nativeCopy)
    }

    // MARK: - Audio transcode

    @Test func h264PlusAc3NeedsAudioConversion() {
        #expect(BridgeProbeClassifier.classify([v("h264"), a("ac-3")])
                == .audioTranscode(audioCodec: "AC-3"))
        #expect(BridgeProbeClassifier.classify([v("avc1"), a("eac3")])
                == .audioTranscode(audioCodec: "E-AC-3"))
        #expect(BridgeProbeClassifier.classify([v("hev1"), a("dts")])
                == .audioTranscode(audioCodec: "DTS"))
        #expect(BridgeProbeClassifier.classify([v("h264"), a("opus")])
                == .audioTranscode(audioCodec: "Opus"))
        #expect(BridgeProbeClassifier.classify([v("h264"), a("mp3")])
                == .audioTranscode(audioCodec: "MP3"))
    }

    /// The FIRST audio track decides — it is the one VLC
    /// selects by default, so it is the one a handoff would
    /// carry. A later AAC track does not rescue an AC-3 first
    /// track, and a later AC-3 track does not spoil an AAC
    /// first track.
    @Test func firstAudioTrackDecides() {
        #expect(BridgeProbeClassifier.classify([v("h264"), a("ac-3"), a("mp4a")])
                == .audioTranscode(audioCodec: "AC-3"))
        #expect(BridgeProbeClassifier.classify([v("h264"), a("mp4a"), a("ac-3")])
                == .nativeCopy)
    }

    // MARK: - Cannot bridge

    @Test func vp9CannotBridgeAndNamesTheCodec() {
        let verdict = BridgeProbeClassifier.classify([v("vp09"), a("opus")])
        guard case .cannotBridge(let reason) = verdict else {
            Issue.record("expected cannotBridge, got \(verdict)")
            return
        }
        #expect(reason.contains("VP9"))
        #expect(verdict.isAvailable == false)
    }

    @Test func otherVideoCodecsCannotBridge() {
        #expect(BridgeProbeClassifier.classify([v("av01"), a("mp4a")])
                == .cannotBridge(reason: "Video is AV1, which the native player can't decode"))
        #expect(BridgeProbeClassifier.classify([v("mp4v")])
                == .cannotBridge(reason: "Video is MPEG-4, which the native player can't decode"))
        #expect(BridgeProbeClassifier.classify([v("vp08")])
                == .cannotBridge(reason: "Video is VP8, which the native player can't decode"))
    }

    @Test func noVideoTrackCannotBridge() {
        #expect(BridgeProbeClassifier.classify([a("mp4a")])
                == .cannotBridge(reason: "No video track in this stream"))
        #expect(BridgeProbeClassifier.classify([])
                == .cannotBridge(reason: "No video track in this stream"))
    }

    // MARK: - Fourcc plumbing

    @Test func fourccStringsDecodePackedValues() {
        #expect(BridgeTrackDescriptor.fourccString(from: 0x61766331) == "avc1")
        #expect(BridgeTrackDescriptor.fourccString(from: 0x76703039) == "vp09")
        #expect(BridgeTrackDescriptor.fourccString(from: 0x6d703461) == "mp4a")
        // "dts " carries a trailing space in libvlc's packing.
        #expect(BridgeTrackDescriptor.fourccString(from: 0x64747320) == "dts")
    }

    @Test func descriptorsNormaliseCaseAndWhitespace() {
        #expect(BridgeTrackDescriptor(kind: .audio, fourcc: "AC-3 ").fourcc == "ac-3")
        #expect(BridgeProbeClassifier.classify(
            [BridgeTrackDescriptor(kind: .video, fourcc: "H264"),
             BridgeTrackDescriptor(kind: .audio, fourcc: "MP4A")]) == .nativeCopy)
    }

    // MARK: - The sheet lines

    @Test func verdictLines() {
        #expect(BridgeVerdict.nativeCopy.line == "Available (direct copy)")
        #expect(BridgeVerdict.nativeCopy.isAvailable)
        #expect(BridgeVerdict.audioTranscode(audioCodec: "AC-3").line
                == "Available (audio converted)")
        #expect(BridgeVerdict.audioTranscode(audioCodec: "AC-3").isAvailable)
        #expect(BridgeVerdict.cannotBridge(reason: "Video is VP9").line
                == "Not available — Video is VP9")
    }
}
#endif
