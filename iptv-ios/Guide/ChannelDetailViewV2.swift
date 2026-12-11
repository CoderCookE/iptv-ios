#if os(iOS)
// ChannelDetailViewV2.swift
//
// The v2 Guide's channel detail sheet — Milestone 4 of
// the rebuild (docs/REBUILD.md B.7), with its M7
// playback surface attached. A port of v1's
// ChannelDetailView — info, stream, favourite, now
// playing — over ChannelRow values:
//
//   - Play (M7): the button routes through the host's
//     PlaybackCenterV2, which fetches the channel's
//     play data (the indexed ChannelOriginV2 read, B.5)
//     and opens the right player sheet. The same fetch
//     fills the full origin list below when the channel
//     has more than one origin. Without a centre (a
//     standalone host) there is no Play button, rather
//     than a dead one — the M4 rule, kept.
//   - Now playing comes from the M3 catalog service's
//     window fetch for this one channel, run once when
//     the sheet opens — a value lookup, not a query
//     over the programme store. ProgrammeRow carries no
//     description (the v2 programme record is title /
//     start / end), so the section shows the title and
//     the minutes left, as the grid's blocks do.

import SwiftUI

struct ChannelDetailViewV2: View {
    @Environment(\.dismiss) private var dismiss
    let channel: ChannelRow
    let isFavorite: Bool
    /// Whether this channel's playlist is VPN-only. The
    /// detail view doesn't fetch the playlist itself —
    /// the Guide passes it in, so the sheet stays a
    /// plain value view.
    let vpnOnly: Bool
    /// The catalog service, for the now-playing window
    /// fetch.
    let service: GuideCatalogService
    /// The host's playback centre (M7), when it
    /// provided one: the Play button and the origin
    /// list's play-data fetch run on it.
    let playback: PlaybackCenterV2?
    let onToggleFavorite: () -> Void

    @StateObject private var vpnMonitor = VpnMonitor.shared
    /// The programme on now, from the sheet's one window
    /// fetch. Nil until the fetch lands, and nil for good
    /// when the channel has no programme on now — the
    /// section simply doesn't appear.
    @State private var nowPlaying: ProgrammeRow?
    /// The channel's play data (M7): fetched once when
    /// the sheet opens, for the full origin list. The
    /// Play button itself re-fetches through the centre
    /// at tap time, so it never plays a stale list.
    @State private var playData: ChannelPlayDataV2?

    /// True when the playlist is VPN-only and no VPN is
    /// detected right now: the sheet says so, instead of
    /// leaving the restriction invisible until a play
    /// fails (M7 attaches the Play side of the lock).
    private var isVpnLocked: Bool {
        vpnOnly && !vpnMonitor.isVpnDetected
    }

    private var categories: [String] {
        IngestProjection.keys(in: channel.categoryKeys)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        CachedPosterImage(
                            urlString: channel.logoURL,
                            width: 56, height: 56,
                            cornerRadius: 8,
                            placeholderSystemImage: "tv"
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            Text(channel.name).font(.headline)
                            if !categories.isEmpty {
                                Text(categories.joined(separator: " · "))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if !channel.country.isEmpty {
                                Text(channel.country.uppercased())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !channel.quality.isEmpty {
                                Text(channel.quality)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if isVpnLocked {
                        Label(VpnMonitor.vpnRestrictedMessage, systemImage: "lock.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if vpnOnly {
                        Text("Restricted to VPN — a VPN is connected, so this channel can play.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if channel.primaryStreamURL.isEmpty {
                        Text("This channel has no stream address saved.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if !channel.isPlayable {
                        Text("This channel's stream format can't play in the app.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    ApproveForKidsV2(
                        key: channel.key, isFilm: false,
                        channelCategoryKeys: channel.categoryKeys)
                }
                if let playback, !channel.primaryStreamURL.isEmpty {
                    Section {
                        Button {
                            Task { await playback.playChannel(channelKey: channel.key) }
                        } label: {
                            Label("Play", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isVpnLocked)
                    }
                }
                if !channel.primaryStreamURL.isEmpty {
                    Section("Stream") {
                        Text(channel.primaryStreamURL)
                            .font(.caption)
                            .lineLimit(3)
                            .textSelection(.enabled)
                        if !channel.primaryReferer.isEmpty {
                            LabeledContent("Referer", value: channel.primaryReferer)
                        }
                        if !channel.primaryUserAgent.isEmpty {
                            LabeledContent("User-Agent", value: channel.primaryUserAgent)
                        }
                    }
                }
                if let playData, playData.origins.count > 1, let playback {
                    Section("Play from… (\(playData.origins.count) sources)") {
                        ForEach(Array(playData.origins.enumerated()), id: \.offset) { index, origin in
                            Button {
                                playback.startChannel(
                                    data: OriginChoiceV2.choosing(playData, origin: origin))
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(OriginChoiceV2.line(index: index, origin: origin))
                                    if index == 0 {
                                        Text("Last worked on this device - Play starts here")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .disabled(isVpnLocked)
                        }
                    }
                }
                Section {
                    Button {
                        onToggleFavorite()
                    } label: {
                        Label(
                            isFavorite ? "Remove from Favorites" : "Add to Favorites",
                            systemImage: isFavorite ? "star.fill" : "star"
                        )
                    }
                }
                if let nowPlaying {
                    Section("Now playing") {
                        Text(nowPlaying.title)
                            .font(.subheadline)
                        Text("\(nowPlaying.minutesLeft()) min left")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task {
                // One window fetch for this channel; the
                // programme on now is the one whose span
                // contains the fetch moment.
                let now = Date()
                let result = await service.window(
                    channelIds: [channel.tvgKey],
                    windowStart: GuideWindowMath.windowStart(for: now),
                    hoursShown: 12)
                nowPlaying = result.programmesByChannel[channel.tvgKey]?
                    .first { $0.start <= now && now < $0.end }
                // The play-data fetch for the origin list
                // (M7): one indexed read, values only.
                if let playback {
                    playData = await playback.service.channelPlayData(
                        channelKey: channel.key)
                }
            }
        }
    }
}
#endif // os(iOS)
