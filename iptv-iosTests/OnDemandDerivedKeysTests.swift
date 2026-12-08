import Testing
@testable import iptv_ios

/// The derived-key split (main-thread audit, Dec 8): the
/// search text used to be an element of the single
/// derivedKey, so every keystroke rebuilt the whole derived
/// catalog — visible pass, Continue Watching, every rail —
/// though the text can only change the search list. These
/// pin the split's contract: a search-only change moves
/// ONLY the full key (the catalog rebuild no-ops, applySearch
/// re-filters); any catalog input change moves both (so the
/// search is always reapplied to the new visible list).
struct OnDemandDerivedKeysTests {

    private func keys(
        searchText: String = "",
        filmsCount: Int = 100,
        epoch: Int = 0,
        hideUnplayable: Bool = true
    ) -> OnDemandDerivedKeys {
        OnDemandDerivedKeys.build(
            filmsCount: filmsCount, resumesCount: 2, importedCount: 1,
            resumeSignature: "newest#all", mode: "movie",
            searchText: searchText,
            adultVisible: false, hideUnplayable: hideUnplayable,
            hideWebmOnly: true, localOnly: false,
            sourceSignature: "a,b",
            trendingCount: 10, trendingIdSum: 55,
            curatedSignature: "popular:3:6",
            epoch: epoch)
    }

    @Test func identicalInputsGiveIdenticalKeys() {
        #expect(keys() == keys())
        #expect(keys(searchText: "abc") == keys(searchText: "abc"))
    }

    @Test func searchTextChangeMovesOnlyTheFullKey() {
        let before = keys(searchText: "a")
        let after = keys(searchText: "ab")
        #expect(before.catalog == after.catalog)
        #expect(before.full != after.full)
    }

    @Test func clearingSearchAlsoMovesOnlyTheFullKey() {
        let typed = keys(searchText: "abc")
        let cleared = keys(searchText: "")
        #expect(typed.catalog == cleared.catalog)
        #expect(typed.full != cleared.full)
    }

    @Test func catalogInputChangesMoveBothKeys() {
        let base = keys(searchText: "abc")
        let byEpoch = keys(searchText: "abc", epoch: 1)
        #expect(byEpoch.catalog != base.catalog)
        #expect(byEpoch.full != base.full)

        let byCount = keys(searchText: "abc", filmsCount: 101)
        #expect(byCount.catalog != base.catalog)
        #expect(byCount.full != base.full)

        let byToggle = keys(searchText: "abc", hideUnplayable: false)
        #expect(byToggle.catalog != base.catalog)
        #expect(byToggle.full != base.full)
    }
}
