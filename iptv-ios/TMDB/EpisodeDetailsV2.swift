// EpisodeDetailsV2.swift
//
// Episode details (Eric, Dec 11, 2026 07:36 EST: "we
// also want the episode details to show up?"). The show
// detail knew the show - overview, cast, where to watch -
// and its episodes were S01 E04 plus whatever decoration
// the panel left in the title. TMDB's season endpoint
// carries the rest whole: one call per season opened
// (TmdbServiceV2.tvSeason), cached 30 days, matched here
// by season and episode number from the grouping
// identity - the only numbers either side actually
// agreed on.
//
// Conservative where it counts, because wrong-episode
// details are worse than none: the show id is the header's
// own match (no second search), a movie-fallback match
// never fetches TV seasons, an episode naming another
// season is dropped, numbers the library does not show
// are not kept at all, and a mismatch or a missing season
// leaves the panel title exactly as it was. That last
// rule is also the kids rule by construction: the shown
// set is the approved set, so an unapproved episode's
// title, overview and still never enter the screen's
// state, let alone its rows.
//
// Local first, always: episodes are playable the moment
// the library read lands, and these details fill in
// behind. No key, no match, TMDB details switched off -
// the detail is complete without them.

import Foundation
import SwiftUI

nonisolated enum EpisodeDetailsLogicV2 {

    /// The season's TMDB episodes keyed by episode
    /// number, keeping ONLY the numbers the screen is
    /// showing. First row wins a duplicated number; an
    /// episode naming a different season than the one
    /// asked for is refused.
    static func matched(
        _ season: TmdbSeasonV2, requestedSeason: Int,
        shownEpisodes: Set<Int>
    ) -> [Int: TmdbEpisodeV2] {
        var out: [Int: TmdbEpisodeV2] = [:]
        for episode in season.episodes {
            guard shownEpisodes.contains(episode.episodeNumber),
                  episode.seasonNumber == nil
                    || episode.seasonNumber == requestedSeason,
                  out[episode.episodeNumber] == nil
            else { continue }
            out[episode.episodeNumber] = episode
        }
        return out
    }

    /// "S01 E04 · The Reckoning". TMDB's name wins over
    /// panel decoration - except TMDB's own placeholder
    /// ("Episode 4"), which says nothing the label does
    /// not, so a real panel title beats it and a bare
    /// label stands alone rather than saying the number
    /// twice.
    static func title(
        label: String, panelTitle: String, episode: Int,
        detail: TmdbEpisodeV2?
    ) -> String {
        let tmdbName = (detail?.name ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = !tmdbName.isEmpty && !isGenericName(tmdbName, episode: episode)
            ? tmdbName : panelTitle
        return name.isEmpty ? label : "\(label) · \(name)"
    }

    static func isGenericName(_ name: String, episode: Int) -> Bool {
        let lower = name.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard lower.hasPrefix("episode ") else { return false }
        return Int(lower.dropFirst("episode ".count)) == episode
    }

    /// "Mar 5, 2021 · 42 min · ★ 8.1", from whatever
    /// TMDB actually sent; nil when it sent none of it,
    /// so the row grows no empty line.
    static func metaLine(_ detail: TmdbEpisodeV2) -> String? {
        var parts: [String] = []
        if let date = airDateLabel(detail.airDate) { parts.append(date) }
        if let runtime = detail.runtime, runtime > 0 {
            parts.append(runtimeLabel(runtime))
        }
        if let vote = detail.voteAverage, vote > 0 {
            parts.append("★ \(String(format: "%.1f", vote))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func runtimeLabel(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0
            ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }

    /// "2021-03-05" as "Mar 5, 2021", by hand: a
    /// DateFormatter per row is the Guide's old lesson,
    /// and an air date has no timezone to get wrong.
    /// Anything malformed is nil, never a guessed date.
    static func airDateLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day), year > 0
        else { return nil }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                      "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return "\(months[month - 1]) \(day), \(year)"
    }

    static func overview(_ detail: TmdbEpisodeV2?) -> String? {
        let text = (detail?.overview ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// One episode's heading on both platforms: the still
/// when TMDB has one (the bounded poster cache, w300),
/// the title, the meta line, and the overview under it.
/// Deliberately NOT a control: Play, Resume and Sources
/// below it are the focus stops they already were, so
/// details add no stops to the TV remote's walk and no
/// maze to scroll. With no detail it is the one text line
/// the detail always showed.
struct EpisodeHeadingV2: View {
    let label: String
    let panelTitle: String
    let episode: Int
    let detail: TmdbEpisodeV2?
    /// The episode's own screen shows the whole overview.
    var fullOverview = false

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack(alignment: .top, spacing: spacing) {
                if let detail, !detail.stillURL.isEmpty {
                    CachedPosterImage(
                        urlString: detail.stillURL,
                        width: stillWidth, height: stillWidth * 9 / 16,
                        cornerRadius: 8,
                        placeholderSystemImage: "tv")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(EpisodeDetailsLogicV2.title(
                        label: label, panelTitle: panelTitle,
                        episode: episode, detail: detail))
                        .font(titleFont)
                    if let detail,
                       let meta = EpisodeDetailsLogicV2.metaLine(detail) {
                        Text(meta)
                            .font(metaFont)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let overview = EpisodeDetailsLogicV2.overview(detail) {
                Text(overview)
                    .font(overviewFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(fullOverview ? nil : overviewLineLimit)
            }
        }
    }

    #if os(tvOS)
    private var spacing: CGFloat { 18 }
    private var stillWidth: CGFloat { 260 }
    private var titleFont: Font { .title3.bold() }
    private var metaFont: Font { .callout }
    private var overviewFont: Font { .callout }
    /// Four lines from the couch: the full overview is
    /// on the episode's own screen (Sources), and a
    /// season of unbounded paragraphs is a scroll
    /// nobody finishes.
    private var overviewLineLimit: Int? { 4 }
    #else
    private var spacing: CGFloat { 10 }
    private var stillWidth: CGFloat { 124 }
    private var titleFont: Font { .subheadline.weight(.semibold) }
    private var metaFont: Font { .caption }
    private var overviewFont: Font { .subheadline }
    private var overviewLineLimit: Int? { nil }
    #endif
}
