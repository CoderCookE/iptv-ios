// OriginChoiceV2.swift
//
// "If there are multiple sources, maybe just let me start
// with the one I want to try first?" (Eric, Dec 10, 2026
// 23:51 EST, watching the TV cycle ABC failures on its
// own). Default play stays one press: the origin that
// last WORKED on this device goes first, the rest behind
// it in rank order, fallback unchanged. Play from... and
// the error screen's Try another source list the origins
// and let Eric pick; a pick that plays becomes the
// remembered one because success is what is remembered,
// and a failure erases nothing.
//
// Local first, per device, deliberately: the right origin
// on the A8 TV is often the wrong one on the phone (that
// is the ABC lesson), so syncing this would fight itself.
// Stored by URL hash, never the URL - panel addresses
// carry credentials. Bounded, oldest out. Films already
// had this surface (preferredSourceURL in film detail on
// both platforms); this is live's, and the movie quality
// dedupe picker should reuse the film one, not this.

import Foundation
import SwiftUI

nonisolated enum OriginChoiceV2 {
    nonisolated static let defaultsKey = "originChoice.lastWorked.v2"
    nonisolated static let cap = 300

    static func hash(_ url: String) -> String { SyncMergeV2.hash(url) }

    /// Chosen/remembered first, the rest in the order they
    /// arrived. An unknown hash changes nothing.
    static func ordered(
        _ origins: [StreamOrigin], firstHash: String?
    ) -> [StreamOrigin] {
        guard let firstHash,
              let index = origins.firstIndex(where: { hash($0.url) == firstHash }),
              index > 0 else { return origins }
        var out = origins
        out.insert(out.remove(at: index), at: 0)
        return out
    }

    /// What a row can honestly say: host, the format the
    /// address ends in, and nothing invented. Codec is
    /// known only after a segment is sniffed, and the
    /// diagnostics name it then.
    static func line(index: Int, origin: StreamOrigin) -> String {
        let ext = URL(string: origin.url)?.pathExtension.lowercased() ?? ""
        let format = ext.isEmpty ? "stream" : ext.uppercased()
        return "Source \(index + 1) — \(origin.host) · \(format)"
    }

    static func rememberedHash(channelKey: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: defaultsKey)
            as? [String: String])?[channelKey]
    }

    @MainActor
    static func remember(channelKey: String, originURL: String) {
        guard !channelKey.isEmpty else { return }
        var map = UserDefaults.standard.dictionary(forKey: defaultsKey)
            as? [String: String] ?? [:]
        map[channelKey] = hash(originURL)
        // Bounded without ceremony: past the cap the whole
        // map is still small, so drop arbitrary old entries
        // rather than tracking ages for a convenience.
        while map.count > cap, let victim = map.keys.first(where: { $0 != channelKey }) {
            map[victim] = nil
        }
        UserDefaults.standard.set(map, forKey: defaultsKey)
    }

    /// One channel's data with a manual pick first.
    static func choosing(
        _ data: ChannelPlayDataV2, origin: StreamOrigin
    ) -> ChannelPlayDataV2 {
        var data = data
        data.origins = ordered(data.origins, firstHash: hash(origin.url))
        data.manualOrigin = true
        return data
    }
}

/// Play from... / Try another source, shared. Tried
/// origins this opening say how they ended, from the
/// diagnostic record, so the choice is informed.
struct OriginPickerV2: View {
    @Environment(\.dismiss) private var dismiss
    let data: ChannelPlayDataV2
    var diagnostic: PlayDiagnostic? = nil
    let onChoose: (ChannelPlayDataV2) -> Void

    var body: some View {
        List {
            Section {
                Text("One press on Play always starts with the source that last worked on this device. Pick here to start with a different one; the rest stay behind it if it fails, and a pick that plays is remembered.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Sources (\(data.origins.count))") {
                ForEach(Array(data.origins.enumerated()), id: \.offset) { index, origin in
                    Button {
                        dismiss()
                        onChoose(OriginChoiceV2.choosing(data, origin: origin))
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(OriginChoiceV2.line(index: index, origin: origin))
                            if let tried = diagnostic?.originAttempts
                                .last(where: { $0.host == origin.host }) {
                                Text("This time: \(tried.result)")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                            if index == 0 {
                                Text("Starts first now")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Play from…")
    }
}
