// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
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
// Error 153 fix (2026-12-06): the first version loaded the embed
// URL directly with `webView.load(URLRequest(url: embedURL))`.
// That gives the player no parent page, so WKWebView sends no
// HTTP Referer on the embed request, and YouTube refuses to finish
// configuring the player: "Video player configuration error —
// Error 153". Per YouTube's IFrame Player API docs, error 153
// means "the request does not include the HTTP Referer header or
// equivalent API Client identification". The fix is to give the
// embed a real origin: the WebView now loads a small wrapper HTML
// page with `loadHTMLString(_:baseURL:)` whose base URL is
// https://<app bundle id> (codercooke.iptv-ios), and the iframe
// carries `origin=https://<app bundle id>` plus `enablejsapi=1`,
// so the iframe request sends that origin as its Referer and
// YouTube can identify the embedder. The regular
// www.youtube.com/embed host was NOT substituted: the
// privacy-enhanced nocookie host is kept, since it is the
// Duck Player form Eric agreed to, and the origin — not the host
// — is what Error 153 is about.
//
// Embed failures are now detected, not just shown by YouTube:
// the wrapper page uses the IFrame Player API and reports
// onError codes back through a WKScriptMessageHandler, so a
// genuinely unplayable video (e.g. embedding disabled by its
// owner, or Error 153 persisting) shows a plain-language message
// with an "Open in YouTube app" button instead of YouTube's bare
// Error 153 screen.
//
// Vimeo gets no embed fallback — native proxy only, honest errors.

import SwiftUI
import WebKit

/// A YouTube privacy-enhanced embed for one video id. Autoplays
/// inline; the video id is validated to YouTube's own alphabet
/// ([A-Za-z0-9_-]) before it is ever put in a URL.
///
/// `startAt` is a best-effort resume position, in seconds: it is
/// passed to the embed as its documented `start` parameter, so
/// the embed is asked to begin there — but YouTube may still
/// start from the beginning, and position is NOT saved while the
/// embed is playing (there is no time source the app polls). The
/// caller says that plainly instead of pretending the embed
/// resumes exactly; the native player is the one that resumes
/// and saves position.
struct YouTubeEmbedView: View {
    let videoId: String
    var startAt: Double? = nil

    @State private var playerError: Int?

    var body: some View {
        if !YouTubeEmbedView.isValidVideoId(videoId) {
            ContentUnavailableView {
                Label("Can't play this video", systemImage: "exclamationmark.triangle")
            } description: {
                Text("This video has no valid YouTube video id saved.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        } else if let code = playerError {
            // The embed player itself reported a failure (via the
            // IFrame Player API onError). Say so plainly instead of
            // leaving YouTube's bare error screen on display.
            VStack(spacing: 12) {
                Label("This video can't play in the embed.", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                    .foregroundStyle(.red)
                Text(YouTubeEmbedView.plainError(for: code))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    if let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Open in YouTube app", systemImage: "arrow.up.forward.app")
                }
                .font(.subheadline)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        } else {
            EmbedWebView(videoId: videoId, startAt: startAt) { code in
                playerError = code
            }
            .background(Color.black)
        }
    }

    static func isValidVideoId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 20
            && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Plain-language meaning of a YouTube IFrame Player API
    /// onError code, per YouTube's IFrame Player API reference.
    static func plainError(for code: Int) -> String {
        switch code {
        case 153:
            return "YouTube couldn't verify this app as the embedder (Error 153) — it still didn't accept the app's origin for this video. Try opening it in the YouTube app instead."
        case 101, 150:
            return "The video's owner doesn't allow it to be played in an embedded player (Error \(code)). Try opening it in the YouTube app instead."
        case 100:
            return "YouTube couldn't find this video, or it's private (Error 100)."
        case 2:
            return "YouTube rejected this video id (Error 2)."
        case 5:
            return "The YouTube HTML5 player couldn't play this video (Error 5)."
        default:
            return "The YouTube player reported an error (Error \(code)). Try opening it in the YouTube app instead."
        }
    }

    /// The embedder origin YouTube uses to identify this app:
    /// https://<bundle id>. Derived from the app's own bundle
    /// identifier at runtime, so it stays correct if the bundle
    /// id ever changes; falls back to the known id.
    static var embedOrigin: String {
        let bundleId = Bundle.main.bundleIdentifier ?? "codercooke.iptv-ios"
        return "https://\(bundleId)"
    }
}

/// WKWebView wrapper that loads a small wrapper HTML page — not
/// the embed URL directly — so the YouTube iframe is created from
/// a page with a real origin. That origin is sent as the HTTP
/// Referer of the iframe request, which is what YouTube requires
/// (Error 153 is the refusal when it is missing). The wrapper
/// uses the IFrame Player API and reports player errors back via
/// a script message handler. No cookie or sign-in handling of any
/// kind.
private struct EmbedWebView: UIViewRepresentable {
    let videoId: String
    let startAt: Double?
    let onPlayerError: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPlayerError: onPlayerError)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var loadedVideoId: String?
        var loadedStartAt: Double?
        let onPlayerError: (Int) -> Void

        init(onPlayerError: @escaping (Int) -> Void) {
            self.onPlayerError = onPlayerError
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "ytPlayerError",
                  let code = message.body as? Int else { return }
            onPlayerError(code)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            // A navigation failure (e.g. no network) is not a
            // player error code; leave the WebView's own state
            // alone — the caller still shows Retry / Open in
            // YouTube app. Do not invent a player error code.
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        // Autoplay inside the embed: no tap-to-play gate.
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(context.coordinator, name: "ytPlayerError")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.loadHTMLString(wrapperHTML, baseURL: URL(string: YouTubeEmbedView.embedOrigin))
        context.coordinator.loadedVideoId = videoId
        context.coordinator.loadedStartAt = startAt
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Load once; SwiftUI re-renders must not restart the video.
        // A different video, or a different requested start
        // position, does reload — Play again after Stop resumes
        // from the newer saved position.
        if context.coordinator.loadedVideoId != videoId
            || context.coordinator.loadedStartAt != startAt {
            webView.loadHTMLString(wrapperHTML, baseURL: URL(string: YouTubeEmbedView.embedOrigin))
            context.coordinator.loadedVideoId = videoId
            context.coordinator.loadedStartAt = startAt
        }
    }

    /// Wrapper page: a full-viewport iframe for the
    /// privacy-enhanced embed, created from a page whose origin
    /// is this app's bundle id. The iframe's `origin` parameter
    /// matches that base URL, the player `host` stays the
    /// nocookie domain, and the IFrame Player API reports
    /// errors back to the app. `startAt` (when past 5 seconds)
    /// becomes the embed's `start` player parameter, asking it
    /// to begin at the saved position — best-effort only, per
    /// YouTubeEmbedView's note above.
    private var wrapperHTML: String {
        let origin = YouTubeEmbedView.embedOrigin
        let startParam = (startAt ?? 0) > 5 ? ", start: \(Int(startAt ?? 0))" : ""
        return """
        <!DOCTYPE html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>html,body{margin:0;padding:0;background:#000;height:100%;overflow:hidden}
        #player{position:absolute;top:0;left:0;width:100%;height:100%}</style></head>
        <body><div id="player"></div>
        <script src="https://www.youtube.com/iframe_api"></script>
        <script>
        var player;
        function onYouTubeIframeAPIReady() {
          player = new YT.Player('player', {
            host: 'https://www.youtube-nocookie.com',
            videoId: '\(videoId)',
            playerVars: { autoplay: 1, rel: 0, playsinline: 1, modestbranding: 1, origin: '\(origin)'\(startParam) },
            events: {
              onReady: function(e) { e.target.playVideo(); },
              onError: function(e) {
                window.webkit.messageHandlers.ytPlayerError.postMessage(e.data);
              }
            }
          });
        }
        </script></body></html>
        """
    }
}

#Preview {
    YouTubeEmbedView(videoId: "dQw4w9WgXcQ")
}

#endif // os(iOS)
