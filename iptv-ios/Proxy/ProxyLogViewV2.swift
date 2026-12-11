// ProxyLogViewV2.swift
//
// Settings → Playback → Proxy log — M11d of the
// rebuild (docs/REBUILD.md B.7). The player error copy
// has pointed at a Settings proxy log since v1
// ("Check the proxy log in Settings → Tools"), but the
// v2 Settings never grew the section: the log existed
// (ProxyLog, the last 200 requests, host + path only)
// and only the error screens' failure summaries ever
// showed any of it. The Settings redesign gives it its
// home on both platforms, and the error copy now names
// this screen.
//
// One shared view: a list of log lines is the same
// screen at arm's length and at ten feet, and the only
// platform difference is real — tvOS rows must be
// focusable or the remote cannot scroll them, and the
// iPhone can copy the whole log for a bug report.
// Newest first: the request that just failed is the
// one anyone opening this screen came for.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

import Combine
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct ProxyLogViewV2: View {
    @ObservedObject private var log = ProxyLog.shared
    @State private var copied = false

    var body: some View {
        List {
            if log.entries.isEmpty {
                Section {
                    #if os(tvOS)
                    // Focusable, or this pushed screen holds
                    // no focus and Menu exits the app.
                    Button {
                    } label: {
                        Text("No requests yet this session. Play a channel or a film and every request the local proxy makes for it — playlist, segments, redirects, failures — lands here, newest first.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    #else
                    Text("No requests yet this session. Play a channel or a film and every request the local proxy makes for it — playlist, segments, redirects, failures — lands here, newest first.")
                        .foregroundStyle(.secondary)
                    #endif
                }
            } else {
                Section {
                    // Copy first, at the top (Eric, Dec 10,
                    // 2026): on TV this is the first focus
                    // stop on the screen.
                    #if os(iOS)
                    Button(copied ? "Copied" : "Copy log") {
                        UIPasteboard.general.string = log.text
                        copied = true
                    }
                    #else
                    CopyDiagnosticsButtonV2(text: log.text, title: "Copy log")
                    #endif
                    Button("Clear log", role: .destructive) {
                        log.clear()
                        copied = false
                    }
                } footer: {
                    Text("Hosts and paths only — query strings are never logged, so a stream address's token or session never reaches this screen. The last 200 requests, in memory for this session only.")
                }
                Section("Requests") {
                    ForEach(Array(log.entries.reversed())) { entry in
                        row(entry)
                    }
                }
            }
        }
        .navigationTitle("Proxy log")
    }

    @ViewBuilder
    private func row(_ entry: ProxyLogEntry) -> some View {
        #if os(tvOS)
        // A focus stop per line, or the remote has
        // nothing to scroll with. Select does nothing:
        // the line is the whole record.
        Button {
        } label: {
            line(entry)
        }
        #else
        line(entry)
            .textSelection(.enabled)
        #endif
    }

    private func line(_ entry: ProxyLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(entry.timeText)  \(entry.method)  \(entry.host)  →  \(entry.statusText)")
                .font(.callout.monospaced())
                .foregroundStyle(isFailure(entry) ? Color.red : Color.primary)
            Text(entry.path + (entry.bytes > 0 ? "  (\(entry.bytes) bytes)" : ""))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if !entry.note.isEmpty {
                Text(entry.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func isFailure(_ entry: ProxyLogEntry) -> Bool {
        guard let status = entry.status else { return false }
        return status >= 400
    }
}
