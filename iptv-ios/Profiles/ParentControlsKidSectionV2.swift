// ParentControlsKidSectionV2.swift
//
// PRD #6 parent UI, one shared section inside the kid's
// Approved content screen (already behind the parent
// door on both platforms): the optional exit PIN, rating
// ceilings with presets, coverage and the bounded fetch,
// the explicit source checklist, imported groups, and
// the hidden list. Buttons with checkmarks throughout,
// so every control is focusable and fires on TV.

import Foundation
import SwiftData
import SwiftUI

struct ParentControlsKidSectionV2: View {
    let profile: ViewingProfileV2
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PlaylistV2.createdAt) private var playlists: [PlaylistV2]
    @Query(sort: \OnDemandSourceV2.createdAt) private var archiveSources: [OnDemandSourceV2]
    @Query(sort: \ImportedVideoV2.importedAt) private var imported: [ImportedVideoV2]
    @State private var coverage: CertificationCoverageV2?
    @State private var coverageNote: String?
    @State private var fetching = false
    @State private var hiddenTitles: [String: String] = [:]

    private var settings: ProfileSettings { profile.settings }
    private var vodPlaylists: [PlaylistV2] { playlists.filter { $0.kind != .live } }
    private var kidSourceIds: Set<String> {
        var ids: Set<String> = []
        for p in vodPlaylists
        where ProfileStoreV2.isPlaylistEnabled(p, profile: profile) {
            ids.insert(p.slug)
        }
        for s in archiveSources
        where ProfileStoreV2.isSourceEnabled(s, profile: profile) {
            ids.insert(s.id)
        }
        return ids
    }

    var body: some View {
        Group {
            exitPinSection
            ceilingSection
            sourceSection
            importedSection
            hiddenSection
        }
        .task(id: settings.hiddenFilmKeys.joined(separator: ",")) {
            loadHiddenTitles()
        }
    }

    private func save(_ updated: ProfileSettings) {
        KidsApprovalV2.save(updated, for: profile, context: modelContext)
    }
    private func check(_ on: Bool) -> String {
        on ? "checkmark.circle.fill" : "circle"
    }

    private var exitPinSection: some View {
        Section("Switching profiles") {
            Button {
                var s = settings
                s.requirePinToSwitchProfiles.toggle()
                save(s)
            } label: {
                Label("Require parent PIN to switch profiles",
                      systemImage: check(settings.requirePinToSwitchProfiles))
            }
            Text("Off by default, at your discretion. With this off and no PIN on an adult profile, \(profile.name) can switch to that adult profile.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func ceilingRow(
        _ title: String, scale: [String], current: String,
        set: @escaping (String) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    Button { set("") } label: {
                        Label("Off", systemImage: check(current.isEmpty))
                    }
                    ForEach(scale, id: \.self) { cert in
                        Button { set(cert) } label: {
                            Label(cert, systemImage: check(current == cert))
                        }
                    }
                }
            }
        }
    }

    private var ceilingSection: some View {
        Section("Add by rating - Rating ceilings") {
            Text("Off means approval-only, as before. With a ceiling on, \(profile.name) also sees titles rated at or below it in the sources switched on below - unrated titles stay out unless you approve them, hidden titles stay out, adult categories never show, and live channels stay approval-only.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(RatingCeilingV2.presets.enumerated()), id: \.offset) { _, preset in
                        Button(preset.name) {
                            var s = settings
                            s.movieCeiling = preset.movie
                            s.tvCeiling = preset.tv
                            save(s)
                        }
                    }
                }
            }
            ceilingRow("Movies", scale: RatingCeilingV2.movieScale,
                       current: settings.movieCeiling) { cert in
                var s = settings; s.movieCeiling = cert; save(s)
            }
            ceilingRow("TV", scale: RatingCeilingV2.tvScale,
                       current: settings.tvCeiling) { cert in
                var s = settings; s.tvCeiling = cert; save(s)
            }
            if let coverage {
                Text(coverage.line + " Ceilings can only admit rated titles; a panel catalog is mostly unrated, and approval is the door for the rest.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let coverageNote {
                Text(coverageNote).font(.callout).foregroundStyle(.secondary)
            }
            Button(fetching ? "Fetching ratings..." : "Fetch ratings") {
                Task { await fetchRatings() }
            }
            .disabled(fetching)
            Button("Check rating coverage") {
                Task { await loadCoverage() }
            }
            .disabled(fetching)
            Text("Fetch ratings asks TMDB about up to \(CertificationServiceV2.batchLimit) unrated titles in \(profile.name)'s sources, slowly, only while this screen is open - never during playback. Run it again to continue.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func loadCoverage() async {
        let service = CertificationServiceV2(container: modelContext.container)
        if await service.hasKey() == false {
            coverageNote = "No TMDB key, so no ratings: ceilings admit nothing until a key is set in Settings. Approved titles still show."
            return
        }
        coverage = await service.coverage(sourceIds: kidSourceIds)
    }
    private func fetchRatings() async {
        fetching = true
        let service = CertificationServiceV2(container: modelContext.container)
        if await service.hasKey() == false {
            coverageNote = "No TMDB key, so no ratings: ceilings admit nothing until a key is set in Settings. Approved titles still show."
            fetching = false
            return
        }
        let rated = await service.fetchRatings(sourceIds: kidSourceIds)
        coverageNote = rated == 0
            ? "No new ratings this run - TMDB matched none of the next titles, or there was nothing left to ask about."
            : "\(rated) more titles rated. Run it again to continue."
        coverage = await service.coverage(sourceIds: kidSourceIds)
        fetching = false
    }

    private var sourceSection: some View {
        Section("Sources on for \(profile.name)") {
            Text("A ceiling only admits titles in sources switched on here. Nothing turns on silently - approving a title switches its source on, and this list is the explicit way.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(vodPlaylists) { playlist in
                let on = ProfileStoreV2.isPlaylistEnabled(playlist, profile: profile)
                Button {
                    var s = settings
                    s.sourceEnabled[playlist.slug] = !on
                    save(s)
                } label: {
                    Label(playlist.name, systemImage: check(on))
                }
            }
            ForEach(archiveSources) { source in
                let on = ProfileStoreV2.isSourceEnabled(source, profile: profile)
                Button {
                    var s = settings
                    s.sourceEnabled[source.id] = !on
                    save(s)
                } label: {
                    Label(source.name, systemImage: check(on))
                }
            }
        }
    }

    private var groups: [(key: String, title: String, count: Int, importer: String)] {
        var seen: [String: (String, Int, String)] = [:]
        var order: [String] = []
        for row in imported {
            let key = ImportedEnablementV2.groupKey(
                playlistKey: row.playlistKey, videoKey: row.key)
            if seen[key] == nil {
                seen[key] = (row.playlistTitle.isEmpty ? row.title : row.playlistTitle,
                             0, row.importedByProfileId)
                order.append(key)
            }
            if var entry = seen[key] { entry.1 += 1; seen[key] = entry }
        }
        return order.map { ($0, seen[$0]?.0 ?? $0, seen[$0]?.1 ?? 0, seen[$0]?.2 ?? "") }
    }

    @ViewBuilder private var importedSection: some View {
        if !imported.isEmpty {
            Section("Imported videos for \(profile.name)") {
                Text("Per imported playlist or single video, off for kids until you switch it on here. No per-video approval inside a group yet.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                    let on = ImportedEnablementV2.isEnabled(
                        explicit: settings.importedGroupEnabled[group.key],
                        importedByProfileId: group.importer,
                        profileId: profile.id, isKids: true)
                    Button {
                        var s = settings
                        s.importedGroupEnabled[group.key] = !on
                        if !on { s.showImportedVideos = true }
                        save(s)
                    } label: {
                        Label("\(group.title) (\(group.count))",
                              systemImage: check(on))
                    }
                }
            }
        }
    }

    private var hiddenSection: some View {
        Section("Hidden from \(profile.name)") {
            if settings.hiddenFilmKeys.isEmpty {
                Text("Nothing hidden. Hide beside Approve on a title keeps it out even when a ceiling would admit it.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(settings.hiddenFilmKeys, id: \.self) { key in
                Button {
                    var s = settings
                    s.hiddenFilmKeys = KidsTitleStateV2.unhiding(
                        key, hidden: s.hiddenFilmKeys)
                    save(s)
                } label: {
                    Label("Unhide \(hiddenTitles[key] ?? key)",
                          systemImage: "eye")
                }
            }
        }
    }

    private func loadHiddenTitles() {
        let wanted = Set(settings.hiddenFilmKeys)
        guard !wanted.isEmpty else { hiddenTitles = [:]; return }
        var d = FetchDescriptor<FilmV2>(
            predicate: #Predicate { wanted.contains($0.key) })
        d.propertiesToFetch = [\.key, \.title]
        d.fetchLimit = 500
        var titles: [String: String] = [:]
        for row in (try? modelContext.fetch(d)) ?? [] {
            titles[row.key] = row.title
        }
        hiddenTitles = titles
    }
}

/// "On for:" toggles for imported groups in Settings
/// (phone): a new import is its importer's alone until
/// someone is switched on here, kids included.
struct ImportedGroupsSectionV2: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]
    @Query(sort: \ImportedVideoV2.importedAt) private var imported: [ImportedVideoV2]

    var body: some View {
        if !imported.isEmpty {
            Section("Imported - on for") {
                Text("A new import shows only for whoever imported it. Switch a playlist or video on for someone else here; kids only ever get it this way or from their parent screen.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(groupKeys, id: \.self) { key in
                    if let first = imported.first(where: {
                        ImportedEnablementV2.groupKey(
                            playlistKey: $0.playlistKey, videoKey: $0.key) == key
                    }) {
                        Text(first.playlistTitle.isEmpty ? first.title : first.playlistTitle)
                            .font(.headline)
                        ForEach(profiles) { person in
                            let on = ImportedEnablementV2.isEnabled(
                                explicit: person.settings.importedGroupEnabled[key],
                                importedByProfileId: first.importedByProfileId,
                                profileId: person.id,
                                isKids: person.settings.kind == .kids)
                            Button {
                                var s = person.settings
                                s.importedGroupEnabled[key] = !on
                                KidsApprovalV2.save(s, for: person, context: modelContext)
                            } label: {
                                Label(person.name, systemImage: on
                                    ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                }
            }
        }
    }
    private var groupKeys: [String] {
        var seen: Set<String> = []
        var order: [String] = []
        for row in imported {
            let key = ImportedEnablementV2.groupKey(
                playlistKey: row.playlistKey, videoKey: row.key)
            if seen.insert(key).inserted { order.append(key) }
        }
        return order
    }
}
