// OriginChoiceTests.swift - written, not run.
import Foundation
import Testing
@testable import iptv_ios

@Suite struct OriginChoiceTests {
    @Test func chosenFirstRestInRankOrder() {
        let origins = ["https://a.example/x.m3u8", "https://b.example/y.m3u8",
                       "https://c.example/z.ts"].map { StreamOrigin(url: $0) }
        let out = OriginChoiceV2.ordered(
            origins, firstHash: OriginChoiceV2.hash(origins[1].url))
        #expect(out.map(\.host) == ["b.example", "a.example", "c.example"])
        #expect(OriginChoiceV2.ordered(origins, firstHash: "nope") == origins)
        #expect(OriginChoiceV2.line(index: 1, origin: origins[1])
            .contains("Source 2"))
    }
    @Test func manualPickIsNamed() {
        var data = ChannelPlayDataV2()
        data.origins = [StreamOrigin(url: "https://a.example/x.m3u8"),
                        StreamOrigin(url: "https://b.example/y.m3u8")]
        let chosen = OriginChoiceV2.choosing(data, origin: data.origins[1])
        #expect(chosen.manualOrigin && chosen.origins.first?.host == "b.example")
    }
}
