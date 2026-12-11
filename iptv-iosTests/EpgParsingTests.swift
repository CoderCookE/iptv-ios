// EpgParsingTests.swift
//
// Milestone 8 of the rebuild (docs/REBUILD.md B.7): the
// XMLTV parser's rules, ported from v1's EpgParser and
// pinned against a FIXED clock (the parser takes `now`),
// so the window rule is tested at its exact boundaries
// rather than approximately:
//   - only programmes overlapping [now-1h, now+12h) are
//     kept (end strictly after the window start, start
//     strictly before the window end);
//   - channel ids are normalised — "@…" stripped — in
//     programme entries AND in the channel index, and the
//     normalisation is the ingest layer's one spelling
//     (IngestProjection.tvgKey), so the two can never
//     drift;
//   - a programme with no title is dropped;
//   - the channel index reads the <channel> head only;
//   - gzip data (the fixture below is the same XML,
//     gzipped) parses identically to plain XML, and
//     garbage parses to nothing — never a throw.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct EpgParsingTests {

    /// 2026-12-09 17:00:00 UTC — the fixtures' "now".
    private static let now = Date(timeIntervalSince1970: 1_796_835_600)

    private static let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tv>
        <channel id="ABC.us@SD"><display-name>ABC US</display-name></channel>
        <channel id="XYZ.us"><display-name>XYZ</display-name></channel>
        <programme start="20261209163000 +0000" stop="20261209173000 +0000" channel="ABC.us@SD"><title>Now Show</title><desc>Live now</desc></programme>
        <programme start="20261209150000 +0000" stop="20261209155900 +0000" channel="ABC.us@SD"><title>Old Show</title></programme>
        <programme start="20261210060000 +0000" stop="20261210070000 +0000" channel="ABC.us@SD"><title>Far Future</title></programme>
        <programme start="20261209200000 +0000" stop="20261209210000 +0000" channel="XYZ.us"><title>Evening Show</title></programme>
        <programme start="20261209180000 +0000" stop="20261209190000 +0000" channel="ABC.us@SD"><desc>No title here</desc></programme>
        </tv>
        """

    /// The same XML, gzipped (generated once, embedded —
    /// the test target has no compressor).
    private static let gzippedBase64 = """
        H4sIAAAAAAACA5VTTW+DMAy971dEuU4thglapED3yWnqDrTStlsEUUGCBCWBbv9+gVZVqQqjl0j2\
        k/3esx2y+ikL1DCpcsEDbM8BI8YTkeZ8F+DtJpot8Sq8I7oxT5JRzlmB8jTAT88v81o9xq84JGmu\
        qoL+zjgtWWgAtI2J1UsS61h70eXz69t0uWxhsiP1lRQ7ScuSIaWp1AF2wPFsB3zbewAAdG8e40Jp\
        UZ1hi3Ps2KzvQue6YOFa7FGciT2xDjFJmUrC97xhiLfZLiTWScSoIBeGBbmuP0nQR5H2BU3htgG8\
        IW6DLWDaMCIqUVTrWrKb2MF3YNh5K+AK++kUDkRvDePmBm+3bka7HBm7/6/1bsNrgTpOlLHW/JWt\
        W+2X+AOBJuruPwMAAA==
        """

    @Test func parsesOnlyTheUsefulWindow() {
        let entries = EpgParserV2.parse(data: Data(Self.xml.utf8), now: Self.now)
        #expect(entries.count == 2)

        let nowShow = entries.first { $0.title == "Now Show" }
        #expect(nowShow?.channelId == "ABC.us")
        #expect(nowShow?.desc == "Live now")
        #expect(nowShow?.start == Self.now.addingTimeInterval(-1800))
        #expect(nowShow?.end == Self.now.addingTimeInterval(1800))

        let evening = entries.first { $0.title == "Evening Show" }
        #expect(evening?.channelId == "XYZ.us")
        #expect(evening?.start == Self.now.addingTimeInterval(3 * 3600))
        #expect(evening?.end == Self.now.addingTimeInterval(4 * 3600))
    }

    @Test func windowBoundariesAreStrict() {
        // A programme ending exactly AT the window start
        // is over; one starting exactly AT the window end
        // is not yet useful. One straddling the window
        // start is kept.
        let boundaryXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <tv>
            <channel id="ABC.us"><display-name>ABC</display-name></channel>
            <programme start="20261209153000 +0000" stop="20261209160000 +0000" channel="ABC.us"><title>Ends At Start</title></programme>
            <programme start="20261210050000 +0000" stop="20261210060000 +0000" channel="ABC.us"><title>Starts At End</title></programme>
            <programme start="20261209160000 +0000" stop="20261209163000 +0000" channel="ABC.us"><title>Straddler</title></programme>
            </tv>
            """
        let entries = EpgParserV2.parse(data: Data(boundaryXML.utf8), now: Self.now)
        #expect(entries.map(\.title) == ["Straddler"])
    }

    @Test func channelIndexReadsTheDeclaredChannelsNormalised() {
        let ids = EpgParserV2.parseChannelIds(data: Data(Self.xml.utf8))
        #expect(ids == ["ABC.us", "XYZ.us"])
    }

    @Test func gzippedGuideParsesIdentically() throws {
        let data = try #require(Data(base64Encoded: Self.gzippedBase64))
        #expect(EpgParserV2.isGzip(data))
        let entries = EpgParserV2.parse(data: data, now: Self.now)
        #expect(entries.map(\.title) == ["Now Show", "Evening Show"])
        #expect(EpgParserV2.parseChannelIds(data: data) == ["ABC.us", "XYZ.us"])
    }

    @Test func garbageParsesToNothing() {
        let junk = Data("this is not a guide at all".utf8)
        #expect(EpgParserV2.parse(data: junk, now: Self.now).isEmpty)
        #expect(EpgParserV2.parseChannelIds(data: junk).isEmpty)
        #expect(EpgParserV2.parse(data: Data(), now: Self.now).isEmpty)
    }

    @Test func timestampsParseWithAndWithoutZone() {
        let zoned = EpgParserV2.parseTimestamp("20261209163000 +0000")
        #expect(zoned == Self.now.addingTimeInterval(-1800))
        // A +0100 timestamp is the same instant an hour
        // later on the clock face.
        let offset = EpgParserV2.parseTimestamp("20261209173000 +0100")
        #expect(offset == Self.now.addingTimeInterval(-1800))
        // No zone: read as UTC.
        let plain = EpgParserV2.parseTimestamp("20261209163000")
        #expect(plain == Self.now.addingTimeInterval(-1800))
        #expect(EpgParserV2.parseTimestamp("not a timestamp") == nil)
        #expect(EpgParserV2.parseTimestamp("") == nil)
    }

    @Test func normalisationIsTheIngestLayersOneSpelling() {
        // The drift guard: whatever the parser produces
        // for a guide id, the channel ingest stamps the
        // same value into ChannelV2.tvgKey.
        for raw in ["ABC.us@SD", "ABC.us", "a@b@c", "@SD", ""] {
            #expect(EpgParserV2.normalizeChannelId(raw)
                        == IngestProjection.tvgKey(tvgId: raw))
        }
        #expect(EpgParserV2.normalizeChannelId("ABC.us@SD") == "ABC.us")
    }
}

/// Guide-to-playlist matching (Dec 10, 2026 - "Guide
/// matched 2,128 of 23,596"): exact first, then only
/// unambiguous id variants and display names. Every test
/// here is as much about what must NOT match: wrong
/// programmes are worse than Unknown. All ids and names
/// invented.
@Suite(.serialized)
struct EpgMatchLogicTests {
    private func channel(_ key: String, _ name: String, _ tvg: String = "")
        -> EpgChannelCandidateV2 {
        EpgChannelCandidateV2(key: key, name: name, tvgKey: tvg)
    }
    private func guide(_ id: String, _ name: String = "") -> EpgGuideChannelV2 {
        EpgGuideChannelV2(id: id, displayName: name)
    }

    @Test func exactWinsAndSiblingsShare() {
        let result = EpgMatchLogicV2.match(
            channels: [channel("a", "US ABC New York", "ABC.us"),
                       channel("b", "US ABC New York HD", "ABC.us")],
            guide: [guide("ABC.us", "ABC New York")])
        #expect(result.exactCount == 2)
        #expect(result.guideIdByChannelKey == ["a": "ABC.us", "b": "ABC.us"])
    }

    @Test func idVariantCaseAndPunctuationOnly() {
        let result = EpgMatchLogicV2.match(
            channels: [channel("a", "Whatever", "abc-us"),
                       channel("b", "Other", "xyz.ca")],
            guide: [guide("ABC.us"), guide("XYZ.us")])
        #expect(result.guideIdByChannelKey["a"] == "ABC.us")
        #expect(result.idVariantCount == 1)
        // Country is identity: xyz.ca never takes XYZ.us.
        #expect(result.guideIdByChannelKey["b"] == nil)
    }

    @Test func ambiguousVariantMatchesNothing() {
        let result = EpgMatchLogicV2.match(
            channels: [channel("a", "One", "abc us")],
            guide: [guide("ABC.us"), guide("abc-us")])
        #expect(result.guideIdByChannelKey.isEmpty)
    }

    @Test func nameMatchFoldsCountryQualityAndAccents() {
        let result = EpgMatchLogicV2.match(
            channels: [channel("a", "US ABC New York FHD"),
                       channel("b", "FR Cinéma Plus HD")],
            guide: [guide("wabc.us", "ABC New York"),
                    guide("cinema.fr", "Cinema Plus")])
        #expect(result.guideIdByChannelKey["a"] == "wabc.us")
        #expect(result.guideIdByChannelKey["b"] == "cinema.fr")
        #expect(result.byNameCount == 2)
        // No tvgKey of its own: programmes land under the
        // guide id the ingest stamps onto the row.
        let stored = EpgMatchLogicV2.storedKeysByGuideId(
            channels: [channel("a", "US ABC New York FHD")], result: result)
        #expect(stored["wabc.us"] == ["wabc.us"])
    }

    @Test func collidingNamesAreNeverGuessed() {
        // US and CA fold together; East/West do not fold at
        // all. Neither pair may be guessed from one guide row.
        let collide = EpgMatchLogicV2.match(
            channels: [channel("a", "US Movie Channel"),
                       channel("b", "CA Movie Channel")],
            guide: [guide("movie.us", "Movie Channel")])
        #expect(collide.guideIdByChannelKey.isEmpty)
        let coasts = EpgMatchLogicV2.match(
            channels: [channel("a", "US Drama East"),
                       channel("b", "US Drama West")],
            guide: [guide("drama.us", "Drama")])
        #expect(coasts.guideIdByChannelKey.isEmpty)
    }

    @Test func claimedGuideIsNeverReusedByName() {
        let result = EpgMatchLogicV2.match(
            channels: [channel("a", "US ABC New York", "ABC.us"),
                       channel("b", "ABC New York")],
            guide: [guide("ABC.us", "ABC New York")])
        #expect(result.guideIdByChannelKey == ["a": "ABC.us"])
    }

    @Test func countsExplainTheHeadline() {
        let result = EpgMatchLogicV2.match(
            channels: [channel("a", "A Channel", "a.us"),
                       channel("b", "B Channel"),
                       channel("c", "C Channel", "c.us")],
            guide: [guide("a.us", "A Channel"), guide("z.us", "Z Channel")])
        #expect(result.channelsWithId == 2)
        #expect(result.guideChannelCount == 2)
        #expect(result.exactCount == 1)
    }

    @Test func channelIndexCarriesFirstDisplayName() {
        let xml = """
            <tv><channel id="wabc.us"><display-name>ABC New York</display-name>\
            <display-name>7</display-name></channel>\
            <programme start="20261209163000 +0000" stop="20261209173000 +0000" \
            channel="wabc.us"><title>Show</title></programme></tv>
            """
        let index = EpgParserV2.parseChannelIndex(data: Data(xml.utf8))
        #expect(index == [EpgGuideChannelV2(id: "wabc.us", displayName: "ABC New York")])
    }

    @Test func verdictSaysWhy() {
        let line = GuideEpgLoadingV2.verdict(
            matched: 2_128, total: 23_596, loading: [], failed: [],
            guideLess: [], guideListed: 2_400, withoutGuideId: 19_000,
            matchedByNameOrVariant: 312)
        #expect(line?.contains("the guides list") == true)
        #expect(line?.contains("carry no guide id") == true)
        #expect(line?.contains("matched by name or id spelling") == true)
        // Unknown facts are omitted, never zero-claimed.
        let bare = GuideEpgLoadingV2.verdict(
            matched: 1, total: 2, loading: [], failed: [], guideLess: [])
        #expect(bare?.contains("guides list") == false)
    }
}
