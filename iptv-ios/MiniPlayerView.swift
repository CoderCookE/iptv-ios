// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// MiniPlayerView.swift
//
// The collapsing pinned mini-player — parity audit gap #9.
// The web app collapses the player into a slim bar on scroll;
// iOS plays in a full player sheet, so once the sheet is
// dismissed there used to be nothing to pause, stop, or reopen
// with. This bar is the slim equivalent: it sits pinned at the
// bottom of the Guide / On Demand list while a channel or film
// is playing, shows the title, pauses / resumes the same
// AVPlayer the full sheet uses, stops the same session, and
// reopens the full player sheet on tap.
//
// It never plays anything itself: it only reads the shared
// PlayerViewModel / VodPlayerViewModel (owned by ContentView
// and passed down through the environment) and calls their
// togglePlayPause / stop. There is one player and one proxy
// session; this is only its remote control.
//
// Scroll collapse: the bar hides on scroll down and reappears
// on scroll up, inside a fixed-height (56pt) slot — the slot's
// height never changes while a session is active, so hiding the
// bar cannot move the list. That is the fix for the web app's
// scrolling-jump lesson (a collapsing header changing height on
// an inner scroller moved the content under the user's finger).
// The slot itself only exists while a session is active; its
// appearance / disappearance is animated, so starting or
// stopping playback slides the list instead of jumping it.

import SwiftUI

/// The mini-player's fixed height. The slot in the Guide and On
/// Demand lists is exactly this tall, always, while a session is
/// active — the bar hides inside it, never by shrinking it.
let miniPlayerHeight: CGFloat = 56

struct MiniPlayerView: View {
    let title: String
    let isPlaying: Bool
    let isLoading: Bool
    let onTogglePlayPause: () -> Void
    let onStop: () -> Void
    let onOpenPlayer: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onTogglePlayPause) {
                if isLoading {
                    ProgressView()
                } else {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.headline)
                }
            }
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            .frame(width: 44, height: 44)

            Button(action: onOpenPlayer) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Text(isLoading ? "Starting…" : (isPlaying ? "Now playing" : "Paused"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open player: \(title)")

            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.headline)
            }
            .accessibilityLabel("Stop")
            .foregroundStyle(.red)
            .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .frame(height: miniPlayerHeight)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }
}

/// The scroll direction the mini-player collapses on: down hides
/// it, up brings it back. Shared by the Guide grid and the On
/// Demand catalog so both lists collapse the same way. A few
/// points of dead band (8pt) keeps a finger's jitter from
/// flickering the bar; reaching the top always expands it.
/// Reference box for a scroll handler's last-offset memory:
/// a class, so writing the offset is NOT a view-state write.
/// Held in @State by the Guide and by On Demand — both
/// scroll handlers run per scroll tick, and as a @State
/// CGFloat each tick's write invalidated the whole tab body
/// mid-scroll even when the collapse state itself did not
/// change (MiniPlayerScrollCollapse.update already writes
/// the collapse binding only on change).
final class ScrollOffsetBox {
    var lastOffset: CGFloat = 0
}

enum MiniPlayerScrollCollapse {
    static func update(collapsed: Binding<Bool>, lastOffset: inout CGFloat, offsetY: CGFloat) {
        let delta = offsetY - lastOffset
        lastOffset = offsetY
        let target: Bool?
        if offsetY <= 0 {
            target = false
        } else if delta > 8 {
            target = true
        } else if delta < -8 {
            target = false
        } else {
            target = nil
        }
        // Write only on an actual change. This runs from a scroll
        // geometry callback, i.e. potentially every frame, and
        // assigning the binding's current value again still
        // notifies the owning view's @State — re-running the
        // Guide / On Demand body and re-diffing its whole list on
        // frames where the bar's state did not change at all.
        // Instruments showed the main thread in a perpetual
        // observer-flush + CA-commit loop at rest; unconditional
        // state writes in scroll callbacks are one of its feeds.
        if let target, collapsed.wrappedValue != target {
            collapsed.wrappedValue = target
        }
    }
}

#Preview {
    VStack(spacing: 0) {
        MiniPlayerView(
            title: "Preview Channel",
            isPlaying: true,
            isLoading: false,
            onTogglePlayPause: {},
            onStop: {},
            onOpenPlayer: {}
        )
        MiniPlayerView(
            title: "A Very Long Film Title That Should Truncate Instead Of Wrapping",
            isPlaying: false,
            isLoading: false,
            onTogglePlayPause: {},
            onStop: {},
            onOpenPlayer: {}
        )
    }
}

#endif // os(iOS)
