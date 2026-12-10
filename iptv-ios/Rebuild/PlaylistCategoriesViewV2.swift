// PlaylistCategoriesViewV2.swift
//
// Settings -> a playlist -> Categories (Eric, Dec 10,
// 2026): every live and On Demand category the
// playlist holds, with counts, each show/hide for the
// active profile, searchable because a panel carries
// hundreds, Show all / Hide all over what is listed.
// One view for iPhone/iPad and TV: a List of toggles
// is focus-friendly on the couch and lazy on both, so
// hundreds of rows cost what is on screen.
//
// Counts load in PlaylistCategoryServiceV2's actor
// with an honest counting state - a million-title VOD
// side takes a while the first time, then caches by
// load stamp. Every flip saves immediately into the
// profile (the toggles lesson: a setting that only
// saves on a switch away is a setting that resets),
// and posts the profiles-changed note so sync pushes
// it. Semantics live in PlaylistCategoriesV2.

import SwiftData
import SwiftUI

struct PlaylistCategoriesViewV2: View {
    @Environment(\.modelContext) private var modelContext
    let playlist: PlaylistV2
    let profile: ViewingProfileV2?

    @State private var categories: [PlaylistCategoryV2]?
    @State private var stored: [String: [String]] = [:]
    @State private var searchText = ""

    private var listed: [PlaylistCategoryV2] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let all = categories ?? []
        return query.isEmpty ? all : all.filter { $0.name.lowercased().contains(query) }
    }

    var body: some View {
        List {
            if profile == nil {
                Text("Categories are per profile, and no profile exists yet.")
            } else if let categories {
                if categories.isEmpty {
                    Text("Nothing stored for this playlist yet — load it first, then its categories will list here.")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        HStack {
                            Button("Show all") { setAll(hidden: false) }
                            Spacer()
                            Button("Hide all") { setAll(hidden: true) }
                        }
                        Text("For \(profile?.name ?? "this profile"). Hidden categories leave the Guide, On Demand and search; favourite channels still show. Show all and Hide all apply to what the search lists.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach([PlaylistCategoryKindV2.live, .vod], id: \.self) { kind in
                        let rows = listed.filter { $0.kind == kind }
                        if !rows.isEmpty {
                            Section(kind.label) {
                                ForEach(rows) { category in
                                    Toggle(isOn: binding(for: category)) {
                                        HStack {
                                            Text(category.name)
                                            Spacer()
                                            Text(category.count.formatted())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if listed.isEmpty {
                        Text("No categories match your search.")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Counting categories… a large On Demand catalog takes a while the first time.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Categories")
        .searchable(text: $searchText, prompt: "Search categories")
        .task {
            stored = profile?.settings.hiddenCategories ?? [:]
            let service = PlaylistCategoryServiceV2(container: modelContext.container)
            categories = await service.categories(
                slug: playlist.slug,
                includeLive: playlist.kind.isLive,
                includeVod: playlist.kind.isVod,
                stamp: playlist.lastFetchedAt?.timeIntervalSince1970 ?? 0)
        }
    }

    private func binding(for category: PlaylistCategoryV2) -> Binding<Bool> {
        Binding(
            get: {
                !HiddenCategoriesV2.isHidden(
                    stored, slug: playlist.slug,
                    kind: category.kind, name: category.name)
            },
            set: { shown in
                stored = HiddenCategoriesV2.setting(
                    stored, slug: playlist.slug, kind: category.kind,
                    name: category.name, hidden: !shown)
                save()
            })
    }

    private func setAll(hidden: Bool) {
        stored = HiddenCategoriesV2.settingAll(
            stored, slug: playlist.slug, categories: listed, hidden: hidden)
        save()
    }

    private func save() {
        guard let profile else { return }
        var settings = profile.settings
        settings.hiddenCategories = stored
        profile.settings = settings
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }
}
