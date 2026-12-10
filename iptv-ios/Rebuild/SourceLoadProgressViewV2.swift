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
            if let snap = aggregate.loadingSnapshot,
               let stored = SourceLoadPresentationV2.storedText(for: snap) {
                Text(stored)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            if aggregate.loadingSnapshot?.stage == .loadingChannels {
                Text("Channels and films appear as they land, in batches. Other sources stay browsable.")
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
