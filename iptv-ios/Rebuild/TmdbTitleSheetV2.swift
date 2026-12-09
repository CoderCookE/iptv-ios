// TmdbTitleSheetV2.swift
//
// Milestone 9 (M9d) of the rebuild (docs/REBUILD.md
// B.7): the sheet a TMDB rail card opens — a title
// from a TMDB list (Trending, a curated list, the
// featured hero), which may or may not be in the
// library.
//
//   - Details + providers come from ONE service call
//     (TmdbServiceV2.titleDetails, cache-first) in a
//     .task; the view renders held values.
//   - Where to watch follows the same rule as the
//     film detail: the service itself first, the TMDB
//     watch page only as the labelled fallback
//     (WatchProviderLinksV2).
//   - Play lives only in the library film's detail.
//     When this title IS in the library, the sheet
//     says so and offers the jump; when it is not, it
//     says that plainly — "Not in your library — no
//     in-app Play for this title." Nothing is faked.

#if os(iOS)
import SwiftUI

struct TmdbTitleSheetV2: View {
    let title: TmdbTitleV2
    let services: OnDemandServicesV2
    /// The library row this title matches, resolved by
    /// the tab through TmdbLibraryMatchV2 — nil when
    /// the title is not in the library.
    let libraryFilm: FilmRow?
    var onOpenLibraryFilm: (FilmRow) -> Void

    @State private var details: TmdbDetailsV2?
    @State private var providers: [WatchProviderEntryV2] = []
    @State private var loaded = false
    @State private var loadError: String?
    @Environment(\.dismiss) private var dismiss

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerBlock
                    if let details, !details.genresList.isEmpty {
                        Text(details.genresList.map(\.name).joined(separator: " · "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let details, let overview = details.overview, !overview.isEmpty {
                        Text(overview)
                            .font(.body)
                    }
                    if let details {
                        creditsBlock(details)
                    }
                    libraryBlock
                    if loaded {
                        whereToWatchBlock
                    } else if loadError == nil {
                        ProgressView("Loading TMDB…")
                    }
                    if let loadError {
                        Text(loadError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("TMDB")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .task { await load() }
    }

    private var headerBlock: some View {
        HStack(alignment: .top, spacing: 12) {
            CachedPosterImage(
                urlString: title.posterURL,
                width: 110, height: 165, cornerRadius: 8,
                placeholderSystemImage: "film")
            VStack(alignment: .leading, spacing: 6) {
                Text(title.displayTitle)
                    .font(.title3.weight(.semibold))
                if title.year > 0 {
                    Text(String(title.year))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let vote = title.voteAverage, vote > 0 {
                    Text("★ \(String(format: "%.1f", vote)) on TMDB")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text(title.mediaKind == "tv" ? "TV series" : "Movie")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func creditsBlock(_ details: TmdbDetailsV2) -> some View {
        if let director = details.director {
            VStack(alignment: .leading, spacing: 2) {
                Text("Director")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(director)
                    .font(.subheadline)
            }
        }
        let cast = details.topCast
        if !cast.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Cast")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(cast.map(\.name).joined(separator: ", "))
                    .font(.subheadline)
            }
        }
    }

    @ViewBuilder
    private var libraryBlock: some View {
        if let libraryFilm {
            VStack(alignment: .leading, spacing: 8) {
                Label("In your library", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
                Button("Open in your library") {
                    onOpenLibraryFilm(libraryFilm)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        } else if loaded {
            Text("Not in your library — no in-app Play for this title.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var whereToWatchBlock: some View {
        if !providers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Where to watch")
                    .font(.headline)
                Text("Each link opens the service itself (its title search).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(WatchProviderLinksV2.grouped(providers)) { group in
                    Text(group.category.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    ForEach(group.entries) { entry in
                        HStack(spacing: 10) {
                            if !entry.provider.logoURL.isEmpty {
                                CachedPosterImage(
                                    urlString: entry.provider.logoURL,
                                    width: 32, height: 32, cornerRadius: 6)
                            }
                            Text(entry.provider.providerName)
                                .font(.subheadline)
                            Spacer()
                            if let link = WatchProviderLinksV2.link(
                                for: entry.provider, title: title.displayTitle,
                                tmdbId: title.id, mediaKind: title.mediaKind) {
                                Link(link.isTmdbFallback ? "Open via TMDB" : "Open",
                                     destination: link.url)
                            }
                        }
                    }
                }
            }
        } else if loadError == nil {
            Text("TMDB has no streaming, rental, or purchase listing for this title.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// One service call for details + providers. When a
    /// key is saved but both come back empty, ask the
    /// service why and show its answer verbatim (the
    /// film detail's diagnostic, same rule).
    private func load() async {
        let result = await services.tmdb.titleDetails(
            id: title.id, mediaKind: title.mediaKind)
        guard !Task.isCancelled else { return }
        details = result.details
        providers = result.providers
        if result.details == nil && result.providers.isEmpty && hasTmdbKey,
           let error = await services.tmdb.checkKey() {
            loadError = error.localizedDescription
        }
        loaded = true
    }
}
#endif // os(iOS)
