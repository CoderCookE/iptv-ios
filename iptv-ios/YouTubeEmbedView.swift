// YouTubeEmbedView.swift
//
// Duck Player embed fallback for YouTube — the fallback Eric agreed
// to after the browser-headers experiment did not move the bot wall
// (2026-12-06: YouTube still answers "Sign in to confirm you're
// not a bot" to the player API, even from this device).
//
// How it works: the video plays in a WKWebView through YouTube's
// privacy-enhanced embed (youtube-nocookie.com/embed/<videoId>),
// the same approach DuckDuckGo's Duck Player uses. The request
// comes from the device as a normal embed, so YouTube serves it —
// no sign-in, no cookies, no credentials. The native AVPlayer via
// the local proxy always stays first; this view is only shown when
// resolving a direct stream fails (ImportedVideoPlayerView), and
// Retry re-resolves through the proxy first before falling back
// to the embed again.
//
// Vimeo gets no embed fallback — native proxy only, honest errors.

import SwiftUI
import WebKit

/// A YouTube privacy-enhanced embed for one video id. Autoplays
/// inline; the video id is validated to YouTube's own alphabet
/// ([A-Za-z0-9_-]) before it is ever put in a URL.
struct YouTubeEmbedView: View {
    let videoId: String

    var body: some View {
        if YouTubeEmbedView.isValidVideoId(videoId) {
            EmbedWebView(url: embedURL)
                .background(Color.black)
        } else {
            ContentUnavailableView {
                Label("Can't play this video", systemImage: "exclamationmark.triangle")
            } description: {
                Text("This video has no valid YouTube video id saved.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        }
    }

    static func isValidVideoId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 20
            && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    private var embedURL: URL {
        // Validated above, so force-unwrap is safe here.
        URL(string: "https://www.youtube-nocookie.com/embed/\(videoId)?autoplay=1&rel=0&playsinline=1&modestbranding=1")!
    }
}

/// Thin WKWebView wrapper: loads the embed URL once and leaves it
/// alone. No cookie or sign-in handling of any kind.
private struct EmbedWebView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var loadedURL: URL?
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        // Autoplay inside the embed: no tap-to-play gate.
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.load(URLRequest(url: url))
        context.coordinator.loadedURL = url
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Load once; SwiftUI re-renders must not restart the video.
        if context.coordinator.loadedURL != url {
            webView.load(URLRequest(url: url))
            context.coordinator.loadedURL = url
        }
    }
}

#Preview {
    YouTubeEmbedView(videoId: "dQw4w9WgXcQ")
}
