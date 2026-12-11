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

/// A notice, not a banner (Eric, Dec 10, 2026 23:58 EST:
/// "the Playing from alternate source (2 of 2) shouldn't
/// stick around forever"). Four seconds, then gone if it
/// is still the same notice - a newer status is never
/// cleared by an older toast, and buffering ticks do not
/// re-show it because nothing re-sets it.
nonisolated enum TransientNoticeV2 {
    nonisolated static let seconds: Double = 4
    static func shouldClear(current: String?, shown: String) -> Bool {
        current == shown
    }
    /// An overlay is up while its four seconds run, or
    /// while the state it names still holds (paused,
    /// loading, a status worth reading). Nothing else
    /// keeps a line over a playing picture.
    static func isShown(timerShown: Bool, pinned: Bool) -> Bool {
        timerShown || pinned
    }
}

/// The toast's view half (Eric, Dec 11, 2026 00:08 EST:
/// "we still have Press Menu to top and go Back also
/// pinned to the bottom" - the hint was an else-branch,
/// so a healthy stream with no status showed it forever,
/// which is exactly when nobody needs it). Shown when
/// playback starts and whenever `wake` moves (a remote
/// press, a state change), faded after the same four
/// seconds as the alternate-source notice, pinned only
/// while `pinned` says the state still holds. The caller
/// owns the state so it can also decide hit testing; a
/// hidden overlay never takes a press.
struct TransientOverlayV2: ViewModifier {
    @Binding var shown: Bool
    var wake: Int
    var pinned: Bool

    func body(content: Content) -> some View {
        let up = TransientNoticeV2.isShown(
            timerShown: shown, pinned: pinned)
        return content
            .opacity(up ? 1 : 0)
            .allowsHitTesting(up)
            .animation(.easeInOut(duration: 0.35), value: up)
            .task(id: wake) {
                shown = true
                try? await Task.sleep(nanoseconds: UInt64(
                    TransientNoticeV2.seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                shown = false
            }
    }
}

extension View {
    func transientOverlay(
        shown: Binding<Bool>, wake: Int, pinned: Bool
    ) -> some View {
        modifier(TransientOverlayV2(
            shown: shown, wake: wake, pinned: pinned))
    }
}

/// Play from... / Try another source, shared. Tried
/// origins this opening say how they ended, from the
/// diagnostic record, so the choice is informed.
///
/// TV shape (Eric, Dec 10, 2026 23:57 EST: "the play from
/// just gives me a black box" - then "o wait, it popped
/// in"): an iOS List in a sheet, presented only after an
/// actor fetch that can queue behind a busy store on the
/// A8, painting black first and rows whenever. Now the
/// TV screen paints at once - channel name, honest loading
/// line if origins are still coming, big focusable rows
/// when they land, focus re-landing on the first origin
/// without hunting, Menu back to where he was.
struct OriginPickerV2: View {
    @Environment(\.dismiss) private var dismiss
    let data: ChannelPlayDataV2?
    var channelName: String = ""
    var diagnostic: PlayDiagnostic? = nil
    let onChoose: (ChannelPlayDataV2) -> Void
    @FocusState private var focusedIndex: Int?

    private var title: String {
        let name = data?.channelName ?? channelName
        return name.isEmpty ? "Play from…" : "Play \(name) from…"
    }

    var body: some View {
        #if os(tvOS)
        tvBody
        #else
        listBody
        #endif
    }

    #if os(tvOS)
    private var tvBody: some View {
        // The same solid panel the Categories menu got
        // (Dec 11, 2026 00:57 EST): this screen already
        // painted its own dark after the black-box sheet,
        // but a full-screen wash with 1200pt rows is the
        // other half of that complaint. Wider than
        // Categories - source lines carry host names.
        // Focus, loading and empty states, Menu/back:
        // unchanged.
        TVMenuPanelV2(width: 1240) {
            VStack(alignment: .leading, spacing: 28) {
                Text(title).font(.largeTitle.bold()).foregroundStyle(.white)
                    .lineLimit(2)
                Text("Play always starts with the source that last worked on this TV. Pick a different one here; the rest stay behind it if it fails.")
                    .font(.title3).foregroundStyle(.white.opacity(0.75))
                if let data {
                    if data.origins.isEmpty {
                        Text("No sources are saved for this channel.")
                            .font(.title3).foregroundStyle(.white)
                        Button("Back") { dismiss() }
                            .focused($focusedIndex, equals: 0)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                ForEach(Array(data.origins.enumerated()), id: \.offset) { index, origin in
                                    Button {
                                        dismiss()
                                        onChoose(OriginChoiceV2.choosing(data, origin: origin))
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(OriginChoiceV2.line(index: index, origin: origin))
                                                .font(.title3.bold())
                                            if index == 0 {
                                                Text("Last worked on this TV - Play starts here")
                                                    .font(.callout).opacity(0.75)
                                            }
                                            if let tried = diagnostic?.originAttempts
                                                .last(where: { $0.host == origin.host }) {
                                                Text("This time: \(tried.result)")
                                                    .font(.callout).opacity(0.75).lineLimit(3)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(12)
                                    }
                                    .focused($focusedIndex, equals: index)
                                }
                            }
                            .padding(8)
                        }
                        .focusSection()
                    }
                } else {
                    HStack(spacing: 20) {
                        ProgressView()
                        Text("Loading sources…").font(.title3).foregroundStyle(.white)
                    }
                    Button("Back") { dismiss() }
                        .focused($focusedIndex, equals: 0)
                }
            }
        }
        .onAppear { focusedIndex = 0 }
        .onChange(of: data?.origins.count) { _, _ in
            // Rows landed late: focus goes to the first
            // origin, not wherever the loading state left it.
            focusedIndex = 0
        }
        .onExitCommand { dismiss() }
    }
    #endif

    private var listBody: some View {
        List {
            Section {
                Text("One press on Play always starts with the source that last worked on this device. Pick here to start with a different one; the rest stay behind it if it fails, and a pick that plays is remembered.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let data {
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
            } else {
                Section { ProgressView("Loading sources…") }
            }
        }
        .navigationTitle("Play from…")
    }
}
