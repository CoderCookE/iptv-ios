#if os(iOS)
// GlobalSearchViewV2.swift
//
// The iPhone face of the global search (GlobalSearchV2):
// one scrolling overlay, three sections in the origin's
// order, each saying its own state — Searching… while it
// runs, its real count when it lands, "first 300" when a
// film kind hit the fetch cap instead of a total nobody
// counted. A landed section is tappable while another is
// still searching; nothing here waits for the slowest.
//
// Navigation is each tab's own idiom, from anywhere: a
// channel opens the channel detail sheet (Play lives
// there, exactly as a Guide row tap; a programme match
// is a channel row, so it lands on its channel), a title
// opens the film detail sheet. The surfaces own those
// sheets and pass the two closures in.
//
// The overlay covers browse state it never touches:
// category, mode, filters and scroll stay in the
// hierarchy underneath, so Cancel drops this view and
// Eric is where he was, by construction rather than by
// a restore that can miss.

import SwiftData
import SwiftUI

struct GlobalSearchViewV2: View {
    @ObservedObject var model: GlobalSearchModelV2
    let query: String
    let favoriteKeys: Set<String>
    let onToggleFavorite: (ChannelRow) -> Void
    let onSelectChannel: (ChannelRow) -> Void
    let onSelectFilm: (FilmRow) -> Void
    /// This parent's kids (KidsApprovalV2.menuKids, by
    /// whichever tab opened search), for a channel row's
    /// long-press menu - search rows had no menu at all.
    var kidsProfiles: [ViewingProfileV2] = []

    private var results: GlobalSearchResultsV2 { model.results }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(scopeLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                // A query the model has not settled yet
                // (debounce) shows the sections searching,
                // never the previous query's rows.
                if results.query == query, results.isComplete,
                   !results.hasAnyRows {
                    // Kids: whose list, where approval lives,
                    // and the PIN-gated door. Renders nothing
                    // in a standard profile.
                    KidsEmptyApprovalViewV2()
                }
                if results.query == query {
                    ForEach(results.origin.sectionOrder, id: \.self) { section in
                        sectionView(section)
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Searching…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(.systemBackground))
    }

    /// The contract, on screen: everything, yours first,
    /// narrowing paused, visibility rules still on.
    private var scopeLine: String {
        let first = results.origin.favoritesFirst
            ? "Favorites first in Live"
            : results.origin.liveCategory.map { "\($0) first in Live" }
                ?? "\(results.origin.section.title) first"
        return "Searching Live, Movies and TV Shows — \(first). Category and guide filters paused; hidden categories and source switches still apply."
    }

    @ViewBuilder
    private func sectionView(_ section: GlobalSearchSectionV2) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(section == .live ? "Channels" : section.title)
                    .font(.headline)
                Text(countLine(section))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if results.status(of: section) != .done {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(.horizontal)
            switch section {
            case .live:
                liveRows
                programmingSection
            case .movies:
                filmGrid(
                    rows: results.movieRows, shown: results.moviesShown,
                    capped: results.moviesCapped, section: .movies)
            case .tvShows:
                filmGrid(
                    rows: results.tvRows, shown: results.tvShown,
                    capped: results.tvCapped, section: .tvShows)
            }
        }
    }

    private func countLine(_ section: GlobalSearchSectionV2) -> String {
        switch section {
        case .live:
            if results.liveStatus == .searching { return "Searching…" }
            let count = results.liveKeys.count
            let checking = results.liveStatus == .checkingProgrammes
                ? " · checking programs…" : ""
            return "\(count.formatted()) channel\(count == 1 ? "" : "s")\(checking)"
        case .movies, .tvShows:
            if results.status(of: section) == .searching { return "Searching…" }
            let rows = section == .movies ? results.movieRows : results.tvRows
            let capped = section == .movies ? results.moviesCapped : results.tvCapped
            return capped
                ? "first \(rows.count.formatted()) — add a word to narrow"
                : "\(rows.count.formatted()) title\(rows.count == 1 ? "" : "s")"
        }
    }

    @ViewBuilder
    private var liveRows: some View {
        if results.liveRows.isEmpty {
            if results.liveStatus == .done {
                emptyLine("No channels match.")
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(results.liveRows.enumerated()), id: \.element.key) { index, row in
                    // The star beside the row, not inside
                    // its button: search showed a filled
                    // star nobody could press, and no star
                    // at all on the channels worth adding.
                    HStack(spacing: 0) {
                        Button { onSelectChannel(row) } label: {
                            channelRow(row, preferred: index < results.livePreferredCount)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Open") { onSelectChannel(row) }
                            Button(favoriteKeys.contains(row.key)
                                ? "Remove favorite" : "Add favorite") {
                                onToggleFavorite(row)
                            }
                            ChannelKidsMenuItemsV2(
                                key: row.key,
                                categoryKeys: row.categoryKeys,
                                kids: kidsProfiles)
                        }
                        FavoriteStarButtonV2(
                            channelName: row.name,
                            isFavorite: favoriteKeys.contains(row.key)
                        ) {
                            onToggleFavorite(row)
                        }
                    }
                    .padding(.trailing, 4)
                    Divider().padding(.leading, 76)
                }
            }
            if results.liveKeysLoaded < results.liveKeys.count {
                Button("Show more channels (\(results.liveRows.count.formatted()) of \(results.liveKeys.count.formatted()))") {
                    Task { await model.showMoreLive() }
                }
                .padding(.horizontal)
            }
        }
    }

    /// Programming, under Channels (Dec 10, 2026): the
    /// stored guide's matches, on now first. A tap opens
    /// the channel detail exactly as a channel row does -
    /// Play lives there, for an on-now programme and an
    /// upcoming one alike; no second navigation shape.
    @ViewBuilder
    private var programmingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Programming")
                    .font(.headline)
                Text(ProgrammingTextV2.countLine(
                    results.programming,
                    searching: results.liveStatus != .done))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if results.liveStatus == .checkingProgrammes {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal)
            if results.programming.rows.isEmpty {
                if results.liveStatus == .done {
                    emptyLine(ProgrammingTextV2.emptyLine(results.programming))
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(results.programming.rows.prefix(
                        results.programmingShown)) { row in
                        Button { onSelectChannel(row.channel) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text(ProgrammingTextV2.timeLine(row))
                                    .font(.caption)
                                    .foregroundStyle(row.isOnNow(at: Date())
                                        ? Color.accentColor : Color.secondary)
                                    .lineLimit(1)
                                if !row.desc.isEmpty {
                                    Text(row.desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.leading)
                    }
                }
                if results.programmingShown < results.programming.rows.count {
                    Button("Show more programs (\(results.programmingShown) of \(results.programming.rows.count)\(results.programming.capped ? "+" : ""))") {
                        model.showMoreProgramming()
                    }
                    .padding(.horizontal)
                }
            }
        }
        .padding(.top, 14)
    }

    private func channelRow(_ row: ChannelRow, preferred: Bool) -> some View {
        HStack(spacing: 12) {
            CachedPosterImage(
                urlString: row.logoURL, width: 52, height: 40,
                cornerRadius: 6, placeholderSystemImage: "tv")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Text(channelDetail(row, preferred: preferred))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func channelDetail(_ row: ChannelRow, preferred: Bool) -> String {
        let category = IngestProjection.keys(in: row.categoryKeys).first
            ?? "Uncategorized"
        guard preferred else { return category }
        return results.origin.favoritesFirst
            ? "Favorite · \(category)" : "In \(category)"
    }

    @ViewBuilder
    private func filmGrid(
        rows: [FilmRow], shown: Int, capped: Bool,
        section: GlobalSearchSectionV2
    ) -> some View {
        if rows.isEmpty {
            if results.status(of: section) == .done {
                emptyLine("No \(section.title.lowercased()) match.")
            }
        } else {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 110), spacing: 12)],
                spacing: 16
            ) {
                ForEach(rows.prefix(shown)) { film in
                    Button { onSelectFilm(film) } label: {
                        FilmCardV2(
                            title: film.cardTitle, year: film.year,
                            posterURL: film.posterURL, detail: film.cardDetail)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            if shown < rows.count {
                Button("Show more (\(min(shown, rows.count).formatted()) of \(rows.count.formatted())\(capped ? "+" : ""))") {
                    model.showMoreFilms(section)
                }
                .padding(.horizontal)
            }
        }
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal)
    }
}
#endif // os(iOS)
