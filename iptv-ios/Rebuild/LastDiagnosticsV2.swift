// LastDiagnosticsV2.swift
//
// Getting a TV failure off the TV (Eric, Dec 10, 2026
// 23:49 EST, mid ABC failure: "I don't think our appleTV
// app has diagnostics?"). He was nearly right. What TV
// had: a Details button on the error screen showing a
// six-line summary inside a non-scrolling unavailable
// view, a button that said "copy them from the iPhone
// app" when nothing had ever been sent to the iPhone,
// and a proxy log under Settings, Playback. A surface
// you cannot read at the moment of failure, and cannot
// get off the box, does not exist.
//
// Now: the error screen's Details is the FULL record
// (steps, origins, engines, proxy log, codec), scrollable
// with the remote at readable size; and every finished
// play attempt writes its redacted record to iCloud KVS,
// one attempt, hard-capped, overwritten never accumulated
// (KVS is 1MB for everything; this is at most ~12KB of
// it). The iPhone shows it under Settings, Data, From
// Apple TV, copy button at the top. Redaction is the
// diagnostics boundary's own - the text published here is
// PlayDiagnostic.text, already redacted, redacted again
// on the way in for belt and braces. tvOS has no real
// pasteboard; this is the honest route off the box.

import Foundation
import SwiftUI
import UIKit

nonisolated enum LastDiagnosticsV2 {
    nonisolated static let cloudKey = "lastDiagnostics.v2"
    nonisolated static let capCharacters = 12_000

    /// Head and tail survive truncation: the steps are at
    /// the top, the failure is at the bottom, the middle
    /// of a long proxy log is what can go.
    static func capped(_ text: String) -> String {
        guard text.count > capCharacters else { return text }
        let head = String(text.prefix(4_000))
        let tail = String(text.suffix(capCharacters - 4_200))
        return head + "\n… (middle of the log trimmed to fit iCloud) …\n" + tail
    }

    static func payload(
        text: String, device: String, at: Date, build: String
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return "Device: \(device)\nWhen: \(formatter.string(from: at))\n"
            + "Build: \(build)\n\n"
            + capped(DiagnosticsRedaction.redact(text))
    }

    @MainActor
    static func publish(_ diagnostic: PlayDiagnostic) {
        let store = NSUbiquitousKeyValueStore.default
        store.set(
            payload(text: diagnostic.text,
                    device: UIDevice.current.name,
                    at: Date(),
                    build: RebuildInfo.buildStamp + " · " + RebuildInfo.configuration),
            forKey: cloudKey)
        _ = store.synchronize()
    }

    @MainActor
    static func received() -> String? {
        let store = NSUbiquitousKeyValueStore.default
        _ = store.synchronize()
        let text = store.string(forKey: cloudKey)
        return (text?.isEmpty == false) ? text : nil
    }
}

/// The full record, scrollable: on TV a focused scroll
/// view the remote can actually move, on iPhone the same
/// text with copy at the top.
struct DiagnosticsTextViewV2: View {
    let title: String
    let text: String
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                CopyDiagnosticsButtonV2(text: text)
                Text(text)
                    .font(.caption.monospaced())
#if os(iOS)
                    .textSelection(.enabled)
#endif
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding()
        }
        .navigationTitle(title)
        #if os(tvOS)
        .focusSection()
        #endif
    }
}

/// Settings, Data, From Apple TV (and the same screen on
/// TV, where it simply shows the last attempt): whatever
/// device played last, named in the record itself.
struct LastDiagnosticsViewV2: View {
    @State private var text: String?
    @State private var checked = false
    var body: some View {
        Group {
            if let text {
                DiagnosticsTextViewV2(title: "Last playback", text: text)
            } else {
                ContentUnavailableView(
                    checked ? "Nothing yet" : "Checking iCloud…",
                    systemImage: "stethoscope",
                    description: Text("The last playback attempt from any of your devices lands here through iCloud, so a TV failure can be copied from the phone. Play something, then look again."))
            }
        }
        .navigationTitle("From Apple TV")
        .task {
            text = LastDiagnosticsV2.received()
            checked = true
        }
        .toolbar {
            Button("Check again") {
                text = LastDiagnosticsV2.received()
                checked = true
            }
        }
    }
}
