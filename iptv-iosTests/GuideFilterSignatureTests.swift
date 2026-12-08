// GuideFilterSignatureTests.swift
//
// Tests for GuideFilterSignature (GuideView.swift): the
// grid-reset signature must NOT move when the search text
// changes (that was the per-keystroke onChange write behind
// SwiftUI's "tried to update multiple times per frame"
// warning), while the full signature must; and every real
// filter input must move both.

import Testing
@testable import iptv_ios

struct GuideFilterSignatureTests {

    private func full(searchText: String = "", category: String? = nil) -> String {
        GuideFilterSignature.build(
            country: "us", category: category, searchText: searchText,
            favoritesOnly: false, onlyGuideData: true,
            adultVisible: false, hideUnplayable: true)
    }

    private func reset(category: String? = nil, favoritesOnly: Bool = false) -> String {
        GuideFilterSignature.gridReset(
            country: "us", category: category,
            favoritesOnly: favoritesOnly, onlyGuideData: true,
            adultVisible: false, hideUnplayable: true)
    }

    @Test func searchTextMovesOnlyTheFullSignature() {
        #expect(full(searchText: "news") != full(searchText: ""))
        #expect(full(searchText: "news") != full(searchText: "sport"))
        // The reset signature has no search input at all:
        // typing cannot change it, so the reset handler
        // cannot fire per keystroke.
        #expect(reset() == reset())
    }

    @Test func filterChangesMoveBothSignatures() {
        #expect(full(category: "News") != full())
        #expect(reset(category: "News") != reset())
        #expect(reset(favoritesOnly: true) != reset())
    }

    /// The full signature's format is unchanged from the
    /// hand-built string it replaces (derivedKey embeds it;
    /// a format change would invalidate every key at once).
    @Test func fullSignatureFormatIsStable() {
        #expect(full() == "us|-|" + "" + "|false|true|false|true")
        #expect(reset() == "us|-|false|true|false|true")
    }
}
