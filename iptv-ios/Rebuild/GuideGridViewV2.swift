#if os(iOS)
// GuideGridViewV2.swift
//
// The v2 Guide's time grid — Milestone 4 of the rebuild
// (docs/REBUILD.md B.7). A port of v1's GuideGridView —
// the layout, the horizontal time scroll, the ruler, the
// now line and the programme blocks are v1's, settled
// behaviour included — with the v1 data plumbing
// replaced throughout:
//
//   - Rows are ChannelRow values handed in by
//     GuideViewV2; the grid fetches nothing itself.
//   - Programmes come from GuideWindowStoreV2 (one
//     background window fetch per signature, over the
//     M3 GuideCatalogService) — rows render the store's
//     values via a dictionary lookup, keyed by the
//     row's stored tvgKey (no normalisation at this
//     layer: ChannelV2.tvgKey and ProgrammeV2.channelId
//     share the ingest normalisation).
//   - The Equatable gate below is v1's: the body re-runs
//     only when a compared input changes, so the
//     LazyVStack's ForEach is never re-diffed over the
//     full channel array by an unrelated parent pass.
//
// Deliberately NOT here: the mini-player collapse on
// scroll (v1 wrote the grid's scroll offset into a
// binding the mini-player read). The mini-player is
// M7's; when it arrives it can observe scroll through
// its own seam. Nothing in this grid writes scroll
// offsets into @State — v1's ScrollOffsetBox lesson
// (A.3) stands: offsets live in the offset state the
// time scroll itself owns, or nowhere.

import SwiftData
import SwiftUI
import UIKit

struct GuideGridViewV2: View {
    let channels: [ChannelRow]
    /// Version of the channels array, bumped by
    /// GuideViewV2 in the same rebuild pass that assigns
    /// a new array — the Equatable gate below compares
    /// this instead of the array's elements.
    let channelsVersion: Int
    /// The catalog service the programme window fetch
    /// runs on (its own background executor — see
    /// GuideCatalogService). Excluded from the Equatable
    /// comparison, like the closures: it is the app's one
    /// service for the grid's whole life.
    let service: GuideCatalogService
    /// Playlist slugs whose guide is still downloading.
    let epgLoadingSlugs: Set<String>
    /// Playlist slugs that are VPN-only with no VPN
    /// detected right now — their rows show a lock, so
    /// the row itself says why Play will be disabled
    /// (M7 attaches the Play side).
    let vpnLockedSlugs: Set<String>
    let now: Date
    @Binding var topRowID: String?
    /// Bumped by the parent on every discrete filter
    /// change: reset time.
    let resetRequest: Int
    /// Bumped by the parent when the user taps Now:
    /// scroll to now.
    let nowRequest: Int
    /// Keys of the favourited channels, and the toggle
    /// that adds / removes one — passed in from
    /// GuideViewV2, which owns the favourites and the
    /// toggle, so the grid never reaches into the outer
    /// view's instance members.
    let favoriteKeys: Set<String>
    let onToggleFavorite: (ChannelRow) -> Void
    let onSelect: (ChannelRow) -> Void
    let onRefresh: () async -> Void
    /// Fetch the next page of channels (the parent owns
    /// the paging state; the grid only reports that its
    /// last row appeared). Excluded from the Equatable
    /// comparison, like the other closures.
    let onLoadMore: () -> Void
    var recentKeys: Set<String> = []
    var onRemoveRecent: (ChannelRow) -> Void = { _ in }
    /// This parent's kids, decided by the Guide screen
    /// (KidsApprovalV2.menuKids), for the row long-press
    /// menu's kids block. In the Equatable gate below by
    /// id, name and approved count: a toggle always moves
    /// a count, so the menu can never offer yesterday's
    /// state from behind the gate.
    var kidsProfiles: [ViewingProfileV2] = []
    var kidsMenuSignature: [String] {
        kidsProfiles.map {
            "\($0.id)|\($0.name)|\($0.settings.approvedChannelKeys.count)"
        }
    }

    /// The grid's programme window: one background fetch
    /// per window signature, held as plain values the
    /// rows render from (see GuideWindowStoreV2). Rows
    /// fetch nothing; scrolling cannot retrigger the
    /// fetch, because the signature is built only from
    /// inputs that already pass through this view's
    /// Equatable gate.
    @StateObject private var programmeStore = GuideWindowStoreV2()

    /// Horizontal offset of the programme grid in
    /// points. Starts one hour in, so now sits near the
    /// left edge.
    @State private var horizontalOffset: CGFloat = 180
    /// Live horizontal drag, added to horizontalOffset
    /// while a drag is in flight and folded in when it
    /// ends.
    @GestureState private var dragTranslation: CGFloat = 0
    /// Size of the Guide area, for the visible programme
    /// width.
    @State private var guideSize: CGSize = .zero

    private let rowHeight: CGFloat = 76
    private let rulerHeight: CGFloat = 36
    /// 176pt left ~80pt for the name after logo, star and
    /// padding — Eric's iPad screenshot: every channel
    /// name truncated to "..." with only stars visible.
    /// Wide screens get a real column; phones keep the
    /// programme area usable.
    private var channelColumnWidth: CGFloat {
        let width = guideSize.width > 0 ? guideSize.width : UIScreen.main.bounds.width
        return width > 700 ? 300 : 196
    }
    private let dividerWidth: CGFloat = 1
    private let hourWidth: CGFloat = 180
    private let hoursShown = 12

    private func hourLabel(for date: Date) -> String {
        SharedFormatters.hour.string(from: date)
    }

    /// Total width of the programme area (12 hours).
    private var totalGridWidth: CGFloat { CGFloat(hoursShown) * hourWidth }

    /// Width of the programme area actually visible on
    /// screen.
    private var programmeVisibleWidth: CGFloat {
        let width = guideSize.width > 0 ? guideSize.width : UIScreen.main.bounds.width
        return max(0, width - channelColumnWidth - dividerWidth)
    }

    private var maxHorizontalOffset: CGFloat {
        max(0, totalGridWidth - programmeVisibleWidth)
    }

    /// The grid's horizontal position: the settled
    /// offset plus any in-flight drag, clamped to the
    /// programme area.
    private var effectiveHorizontalOffset: CGFloat {
        min(max(horizontalOffset + dragTranslation, 0), maxHorizontalOffset)
    }

    private func clampHorizontalOffset(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), maxHorizontalOffset)
    }

    var body: some View {
        let start = GuideWindowMath.windowStart(for: now)
        // The programme window fetch's identity: the
        // loaded channels' stored tvgKeys, this window,
        // the EPG-loading set, and the catalog version.
        // Every input already passes through this view's
        // Equatable gate, so the .task(id:) below
        // restarts exactly when the window genuinely
        // changes — a page appended, the hour rolling
        // over, an EPG load starting or finishing, a
        // rebuild — and never on scroll: rows joining or
        // leaving the viewport change none of these.
        let programmeSignature = GuideWindowSignatureV2(
            channelIds: channels.map(\.tvgKey),
            windowStart: start,
            hoursShown: hoursShown,
            epgLoadingSlugs: epgLoadingSlugs,
            channelsVersion: channelsVersion)
        let nowX = CGFloat(GuideWindowMath.x(
            for: now, windowStart: start, hourWidth: Double(hourWidth)))
        let offset = effectiveHorizontalOffset
        let rowWidth = channelColumnWidth + dividerWidth + programmeVisibleWidth
        let nowLineVisible = nowX - offset >= 0 && nowX - offset <= programmeVisibleWidth
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(channels) { channel in
                        HStack(spacing: 0) {
                            channelCell(channel)
                                .frame(width: channelColumnWidth)
                                .clipped()
                            // Programme viewport: the
                            // programme row is
                            // totalGridWidth wide and
                            // shifted left by the time
                            // offset, but it is drawn
                            // INSIDE this clipped
                            // viewport, whose left edge
                            // is the right edge of the
                            // channel column.
                            ZStack(alignment: .topLeading) {
                                programmeRow(channel, width: totalGridWidth, start: start, offset: offset)
                                    .offset(x: -offset)
                            }
                            .frame(width: programmeVisibleWidth, alignment: .topLeading)
                            .clipped()
                        }
                        .frame(width: rowWidth, alignment: .leading)
                        .clipped()
                        .onAppear {
                            // Infinite scroll at the data
                            // layer: the last loaded row
                            // appearing asks the parent
                            // for the next page.
                            if channel.key == channels.last?.key {
                                onLoadMore()
                            }
                        }
                    }
                } header: {
                    rulerHeader(start: start, offset: offset, width: rowWidth)
                }
            }
            .overlay(alignment: .topLeading) {
                // Now-line and column divider, drawn over
                // the rows so they travel with the one
                // vertical scroll.
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: dividerWidth)
                        .frame(maxHeight: .infinity)
                        .offset(x: channelColumnWidth, y: rulerHeight)
                    Rectangle()
                        .fill(Color.red)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .offset(
                            x: CGFloat(GuideWindowMath.nowLineXInRow(
                                now: now, windowStart: start,
                                hourWidth: Double(hourWidth),
                                channelColumnWidth: Double(channelColumnWidth),
                                dividerWidth: Double(dividerWidth),
                                scrollOffset: Double(offset))),
                            y: rulerHeight)
                        .opacity(nowLineVisible ? 1 : 0)
                }
                // topLeading is load-bearing (Dec 10, 2026,
                // Eric: "is the red line supposed to be the
                // current time?" - it drew near 11:30 PM at
                // 7:42 PM, corner clock correct). .offset does
                // not count toward a view's size, so this stack
                // is 2pt wide (its widest child), and
                // .frame(width:) CENTRES by default: the line
                // and the divider each started at the middle
                // of the screen and then took their full offset
                // on top - half a screen of error, worse the
                // wider the device, which is why the arithmetic
                // "could not draw that" and the screen did. The
                // blocks, the ruler and the TV grid all pin
                // top-leading; now the overlay does too.
                .frame(width: rowWidth, alignment: .topLeading)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .clipped()
                // Lines are drawn, never pressed: the
                // overlay sits over every row's star.
                .allowsHitTesting(false)
            }
        }
        .scrollPosition(id: $topRowID)
        .refreshable { await onRefresh() }
        .simultaneousGesture(horizontalDragGesture())
        .onGeometryChange(for: CGSize.self, of: \.size) { newSize in
            // Only a real width change is written.
            // guideSize feeds programmeVisibleWidth, which
            // sets every row's width — so writing it
            // re-runs this body and re-lays-out the grid,
            // which is measured again, which reports
            // again. If the reported width oscillates by a
            // fraction of a point between the two layouts
            // the state itself produces (the zero-size
            // fallback uses the screen width; the measured
            // width can sit a rounding step away), write →
            // layout → measure → write is a
            // self-sustaining cycle — one feed of the
            // frame-rate observer-flush + CA-commit loop
            // in v1's Instruments profile. A sub-point
            // width difference is invisible (the fallback
            // is the screen width, within a point of the
            // measured one), so it never needs the write.
            // Height is never read, so it never needs one
            // either.
            if abs(newSize.width - guideSize.width) > 1 {
                guideSize = newSize
            }
        }
        .onChange(of: resetRequest) { _, _ in
            withAnimation(.easeOut(duration: 0.3)) {
                horizontalOffset = hourWidth
            }
        }
        .onChange(of: nowRequest) { _, _ in
            scrollToNow()
        }
        .task(id: programmeSignature) {
            await programmeStore.loadIfNeeded(programmeSignature, service: service)
        }
    }

    /// The time ruler, pinned to the top while the grid
    /// scrolls vertically, and shifted by the same
    /// horizontal offset as the programme rows.
    private func rulerHeader(start: Date, offset: CGFloat, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            // The corner says what clock this grid is on:
            // the window is the previous hour through the
            // next eleven and the red line is `now` in the
            // same coordinates as the labels, so if the line
            // ever looks hours from where the user is, this
            // is the fact that settles whose clock it is
            // (Dec 10: a screenshot read as a 10 PM line at
            // 6:22 PM. The arithmetic could not draw that -
            // the layout could, and did: the overlay stack was
            // centred before its offset applied. See the
            // overlay's topLeading note. The clock stays: it
            // is what proved the time was right and the
            // drawing wrong.)
            Text(now.formatted(
                .dateTime.weekday(.abbreviated).hour().minute()))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.leading, 8)
                .frame(width: channelColumnWidth + dividerWidth,
                       height: rulerHeight, alignment: .bottomLeading)
            // Same clipped programme viewport as the rows:
            // the hour labels are shifted left by the time
            // offset INSIDE this viewport, so the first
            // hour is hidden behind the channel column
            // instead of drawing over it.
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(0..<hoursShown, id: \.self) { hour in
                        let hourDate = Calendar.current.date(
                            byAdding: .hour, value: hour, to: start) ?? start
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hourLabel(for: hourDate))
                                .font(.subheadline)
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

    /// Horizontal time scroll: a drag on the grid moves
    /// the ruler and every programme row together. Only
    /// the horizontal component is taken here — the
    /// vertical component belongs to the ScrollView,
    /// which scrolls at the same time.
    private func horizontalDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragTranslation) { value, state, _ in
                // Only the horizontal component belongs to
                // the time scroll: a mostly-vertical drag
                // is the user scrolling the channel list,
                // and it used to slide the grid sideways at
                // the same time.
                state = abs(value.translation.width) > abs(value.translation.height)
                    ? CGFloat(GuideWindowMath.offsetDelta(
                        forDragTranslation: Double(value.translation.width))) : 0
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                // Inertia: project from the release
                // velocity, then settle.
                // Same sign rule as the live drag, velocity
                // included: a leftward flick keeps travelling
                // into later hours.
                let projected = horizontalOffset
                    + CGFloat(GuideWindowMath.offsetDelta(
                        forDragTranslation: Double(
                            value.translation.width + value.velocity.width * 0.15)))
                withAnimation(.easeOut(duration: 0.3)) {
                    horizontalOffset = clampHorizontalOffset(projected)
                }
            }
    }

    /// Jump so now sits one hour in from the left edge.
    private func scrollToNow() {
        let instant = Date()
        withAnimation(.easeOut(duration: 0.3)) {
            horizontalOffset = CGFloat(GuideWindowMath.scrollOffsetForNow(
                now: instant,
                windowStart: GuideWindowMath.windowStart(for: instant),
                hourWidth: Double(hourWidth),
                maxOffset: Double(maxHorizontalOffset)))
        }
    }

    private func channelCell(_ channel: ChannelRow) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Tapping the name/logo opens the channel
                // details.
                Button { onSelect(channel) } label: {
                    HStack(spacing: 8) {
                        CachedPosterImage(
                            urlString: channel.logoURL,
                            width: 40, height: 40,
                            cornerRadius: 6,
                            placeholderSystemImage: "tv"
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channel.name)
                                .font(.body)
                                .fontWeight(.semibold)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(IngestProjection.keys(in: channel.categoryKeys).first ?? "Uncategorized")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        // VPN-only and no VPN detected: a
                        // lock, so the row itself says why
                        // Play will be disabled (M7
                        // attaches the Play side).
                        if vpnLockedSlugs.contains(channel.playlistSlug) {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: rowHeight, alignment: .leading)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Open") { onSelect(channel) }
                    Button(favoriteKeys.contains(channel.key)
                        ? "Remove favorite" : "Add favorite") {
                        onToggleFavorite(channel)
                    }
                    if recentKeys.contains(channel.key) {
                        Button("Remove from Recently Viewed",
                               role: .destructive) {
                            onRemoveRecent(channel)
                        }
                    }
                    ChannelKidsMenuItemsV2(
                        key: channel.key,
                        categoryKeys: channel.categoryKeys,
                        kids: kidsProfiles)
                }
                // The star (FavoriteStarButtonV2): its own
                // 48pt-wide, full-row-height button beside
                // the row tap, layout priority over the
                // name so a narrow column truncates the
                // name and never the target. It was 36pt
                // at a clipped column edge under a drag
                // gesture, with a toggle that trusted a
                // captured list (Eric, Dec 11, 2026: the
                // star should add to favorites).
                FavoriteStarButtonV2(
                    channelName: channel.name,
                    isFavorite: favoriteKeys.contains(channel.key),
                    height: rowHeight
                ) {
                    onToggleFavorite(channel)
                }
            }
            Divider()
        }
    }

    private func programmeRow(_ channel: ChannelRow, width: CGFloat, start: Date, offset: CGFloat) -> some View {
        VStack(spacing: 0) {
            Button { onSelect(channel) } label: {
                // The row renders the values the grid's
                // one window fetch loaded for this channel
                // (see GuideWindowStoreV2) — a dictionary
                // lookup here, no fetch in the row itself.
                ChannelProgrammeRowV2(
                    programmes: programmeStore.programmes(for: channel.tvgKey),
                    windowStart: start,
                    hoursShown: hoursShown,
                    hourWidth: hourWidth,
                    totalGridWidth: totalGridWidth,
                    rowHeight: rowHeight,
                    width: width,
                    now: now,
                    visibleOffset: offset,
                    isEpgLoading: epgLoadingSlugs.contains(channel.playlistSlug)
                )
            }
            .buttonStyle(.plain)
            Divider()
        }
    }
}

/// The grid's equality gate (used via EquatableView at
/// the call site): the body re-runs only when a compared
/// input changes.
///
/// Why: GuideViewV2's body re-evaluates for many reasons
/// that have nothing to do with the grid's content — the
/// scroll view writing the top-row id back into
/// topRowID, singleton republications, search
/// keystrokes. Each such pass used to re-run this body
/// too, and SwiftUI then diffed the LazyVStack's ForEach
/// over the full channel array per pass. That diff — not
/// any single piece of work — is what kept v1's main
/// thread busy between the real updates in Eric's
/// Instruments profile.
///
/// Compared: the channels VERSION (GuideViewV2 bumps it
/// in the same rebuild pass that assigns a new array, and
/// that is the only writer of either — so equal versions
/// guarantee the same array, without an O(n) element
/// comparison), the clock (the TimelineView's minute tick
/// must still re-render progress/minutes), the two slug
/// sets, the reset/now request counters, and the
/// favourite keys.
///
/// Deliberately NOT compared: the service, the bindings
/// and the closures. topRowID is write-through — the
/// scroll view reports the top row OUT through it, and
/// GuideViewV2's own writes to it happen inside the
/// rebuild, which always bumps the version in the same
/// pass, so the body re-runs and re-reads the binding
/// then. The closures call back into GuideViewV2's live
/// state at tap time, and any favourites change
/// refreshes them via favoriteKeys above.
extension GuideGridViewV2: Equatable {
    static func == (lhs: GuideGridViewV2, rhs: GuideGridViewV2) -> Bool {
        lhs.channelsVersion == rhs.channelsVersion
            && lhs.now == rhs.now
            && lhs.epgLoadingSlugs == rhs.epgLoadingSlugs
            && lhs.vpnLockedSlugs == rhs.vpnLockedSlugs
            && lhs.resetRequest == rhs.resetRequest
            && lhs.nowRequest == rhs.nowRequest
            && lhs.favoriteKeys == rhs.favoriteKeys
            && lhs.recentKeys == rhs.recentKeys
            && lhs.kidsMenuSignature == rhs.kidsMenuSignature
    }
}

/// One channel's programme row, rendered from the plain
/// values the grid's window fetch handed it (see
/// GuideWindowStoreV2). It performs NO fetch of its own:
/// the per-row @Query it used to carry in v1 ran one scan
/// of the programme store per rendered or recycled row,
/// on the main context — the cost this replaces.
///
/// The row's rendering is v1's: real time-positioned
/// blocks — each programme sits at the horizontal
/// position of its start time and is as wide as its
/// duration; the programme on now is highlighted with
/// its progress bar and minutes left; no programmes in
/// the window shows "Loading…" while the guide is
/// downloading, else "Unknown" (the display decision is
/// GuideProgrammeRowDisplayV2's, pinned by its tests).
private struct ChannelProgrammeRowV2: View {
    let programmes: [ProgrammeRow]
    let windowStart: Date
    let hoursShown: Int
    let hourWidth: CGFloat
    let totalGridWidth: CGFloat
    let rowHeight: CGFloat
    let width: CGFloat
    let now: Date
    /// Where the visible viewport starts in this row's
    /// coordinates (the time scroll's offset). The empty
    /// label rides it: it used to sit at the row's x=8
    /// while the row itself was shifted left by the
    /// offset, so at the resting one-hour offset
    /// "Loading…"/"Unknown" was clipped behind the
    /// channel column and every programme-less row was a
    /// bare dark cell (Eric's Dec 10 screenshot).
    let visibleOffset: CGFloat
    let isEpgLoading: Bool

    var body: some View {
        let display = GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: programmes.isEmpty, isEpgLoading: isEpgLoading)
        if display != .blocks {
            HStack(spacing: 0) {
                Text(display.emptyLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, visibleOffset + 8)
                Spacer(minLength: 0)
            }
            .frame(width: width, height: rowHeight, alignment: .leading)
            .background(Color.secondary.opacity(0.06))
        } else {
            ZStack(alignment: .topLeading) {
                ForEach(programmes) { programme in
                    let x = max(0, CGFloat(GuideWindowMath.x(
                        for: programme.start, windowStart: windowStart,
                        hourWidth: Double(hourWidth))))
                    let endX = min(
                        totalGridWidth,
                        CGFloat(GuideWindowMath.x(
                            for: programme.end, windowStart: windowStart,
                            hourWidth: Double(hourWidth))))

                    programmeBlock(programme, width: max(36, endX - x))
                        .offset(x: x + 1)
                }
            }
            .frame(width: width, height: rowHeight, alignment: .topLeading)
        }
    }

    /// One programme block: title, and for the programme
    /// on now a progress bar and minutes left. Blocks
    /// are inset 1pt so neighbours read as separate
    /// programmes, not one smear. Short programmes get a
    /// compact block — title only — so a 30-minute show
    /// (90pt wide) isn't crammed with a minutes label and
    /// a start time it has no room for.
    private func programmeBlock(_ programme: ProgrammeRow, width: CGFloat) -> some View {
        let isCurrent = programme.start <= now && now < programme.end
        let compact = width < 144
        let showMinutes = width >= 225
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(programme.title)
                    .font(.body)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if isCurrent, showMinutes {
                    Text("\(programme.minutesLeft(from: now)) min")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.accentColor)
                }
            }
            if !compact {
                if isCurrent {
                    ProgressView(value: programme.progress(at: now))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                } else {
                    Text(SharedFormatters.hour.string(from: programme.start))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: max(36, width - 2), height: rowHeight - 4, alignment: .topLeading)
        .background(isCurrent ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
#endif // os(iOS)
