// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// ImportedVideoPlayerView.swift
//
// Playback for an imported YouTube / Vimeo video — Checkpoint 7.
//
// Native AVPlayer via the local proxy stays first: the video is
// resolved to a direct stream at play time (ImportedVideoService —
// Vimeo's player config, YouTube's player API), and that stream is
// played by the same PlayerViewModel as a channel, so it goes
// through the local proxy with AirPlay, origin fall-through (there
// is only one origin here), Stop, Retry, and the per-play
// diagnostic record. The resolved URL is never stored — direct
// stream URLs expire, so every Play (and every Retry) re-resolves
// fresh.
//
// Duck Player embed fallback (YouTube only): when resolving a
// direct stream fails — the bot wall ("Sign in to confirm you're
// not a bot") or any other resolve failure — the video plays via
// YouTube's privacy-enhanced embed (YouTubeEmbedView, a
// youtube-nocookie WKWebView), the same approach DuckDuckGo's Duck
// Player uses. The UI says plainly that the embed is being used
// and why, and Retry always re-resolves through the proxy first
// before falling back to the embed again. Vimeo gets no embed
// fallback: native proxy only, honest errors.
//
// Where a platform won't give this device a stream and there is no
// fallback (Vimeo), the resolving step fails first and the error
// is shown plainly, with a Retry button — the player is never
// handed a watch page to choke on.
//
// Resume: an imported video stopped part-way through is saved the
// same way a library film is — a VodResume row for the video's
// key, written about once a second while the native player is
// playing (PlayerViewModel's opt-in resume) and deleted when the
// video is watched to within 10 seconds of the end. The row is
// read fresh on every Play, so Stop → Play again resumes from
// where playback stopped. The embed fallback (below) is
// best-effort only: it gets the saved position as the embed's
// `start` parameter, and the UI says plainly that the embed may
// still start from the beginning and that position isn't saved
// while the embed is playing. Only the video's id, title, and
// position are stored — never a resolved stream URL.

import SwiftUI
import SwiftData
import AVKit
import UIKit

struct ImportedVideoPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let video: ImportedVideo

    @StateObject private var viewModel = PlayerViewModel()
    @State private var stopped = false
    @State private var diagnosticsCopied = false
    @State private var isResolving = false
    @State private var resolveError: String?
    /// True when the YouTube embed fallback is showing instead of
    /// the native player. Only ever set for YouTube, only after a
    /// resolve failure — never for Vimeo.
    @State private var useEmbedFallback = false
    /// Saved position this play started from, if any — read from
    /// the video's VodResume row in startPlay. Passed to the
    /// embed as its best-effort start position when the native
    /// player can't be used.
    @State private var resumeFrom: Double?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                statusArea
            }
            .navigationTitle(video.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    AirPlayButton()
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        viewModel.stop()
                        dismiss()
                    }
                }
            }
            .task { await startPlay() }
            .onDisappear { viewModel.stop() }
        }
    }

    // MARK: - Play

    /// Resolve a fresh direct stream, then play it through the
    /// local proxy like any other stream. For YouTube, a resolve
    /// failure falls back to the privacy-enhanced embed
    /// (YouTubeEmbedView) instead of stopping — the native player
    /// is always tried first, and Retry re-resolves first too.
    /// Vimeo has no embed fallback: a resolve failure there is
    /// shown plainly and never reaches the player.
    /// The saved position (if any) is read from the video's
    /// VodResume row here, so Resume, Stop → Play again, and
    /// Retry all start from where playback last stopped.
    private func startPlay() async {
        stopped = false
        resolveError = nil
        useEmbedFallback = false
        resumeFrom = savedResumePosition()
        isResolving = true
        defer { isResolving = false }
        let streamURL: URL
        do {
            streamURL = try await ImportedVideoService.resolveStream(video: video)
        } catch {
            resolveError = error.localizedDescription
            if video.platform == .youtube {
                // Duck Player fallback: YouTube's privacy-enhanced
                // embed, served to this device as a normal embed.
                useEmbedFallback = true
                if let watchURL = URL(string: video.watchURL) {
                    ProxyLog.shared.appendUpstream(method: "PLAY", url: watchURL, status: nil, bytes: 0,
                                                   note: "YouTube embed fallback — native resolve failed: \(error.localizedDescription)")
                }
            }
            return
        }
        await viewModel.play(
            channelName: video.title,
            channelKey: video.key,
            origins: [StreamOrigin(url: streamURL.absoluteString)],
            context: modelContext,
            resumeKey: video.key,
            resumeFrom: resumeFrom,
            resumeItemJSON: resumeItemJSON(for: video),
            resumeDurationSec: Double(video.durationSec))
    }

    /// The saved position for this video, if it was stopped
    /// part-way through: the VodResume row for the video's key.
    /// Nil before 5 seconds in (too early to be a resume point)
    /// and nil when the video was watched to the end (the row is
    /// deleted then, so there is nothing to resume).
    private func savedResumePosition() -> Double? {
        let key = video.key
        guard let row = try? modelContext.fetch(FetchDescriptor<VodResume>(
            predicate: #Predicate { $0.key == key }
        )).first else { return nil }
        guard row.positionSeconds > 5 else { return nil }
        if row.durationSeconds > 0, row.positionSeconds >= row.durationSeconds - 10 { return nil }
        return row.positionSeconds
    }

    /// The display record for this video's resume row — title,
    /// poster, duration, platform — so Continue Watching can
    /// render it. Never a stream URL: streams are resolved fresh
    /// at play time and expire.
    private func resumeItemJSON(for video: ImportedVideo) -> String {
        let item = VodResumeItem(
            title: video.title, posterURL: video.posterURL,
            durationSec: video.durationSec, group: video.platform.label)
        guard let data = try? JSONEncoder().encode(item) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Player

    @ViewBuilder
    private var playerArea: some View {
        if useEmbedFallback {
            YouTubeEmbedView(videoId: video.videoId, startAt: resumeFrom)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        } else if stopped {
            ContentUnavailableView {
                Label("Stopped", systemImage: "stop.circle")
            } description: {
                Text("Playback is stopped. The stream is no longer relayed.")
            } actions: {
                Button("Play again") {
                    Task { await startPlay() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        } else if let player = viewModel.player {
            VideoPlayer(player: player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
        } else {
            ProgressView(isResolving ? "Resolving stream…" : "Starting video…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .foregroundStyle(.white)
        }
    }

    // MARK: - Status / controls

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if useEmbedFallback {
                Label("Playing via YouTube embed — the native player couldn't get a stream for this video.", systemImage: "play.rectangle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let resumeFrom {
                    Text("Resume in the embed is best-effort: the saved position (\(formatDuration(Int(resumeFrom)))) was requested, but the embed may still start from the beginning — and position isn't saved while playing in the embed, so the native player resumes from here next time.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    if let url = URL(string: video.watchURL) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Open in YouTube app", systemImage: "arrow.up.forward.app")
                }
                .font(.subheadline)
            }
            if let status = viewModel.statusMessage {
                Label(status, systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = resolveError ?? viewModel.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button {
                    Task { await startPlay() }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Text("Retry resolves a fresh stream — direct stream links expire, so the same link is never retried.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // Same per-play diagnostic record as live playback and
            // library films: steps, the origin tried, the error
            // chain, and the proxy log for this attempt. Shown
            // whenever a record exists (not only on failure), in
            // the same shape as PlayerView / VodPlayerView.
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
            if (viewModel.isPlaying || useEmbedFallback), !stopped {
                Button(role: .destructive) {
                    if useEmbedFallback {
                        useEmbedFallback = false
                    } else {
                        viewModel.stop()
                    }
                    stopped = true
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if viewModel.isLoading || isResolving, !stopped {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding()
    }
}

#Preview {
    ImportedVideoPlayerView(video: ImportedVideo(
        platform: .youtube, videoId: "dQw4w9WgXcQ", title: "Preview Video",
        watchURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"))
    .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self], inMemory: true)
}

#endif // os(iOS)
