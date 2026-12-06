// GuideView.swift
//
// The Guide — the one place to watch, as in the web app.
// Checkpoint 3: tapping a channel opens its details, and Play opens
// the native player, which streams through the local proxy on the
// device (header-gated channels, origin fall-through, AirPlay).
// Checkpoint 6: each playlist's XMLTV guide is loaded into
// SwiftData, and a channel's programme slot shows the programme
// playing now — title, progress bar, minutes left — or the next
// programme, "Loading…" while its guide is still downloading, or
// "Unknown" when its playlist declares no guide. Nothing is faked:
// a channel with no programme data says so, and "Only guide data"
// hides exactly those channels.
// Checkpoint 8: the Guide's filtering is complete — country and
// category chips derived from the loaded channels (with counts,
// tap again to clear), search over channel names and programme
// titles, and the four toggles (Favorites only, Only guide data,
// Show adult channels, Hide channels with no playable source) all
// persisted and all applied together. The Guide opens with the
// default country/category from Settings; an empty result names
// every active filter and offers a one-tap "Show everything".
// Guide scroll fix: the grid is one vertical scroll view — each row
// is its channel cell plus its programme row — so the column and the
// programmes scroll together by construction. Time scrolls
// horizontally through one shared offset used by the ruler and
// every row, so they can never drift apart either.

import SwiftUI
import SwiftData

struct GuideView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \GuideChannel.name) private var channels: [GuideChannel]
    @Query(sort: \Favorite.createdAt) private var favorites: [Favorite]
    @Query(sort: \EpgProgramme.start) private var programmes: [EpgProgramme]

    @AppStorage(AppSettingsKey.favoritesOnly) private var favoritesOnly: Bool = false
    @AppStorage(AppSettingsKey.onlyGuideData) private var onlyGuideData: Bool = false
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    /// Defaults the Guide opens with, set in Settings (Checkpoint 8).
    /// "" means no default; "xx" means channels with no country.
    @AppStorage(AppSettingsKey.defaultGuideCountry) private var defaultGuideCountry: String = ""
    @AppStorage(AppSettingsKey.defaultGuideCategory) private var defaultGuideCategory: String = ""

    @State private var searchText: String = ""
    /// The active country/category filters. nil means all; "" as a
    /// country means channels with no country stored ("Unknown").
    /// Session state, seeded once from the Settings defaults — the
    /// user can change them freely from the Guide itself.
    @State private var selectedCountry: String?
    @State private var selectedCategory: String?
    @State private var didSeedDefaultFilters = false
    @State private var isLoading: Bool = false
    @State private var isEpgLoading: Bool = false
    @State private var loadError: String?
    @State private var selectedChannel: GuideChannel?
    /// Horizontal offset of the programme grid in points, shared by
    /// the time ruler and every programme row. Starts one hour in
    /// (one hourWidth), so now sits near the left edge, as the old
    /// hour-1 scroll target did.
    @State private var horizontalOffset: CGFloat = 120
    /// Live horizontal drag, added to horizontalOffset while a drag
    /// is in flight and folded in when it ends.
    @GestureState private var dragTranslation: CGFloat = 0
    /// Size of the Guide area, for the visible programme width.
    @State private var guideSize: CGSize = .zero
    /// Top row of the one vertical scroll view. The only scrollPosition
    /// left: a single scroller needs no sync, and setting it is how a
    /// filter change restarts the Guide at its first row (Checkpoint 8).
    @State private var topRowID: String?

    private let rowHeight: CGFloat = 56
    private let rulerHeight: CGFloat = 30
    private let channelColumnWidth: CGFloat = 132
    private let dividerWidth: CGFloat = 1
    private let hourWidth: CGFloat = 120
    private let hoursShown = 12

    private var livePlaylists: [UserPlaylist] {
        playlists.filter { $0.isEnabled && $0.kind == .live }
    }

    private var favoriteKeys: Set<String> {
        Set(favorites.map(\.key))
    }

    /// Channels in enabled live playlists, before any filter.
    private var liveChannels: [GuideChannel] {
        let slugs = Set(livePlaylists.map(\.slug))
        return channels.filter { slugs.contains($0.playlistSlug) }
    }

    /// The channels the filter chips draw from: enabled live
    /// playlists with the adult rule applied — an Adult chip is
    /// meaningless while adult channels are hidden. Chip counts are
    /// the loaded counts, like the web app's country/category lists.
    private var filterBaseChannels: [GuideChannel] {
        liveChannels.filter { adultVisible || !$0.categories.contains("Adult") }
    }

    /// Countries present in the loaded channels, with counts —
    /// derived, never hard-coded. "" is channels with no country.
    /// "Unknown" sorts last.
    private var availableCountries: [(code: String, count: Int)] {
        let counts = Dictionary(grouping: filterBaseChannels, by: \.country)
            .mapValues(\.count)
        return counts.keys.sorted { a, b in
            if a.isEmpty { return false }
            if b.isEmpty { return true }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }.map { (code: $0, count: counts[$0] ?? 0) }
    }

    /// Categories present in the loaded channels, with counts —
    /// derived from the channel groups, never hard-coded.
    private var availableCategories: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for channel in filterBaseChannels {
            for category in channel.categories { counts[category, default: 0] += 1 }
        }
        return counts.keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { (name: $0, count: counts[$0] ?? 0) }
    }

    private func countryLabel(for code: String) -> String {
        code.isEmpty ? "Unknown" : code.uppercased()
    }

    /// All filters apply together — country + category + search +
    /// every toggle — none overrides another. Search matches channel
    /// names and programme titles (where guide data exists), and
    /// collapses the Guide to the matching channels.
    private var visibleChannels: [GuideChannel] {
        liveChannels.filter { channel in
            if !adultVisible, channel.categories.contains("Adult") { return false }
            if favoritesOnly, !favoriteKeys.contains(channel.key) { return false }
            if onlyGuideData, !channel.hasGuideData { return false }
            if hideUnplayable, channel.origins.isEmpty { return false }
            if let country = selectedCountry, channel.country != country { return false }
            if let category = selectedCategory, !channel.categories.contains(category) { return false }
            let query = searchText.trimmingCharacters(in: .whitespaces)
            if !query.isEmpty {
                let nameMatch = channel.name.localizedCaseInsensitiveContains(query)
                let programmeMatch = programmes(for: channel).contains {
                    $0.title.localizedCaseInsensitiveContains(query)
                }
                if !nameMatch && !programmeMatch { return false }
            }
            return true
        }
    }

    /// Every filter currently narrowing the Guide, in plain words,
    /// for the empty state. The adult and no-playable-source toggles
    /// are only named when they actually hide loaded channels.
    private var activeFilterDescriptions: [String] {
        var parts: [String] = []
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { parts.append("search “\(query)”") }
        if let country = selectedCountry { parts.append("country \(countryLabel(for: country))") }
        if let category = selectedCategory { parts.append("category \(category)") }
        if favoritesOnly { parts.append("Favorites only") }
        if onlyGuideData { parts.append("Only guide data") }
        if !adultVisible, liveChannels.contains(where: { $0.categories.contains("Adult") }) {
            parts.append("adult channels hidden")
        }
        if hideUnplayable, liveChannels.contains(where: { $0.origins.isEmpty }) {
            parts.append("channels with no playable source hidden")
        }
        return parts
    }

    private var hasActiveFilters: Bool { !activeFilterDescriptions.isEmpty }

    /// One tap restores the whole Guide, like the web app's "Show
    /// everything": search, country and category cleared, the Guide
    /// toggles off, adult channels shown again. Hide-no-playable is
    /// the same shared setting as in Settings / On Demand, so it is
    /// turned off here too and can be re-enabled there.
    private func clearAllFilters() {
        searchText = ""
        selectedCountry = nil
        selectedCategory = nil
        favoritesOnly = false
        onlyGuideData = false
        adultVisible = true
        hideUnplayable = false
    }

    /// Seed the session filters from the Settings defaults, once.
    /// A default naming a country/category that hasn't loaded yet is
    /// retried when channels arrive; once applied (or when there is
    /// no default) the user's own picks are never overridden.
    private func seedDefaultFilters() {
        if !defaultGuideCountry.isEmpty {
            if defaultGuideCountry == "xx" {
                if selectedCountry == nil { selectedCountry = "" }
            } else if availableCountries.contains(where: { $0.code == defaultGuideCountry }) {
                if selectedCountry == nil { selectedCountry = defaultGuideCountry }
            } else {
                return // Not loaded yet — try again when channels change.
            }
        }
        if !defaultGuideCategory.isEmpty {
            if availableCategories.contains(where: { $0.name == defaultGuideCategory }) {
                if selectedCategory == nil { selectedCategory = defaultGuideCategory }
            } else {
                return // Not loaded yet — try again when channels change.
            }
        }
        didSeedDefaultFilters = true
    }

    /// A change to any filter restarts the Guide at its first row,
    /// like the web app resetting its page on a filter change.
    private var filterSignature: String {
        "\(selectedCountry ?? "-")|\(selectedCategory ?? "-")|\(searchText)"
            + "|\(favoritesOnly)|\(onlyGuideData)|\(adultVisible)|\(hideUnplayable)"
    }

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 60)) { timeline in
            let now = timeline.date
            NavigationStack {
                VStack(spacing: 0) {
                    if livePlaylists.isEmpty {
                        ContentUnavailableView {
                            Label("No playlists yet", systemImage: "tv")
                        } description: {
                            Text("This app ships with no channels. Add a playlist in Settings to see its channels here.")
                        } actions: {
                            Text("Open the Settings tab to add one.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if isLoading, visibleChannels.isEmpty, loadError == nil {
                        ProgressView("Loading channels…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if visibleChannels.isEmpty {
                        ContentUnavailableView {
                            Label(emptyTitle, systemImage: "tv.slash")
                        } description: {
                            Text(emptyReason)
                        } actions: {
                            if hasActiveFilters, loadError == nil {
                                Button("Show everything") { clearAllFilters() }
                            }
                            if loadError != nil {
                                Button("Try again") { Task { await refreshAll() } }
                            }
                        }
                    } else {
                        filterBar
                        guideGrid(now: now)
                    }
                }
                .onGeometryChange(for: CGSize.self, of: \.size) { newSize in
                    guideSize = newSize
                }
                .navigationTitle("Guide")
                .searchable(text: $searchText, prompt: "Search channels and programmes")
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Menu {
                            Toggle("Favorites only", isOn: $favoritesOnly)
                            Toggle("Only guide data", isOn: $onlyGuideData)
                            Toggle("Show adult channels", isOn: $adultVisible)
                            Toggle("Hide channels with no playable source", isOn: $hideUnplayable)
                        } label: {
                            Label("Guide options", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Now") { scrollToNow() }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            Task { await refreshAll() }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .disabled(isLoading)
                    }
                }
                .task {
                    seedDefaultFilters()
                    await loadMissingChannels()
                    await loadMissingEpg()
                }
                .onChange(of: channels.count) { _, _ in
                    if !didSeedDefaultFilters { seedDefaultFilters() }
                }
                .onChange(of: filterSignature) { _, _ in
                    topRowID = visibleChannels.first?.key
                    horizontalOffset = hourWidth
                }
                .onChange(of: livePlaylists.map(\.slug)) { _, _ in
                    Task {
                        await loadMissingChannels()
                        await loadMissingEpg()
                    }
                }
                .sheet(item: $selectedChannel) { channel in
                    ChannelDetailView(
                        channel: channel,
                        isFavorite: favoriteKeys.contains(channel.key),
                        nowPlaying: currentProgramme(for: channel, now: Date())
                    ) {
                        toggleFavorite(channel)
                    }
                }
            }
        }
    }

    private var emptyTitle: String {
        if loadError != nil { return "Couldn't load channels" }
        if hasActiveFilters { return "No channels match" }
        return "No channels to show"
    }

    private var emptyReason: String {
        if let loadError {
            return loadError
        }
        if hasActiveFilters {
            let loaded = liveChannels.count
            return "No channels match the current filters: \(activeFilterDescriptions.joined(separator: ", ")). \(loaded) channel\(loaded == 1 ? "" : "s") loaded."
        }
        return "This playlist loaded but has no channels stored yet. Pull to refresh to try again."
    }

    // MARK: - Filter bar

    /// Country and category chips, derived from the loaded channels
    /// (never hard-coded), with loaded counts — like the web app's
    /// filter panel. Tapping a selected chip clears it; "Show
    /// everything" clears every filter at once.
    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !availableCountries.isEmpty {
                chipRow(title: "Country") {
                    ForEach(availableCountries, id: \.code) { country in
                        FilterChip(
                            label: "\(countryLabel(for: country.code)) · \(country.count)",
                            isSelected: selectedCountry == country.code
                        ) {
                            selectedCountry = selectedCountry == country.code ? nil : country.code
                        }
                    }
                }
            }
            if !availableCategories.isEmpty {
                chipRow(title: "Category") {
                    ForEach(availableCategories, id: \.name) { category in
                        FilterChip(
                            label: "\(category.name) · \(category.count)",
                            isSelected: selectedCategory == category.name
                        ) {
                            selectedCategory = selectedCategory == category.name ? nil : category.name
                        }
                    }
                }
            }
            if hasActiveFilters {
                Button("Show everything") { clearAllFilters() }
                    .font(.subheadline)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func chipRow<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { content() }
            }
        }
    }

    // MARK: - The grid

    /// Window start: the start of the previous hour, so now sits one
    /// hour into the ruler and the Now button has somewhere to go.
    private func windowStart(now: Date) -> Date {
        let hourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        return Calendar.current.date(byAdding: .hour, value: -1, to: hourStart) ?? hourStart
    }

    private func hourLabel(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "h a"
        return formatter.string(from: date)
    }

    /// Total width of the programme area (12 hours).
    private var totalGridWidth: CGFloat { CGFloat(hoursShown) * hourWidth }

    /// Width of the programme area actually visible on screen.
    private var programmeVisibleWidth: CGFloat {
        let width = guideSize.width > 0 ? guideSize.width : UIScreen.main.bounds.width
        return max(0, width - channelColumnWidth - dividerWidth)
    }

    private var maxHorizontalOffset: CGFloat {
        max(0, totalGridWidth - programmeVisibleWidth)
    }

    /// The grid's horizontal position: the settled offset plus any
    /// in-flight drag, clamped to the programme area.
    private var effectiveHorizontalOffset: CGFloat {
        min(max(horizontalOffset + dragTranslation, 0), maxHorizontalOffset)
    }

    private func clampHorizontalOffset(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), maxHorizontalOffset)
    }

    /// The whole grid is ONE vertical scroll view: each row is a
    /// channel cell plus its programme row, so the column and the
    /// programmes scroll together by construction — there is nothing
    /// to keep in step. (The old layout had two vertical scroll
    /// views sharing one scrollPosition id; an id can only say which
    /// row is on top, never a fractional offset, and scrollPosition
    /// only moves a view the minimum to make the id visible — so the
    /// column stayed put while the grid scrolled.)
    ///
    /// Time scrolls horizontally through one shared offset: the
    /// pinned ruler and every programme row are shifted by the same
    /// value, so they can never drift apart either.
    private func guideGrid(now: Date) -> some View {
        let start = windowStart(now: now)
        let nowX = CGFloat(now.timeIntervalSince(start)) / 3600 * hourWidth
        let offset = effectiveHorizontalOffset
        let rowWidth = channelColumnWidth + dividerWidth + programmeVisibleWidth
        let nowLineVisible = nowX - offset >= 0 && nowX - offset <= programmeVisibleWidth
        return ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(visibleChannels) { channel in
                        HStack(spacing: 0) {
                            channelCell(channel)
                                .frame(width: channelColumnWidth)
                                .clipped()
                            // Programme viewport: the programme row is
                            // totalGridWidth wide and shifted left by the
                            // time offset, but it is drawn INSIDE this
                            // clipped viewport, whose left edge is the
                            // right edge of the channel column. Before,
                            // the offset was applied to the programme
                            // row itself in the row HStack, so it started
                            // at x = channelColumnWidth - offset and
                            // drew over the channel column (programme
                            // titles and progress bars on top of the
                            // channel logos/names). The viewport clips
                            // the scrolled-off hours instead.
                            ZStack(alignment: .topLeading) {
                                programmeRow(channel, width: totalGridWidth, now: now)
                                    .offset(x: -offset)
                            }
                            .frame(width: programmeVisibleWidth, alignment: .topLeading)
                            .clipped()
                        }
                        .frame(width: rowWidth, alignment: .leading)
                        .clipped()
                    }
                } header: {
                    rulerHeader(start: start, offset: offset, width: rowWidth)
                }
            }
            .overlay(alignment: .topLeading) {
                // Now-line and column divider, drawn over the rows so
                // they travel with the one vertical scroll.
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: dividerWidth)
                        .frame(maxHeight: .infinity)
                        .offset(x: channelColumnWidth)
                    Rectangle()
                        .fill(Color.red)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .offset(x: channelColumnWidth + dividerWidth + nowX - offset, y: rulerHeight)
                        .opacity(nowLineVisible ? 1 : 0)
                }
                .frame(width: rowWidth)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            }
        }
        .scrollPosition(id: $topRowID)
        .refreshable { await refreshAll() }
        .simultaneousGesture(horizontalDragGesture())
    }

    /// The time ruler, pinned to the top while the grid scrolls
    /// vertically, and shifted by the same horizontal offset as the
    /// programme rows.
    private func rulerHeader(start: Date, offset: CGFloat, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: channelColumnWidth + dividerWidth)
            // Same clipped programme viewport as the rows: the hour
            // labels are shifted left by the time offset INSIDE this
            // viewport, so the first hour is hidden behind the channel
            // column instead of drawing over it (the old layout
            // offset the whole hour strip, so "2 PM" started at the
            // left edge of the screen).
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(0..<hoursShown, id: \.self) { hour in
                        let hourDate = Calendar.current.date(
                            byAdding: .hour, value: hour, to: start) ?? start
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hourLabel(for: hourDate))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Rectangle()
                                .fill(Color.secondary.opacity(0.4))
                                .frame(height: 1)
                        }
                        .frame(width: hourWidth, height: rulerHeight, alignment: .bottomLeading)
                    }
                }
                .frame(width: totalGridWidth, alignment: .leading)
                .offset(x: -offset)
            }
            .frame(width: programmeVisibleWidth, height: rulerHeight, alignment: .topLeading)
            .clipped()
        }
        .frame(width: width, height: rulerHeight, alignment: .leading)
        .clipped()
        .background(.background)
    }

    /// Horizontal time scroll: a drag on the grid moves the ruler and
    /// every programme row together. Only the horizontal component
    /// is taken here — the vertical component belongs to the
    /// ScrollView, which scrolls at the same time.
    private func horizontalDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragTranslation) { value, state, _ in
                state = value.translation.width
            }
            .onEnded { value in
                // Inertia: project from the release velocity, then settle.
                let projected = horizontalOffset + value.translation.width + value.velocity.width * 0.15
                withAnimation(.easeOut(duration: 0.3)) {
                    horizontalOffset = clampHorizontalOffset(projected)
                }
            }
    }

    /// Jump so now sits one hour in from the left edge, as the old
    /// hour-1 scroll target did.
    private func scrollToNow() {
        let now = Date()
        let nowX = CGFloat(now.timeIntervalSince(windowStart(now: now))) / 3600 * hourWidth
        withAnimation(.easeOut(duration: 0.3)) {
            horizontalOffset = clampHorizontalOffset(nowX - hourWidth)
        }
    }

    private func channelCell(_ channel: GuideChannel) -> some View {
        VStack(spacing: 0) {
            Button { selectedChannel = channel } label: {
                HStack(spacing: 8) {
                    AsyncImage(url: URL(string: channel.logoURL)) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        Image(systemName: "tv")
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.name)
                            .font(.subheadline)
                            .lineLimit(2)
                        Text(channel.categories.first ?? "Uncategorised")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: rowHeight, alignment: .leading)
            }
            .buttonStyle(.plain)
            Divider()
        }
    }

    private func programmeRow(_ channel: GuideChannel, width: CGFloat, now: Date) -> some View {
        VStack(spacing: 0) {
            Button { selectedChannel = channel } label: {
                programmeCell(channel, width: width, now: now)
            }
            .buttonStyle(.plain)
            Divider()
        }
    }

    /// The programme slot for one channel: the programme playing now
    /// with its progress bar and minutes left, the next programme
    /// when nothing is on yet, "Loading…" while its playlist's guide
    /// is still downloading, or "Unknown" when its playlist declares
    /// no guide at all.
    private func programmeCell(_ channel: GuideChannel, width: CGFloat, now: Date) -> some View {
        Group {
            if let current = currentProgramme(for: channel, now: now) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(current.title)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(current.minutesLeft(from: now)) min left")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: current.progress(at: now))
                        .progressViewStyle(.linear)
                }
                .padding(.horizontal, 8)
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.accentColor.opacity(0.08))
            } else if let next = nextProgramme(for: channel, now: now) {
                HStack(spacing: 0) {
                    Text("Next: \(next.title) · \(hourLabel(for: next.start))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.leading, 8)
                    Spacer(minLength: 0)
                }
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.secondary.opacity(0.06))
            } else if isEpgLoading(for: channel) {
                HStack(spacing: 0) {
                    Text("Loading…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                    Spacer(minLength: 0)
                }
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.secondary.opacity(0.06))
            } else {
                HStack(spacing: 0) {
                    Text("Unknown")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                    Spacer(minLength: 0)
                }
                .frame(width: width, height: rowHeight, alignment: .leading)
                .background(Color.secondary.opacity(0.06))
            }
        }
    }

    // MARK: - Programme lookup

    /// Stored programmes grouped by normalised channel id, so a
    /// guide's "ABC.us@SD" finds a channel whose tvg-id is "ABC.us".
    private var programmesByChannel: [String: [EpgProgramme]] {
        Dictionary(grouping: programmes, by: \.channelId)
    }

    private func programmes(for channel: GuideChannel) -> [EpgProgramme] {
        programmesByChannel[EpgParser.normalizeChannelId(channel.tvgId)] ?? []
    }

    private func currentProgramme(for channel: GuideChannel, now: Date) -> EpgProgramme? {
        programmes(for: channel).first { $0.start <= now && now < $0.end }
    }

    private func nextProgramme(for channel: GuideChannel, now: Date) -> EpgProgramme? {
        programmes(for: channel)
            .filter { $0.start > now }
            .min(by: { $0.start < $1.start })
    }

    /// True when this channel's playlist declares a guide that has
    /// never loaded and is not known to have failed — i.e. its
    /// programmes are genuinely still on their way, not absent.
    private func isEpgLoading(for channel: GuideChannel) -> Bool {
        guard isEpgLoading,
              let playlist = livePlaylists.first(where: { $0.slug == channel.playlistSlug }),
              !playlist.epgURL.isEmpty,
              playlist.epgLastFetchedAt == nil,
              playlist.epgLastFetchError == nil
        else { return false }
        return true
    }

    // MARK: - Loading

    /// Fetch any enabled live playlist that has no stored channels yet.
    private func loadMissingChannels() async {
        let missing = livePlaylists.filter { playlist in
            !channels.contains { $0.playlistSlug == playlist.slug }
                && playlist.lastFetchedAt == nil
        }
        guard !missing.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        for playlist in missing {
            do {
                _ = try await PlaylistLoader.refresh(playlist, context: modelContext)
            } catch {
                playlist.lastFetchError = error.localizedDescription
                loadError = error.localizedDescription
                try? modelContext.save()
            }
        }
    }

    private func refreshAll() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        await PlaylistLoader.refreshAll(livePlaylists, context: modelContext)
        if let failed = livePlaylists.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        }
        // Pull-to-refresh also forces a fresh guide download.
        isEpgLoading = true
        defer { isEpgLoading = false }
        await EpgLoader.refreshAll(livePlaylists, context: modelContext, force: true)
    }

    /// Fetch the guides of playlists that have never loaded one.
    /// Throttled inside EpgLoader, so opening the Guide does not
    /// re-download a guide on every launch.
    private func loadMissingEpg() async {
        isEpgLoading = true
        defer { isEpgLoading = false }
        await EpgLoader.refreshMissing(livePlaylists, context: modelContext)
    }

    // MARK: - Favorites

    private func toggleFavorite(_ channel: GuideChannel) {
        if let existing = favorites.first(where: { $0.key == channel.key }) {
            modelContext.delete(existing)
        } else {
            modelContext.insert(Favorite(
                key: channel.key,
                name: channel.name,
                tvgId: channel.tvgId,
                streamURL: channel.streamURL
            ))
        }
        try? modelContext.save()
    }
}

/// One filter chip: accent-filled while its filter is on, plain
/// otherwise. Tapping a selected chip clears that filter.
private struct FilterChip: View {
    let label: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Channel details, with a Play button that opens the native player
/// (Checkpoint 3). The stream plays through the local proxy on the
/// device, with the headers the channel's playlist declared.
struct ChannelDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let channel: GuideChannel
    let isFavorite: Bool
    let nowPlaying: EpgProgramme?
    let onToggleFavorite: () -> Void

    @State private var showPlayer = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        AsyncImage(url: URL(string: channel.logoURL)) { image in
                            image.resizable().scaledToFit()
                        } placeholder: {
                            Image(systemName: "tv").font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(channel.name).font(.headline)
                            Text(channel.categories.joined(separator: " · "))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if !channel.country.isEmpty {
                                Text(channel.country.uppercased())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button {
                        showPlayer = true
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(channel.origins.isEmpty)
                    if channel.origins.count > 1 {
                        Text("\(channel.origins.count) sources — the player tries them in order if one fails.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if channel.origins.isEmpty {
                        Text("This channel has no stream address saved.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Stream") {
                    Text(channel.streamURL)
                        .font(.caption)
                        .textSelection(.enabled)
                    if !channel.referer.isEmpty {
                        LabeledContent("Referer", value: channel.referer)
                    }
                    if !channel.userAgent.isEmpty {
                        LabeledContent("User-Agent", value: channel.userAgent)
                    }
                }
                Section {
                    Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                        onToggleFavorite()
                    }
                }
                if let nowPlaying {
                    Section("Now playing") {
                        Text(nowPlaying.title)
                            .font(.subheadline)
                        if !nowPlaying.desc.isEmpty {
                            Text(nowPlaying.desc)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text("\(nowPlaying.minutesLeft()) min left")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $showPlayer) {
                PlayerView(channel: channel)
            }
        }
    }
}

#Preview {
    GuideView()
        .modelContainer(for: [UserPlaylist.self, Favorite.self, RecentlyWatched.self, VodResume.self, GuideChannel.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self], inMemory: true)
}
