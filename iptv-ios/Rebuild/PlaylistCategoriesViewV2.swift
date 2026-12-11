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
// Counts are stored bookkeeping (Dec 10, 2026, Eric:
// "why do the categories take so long"): this screen
// used to build a fresh service per open, so its
// in-memory cache never survived a reopen and every
// open re-scanned 1.17M rows behind one spinner. Now
// an open is a file read; the one backfill shows the
// live side first and names what it is counting, and
// Recount is the repair. Every flip saves immediately into the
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
    /// The backfill/recount in flight, and the title
    /// count it is walking (nil at rest).
    @State private var countingTitles: Int?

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
                if categories.isEmpty && countingTitles == nil {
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
                        if let countingTitles {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Counting On Demand categories over \(countingTitles.formatted()) titles — once, then this screen opens instantly. The live categories below already work.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Button("Recount categories") {
                                Task { await load(forceRecount: true) }
                            }
                            .font(.caption)
                        }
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
                    if listed.isEmpty && countingTitles == nil {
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
            await load(forceRecount: false)
        }
    }

    /// Bookkeeping first (instant), else the live side
    /// at once and the VOD count behind it, stored by
    /// the service before it returns.
    private func load(forceRecount: Bool) async {
        let service = PlaylistCategoryServiceV2(container: modelContext.container)
        let stamp = playlist.lastFetchedAt?.timeIntervalSince1970 ?? 0
        if !forceRecount, let bookkeeping = await service.storedCategories(
            slug: playlist.slug,
            includeLive: playlist.kind.isLive,
            includeVod: playlist.kind.isVod, stamp: stamp) {
            categories = bookkeeping
            return
        }
        if playlist.kind.isVod {
            countingTitles = await service.vodSourceCount(slug: playlist.slug)
        }
        if playlist.kind.isLive, categories == nil {
            categories = await service.countedSide(slug: playlist.slug, kind: .live)
        }
        categories = await service.categories(
            slug: playlist.slug,
            includeLive: playlist.kind.isLive,
            includeVod: playlist.kind.isVod,
            stamp: stamp, forceRecount: true)
        countingTitles = nil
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
        // A live category shown again owes its guide
        // (Dec 10, 2026): the last EPG load may have
        // skipped it because no profile could see it, so
        // its rows say Loading... and the Guide fetches,
        // instead of Unknown until the guide goes stale.
        let before = HiddenCategoriesV2.names(
            settings.hiddenCategories, kind: .live)[playlist.slug] ?? []
        let after = HiddenCategoriesV2.names(
            stored, kind: .live)[playlist.slug] ?? []
        if !before.subtracting(after).isEmpty {
            playlist.epgRefetchOwed = true
        }
        settings.hiddenCategories = stored
        profile.settings = settings
        try? modelContext.save()
        NotificationCenter.default.post(name: .iptvProfilesChanged, object: nil)
    }
}
