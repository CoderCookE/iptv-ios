#if os(iOS)
// FilmDetailViewV2.swift
//
// The v2 film detail sheet — Milestone 5 of the rebuild
// (docs/REBUILD.md B.7): v1's FilmDetailView rebuilt
// over values, with the A.3.1 defect designed out: v1's
// detail computed its related films by walking the
// catalog INSIDE body (the first recorded instance of
// the whole-catalog-on-a-body-path class). Here the
// sheet receives one FilmRow value, and its sources and
// related films are computed by the services in
// .task(id:) into @State — body renders values only.
//
// Playback (M7, landed): the Play / Resume buttons and
// the per-source play buttons run on the host's
// PlaybackCenterV2 (via services.playback) when the
// host provided one, and appear only once the sources
// are loaded and at least one routes to a player — an
// unplayable film stays badged "No playable source"
// instead of being offered a dead control, the honesty
// rule v1's detail and M4's channel detail both follow.
//
// Deliberately NOT here, with its milestone:
//   - No TMDB sections (M9): no overview / ratings /
//     Where to watch until the TMDB layer exists in v2.

import SwiftData
import SwiftUI

struct FilmDetailViewV2: View {
    @Environment(\.dismiss) private var dismiss

    let film: FilmRow
    let services: OnDemandServicesV2
    /// The visible source set (the parent tab's filter
    /// sources) — related films must be visible under
    /// the same set the catalog was loaded with.
    let enabledSourceIds: Set<String>
    /// Tapping a related film replaces the sheet's film
    /// (the parent owns the selection).
    var onSelectFilm: (FilmRow) -> Void

    @State private var sources: [FilmSourceRow] = []
    @State private var related: [FilmRow] = []
    @State private var didLoad = false
    /// The saved resume position in seconds (M7), from
    /// the playback service's one read in load(). Nil
    /// when there is nothing to resume — the Resume
    /// button simply doesn't appear.
    @State private var resumePosition: Double?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    if services.playback != nil,
                       sources.contains(where: { !$0.engineRaw.isEmpty }) {
                        playRow
                    }
                    if !sources.isEmpty {
                        sourcesSection
                    }
                    if !related.isEmpty {
                        relatedSection
                    }
                }
                .padding()
            }
            .navigationTitle(film.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: film.key) { await load() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            CachedPosterImage(
                urlString: film.posterURL,
                width: 110, height: 165,
                cornerRadius: 8,
                placeholderSystemImage: "film")
            VStack(alignment: .leading, spacing: 6) {
                Text(film.title)
                    .font(.title3.weight(.semibold))
                if !film.group.isEmpty {
                    Text(film.group)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach(FilmDetailLogicV2.badges(for: film), id: \.self) { badge in
                        Text(badge)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                }
                if !didLoad {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
    }

    /// Play / Resume (M7). Both go through the centre,
    /// which fetches the play data fresh at tap time;
    /// Resume carries the position load() read.
    private var playRow: some View {
        HStack(spacing: 12) {
            Button {
                guard let playback = services.playback else { return }
                Task {
                    await playback.playFilm(
                        filmKey: film.key,
                        enabledSourceIds: enabledSourceIds,
                        resumeFrom: nil)
                }
            } label: {
                Label("Play", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            if let resumePosition {
                Button {
                    guard let playback = services.playback else { return }
                    Task {
                        await playback.playFilm(
                            filmKey: film.key,
                            enabledSourceIds: enabledSourceIds,
                            resumeFrom: resumePosition)
                    }
                } label: {
                    Label("Resume", systemImage: "play.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sources")
                .font(.headline)
            ForEach(sources) { source in
                HStack {
                    Text(FilmDetailLogicV2.sourceBadge(for: source))
                        .font(.caption.weight(.semibold))
                        .frame(width: 52, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.sourceSlug.isEmpty ? "Imported" : source.sourceSlug)
                            .font(.subheadline)
                        if source.durationSec > 0,
                           let label = OnDemandFormatV2.durationLabel(seconds: source.durationSec) {
                            Text(label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if let playback = services.playback, !source.engineRaw.isEmpty {
                        Button {
                            Task {
                                await playback.playFilm(
                                    filmKey: film.key,
                                    enabledSourceIds: enabledSourceIds,
                                    resumeFrom: nil,
                                    preferredSourceURL: source.url)
                            }
                        } label: {
                            Image(systemName: "play.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Play this source")
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Related")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(related) { relatedFilm in
                        Button { onSelectFilm(relatedFilm) } label: {
                            FilmCardV2(
                                title: relatedFilm.title, year: relatedFilm.year,
                                posterURL: relatedFilm.posterURL)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Sources + related, computed off the body path by
    /// the services (B.2/B.4): the source list from the
    /// film's indexed records, the related set from
    /// RelatedFilmsService's one paged pass, resolved to
    /// full rows through byKeys so a tap can open the
    /// same sheet for the related film.
    private func load() async {
        let sourceResult = await services.catalog.sources(forFilmKey: film.key)
        guard !Task.isCancelled else { return }
        sources = sourceResult.sources
        if let playback = services.playback {
            let resume = await playback.service.resumePosition(forKey: film.key)
            guard !Task.isCancelled else { return }
            resumePosition = resume.positionSeconds
        }
        let relatedResult = await services.related.related(
            target: FilmDetailLogicV2.relatedTarget(for: film),
            enabledSourceIds: enabledSourceIds,
            tmdbKeys: [])
        guard !Task.isCancelled else { return }
        if !relatedResult.related.isEmpty {
            let rows = await services.catalog.byKeys(relatedResult.related.map(\.key))
            guard !Task.isCancelled else { return }
            related = rows.rows
        } else {
            related = []
        }
        didLoad = true
    }
}
#endif // os(iOS)
