// TVMenuPanelV2.swift
//
// The one presentation a TV menu gets (Eric, Dec 11, 2026
// 00:57 EST, minutes after the Categories screen landed:
// "that works but the menu looks terrible, it's way to
// transparent and covers the entire screen").
//
// The defect identifiable in code, and consistent with
// those words: the Categories screen was a
// fullScreenCover that painted NO background
// of its own - and a tvOS cover with no background is not
// opaque, it is the screen underneath showing through.
// On top of the still-visible Guide sat rows stretched
// maxWidth .infinity across a 1080p screen, in a row
// style whose unfocused fill is secondary at 8% - a tint
// meant to sit on a solid screen, not to BE the screen.
// The Play from... picker had already learned half of
// this the night before (it paints Color(white: 0.08)
// after the black-box sheet), but it was still a
// full-screen wash with 1200pt rows, so the lesson lives
// in one place now instead of per screen:
//
//   - The screen underneath is dimmed hard, not shared
//     with: a menu is the thing being read, and guide
//     rows behind category names help nobody at couch
//     distance.
//   - The menu itself is a solid card, centered, with a
//     fixed width the caller picks for its content and a
//     height ceiling that always leaves dimmed screen
//     visible around it - it reads as a panel over the
//     Guide, never as the Guide replaced by a worse one.
//   - Dark is forced, text and all: the TV's own
//     appearance setting can be light, and white-on-solid
//     -dark is the contrast the row styles (accent tint
//     plus ring when focused, TVRowButtonStyle) were
//     tuned against. Explicit .secondary inside still
//     wins over the white default, resolved in dark.
//   - No material, no blur, no big shadow: Eric's TV is
//     an A8, a solid fill and a hairline border cost it
//     nothing, and translucency is the complaint.
//
// What this is NOT for: players (full screen is the
// point), sheets (Add source, Details, the PIN doors -
// all NavigationStack/Form in a system sheet, none of
// them a background-less cover like this was), alerts
// and confirmation dialogs (system), and the hold-Select
// context menu itself. Honest limit, stated plainly:
// nobody here saw Eric's TV, and "the menu" could have
// meant that hold menu rather than the Categories cover.
// The cover is the defect the code proves - it painted
// nothing at all - so it is what this fix changes; the
// .contextMenu is UNCHANGED and unobserved on a device
// from here. If the hold menu is what he meant, this
// does not fix that surface, and the next step is a
// custom focusable panel like this one in its place -
// not a guess shipped blind over a hold that works.
//
// Focus is the caller's, unchanged: the backdrop is not
// focusable, and each screen keeps its own focus scope,
// default focus and re-landing exactly as before - this
// only decides what the thing looks like.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import SwiftUI

struct TVMenuPanelV2<Content: View>: View {
    /// Fixed, per menu: categories are names and counts,
    /// sources are long host lines. Never the screen.
    let width: CGFloat
    let content: Content

    init(width: CGFloat, @ViewBuilder content: () -> Content) {
        self.width = width
        self.content = content()
    }

    var body: some View {
        ZStack {
            // The Guide, put out of the way. Not focusable,
            // no gesture: Menu/back is how a remote leaves,
            // and each caller already handles it.
            Color.black.opacity(0.78)
                .ignoresSafeArea()
            content
                .padding(48)
                .frame(width: width)
                // A ceiling, not a height: a menu with a
                // ScrollView fills it, a loading or empty
                // state shrinks to what it has to say. 880
                // of 1080 always leaves the panel visibly a
                // panel.
                .frame(maxHeight: 880)
                .background(
                    RoundedRectangle(cornerRadius: 28)
                        .fill(Color(white: 0.14)))
                .overlay(
                    RoundedRectangle(cornerRadius: 28)
                        .strokeBorder(
                            Color.white.opacity(0.18), lineWidth: 2))
        }
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
    }
}
#endif // os(tvOS)
