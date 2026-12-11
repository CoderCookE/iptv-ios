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
//   - Play is HERE (Dec 10, 2026, Eric, looking at this
//     sheet: "we should just play form here there's no
//     reason to bring you to another card to click
//     play"). It used to live only in the library film's
//     detail, one card further on. An in-library title
//     gets Play and, when a position is saved, Resume -
//     the film detail's exact centre call, default
//     source, fresh play data at tap time. Open in your
//     library stays as the secondary path: sources to
//     choose from, related titles, the full card. When
//     the title is not in the library the sheet says so
//     plainly and Where to watch is the offer. Nothing
//     is faked either way. A series plays the library
//     row the match resolved - with series grouping at
//     slice one (ShowIdentityV2) there is no honest
//     next-episode identity yet, so episodes still live
//     in the library card, and the button says Play, not
//     a promise it cannot keep.

#if os(iOS)
import SwiftUI

struct TmdbTitleSheetV2: View {
    let title: TmdbTitleV2
    let services: OnDemandServicesV2
    /// The library row this title matches, resolved by
    /// the tab through TmdbLibraryMatchV2 — nil when
    /// the title is not in the library.
    let libraryFilm: FilmRow?
    /// The tab's visible source set, as the film detail
    /// takes it - Play must choose among the same sources.
    var enabledSourceIds: Set<String> = []
    var hiddenCategories: [String: Set<String>] = [:]
    var onOpenLibraryFilm: (FilmRow) -> Void

    @State private var details: TmdbDetailsV2?
    @State private var providers: [WatchProviderEntryV2] = []
    @State private var loaded = false
    @State private var loadError: String?
    /// Saved resume position for the library row, read
    /// once in load() beside the TMDB call.
    @State private var resumePosition: Double?
    /// Whether the library row has a source that routes to
    /// a player, checked against its real sources - the
    /// film detail's rule, so this sheet never offers a
    /// dead Play. Nil until read.
    @State private var libraryPlayable: Bool?
    @Environment(\.dismiss) private var dismiss
    @State private var alsoLike: [YouMayAlsoLikeItemV2] = []
    @State private var alsoLikeFilm: FilmRow?
    @State private var alsoLikeTmdb: TmdbTitleV2?

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    var body: some View {
        // ONE detail per title (Eric, Dec 11, 2026: "still
        // don't follow why there is a separate library
        // card" - because there were two screens, and this
        // one had a lone Play button, no episodes and no
        // recommendations). In the library IS the film
        // detail, whatever route arrived here; this sheet
        // is only the not-in-your-library case now.
        if let libraryFilm {
            FilmDetailViewV2(
                film: libraryFilm, services: services,
                enabledSourceIds: enabledSourceIds,
                onSelectFilm: onOpenLibraryFilm,
                hiddenCategories: hiddenCategories)
        } else {
            tmdbOnlyBody
        }
    }

    private var tmdbOnlyBody: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerBlock
                    if let details, !details.genresList.isEmpty {
                        Text(details.genresList.joined(separator: " · "))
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
                    Text("Not in your library — no in-app Play for this title.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if loaded {
                        whereToWatchBlock
                    } else if loadError == nil {
                        ProgressView("Loading TMDB…")
                    }
                    if !alsoLike.isEmpty {
                        alsoLikeSection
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
        .sheet(item: $alsoLikeFilm) { film in
            FilmDetailViewV2(
                film: film, services: services,
                enabledSourceIds: enabledSourceIds,
                onSelectFilm: { alsoLikeFilm = $0 },
                hiddenCategories: hiddenCategories)
        }
        .sheet(item: $alsoLikeTmdb) { next in
            TmdbTitleSheetV2(
                title: next, services: services, libraryFilm: nil,
                enabledSourceIds: enabledSourceIds,
                hiddenCategories: hiddenCategories,
                onOpenLibraryFilm: onOpenLibraryFilm)
        }
    }

    private var alsoLikeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("You may also like").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(alsoLike) { item in
                        Button {
                            if let film = item.libraryFilm {
                                alsoLikeFilm = film
                            } else {
                                alsoLikeTmdb = item.title
                            }
                        } label: {
                            FilmCardV2(
                                title: item.title.displayTitle,
                                year: item.title.year,
                                posterURL: item.title.posterURL,
                                detail: item.libraryFilm != nil
                                    ? "In your library" : "Not in your library")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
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
                Text(title.resolvedMediaKind == "tv" ? "TV series" : "Movie")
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
                Text(cast.joined(separator: ", "))
                    .font(.subheadline)
            }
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
                                tmdbId: title.id, mediaKind: title.resolvedMediaKind) {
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
    /// The film detail's Play, verbatim: the centre
    /// fetches play data fresh, picks the default source,
    /// presents the player (full-screen cover, diagnostics
    /// and all - the centre presents over a detail sheet
    /// by design, so this sheet stays where it is, exactly
    /// as the film detail does).
    private func load() async {
        let result = await services.tmdb.titleDetails(
            id: title.id, mediaKind: title.resolvedMediaKind)
        guard !Task.isCancelled else { return }
        details = result.details
        providers = result.providers
        if result.details == nil && result.providers.isEmpty && hasTmdbKey,
           let error = await services.tmdb.checkKey() {
            loadError = error.localizedDescription
        }
        loaded = true
        alsoLike = await YouMayAlsoLikeV2.load(
            tmdb: services.tmdb, catalog: services.catalog,
            title: title.displayTitle, year: title.year,
            kind: title.resolvedMediaKind == "tv" ? "tv" : "movies",
            enabledSourceIds: enabledSourceIds,
            hiddenCategories: hiddenCategories)
    }
}
#endif // os(iOS)
