// RatingCeilingV2.swift
//
// PRD #6 slices 4-5, the pure rules: US certification
// scales, age presets as UI sugar (never stored), the
// one-state-per-title hide/approve rule, imported-group
// enablement, and the bounded history fence. The kid
// visibility sentence, once: visible = (rated at or
// below the ceiling AND not hidden) OR approved; adult
// categories out regardless (the catalog filter's
// clause); unrated out unless approved; live channels
// approval-only. Kid screens read the stamp on the film
// row only - no per-row network, ever.

import Foundation
import SwiftData

nonisolated enum RatingCeilingV2 {
    static let movieScale = ["G", "PG", "PG-13", "R", "NC-17"]
    static let tvScale = ["TV-Y", "TV-Y7", "TV-G", "TV-PG", "TV-14", "TV-MA"]

    static func normalized(_ cert: String) -> String {
        cert.trimmingCharacters(in: .whitespaces).uppercased()
    }
    /// Only a certification on the scale counts. "NR",
    /// "Unrated", foreign or empty is unrated, and
    /// unrated is out unless a parent approved it.
    static func rank(kind: String, certification: String) -> Int? {
        (kind == "tv" ? tvScale : movieScale)
            .firstIndex(of: normalized(certification))
    }
    static func admits(
        kind: String, certification: String,
        movieCeiling: String, tvCeiling: String
    ) -> Bool {
        let ceiling = kind == "tv" ? tvCeiling : movieCeiling
        guard !ceiling.isEmpty,
              let mine = rank(kind: kind, certification: certification),
              let cap = rank(kind: kind, certification: ceiling)
        else { return false }
        return mine <= cap
    }
    /// Age presets fill the two ceilings; nothing about
    /// the preset itself is stored (PRD #6, question 8).
    static let presets: [(name: String, movie: String, tv: String)] = [
        ("6 and under", "G", "TV-Y7"),
        ("7 to 9", "PG", "TV-G"),
        ("10 to 12", "PG", "TV-PG"),
        ("13 and up", "PG-13", "TV-14"),
    ]
}

/// One state per title per kid - approved, hidden, or
/// neither; the latest explicit action wins.
nonisolated enum KidsTitleStateV2 {
    static func hiding(
        _ key: String, approved: [String], hidden: [String]
    ) -> (approved: [String], hidden: [String]) {
        (approved.filter { $0 != key },
         hidden.contains(key) ? hidden : hidden + [key])
    }
    static func approving(
        _ key: String, approved: [String], hidden: [String]
    ) -> (approved: [String], hidden: [String]) {
        (approved.contains(key) ? approved : approved + [key],
         hidden.filter { $0 != key })
    }
    static func unhiding(_ key: String, hidden: [String]) -> [String] {
        hidden.filter { $0 != key }
    }
}

/// Imported YouTube/Vimeo, per group (PRD #6 section 4):
/// a group is what was imported together - one playlist,
/// or one single video. Explicit switch wins; a new
/// group is its importer's alone; a legacy group (no
/// importer recorded) stays on for standard profiles and
/// off for kids, exactly as it behaved before.
nonisolated enum ImportedEnablementV2 {
    static func groupKey(playlistKey: String, videoKey: String) -> String {
        playlistKey.isEmpty ? videoKey : playlistKey
    }
    static func isEnabled(
        explicit: Bool?, importedByProfileId: String,
        profileId: String?, isKids: Bool
    ) -> Bool {
        if let explicit { return explicit }
        guard let profileId else { return !isKids }
        if importedByProfileId.isEmpty { return !isKids }
        return importedByProfileId == profileId
    }
}

/// Continue Watching / recents inside the same fence,
/// with the row's real rating: ONE bounded indexed fetch
/// for the history keys (user-scale), never a catalog
/// walk, never network. Titles no longer in the library
/// fall back to approved-only, which is the safe side.
@MainActor
enum KidsHistoryFenceV2 {
    static func allowedKeys(
        _ keys: [String], restriction: KidsRestrictionV2,
        context: ModelContext
    ) -> Set<String> {
        guard restriction.isKids else { return Set(keys) }
        let wanted = Set(keys)
        guard !wanted.isEmpty else { return [] }
        var descriptor = FetchDescriptor<FilmV2>(
            predicate: #Predicate { wanted.contains($0.key) })
        descriptor.propertiesToFetch = [
            \.key, \.showKey, \.kind, \.group, \.usCertification,
        ]
        let rows = (try? context.fetch(descriptor)) ?? []
        var allowed: Set<String> = []
        var seen: Set<String> = []
        for row in rows {
            seen.insert(row.key)
            if AdultCategoryV2.isAdult(row.group) { continue }
            if restriction.allowsFilm(
                row.key, showKey: row.showKey, kind: row.kind,
                certification: row.usCertification) {
                allowed.insert(row.key)
            }
        }
        for key in wanted where !seen.contains(key) {
            if restriction.allowsFilm(key) { allowed.insert(key) }
        }
        return allowed
    }

    /// Imported keys switched on for one profile.
    static func importedAllowedKeys(
        profile: ViewingProfileV2?, isKids: Bool, context: ModelContext
    ) -> Set<String> {
        let rows = (try? context.fetch(FetchDescriptor<ImportedVideoV2>())) ?? []
        return Set(rows.filter {
            ImportedEnablementV2.isEnabled(
                explicit: profile?.settings.importedGroupEnabled[
                    ImportedEnablementV2.groupKey(
                        playlistKey: $0.playlistKey, videoKey: $0.key)],
                importedByProfileId: $0.importedByProfileId,
                profileId: profile?.id, isKids: isKids)
        }.map(\.key))
    }
}
