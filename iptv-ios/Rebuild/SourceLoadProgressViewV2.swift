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
// Channels appear per playlist, when its load finishes
// (the loadProgressTick the grids already rebuild on),
// not per chunk: the chunks are committed as they land,
// but re-scanning a growing 100,000-row catalog eleven
// times to show a partial grid would spend the load's
// CPU on display, and on TV the focus would be chasing
// rows that move under it. Sources already loaded stay
// browsable throughout — this screen is only for when
// there is nothing stored to show.

import SwiftUI

struct SourceLoadProgressViewV2: View {
    let aggregate: SourceLoadAggregateV2
    var fallbackText: String = "Loading channels…"

    var body: some View {
        VStack(spacing: 16) {
            if let name = aggregate.loadingName {
                Text(name)
                    .font(.title3)
                    .bold()
                    .lineLimit(1)
            }
            if let snap = aggregate.loadingSnapshot,
               let fraction = SourceLoadPresentationV2.fraction(for: snap) {
                ProgressView(value: fraction)
                    .frame(maxWidth: 520)
            } else {
                ProgressView()
            }
            Text(detailText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if aggregate.loadingSnapshot?.stage == .loadingChannels {
                Text("Channels appear when this playlist finishes. Other sources stay browsable.")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
