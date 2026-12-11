// LivePageResolverV2Tests.swift
//
// YouTube live channels resolved to real streams
// (Eric's decision Dec 10, 2026, from his TV screenshot
// of youtube.com/user/canalabctv/live handed to
// AVPlayer as HTML). The network half was verified live
// that day against the Free-TV sample's real addresses
// (see LivePageResolverV2's header); what is pinned here
// is everything that needs no network:
//
//   - Classification of every URL form the sample
//     actually carries, plus the forms a user's own
//     playlist may add — and streams staying streams,
//     whatever host serves them.
//   - The page parse, on fixtures shaped like the real
//     mobile pages: manifest + canonical video, the
//     channel that is not live, the private video, the
//     dead video whose canonical is "undefined".
//   - The plain failure sentences, each naming the real
//     problem instead of a player error code.
//   - The proxy log never carrying a googlevideo
//     session path (device address + signature).

import Foundation
import Testing
@testable import iptv_ios

@MainActor
struct LivePageResolverV2Tests {

    // MARK: - Classification

    @Test func channelLiveFormsFromTheSample() {
        // Eric's test case, and one of each form counted
        // in the Free-TV sample on Dec 10, 2026.
        for address in [
            "https://www.youtube.com/user/canalabctv/live",
            "https://www.youtube.com/@EuronewsAlbania/live",
            "https://www.youtube.com/c/todonoticias/live",
            "https://www.youtube.com/channel/UC6YundoLrEuBJaPp_oEPWaA/live",
            "https://www.youtube.com/euronews/live",
            "https://m.youtube.com/@EuronewsAlbania/live",
        ] {
            #expect(LivePageResolverV2.classify(urlString: address)
                == .youTubePage(pageURL: address, videoId: ""))
        }
    }

    @Test func knownVideoFormsFetchTheCleanWatchPage() {
        let watch = LiveOriginKindV2.youTubePage(
            pageURL: "https://www.youtube.com/watch?v=sYZtOFzM78M",
            videoId: "sYZtOFzM78M")
        for address in [
            "https://www.youtube.com/watch?v=sYZtOFzM78M",
            "https://www.youtube.com/watch?v=sYZtOFzM78M&list=PLxyz&si=tracking",
            "https://youtu.be/sYZtOFzM78M",
            "https://www.youtube.com/live/sYZtOFzM78M",
            "https://www.youtube.com/shorts/sYZtOFzM78M",
            "https://www.youtube.com/embed/sYZtOFzM78M",
            "https://m.youtube.com/watch?v=sYZtOFzM78M",
        ] {
            #expect(LivePageResolverV2.classify(urlString: address) == watch)
        }
    }

    @Test func bareChannelAddressesGainTheirLivePage() {
        #expect(LivePageResolverV2.classify(
            urlString: "https://www.youtube.com/@EuronewsAlbania")
            == .youTubePage(
                pageURL: "https://www.youtube.com/@EuronewsAlbania/live", videoId: ""))
        #expect(LivePageResolverV2.classify(
            urlString: "http://www.youtube.com/user/canalabctv")
            == .youTubePage(
                pageURL: "https://www.youtube.com/user/canalabctv/live", videoId: ""))
    }

    @Test func pagesWithNoOneStreamAreRefusedPlainly() {
        #expect(LivePageResolverV2.classify(
            urlString: "https://www.youtube.com/playlist?list=PLxyz")
            == .unresolvablePage(service: "YouTube"))
        #expect(LivePageResolverV2.classify(
            urlString: "https://www.twitch.tv/abcnewsal")
            == .unresolvablePage(service: "Twitch"))
        #expect(LivePageResolverV2.classify(
            urlString: "https://www.dailymotion.com/video/x3b68jn")
            == .unresolvablePage(service: "Dailymotion"))
        #expect(LivePageResolverV2.classify(
            urlString: "https://vimeo.com/123456789")
            == .unresolvablePage(service: "Vimeo"))
        let twitch = LivePageResolverV2.unresolvableMessage(service: "Twitch")
        #expect(twitch.contains("Twitch web page, not a stream"))
        #expect(twitch.contains("doesn't resolve Twitch pages"))
    }

    @Test func streamsStayStreamsWhateverTheHost() {
        for address in [
            "https://stream.example.com/live/index.m3u8",
            "http://stream.mcquack.net/219/index.m3u8",
            // A Dailymotion CDN playlist is a stream, not a page.
            "https://cdndirector.dailymotion.com/cdn/live/video/x9us6y4.m3u8?sec=abc",
            "https://usher.ttvnw.net/api/channel/hls/abc.m3u8",
            "http://panel.example:8080/live/user/pass/12345.ts",
            "https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1/sig/abc",
            "https://notyoutube.com/user/someone/live",
            "not a url at all",
        ] {
            #expect(LivePageResolverV2.classify(urlString: address) == .stream)
        }
    }

    // MARK: - The page parse

    /// The deciding fields of a real mobile live page,
    /// in the shapes YouTube served them on Dec 10, 2026
    /// (manifest address shortened; the escapes are the
    /// point).
    private var livePageHTML: String {
        """
        <html><head><link rel="canonical" href="https://www.youtube.com/watch?v=momknitqqSs">
        <meta property="og:title" content="EN VIVO ABC NOTICIAS"></head><body>
        <script>var ytInitialPlayerResponse = {"playabilityStatus":{"status":"OK","playableInEmbed":true},\
        "streamingData":{"expiresInSeconds":"21540",\
        "hlsManifestUrl":"https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1796936373/ei/abc/ip/203.0.113.7/id/momknitqqSs.1/itag/96/source/yt_live_broadcast/sparams/expire,ei,ip/sig/XYZ\\u0026more",\
        "adaptiveFormats":[]}};</script></body></html>
        """
    }

    @Test func livePageGivesManifestAndVideo() {
        let page = LivePageResolverV2.parseYouTubePage(html: livePageHTML)
        #expect(page.videoId == "momknitqqSs")
        #expect(page.playabilityStatus == "OK")
        #expect(page.hlsManifestURL.hasPrefix(
            "https://manifest.googlevideo.com/api/manifest/hls_variant/"))
        // JSON escapes are unescaped, not handed to the proxy raw.
        #expect(page.hlsManifestURL.hasSuffix("/sig/XYZ&more"))
        #expect(!page.hlsManifestURL.contains("\\u0026"))
    }

    @Test func channelNotLiveServesTheChannelPage() {
        // Barricada TV's shape on Dec 10, 2026: canonical
        // stays the channel, no manifest, no playability.
        let html = """
        <html><head><link rel="canonical" href="https://www.youtube.com/channel/UC6YundoLrEuBJaPp_oEPWaA/live">
        <meta property="og:title" content="Barricada TV"></head><body>channel</body></html>
        """
        let page = LivePageResolverV2.parseYouTubePage(html: html)
        #expect(page == YouTubeLivePageV2())
        let message = LivePageResolverV2.failureMessage(page: page, knownVideoId: "")
        #expect(message.contains("doesn't appear to be live right now"))
    }

    @Test func privateAndDeadVideosSaySo() {
        let privateHTML = """
        <link rel="canonical" href="https://www.youtube.com/watch?v=dZp87qnWelE">
        {"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"This video is private"}}
        """
        let privatePage = LivePageResolverV2.parseYouTubePage(html: privateHTML)
        #expect(privatePage.playabilityStatus == "LOGIN_REQUIRED")
        #expect(privatePage.playabilityReason == "This video is private")
        #expect(LivePageResolverV2.failureMessage(page: privatePage, knownVideoId: "dZp87qnWelE")
            .contains("is private"))

        // A removed recording: canonical "undefined",
        // YouTube's own reason carried into the sentence.
        let deadHTML = """
        <link rel="canonical" href="undefined">
        {"playabilityStatus":{"status":"UNPLAYABLE","reason":"This live stream recording is not available."}}
        """
        let dead = LivePageResolverV2.parseYouTubePage(html: deadHTML)
        #expect(dead.videoId.isEmpty)
        let message = LivePageResolverV2.failureMessage(page: dead, knownVideoId: "oUdd3CsxYaE")
        #expect(message.contains("This live stream recording is not available."))
    }

    @Test func offlineAndSignInWallsAreDistinct() {
        var page = YouTubeLivePageV2()
        page.playabilityStatus = "LIVE_STREAM_OFFLINE"
        #expect(LivePageResolverV2.failureMessage(page: page, knownVideoId: "x")
            .contains("isn't live right now"))
        page.playabilityStatus = "LOGIN_REQUIRED"
        page.playabilityReason = "Sign in to confirm you're not a bot"
        let wall = LivePageResolverV2.failureMessage(page: page, knownVideoId: "x")
        #expect(wall.contains("asked this device to sign in"))
        #expect(wall.contains("doesn't sign in to YouTube"))
        page.playabilityStatus = "OK"
        page.playabilityReason = ""
        #expect(LivePageResolverV2.failureMessage(page: page, knownVideoId: "x")
            .contains("didn't give this device a stream address"))
    }

    // MARK: - The log never carries the session

    @Test func googlevideoPathsAreCutToTheirKind() {
        let manifest = URL(string:
            "https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1796936373/ei/abc/ip/203.0.113.7/id/momknitqqSs.1/sig/SECRET")!
        let (host, path) = ProxyLogEntry.hostAndPath(of: manifest)
        #expect(host == "manifest.googlevideo.com")
        #expect(path == "/api/manifest/hls_variant/…")
        #expect(!path.contains("203.0.113.7"))
        #expect(!path.contains("SECRET"))

        let segment = URL(string:
            "https://rr2---sn.example.googlevideo.com/videoplayback/id/x.1/itag/96/ip/203.0.113.7/sig/SECRET")!
        #expect(ProxyLogEntry.hostAndPath(of: segment).path == "/videoplayback/…")

        // Every other host keeps the old rule: path only,
        // query dropped.
        let ordinary = URL(string: "https://stream.example.com/live/index.m3u8?token=abc")!
        #expect(ProxyLogEntry.hostAndPath(of: ordinary).path == "/live/index.m3u8")
    }
}
