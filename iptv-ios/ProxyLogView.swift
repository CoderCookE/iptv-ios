// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// ProxyLogView.swift
//
// The proxy log, in Settings → Tools — the iOS equivalent of the web
// app's proxy log in Tools. The last 200 requests the local proxy made,
// newest last, each with time, host, path, status, bytes, and a note
// (e.g. what CODECS a rewritten playlist declared, whether its audio
// rendition was relayed). Copy log puts the whole thing on the
// clipboard so it can be pasted to Atlas. Only hosts and paths are
// ever shown — never a full upstream URL or query string.

import SwiftUI
import UIKit

struct ProxyLogView: View {
    @StateObject private var log = ProxyLog.shared
    @State private var copied = false

    var body: some View {
        List {
            Section {
                if log.entries.isEmpty {
                    Text("No proxy requests yet. Play a channel and its playlist, variant, audio, segment, and key requests appear here.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(log.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(entry.timeText)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(entry.method)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text("\(entry.host)\(entry.path)")
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(2)
                                Spacer()
                                Text(entry.statusText)
                                    .font(.system(.caption, design: .monospaced))
                                    .bold(entry.status != nil && !(200..<300).contains(entry.status!))
                                    .foregroundStyle(entry.status != nil && !(200..<300).contains(entry.status!) ? Color.red : Color.secondary)
                            }
                            if entry.bytes > 0 || !entry.note.isEmpty {
                                Text([entry.bytes > 0 ? "\(entry.bytes) bytes" : nil, entry.note.isEmpty ? nil : entry.note]
                                    .compactMap { $0 }.joined(separator: " — "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("Last \(ProxyLog.maxEntries) proxy requests")
            } footer: {
                Text("Hosts and paths only — full stream URLs and query strings are never logged.")
            }

            Section {
                Button {
                    UIPasteboard.general.string = log.text
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy log", systemImage: "doc.on.doc")
                }
                .disabled(log.entries.isEmpty)
                Button("Clear log", role: .destructive) {
                    log.clear()
                    copied = false
                }
                .disabled(log.entries.isEmpty)
            }
        }
        .navigationTitle("Proxy log")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#endif // os(iOS)
