// TVGuideCategoryView.swift
//
// The TV Guide's categories as a real screen (Eric,
// Dec 11, 2026 00:47 EST: "pressing and holding the
// recently viewed doesn't let me clear it").
//
// Why the old shape could never work: the categories
// were a SwiftUI Menu, and Clear all was a .contextMenu
// stacked on that same Menu control, offered only while
// Recently Viewed was already the standing selection.
// A Menu consumes the press to open itself; the context
// menu on the same control never gets the hold, and
// items INSIDE a Menu cannot carry context menus of
// their own on tvOS or iOS. The risk was flagged when it
// shipped ("unproven until Eric holds it"); he held it,
// and it did not fire.
//
// So the categories are rows now - the same plain
// focusable Button with a .contextMenu that a channel
// row already uses for Play from... and Remove from
// Recently Viewed, which the remote demonstrably can
// hold. Select picks and goes back; hold Select opens
// that category's own menu; Menu/back dismisses without
// changing the selection. Focus lands on the standing
// pick, the pinned rows are always present so the
// screen is focusable in every state (no categories, no
// recents, still loading), and the counts are the held
// scan's byproducts handed in as values - nothing here
// touches the catalog in a body.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import SwiftUI

/// One category pick, as a value the Guide applies to
/// its session state in one place.
enum TVGuideCategoryPick: Equatable, Hashable {
    case all
    case favorites
    case recentlyViewed
    case named(String)

    /// Stable focus/scroll identity. Named categories are
    /// prefixed so a panel category literally called
    /// "Favorites" can never collide with the pinned row.
    var rowId: String {
        switch self {
        case .all: return "pinned|all"
        case .favorites: return "pinned|favorites"
        case .recentlyViewed: return "pinned|recents"
        case .named(let name): return "named|" + name
        }
    }
}

struct TVGuideCategoryView: View {
    @Environment(\.dismiss) private var dismiss

    /// The held scan's categories and counts, values only.
    let categories: [(name: String, count: Int)]
    let favoritesCount: Int
    /// The standing session pick: default focus and the
    /// checkmark. Menu/back leaves it exactly as it was.
    let current: TVGuideCategoryPick
    let onPick: (TVGuideCategoryPick) -> Void
    /// Delete this profile's Recently Viewed rows (the
    /// Guide owns the store write; the next recents sync
    /// tombstones the clear, SetupSyncV2).
    let onClearRecents: () -> Void

    /// Local copies so clearing updates this screen at
    /// once; the Guide underneath rebuilds from its own
    /// query when the rows go.
    @State private var recentsCount: Int
    @State private var recentsStored: Bool
    @State private var confirmingClearRecents = false
    @FocusState private var focusedId: String?
    @Namespace private var categoryFocusScope

    init(
        categories: [(name: String, count: Int)],
        favoritesCount: Int,
        recentsCount: Int,
        recentsStored: Bool,
        current: TVGuideCategoryPick,
        onPick: @escaping (TVGuideCategoryPick) -> Void,
        onClearRecents: @escaping () -> Void
    ) {
        self.categories = categories
        self.favoritesCount = favoritesCount
        self.current = current
        self.onPick = onPick
        self.onClearRecents = onClearRecents
        _recentsCount = State(initialValue: recentsCount)
        _recentsStored = State(initialValue: recentsStored)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Categories")
                .font(.system(size: 44, weight: .bold))
            Text("Select picks a category. Hold Select on a category for more - Recently Viewed can be cleared there. Menu goes back without changing anything.")
                .font(.system(size: 23))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        pinnedRows
                        ForEach(categories, id: \.name) { category in
                            namedRow(category.name, count: category.count)
                        }
                        if categories.isEmpty {
                            Text("No categories from the switched-on sources yet. Favorites and Recently Viewed above still work.")
                                .font(.system(size: 23))
                                .foregroundStyle(.secondary)
                                .padding(.top, 16)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .task {
                    // Land on the standing pick, scrolled
                    // into view first so the focus engine
                    // has a realised row to take. A pick
                    // the current filters no longer list
                    // falls back to Recently Viewed's
                    // neighbour, All categories - never
                    // nowhere.
                    let listed = current == .all
                        || current == .favorites
                        || current == .recentlyViewed
                        || categories.contains {
                            TVGuideCategoryPick.named($0.name) == current
                        }
                    let landing = listed
                        ? current.rowId : TVGuideCategoryPick.all.rowId
                    proxy.scrollTo(landing, anchor: .center)
                    focusedId = landing
                }
            }
        }
        .padding(.horizontal, 80)
        .padding(.vertical, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .focusScope(categoryFocusScope)
        .onExitCommand { dismiss() }
        .confirmationDialog(
            "Clear Recently Viewed?",
            isPresented: $confirmingClearRecents,
            titleVisibility: .visible
        ) {
            Button("Clear all", role: .destructive) {
                onClearRecents()
                recentsCount = 0
                recentsStored = false
                // Selection is NOT yanked: if Recently
                // Viewed was standing, the Guide shows its
                // honest empty state. Focus stays on the
                // row Eric is looking at.
                focusedId = TVGuideCategoryPick.recentlyViewed.rowId
            }
            Button("Cancel", role: .cancel) {
                focusedId = TVGuideCategoryPick.recentlyViewed.rowId
            }
        } message: {
            Text("This profile's recently viewed channels, on every device. Favorites and approvals are untouched.")
        }
    }

    // MARK: - Rows

    @ViewBuilder private var pinnedRows: some View {
        row(.all, title: "All categories", count: nil, systemImage: nil)
        row(.favorites, title: "Favorites",
            count: favoritesCount, systemImage: "star.fill")
        row(.recentlyViewed, title: "Recently Viewed",
            count: recentsCount, systemImage: "clock.arrow.circlepath")
            .contextMenu {
                Button("Open Recently Viewed") {
                    pick(.recentlyViewed)
                }
                if recentsStored {
                    Button("Clear all Recently Viewed", role: .destructive) {
                        confirmingClearRecents = true
                    }
                }
            }
    }

    private func namedRow(_ name: String, count: Int) -> some View {
        row(.named(name), title: name, count: count, systemImage: nil)
    }

    private func row(
        _ pickValue: TVGuideCategoryPick, title: String,
        count: Int?, systemImage: String?
    ) -> some View {
        Button {
            pick(pickValue)
        } label: {
            HStack(spacing: 16) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 24))
                        .frame(width: 34)
                }
                Text(title)
                    .font(.system(size: 29, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 24)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if current == pickValue {
                    Image(systemName: "checkmark")
                        .font(.system(size: 24, weight: .bold))
                }
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
        }
        .buttonStyle(TVRowButtonStyle())
        .focused($focusedId, equals: pickValue.rowId)
        .id(pickValue.rowId)
    }

    private func pick(_ value: TVGuideCategoryPick) {
        onPick(value)
        dismiss()
    }
}
#endif // os(tvOS)
