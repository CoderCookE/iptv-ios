// TVTmdbDetailView.swift
//
// A TMDB title that is not in the library, at ten feet
// (Dec 10, 2026, TV TMDB rails). In-library titles never
// come here - they open the film/show detail itself, where
// Play is direct, as the iPhone learned tonight. This
// screen says what the title is and where it streams, and
// always holds focus.

#if os(tvOS)
import SwiftUI

struct TVTmdbDetailView: View {
    let title: TmdbTitleV2
    let mode: String
    let services: TVOnDemandServices
    @State private var providers: [WatchProviderEntryV2] = []
    var enabledSourceIds: Set<String> = []
    var hiddenCategories: [String: Set<String>] = [:]
    var namesBySlug: [String: String] = [:]
    @State private var loaded = false
    @State private var alsoLike: [YouMayAlsoLikeItemV2] = []
    @State private var alsoLikeFilm: FilmRow?
    @State private var alsoLikeTmdb: TmdbTitleV2?

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 32) {
                if !title.backdropURL.isEmpty {
                    CachedPosterImage(
                        urlString: title.backdropURL,
                        width: 1720, height: 420, cornerRadius: 20,
                        placeholderSystemImage: "film")
                }
                HStack(alignment: .top, spacing: 40) {
                    CachedPosterImage(
                        urlString: title.posterURL,
                        width: 260, height: 390, cornerRadius: 14,
                        placeholderSystemImage: "film")
                    VStack(alignment: .leading, spacing: 14) {
                        Text(title.displayTitle).font(.largeTitle).bold()
                        HStack(spacing: 16) {
                            if title.year > 0 { Text(String(title.year)) }
                            if let vote = title.voteAverage, vote > 0 {
                                Text("★ \(String(format: "%.1f", vote)) TMDB")
                            }
                            Text("Not in your library")
                                .foregroundStyle(.secondary)
                        }
                        .font(.title3)
                        if let overview = title.overview, !overview.isEmpty {
                            Text(overview).font(.title3)
                        }
                    }
                    Spacer(minLength: 0)
                }
                // A focus stop in every state (navigation law).
                Button { } label: {
                    Text(loaded
                         ? (providers.isEmpty
                            ? "TMDB has no streaming, rental, or purchase listing for this title."
                            : "Also available on: " + providers
                                .map(\.provider.providerName)
                                .joined(separator: " · "))
                         : "Checking where to watch…")
                        .font(.title3)
                        .multilineTextAlignment(.leading)
                }
                .focusSection()
                if !alsoLike.isEmpty {
                    alsoLikeSection
                }
            }
            .padding(.horizontal, 64)
            .padding(.vertical, 32)
        }
        .task(id: title.id) {
            providers = await services.tmdb.watchProviders(
                title: title.displayTitle, year: title.year,
                mediaKind: mode == "tv" ? "tv" : "movie")
            loaded = true
            alsoLike = await YouMayAlsoLikeV2.load(
                tmdb: services.tmdb, catalog: services.catalog,
                title: title.displayTitle, year: title.year,
                kind: mode, enabledSourceIds: enabledSourceIds,
                hiddenCategories: hiddenCategories)
        }
        .navigationDestination(item: $alsoLikeFilm) { film in
            TVFilmDetailView(
                film: film, catalog: services.catalog,
                services: services,
                enabledSourceIds: enabledSourceIds,
                namesBySlug: namesBySlug,
                hiddenCategories: hiddenCategories)
        }
        .navigationDestination(item: $alsoLikeTmdb) { next in
            TVTmdbDetailView(
                title: next, mode: mode, services: services,
                enabledSourceIds: enabledSourceIds,
                hiddenCategories: hiddenCategories,
                namesBySlug: namesBySlug)
        }
    }

    private var alsoLikeSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("You may also like").font(.title2).bold()
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 32) {
                    ForEach(alsoLike) { item in
                        Button {
                            if let film = item.libraryFilm {
                                alsoLikeFilm = film
                            } else {
                                alsoLikeTmdb = item.title
                            }
                        } label: {
                            TVFilmCard(
                                title: item.title.displayTitle,
                                year: item.title.year,
                                posterURL: item.title.posterURL,
                                detail: item.libraryFilm != nil
                                    ? "In your library" : "Not in your library")
                        }
                        .buttonStyle(TVPosterButtonStyle())
                    }
                }
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
            }
            .focusSection()
        }
    }
}
#endif // os(tvOS)
