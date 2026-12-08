// EpgChannelIndexTests.swift
//
// Tests for the EPG channel-index pass (EpgParser.parseChannelIds
// + EpgLoader.markGuideCoverage / programmesToStore):
//
//  - The index pass collects exactly the guide's <channel> ids,
//    normalised the same way programme matching normalises them
//    (an "ABC.us@SD" channel id and an "ABC.us@SD" programme
//    channel land on the same key).
//  - Coverage marking sets hasGuideData on exactly the covered
//    stored channels of the playlist, clears a stale mark for a
//    channel the guide dropped, and never touches another
//    playlist's channels.
//  - The ingest filter stores no programmes for channel ids the
//    playlist doesn't have.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@MainActor
struct EpgChannelIndexTests {

    /// XMLTV fixture: three channels (one with an "@SD" suffix,
    /// one with no programmes at all), programmes for two of
    /// them plus one for a channel nobody stores.
    private func fixtureXML(now: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss +0000"
        let start = formatter.string(from: now.addingTimeInterval(-600))
        let stop = formatter.string(from: now.addingTimeInterval(1800))
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tv>
          <channel id="ABC.us@SD"><display-name>ABC</display-name></channel>
          <channel id="XYZ.us"><display-name>XYZ</display-name></channel>
          <channel id="NoProg.us"><display-name>No Programmes</display-name></channel>
          <programme start="\(start)" stop="\(stop)" channel="ABC.us@SD"><title>News</title></programme>
          <programme start="\(start)" stop="\(stop)" channel="XYZ.us"><title>Show</title></programme>
          <programme start="\(start)" stop="\(stop)" channel="Ghost.us"><title>Ghost</title></programme>
        </tv>
        """
        return Data(xml.utf8)
    }

    @Test func indexPassCollectsExactlyTheCoveredIds() {
        let ids = EpgParser.parseChannelIds(data: fixtureXML(now: Date()))
        #expect(ids == ["ABC.us", "XYZ.us", "NoProg.us"])
    }

    @Test func indexNormalisationMatchesProgrammeMatching() {
        let data = fixtureXML(now: Date())
        let ids = EpgParser.parseChannelIds(data: data)
        let entries = EpgParser.parse(data: data)
        // The ABC programme's channel ("ABC.us@SD") normalises
        // to the same key the index collected for its <channel>.
        let abc = entries.first { $0.title == "News" }
        #expect(abc?.channelId == "ABC.us")
        #expect(ids.contains(abc?.channelId ?? ""))
        // Every stored-channel programme id is in the index;
        // the ghost programme's id is not a covered channel.
        #expect(entries.contains { $0.channelId == "Ghost.us" })
        #expect(!ids.contains("Ghost.us"))
    }

    @Test func indexPassOnGarbageIsEmpty() {
        #expect(EpgParser.parseChannelIds(data: Data("not xml".utf8)).isEmpty)
        #expect(EpgParser.parseChannelIds(data: Data()).isEmpty)
    }

    // MARK: - Coverage marking

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([GuideChannel.self, UserPlaylist.self, EpgProgramme.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    private func channel(
        _ key: String, slug: String, tvgId: String, hasGuideData: Bool
    ) -> GuideChannel {
        GuideChannel(
            key: key, playlistSlug: slug, name: key, tvgId: tvgId,
            streamURL: "https://x/\(key).m3u8", hasGuideData: hasGuideData)
    }

    @Test func coverageMarksExactlyTheCoveredChannelsAndClearsStale() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let playlist = UserPlaylist(slug: "p1", name: "P1", url: "https://x/p1.m3u", kind: .live)
        context.insert(playlist)
        let covered = channel("covered", slug: "p1", tvgId: "ABC.us", hasGuideData: false)
        let stale = channel("stale", slug: "p1", tvgId: "Dropped.us", hasGuideData: true)
        let otherPlaylist = channel("other", slug: "p2", tvgId: "ABC.us", hasGuideData: false)
        context.insert(covered)
        context.insert(stale)
        context.insert(otherPlaylist)
        try context.save()

        EpgLoader.markGuideCoverage(
            coveredChannelIds: ["ABC.us", "XYZ.us"], for: playlist, context: context)

        #expect(covered.hasGuideData)          // listed in the guide
        #expect(!stale.hasGuideData)           // dropped by the guide: stale mark cleared
        #expect(!otherPlaylist.hasGuideData)   // another playlist's channel: untouched
    }

    // MARK: - Ingest skipping

    @Test func ingestStoresNoProgrammesForUnknownChannels() {
        let now = Date()
        func entry(_ id: String) -> EpgProgrammeEntry {
            EpgProgrammeEntry(channelId: id, title: "T", desc: "", start: now, end: now.addingTimeInterval(600))
        }
        let stored = EpgLoader.programmesToStore(
            [entry("ABC.us"), entry("Ghost.us"), entry("XYZ.us")],
            knownChannelIds: ["ABC.us", "XYZ.us"])
        #expect(stored.map(\.channelId) == ["ABC.us", "XYZ.us"])
        #expect(EpgLoader.programmesToStore([entry("Ghost.us")], knownChannelIds: []).isEmpty)
    }
}
