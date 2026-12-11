//  TVImportedView.swift
//  Imported YouTube/Vimeo videos on Apple TV
//  (Dec 11, 2026). The list syncs already; this is the
//  TV surface. The resolver and routing are the shared
//  ones the phone uses, playback goes through the same
//  local proxy session, and the two things TV cannot do
//  are said plainly instead of faked: there is no
//  WebKit embed on tvOS, and a stream whose codecs need
//  VLC is named as such (the phone's VLC imported path
//  is not ported yet). Kids never see this rail.

import AVKit
import Foundation
import SwiftData
import SwiftUI

struct TVImportedRailView: View {
    @Query(sort: \ImportedVideoV2.importedAt, order: .reverse)
    private var imported: [ImportedVideoV2]
    @State private var playing: ImportedVideoValueV2?

    private var values: [ImportedVideoValueV2] {
        imported.prefix(30).map(ImportedVideoValueV2.init)
    }

    var body: some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("Imported videos").font(.title3.bold())
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 28) {
                        ForEach(values) { video in
                            Button { playing = video } label: {
                                VStack(alignment: .leading, spacing: 10) {
                                    AsyncImage(url: URL(string: video.posterURL)) { image in
                                        image.resizable().scaledToFill()
                                    } placeholder: {
                                        Rectangle().fill(.gray.opacity(0.3))
                                    }
                                    .frame(width: 320, height: 180)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    Text(video.title)
                                        .font(.callout)
                                        .lineLimit(2)
                                        .frame(width: 320, alignment: .leading)
                                    Text(video.platform == .youtube ? "YouTube" : "Vimeo")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(TVPosterButtonStyle())
                        }
                    }
                    .padding(.vertical, 12)
                }
                .focusSection()
            }
            .fullScreenCover(item: $playing) { video in
                TVImportedPlayerView(video: video)
            }
        }
    }
}

struct TVImportedPlayerView: View {
    let video: ImportedVideoValueV2
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var sessionId: String?
    @State private var message: String?
    @State private var isLoading = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player).ignoresSafeArea()
            } else {
                VStack(spacing: 24) {
                    Text(video.title).font(.title2.bold())
                        .multilineTextAlignment(.center)
                    if isLoading {
                        ProgressView()
                        Text("Resolving the stream…")
                            .foregroundStyle(.secondary)
                    }
                    if let message {
                        Text(message)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 900)
                        Button("Try again") {
                            Task { await start() }
                        }
                    }
                    Button("Back") { dismiss() }
                }
                .padding(60)
                .focusSection()
            }
        }
        .task { await start() }
        .onDisappear {
            player?.pause()
            if let sessionId { LocalProxyServer.shared.endSession(sessionId) }
        }
        .onExitCommand { dismiss() }
    }

    private func start() async {
        isLoading = true
        message = nil
        guard await LocalProxyServer.shared.start() != nil else {
            isLoading = false
            message = "The local proxy isn't running, so the video can't be relayed."
            return
        }
        do {
            let resolved = try await ImportedStreamResolverV2.resolve(video: video)
            let engine = ImportedPlaybackRoutingV2.engine(
                forMimeType: resolved.mimeType)
            guard engine == .avPlayer else {
                isLoading = false
                message = "This video resolved to codecs the native player can't decode (\(resolved.mimeType.isEmpty ? "no type declared" : resolved.mimeType)). It plays in VLC on the iPhone; the TV's imported VLC path isn't built yet."
                return
            }
            let proxy = LocalProxyServer.shared
            if let sessionId { proxy.endSession(sessionId) }
            let session = proxy.createSession(
                origins: [StreamOrigin(url: resolved.url.absoluteString)])
            sessionId = session
            guard let playURL = proxy.playURL(sessionId: session) else {
                isLoading = false
                message = "The local proxy has no address for this session."
                return
            }
            let made = AVPlayer(playerItem: AVPlayerItem(url: playURL))
            player = made
            isLoading = false
            made.play()
        } catch {
            isLoading = false
            message = "The stream couldn't be resolved: \(ImportedVideoMetadataV2.describe(error)) There is no web embed on Apple TV, so this one is iPhone-only for now."
        }
    }
}
