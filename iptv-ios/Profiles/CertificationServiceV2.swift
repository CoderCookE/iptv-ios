// CertificationServiceV2.swift
//
// PRD #6 slice 4: rating stamps, honestly bounded.
// Coverage is a paged actor walk over catalog cards in
// one kid's sources (counts only, one page held).
// The fetch pass is parent-started from the ceiling
// screen, at most `batchLimit` titles a run, a pause
// between titles (half speed), resumable by the
// certificationChecked stamp, and it lives only while
// that Settings screen's task does - so it never runs
// during playback and never storms the A8. TMDB work
// is the existing cache-first details call; no key
// means no ratings, said plainly by the screen.

import Foundation
import SwiftData

nonisolated struct CertificationCoverageV2: Equatable, Sendable {
    var rated: Int = 0
    var total: Int = 0
    var line: String {
        "\(rated) of \(total) titles in these sources have a rating."
    }
}

actor CertificationServiceV2 {
    nonisolated static let batchLimit = 120
    private let container: ModelContainer
    private let tmdb: TmdbServiceV2
    init(container: ModelContainer) {
        self.container = container
        self.tmdb = TmdbServiceV2(container: container)
    }
    func hasKey() async -> Bool { await tmdb.hasKey }

    private struct Card: Sendable {
        var key: String; var title: String; var year: Int
        var kind: String; var showKey: String; var showTitle: String
        var cert: String; var checked: Bool; var group: String
    }

    private func page(
        _ context: ModelContext, offset: Int, limit: Int
    ) -> [Card] {
        var d = FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.isCatalogCard == true },
            sortBy: [SortDescriptor(\.title), SortDescriptor(\.key)])
        d.propertiesToFetch = [
            \.key, \.title, \.year, \.kind, \.showKey, \.showTitle,
            \.usCertification, \.certificationChecked, \.group,
        ]
        d.fetchLimit = limit; d.fetchOffset = offset
        return ((try? context.fetch(d)) ?? []).map {
            Card(key: $0.key, title: $0.title, year: $0.year,
                 kind: $0.kind, showKey: $0.showKey,
                 showTitle: $0.showTitle, cert: $0.usCertification,
                 checked: $0.certificationChecked, group: $0.group)
        }
    }

    private func inSources(
        _ cards: [Card], _ sourceIds: Set<String>,
        _ context: ModelContext
    ) -> Set<String> {
        let keys = Set(cards.map(\.key))
        guard !keys.isEmpty else { return [] }
        var d = FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { keys.contains($0.filmKey) })
        d.propertiesToFetch = [\.filmKey, \.sourceSlug]
        var out: Set<String> = []
        for row in (try? context.fetch(d)) ?? []
        where sourceIds.contains(row.sourceSlug) || row.sourceSlug.isEmpty {
            out.insert(row.filmKey)
        }
        return out
    }

    func coverage(sourceIds: Set<String>) async -> CertificationCoverageV2 {
        let context = ModelContext(container)
        var result = CertificationCoverageV2()
        var offset = 0
        while !Task.isCancelled {
            let cards = page(context, offset: offset, limit: 2000)
            if cards.isEmpty { break }
            let mine = inSources(cards, sourceIds, context)
            for card in cards where mine.contains(card.key)
                && !AdultCategoryV2.isAdult(card.group) {
                result.total += 1
                if RatingCeilingV2.rank(
                    kind: card.kind, certification: card.cert) != nil {
                    result.rated += 1
                }
            }
            offset += cards.count
            if cards.count < 2000 { break }
            await Task.yield()
        }
        return result
    }

    /// One bounded run. Returns titles newly rated.
    /// A show's rating stamps its episodes too (one
    /// indexed showKey fetch, capped), so the show
    /// governs in the episode list.
    func fetchRatings(sourceIds: Set<String>) async -> Int {
        guard await tmdb.hasKey else { return 0 }
        let context = ModelContext(container)
        var todo: [Card] = []
        var offset = 0
        while todo.count < Self.batchLimit, !Task.isCancelled {
            let cards = page(context, offset: offset, limit: 2000)
            if cards.isEmpty { break }
            let mine = inSources(cards, sourceIds, context)
            for card in cards where mine.contains(card.key)
                && !card.checked && card.cert.isEmpty
                && !AdultCategoryV2.isAdult(card.group) {
                todo.append(card)
                if todo.count >= Self.batchLimit { break }
            }
            offset += cards.count
            if cards.count < 2000 { break }
            await Task.yield()
        }
        var rated = 0
        for card in todo {
            if Task.isCancelled { break }
            let isTV = card.kind == "tv"
            let name = isTV && !card.showTitle.isEmpty
                ? card.showTitle : card.title
            let details = await tmdb.details(
                title: name, year: card.year,
                mediaKind: isTV ? "tv" : "movie")
            let cert = details?.usCertification ?? ""
            stamp(card, cert: cert, context: context)
            if !cert.isEmpty { rated += 1 }
            // Half speed on purpose: the details call is
            // cache-first and throttled there; this pause
            // keeps the store writes from bunching.
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        try? context.save()
        return rated
    }

    private func stamp(_ card: Card, cert: String, context: ModelContext) {
        let wanted = card.key
        if let row = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.key == wanted })))?.first {
            row.certificationChecked = true
            if !cert.isEmpty { row.usCertification = cert }
        }
        guard !cert.isEmpty, !card.showKey.isEmpty else { return }
        let show = card.showKey
        var d = FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.showKey == show })
        d.fetchLimit = 4000
        for row in (try? context.fetch(d)) ?? [] {
            row.usCertification = cert
            row.certificationChecked = true
        }
    }
}
