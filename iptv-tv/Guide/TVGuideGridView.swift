// TVGuideGridView.swift
//
// The Apple TV time-grid — M11b of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan).
//
// The iPhone grid (GuideGridViewV2) is a finger surface:
// drag time sideways, tap a channel or a programme row,
// star beside the name. Stretching that to a TV would
// give the remote hundreds of focus stops and no way to
// drag. This grid keeps the iPhone's DATA — the same
// 12-hour window fetch, the same ChannelRow /
// ProgrammeRow values, the same Unknown/Loading…
// decision — and changes the interaction to the remote's:
//
//   - ONE focusable row per channel. Up/down walks
//     channels, Select plays, hold Select (the context
//     menu) favourites. Programme blocks are drawing,
//     never focus stops: the action a block would offer
//     is "play this channel", which the row already is.
//   - Three visible hours at a whole-hour offset, stepped
//     by the header's hour buttons (TVGuideGridMath).
//     Steps inside the fetched window touch no store.
//   - The ruler sits above the scroll, always visible;
//     the now line is drawn per row inside the programme
//     area, so it scrolls with the rows it describes and
//     vanishes honestly when the user steps away from
//     now.
//
// Rows render values and fetch nothing: programmes come
// from the parent's GuideWindowStoreV2 by dictionary
// lookup on the row's stored tvgKey. The last loaded row
// appearing asks the parent for the next page — focus
// travel is the scroll, so paging follows the remote.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftData
import SwiftUI

/// Clock labels for the TV Guide ("7:30 PM"). One cached
/// formatter, as SharedFormatters keeps the hour one —
/// DateFormatters are expensive and rows re-render on
/// every focus move.
enum TVTimeFormat {
    static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return formatter
    }()
}

struct TVGuideGridView: View {
    let rows: [ChannelRow]
    /// The held programme window (the parent fetches it;
    /// rows look values up in it).
    @ObservedObject var windowStore: GuideWindowStoreV2
    /// Start of the FETCHED window (previous hour).
    let windowStart: Date
    let hourOffset: Int
    let now: Date
    let epgLoadingSlugs: Set<String>
    let vpnLockedSlugs: Set<String>
    let favoriteKeys: Set<String>
    @FocusState.Binding var focus: TVGuideFocus?
    let onPlay: (ChannelRow) -> Void
    let onToggleFavorite: (ChannelRow) -> Void
    var onPlayFrom: (ChannelRow) -> Void = { _ in }
    var recentKeys: Set<String> = []
    var onRemoveRecent: (ChannelRow) -> Void = { _ in }
    /// This parent's kids, decided by the Guide screen
    /// (KidsApprovalV2.menuKids) and handed down as
    /// values: rows fetch nothing, and neither does
    /// their hold menu any more.
    var kidsProfiles: [ViewingProfileV2] = []
    let onRowAppeared: (String) -> Void
    /// The channel whose Kids approvals sheet is up
    /// (tvOS: one button in the hold menu, the items on
    /// their own screen - a nested Menu flattens there).
    @State private var kidsSheetRow: ChannelRow?

    // Density (Dec 10, 2026 — Eric's screenshot: five
    // shouting rows, names truncating): explicit point
    // sizes, not tvOS text styles (whose callout alone is
    // ~29pt and made every fixed frame here a lie). A
    // 460pt channel column, 76pt rows 6pt apart, 24pt
    // names, 21pt programme titles in a reserved two-line
    // box: with the compact header/strip in TVGuideView
    // that is seven-plus rows on a 1080pt screen, and no
    // text can outgrow its region.
    private let channelColumnWidth: CGFloat = 460
    private let rowHeight: CGFloat = 76
    private let rulerHeight: CGFloat = 36

    private var visibleStart: Date {
        TVGuideGridMath.visibleStart(windowStart: windowStart, hourOffset: hourOffset)
    }

    var body: some View {
        GeometryReader { geo in
            let programmeWidth = max(0, geo.size.width - channelColumnWidth)
            let hourWidth = programmeWidth / CGFloat(TVGuideGridMath.visibleHours)
            VStack(spacing: 0) {
                ruler(hourWidth: hourWidth)
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 6) {
                        ForEach(rows) { row in
                            channelRow(row, hourWidth: hourWidth)
                                .onAppear { onRowAppeared(row.key) }
                        }
                    }
                    .padding(.vertical, 8)
                }
                // The grid is one focus section: moving
                // down from the header lands in the rows
                // predictably, and up from the first row
                // leaves again — no trap either way.
                .focusSection()
            }
        }
        .sheet(item: $kidsSheetRow) { row in
            ChannelKidsApprovalSheetV2(
                key: row.key, categoryKeys: row.categoryKeys,
                kids: kidsProfiles)
        }
    }

    // MARK: - Ruler

    private func ruler(hourWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: channelColumnWidth, height: rulerHeight)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(
                        TVGuideGridMath.hourStarts(
                            windowStart: windowStart, hourOffset: hourOffset),
                        id: \.self
                    ) { hour in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(SharedFormatters.hour.string(from: hour))
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Rectangle()
                                .fill(Color.secondary.opacity(0.4))
                                .frame(height: 1)
                        }
                        .frame(width: hourWidth, height: rulerHeight, alignment: .bottomLeading)
                    }
                }
                if let x = TVGuideGridMath.nowLineX(
                    now: now, visibleStart: visibleStart,
                    hourWidth: Double(hourWidth)) {
                    Rectangle()
                        .fill(Color.red)
                        .frame(width: 3, height: rulerHeight)
                        .offset(x: CGFloat(x))
                }
            }
        }
    }

    // MARK: - Rows

    private func channelRow(_ row: ChannelRow, hourWidth: CGFloat) -> some View {
        let locked = vpnLockedSlugs.contains(row.playlistSlug)
        return Button {
            // A locked row stays FOCUSABLE (the detail
            // strip explains the lock) but Select does not
            // play it. The M10 list disabled only its Play
            // button, so Select on a locked row played
            // anyway and the player model refused — the
            // backstop worked, the row lied. The models'
            // refusal stays as the backstop.
            if !locked { onPlay(row) }
        } label: {
            HStack(spacing: 0) {
                channelCell(row, locked: locked)
                    .frame(width: channelColumnWidth, height: rowHeight)
                programmeArea(row, hourWidth: hourWidth)
            }
        }
        .buttonStyle(TVRowButtonStyle())
        .focused($focus, equals: .channel(row.key))
        .contextMenu {
            if !locked {
                Button("Play") { onPlay(row) }
                Button("Play from…") { onPlayFrom(row) }
            }
            Button(favoriteKeys.contains(row.key)
                ? "Remove favorite" : "Add favorite") {
                onToggleFavorite(row)
            }
            if recentKeys.contains(row.key) {
                Button("Remove from Recently Viewed", role: .destructive) {
                    onRemoveRecent(row)
                }
            }
            ChannelKidsMenuItemsV2(
                key: row.key, categoryKeys: row.categoryKeys,
                kids: kidsProfiles,
                onOpenApprovals: { kidsSheetRow = row })
        }
    }

    private func channelCell(_ row: ChannelRow, locked: Bool) -> some View {
        HStack(spacing: 16) {
            CachedPosterImage(
                urlString: row.logoURL,
                width: 68, height: 51,
                placeholderSystemImage: "tv")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(row.name)
                        .font(.system(size: 24, weight: .semibold))
                        .lineLimit(1)
                    if favoriteKeys.contains(row.key) {
                        Image(systemName: "star.fill")
                            .foregroundStyle(.yellow)
                    }
                    if locked {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.red)
                    }
                }
                Text(IngestProjection.keys(in: row.categoryKeys).first ?? "Uncategorized")
                    .font(.system(size: 19))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }

    /// One channel's visible three hours: clipped blocks
    /// at their real times, the now line over them, or the
    /// honest empty label. The empty decision is the
    /// shared one (Loading… while the guide downloads,
    /// Unknown otherwise) with one TV addition: a channel
    /// WITH programmes in the fetched window but none in
    /// this slice says so, instead of claiming Unknown
    /// about a guide we hold.
    private func programmeArea(_ row: ChannelRow, hourWidth: CGFloat) -> some View {
        let programmes = windowStore.programmes(for: row.tvgKey)
        let start = visibleStart
        let blocks: [TVPlacedBlock] = programmes.compactMap { programme in
            TVGuideGridMath.block(
                programme: programme, visibleStart: start,
                hourWidth: Double(hourWidth), now: now
            ).map { TVPlacedBlock(programme: programme, layout: $0) }
        }
        return ZStack(alignment: .topLeading) {
            // The now line FIRST, under the blocks (Dec 10:
            // it struck through programme text). Block
            // fills are translucent, so the line shows
            // through the tint and under every word; the
            // ruler's line above stays full strength.
            if let x = TVGuideGridMath.nowLineX(
                now: now, visibleStart: start, hourWidth: Double(hourWidth)) {
                Rectangle()
                    .fill(Color.red.opacity(0.8))
                    .frame(width: 3, height: rowHeight)
                    .offset(x: CGFloat(x))
            }
            if blocks.isEmpty {
                Text(emptyLabel(programmes: programmes, row: row))
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 12)
                    .frame(height: rowHeight, alignment: .leading)
            } else {
                ForEach(blocks) { block in
                    programmeBlock(block.programme, layout: block.layout)
                        .offset(x: CGFloat(block.layout.x) + 1, y: 4)
                }
            }
        }
        .frame(
            width: hourWidth * CGFloat(TVGuideGridMath.visibleHours),
            height: rowHeight, alignment: .topLeading)
        .clipped()
    }

    private func emptyLabel(programmes: [ProgrammeRow], row: ChannelRow) -> String {
        guard programmes.isEmpty else { return "Nothing listed in these hours" }
        return GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: true,
            isEpgLoading: epgLoadingSlugs.contains(row.playlistSlug)).emptyLabel
    }

    /// One block: title, then progress and minutes left
    /// for the programme on now, else its start time —
    /// unless the start is off screen to the left, where
    /// naming the slice edge as a start would be wrong
    /// and the real start is in the detail strip. Narrow
    /// blocks carry the title alone; the strip is where
    /// the focused channel's full story lives.
    private func programmeBlock(
        _ programme: ProgrammeRow, layout: TVProgrammeBlockLayout
    ) -> some View {
        let width = CGFloat(layout.width)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(programme.title)
                    .font(.system(
                        size: 21,
                        weight: layout.isCurrent ? .semibold : .regular))
                    .lineLimit(2)
                Spacer(minLength: 2)
                if layout.isCurrent, width >= 260 {
                    Text("\(programme.minutesLeft(from: now)) min")
                        .font(.system(size: 18))
                        .lineLimit(1)
                        .fixedSize()
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.accentColor)
                }
            }
            if width >= 170 {
                if layout.isCurrent {
                    ProgressView(value: programme.progress(at: now))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                } else if !layout.startsBeforeSlice {
                    Text(TVTimeFormat.time.string(from: programme.start))
                        .font(.system(size: 17))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(width: max(8, width - 2), height: rowHeight - 8, alignment: .topLeading)
        .background(layout.isCurrent
            ? Color.accentColor.opacity(0.22)
            : Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        // A block's text ends at its block, always.
        .clipped()
    }
}

/// A programme and its decided place in the slice —
/// a value, so ForEach identity is the programme's own.
private struct TVPlacedBlock: Identifiable {
    let programme: ProgrammeRow
    let layout: TVProgrammeBlockLayout
    var id: String { programme.id }
}

/// Focused rows lift and tint; unfocused rows stay flat.
/// The focus ring itself is the system's — this only
/// makes the focused row unmistakable at TV distance.
/// Shared by the Guide grid and Search results.
///
/// The chrome lives in a wrapper view rather than
/// directly in the style: `ButtonStyleConfiguration` has
/// no focus member (only `label` and `isPressed` —
/// reading `configuration.isFocused` was a compile error
/// in the M10 Guide). On tvOS the focus state reaches a
/// button's content through the `\.isFocused`
/// environment value, which only a `View` can read.
struct TVRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVRowBody(label: configuration.label)
    }
}

private struct TVRowBody<Label: View>: View {
    @Environment(\.isFocused) private var isFocused
    let label: Label

    var body: some View {
        label
            .background(isFocused
                ? Color.accentColor.opacity(0.28)
                : Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        isFocused ? Color.accentColor : Color.clear,
                        lineWidth: 3))
            // No scaleEffect (Dec 10): a focused row growing
            // 1% overlaps its neighbours in a 6pt-spaced
            // grid. Tint plus ring, same footprint.
    }
}
#endif // os(tvOS)
