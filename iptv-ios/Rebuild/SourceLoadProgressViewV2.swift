// SourceLoadProgressViewV2.swift
//
// The full-screen load state, one view for iPhone and
// TV (M11d): the playlist by name, the plain phase,
// the live counts, and a bar only when a real fraction
// exists (the reading phase's entries consumed of
// entries held). A download or a guide load gets a
// moving indicator and its counts — never a fake
// percentage, and never static text for minutes, which
// is what Eric's 103,000-entry Xtream showed before
// ingest fed the centre its chunk counts.
//
// Channels and films appear at defined boundaries —
// every 100,000 entries and at playlist finish (the
// loadProgressTick the grids rebuild on). The first
// version of this comment said per playlist only, at
// 103,000 entries; Eric's panel is 1,215,433, where
// per-playlist means an empty On Demand for the whole
// load. Per chunk is still wrong (a catalog scan every
// 10,000 entries spends the load's CPU on display);
// a dozen boundaries for the biggest panel is the
// trade. Sources already loaded stay browsable.

import SwiftUI

struct SourceLoadProgressViewV2: View {
    let aggregate: SourceLoadAggregateV2
    var fallbackText: String = "Loading channels…"

    // Explicit sizes and reserved, clipped regions
    // (Dec 10, 2026, Eric: "The firs loading screen has a
    // lot of overlapping text"). Text STYLES are different
    // sizes on tvOS and iOS, a frame does not clip, and
    // these lines change length every chunk - a playlist
    // name, "1,215,873 entries", a phase sentence - so a
    // stack that sizes to whatever the text is this second
    // reflows and collides with the chrome around it. Now
    // every line owns a fixed region, truncates inside it,
    // and updates in place; the screen's shape never moves
    // while it counts. One status area: the Guide bars
    // above this view stand down while it is up, so the
    // same counts are never said twice on one screen.
    #if os(tvOS)
    private let nameSize: CGFloat = 40
    private let detailSize: CGFloat = 27
    private let noteSize: CGFloat = 22
    private let contentWidth: CGFloat = 900
    #else
    private let nameSize: CGFloat = 24
    private let detailSize: CGFloat = 17
    private let noteSize: CGFloat = 14
    private let contentWidth: CGFloat = 560
    #endif

    var body: some View {
        VStack(spacing: 14) {
            Text(aggregate.loadingName ?? "Loading")
                .font(.system(size: nameSize, weight: .bold))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: contentWidth, minHeight: nameSize * 1.35,
                       maxHeight: nameSize * 1.35)
                .clipped()
            Group {
                if let snap = aggregate.loadingSnapshot,
                   let fraction = SourceLoadPresentationV2.fraction(for: snap) {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
            }
            .frame(width: contentWidth * 0.8, height: 24)
            .clipped()
            Text(detailText)
                .font(.system(size: detailSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: contentWidth,
                       minHeight: detailSize * 2.7,
                       maxHeight: detailSize * 2.7)
                .clipped()
            Text(storedText)
                .font(.system(size: noteSize))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: contentWidth,
                       minHeight: noteSize * 1.4,
                       maxHeight: noteSize * 1.4)
                .clipped()
            Text(aggregate.loadingSnapshot?.stage == .loadingChannels
                ? "Channels and films appear as they land, in batches. Other sources stay browsable."
                : " ")
                .font(.system(size: noteSize))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(maxWidth: contentWidth,
                       minHeight: noteSize * 2.8,
                       maxHeight: noteSize * 2.8)
                .clipped()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The stored-counts line, or a blank that keeps its
    /// region - a line appearing mid-load must not shove
    /// the rest of the screen around.
    private var storedText: String {
        guard let snap = aggregate.loadingSnapshot,
              let stored = SourceLoadPresentationV2.storedText(for: snap)
        else { return " " }
        return stored
    }

    /// The phase and counts without the name repeated —
    /// the name is the title above.
    private var detailText: String {
        if let snap = aggregate.loadingSnapshot {
            return SourceLoadPresentationV2.label(for: snap, isVod: false)
        }
        return aggregate.loadingText ?? fallbackText
    }
}
