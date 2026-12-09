// EpisodeLabelTests.swift
//
// Tests for VodParser.episodeLabel — the DISPLAY-ONLY
// episode marker extraction (VodParser.swift). Eric's
// catalog writes episode markers spaced ("S01 E04"), which
// episodeMarker — the identity scan inside mergeKey —
// does not recognise (it wants the contiguous "s01e04");
// the label exists so FilmCard can show the distinguisher
// the card's two-line title truncates away, without
// touching any stored key.

import Testing
@testable import iptv_ios

struct EpisodeLabelTests {

    /// The spaced form, as stored throughout the catalog:
    /// the label is found and canonicalised.
    @Test func spacedMarkerIsFound() {
        #expect(VodParser.episodeLabel(in: "ABC Monsters (2015) S01 E04") == "S01 E04")
        #expect(VodParser.episodeLabel(in: "Aikatsu! (2012) S01 E08") == "S01 E08")
    }

    /// The screenshot's case: a long show name whose episode
    /// segment is still in the title — the label recovers it
    /// whole, so the card can show it on the meta line.
    @Test func longShowNameKeepsItsEpisode() {
        #expect(VodParser.episodeLabel(
            in: "A Pillow Case of Mystery (2006) S01 E01") == "S01 E01")
        #expect(VodParser.episodeLabel(
            in: "A Pillow Case of Mystery (2006) S01 E20") == "S01 E20")
    }

    /// The contiguous form is recognised too, and shown in
    /// the same canonical spaced form.
    @Test func contiguousMarkerIsCanonicalised() {
        #expect(VodParser.episodeLabel(in: "Some Show S01E04") == "S01 E04")
        #expect(VodParser.episodeLabel(in: "some show s12e10") == "S12 E10")
    }

    /// Single-digit season/episode keep their digits as-is.
    @Test func singleDigits() {
        #expect(VodParser.episodeLabel(in: "Show S1 E2") == "S1 E2")
    }

    /// No marker, no label — films and marker-less titles
    /// are untouched.
    @Test func noMarkerNoLabel() {
        #expect(VodParser.episodeLabel(in: "A Most Annoying Island") == nil)
        #expect(VodParser.episodeLabel(in: "'The Navigator' (1924)") == nil)
        #expect(VodParser.episodeLabel(in: "Seven Days (1998)") == nil)
    }

    /// The identity scan's backtracking discipline is kept:
    /// three season digits are not a marker, spaced or not.
    @Test func threeDigitSeasonIsNotAMarker() {
        #expect(VodParser.episodeLabel(in: "Show S123E01") == nil)
        #expect(VodParser.episodeLabel(in: "Show S123 E01") == nil)
    }

    /// Identity is NOT widened by the label: mergeKey and
    /// episodeMarker keep their frozen answers for the
    /// spaced form (stored keys and resume rows depend on
    /// them) — episodes still key apart because the full
    /// title, episode segment included, is in the key.
    @Test func identityAnswersAreUnchanged() {
        #expect(VodParser.episodeMarker(in: "abc monsters (2015) s01 e04") == nil)
        #expect(VodParser.mergeKey(title: "ABC Monsters (2015) S01 E04", year: 0)
            != VodParser.mergeKey(title: "ABC Monsters (2015) S01 E26", year: 0))
    }
}
