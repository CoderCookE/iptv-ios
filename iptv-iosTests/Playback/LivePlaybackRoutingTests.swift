// LivePlaybackRoutingTests.swift
//
// Tests for the live half of the one routing decision (see
// LivePlaybackRouting in StreamOrigin.swift): a stream URL
// whose path ends in .ts routes to the VLC player — a raw
// transport stream is the one common live format AVPlayer
// refuses outright — and everything else routes to
// AVPlayer. The channel-level decision (Dec 11, 2026,
// Web Young jumpy on the A8) is native-first: VLC only
// when EVERY origin is raw .ts, because one HLS origin
// anywhere means hardware decode should get the channel
// first and the bounded fallback still hands a real
// failure to VLC. Stable and testable without any view.

import Testing
@testable import iptv_ios

struct LivePlaybackRoutingTests {

    private func origin(_ url: String) -> StreamOrigin {
        StreamOrigin(url: url)
    }

    @Test func tsStreamsRouteToVlc() {
        #expect(LivePlaybackRouting.engine(forURL: "http://panel.example/live/u/p/123.ts") == .vlc)
        #expect(LivePlaybackRouting.engine(forURL: "http://panel.example/u/p/123.ts") == .vlc)
        // A token in the query string doesn't change the
        // answer — the decision reads the path only.
        #expect(LivePlaybackRouting.engine(forURL: "http://panel.example/live/123.ts?token=abc") == .vlc)
        // Case doesn't matter.
        #expect(LivePlaybackRouting.engine(forURL: "http://panel.example/live/123.TS") == .vlc)
    }

    @Test func everythingElseRoutesToAvPlayer() {
        #expect(LivePlaybackRouting.engine(forURL: "https://cdn.example/news/playlist.m3u8") == .avPlayer)
        // Extensionless panel URLs: AVPlayer resolves them
        // by content type.
        #expect(LivePlaybackRouting.engine(forURL: "http://panel.example/u/p/123") == .avPlayer)
        #expect(LivePlaybackRouting.engine(forURL: "http://panel.example/live/u/p/123") == .avPlayer)
        // ".ts" inside a longer name is not a .ts stream.
        #expect(LivePlaybackRouting.engine(forURL: "https://cdn.example/feeds/latest.m3u8") == .avPlayer)
        #expect(LivePlaybackRouting.engine(forURL: "https://cdn.example/a.ts.backup.m3u8") == .avPlayer)
    }

    @Test func originCarriesItsOwnEngine() {
        #expect(origin("http://panel.example/live/1.ts").playbackEngine == .vlc)
        #expect(origin("https://cdn.example/x.m3u8").playbackEngine == .avPlayer)
    }

    @Test func channelEngineIsNativeFirst() {
        // One HLS origin anywhere, even behind a .ts first
        // origin: the native player gets the channel first.
        #expect(LivePlaybackRouting.engine(forOrigins: [
            origin("http://panel.example/live/1.ts"),
            origin("https://cdn.example/backup.m3u8"),
        ]) == .avPlayer)
        // Every origin raw .ts is the one VLC-first channel.
        #expect(LivePlaybackRouting.engine(forOrigins: [
            origin("http://panel.example/live/1.ts"),
            origin("http://other.example/live/9.ts"),
        ]) == .vlc)
        #expect(LivePlaybackRouting.engine(forOrigins: [
            origin("https://cdn.example/main.m3u8"),
            origin("http://panel.example/live/2.ts"),
        ]) == .avPlayer)
        // No origins at all: AVPlayer, whose play path then
        // reports the missing stream address plainly.
        #expect(LivePlaybackRouting.engine(forOrigins: []) == .avPlayer)
    }

    @Test func channelModelFeedsTheDecision() {
        // The decision the players make, from the origins
        // the store seam resolved for a channel row. (M10:
        // this used to build v1 GuideChannel rows and read
        // their decoded origins; the row-level path — a
        // ChannelV2's origins resolved by PlaybackService
        // into exactly these values — is covered by
        // PlaybackServiceTests, so the fixture here is the
        // resolved origins themselves, with the same
        // assertions.)
        let tsOrigins = [origin("http://panel.example/live/u/p/7.ts")]
        #expect(LivePlaybackRouting.engine(forOrigins: tsOrigins) == .vlc)
        let hlsOrigins = [origin("https://cdn.example/x.m3u8")]
        #expect(LivePlaybackRouting.engine(forOrigins: hlsOrigins) == .avPlayer)
    }
}
