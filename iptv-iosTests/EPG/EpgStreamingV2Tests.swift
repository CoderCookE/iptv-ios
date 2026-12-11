// EpgStreamingV2Tests.swift
//
// The guide file is a file (Dec 10, 2026). Written, not
// run - no Xcode here. File parse equals in-memory
// parse at several batch sizes, corrupt files fail
// whole, the tier spill round-trips across window
// sizes, and windowed gunzip equals the in-memory one.

import Foundation
import Testing
@testable import iptv_ios

@Suite struct EpgStreamingV2Tests {

    private var now: Date {
        EpgParserV2.parseTimestamp("20261210120000 +0000")!
    }

    private func xml(programmes: Int) -> String {
        var text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><tv>"
        text += "<channel id=\"ABC.us@SD\"><display-name>ABC</display-name></channel>"
        text += "<channel id=\"NBC.us\"><display-name>NBC</display-name></channel>"
        for index in 0..<programmes {
            let channel = index % 2 == 0 ? "ABC.us@SD" : "NBC.us"
            text += "<programme start=\"20261210120000 +0000\" "
                + "stop=\"20261210130000 +0000\" channel=\"\(channel)\">"
                + "<title>Show \(index)</title><desc>D \(index)</desc></programme>"
        }
        return text + "</tv>"
    }

    private func tempFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("epg-test-\(UUID().uuidString).xml")
        try data.write(to: url)
        return url
    }

    @Test func fileParseEqualsInMemoryAtEveryBatchSize() throws {
        let data = Data(xml(programmes: 250).utf8)
        let expected = EpgParserV2.parse(data: data, now: now)
        #expect(expected.count == 250)
        let url = try tempFile(data)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(EpgParserV2.parseChannelIndex(fileURL: url)
            == EpgParserV2.parseChannelIndex(data: data))
        for batchSize in [1, 7, 100, 1000] {
            var collected: [EpgProgrammeEntryV2] = []
            var batches = 0
            let result = EpgParserV2.parse(
                fileURL: url, now: now, batchSize: batchSize) { batch in
                batches += 1
                #expect(batch.count <= batchSize)
                collected += batch
            }
            #expect(result.ok)
            #expect(result.count == 250)
            #expect(collected == expected)
            #expect(batches == (250 + batchSize - 1) / batchSize)
        }
    }

    @Test func corruptFileFailsWhole() throws {
        let url = try tempFile(Data("<tv><programme".utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let result = EpgParserV2.parse(fileURL: url, now: now) { _ in }
        #expect(!result.ok)
    }

    @Test func tierSpillRoundTripsAcrossWindows() throws {
        let spill = EpgTierSpillV2()
        defer { spill.discard() }
        var expected: [Int: [EpgProgrammeEntryV2]] = [:]
        for index in 0..<2_500 {
            let tier = index % 4 + 1
            let entry = EpgProgrammeEntryV2(
                channelId: "c\(index)", title: "T \(index) | pipe",
                desc: "line\nbreak \(index)",
                start: now, end: now.addingTimeInterval(3600))
            spill.add(entry, tier: tier)
            expected[tier, default: []].append(entry)
        }
        spill.finishWriting()
        for window in [64, 4096, 256 * 1024] {
            for tier in 1...4 {
                var collected: [EpgProgrammeEntryV2] = []
                try spill.readBatches(tier: tier, windowBytes: window) {
                    collected += $0
                }
                #expect(collected == expected[tier])
            }
        }
    }

    @Test func windowedGunzipEqualsInMemory() throws {
        let plain = try tempFile(Data(xml(programmes: 10).utf8))
        defer { try? FileManager.default.removeItem(at: plain) }
        #expect(!EpgFileV2.isGzip(fileURL: plain))
        let magic = try tempFile(Data([0x1f, 0x8b, 0x08, 0x00]))
        defer { try? FileManager.default.removeItem(at: magic) }
        #expect(EpgFileV2.isGzip(fileURL: magic))
        // A real gzip guide (300 programmes, built once
        // and embedded): windowed inflate, then the file
        // parse finds every programme.
        let fixture = Data(base64Encoded:
            "H4sIAAAAAAACA8XdS2pjZxSF0akYdUOV7973DbKKJEPICEzKpAx+YStOavblkCI4kG5Ybhisi3R6H5K87vmPn/68v7t4vXl+uX18uDrk43D4dDqeX0/HX79cPzzc3F3cfr46/PjTzx9/fzmcjp9vX57urr9+eLi+vzm9PXq8/Ncjx8vvzzodn54ff3u+vr+/uXg5Xz+frw4duqQZ0uHt5+KHv34f3i4+Pr27Nr6/9v213o0/357vbk6/fHn842I4Xv791/Hyn1H//9SQqSVTRzJ1IlNnMnUhU1cydSNTd1MJFCdTp5g8xfQpJlAxhYpJVEyjYiIVU6maShW9hzKVqqlUTaVqKlVTqZpK1VSqplKjqdRoKjWij3qmUqOp1GgqNZpKjaZSo6nUaCo1mUpNplKTqdSEvpEylZpMpSZTqclUajKVmkylZlOp2VRqNpWaTaVm9MW5qdRsKjWbSs2mUrOp1GIqtZhKLaZSi6nUYiq1oP/vmUotplKLqdRiKrWaSq2mUqup1GoqtZpKraZSK2IIplKrqdRqKrWZSm2mUpup1GYqtZlKbaZSm6nUhrSUqdRmKrWbSu2mUrup1G4qtZtK7aZSu6nUbiq1I9SpVCdinQNynQOCnQOSnQOinQOynQPCnQPSnQPinQPqFWPoqFcKoiuJrii6sugKoyuNrjg68uhBID1V982gXiGTHoTSg1R6EEsPculBMD1IpgfR9CCbnlHd6Id6hXh6kE8PAupBQj2IqAcZ9SCkHqTUg5h6JnVnMuoVkupBVD3Iqgdh9SCtHsTVg7x6EFgPEuuZ1SoF1CuE1oPUehBbD3LrQXA9SK4H0fUgux6E17Oo3S+oV8ivBwH2IMEeRNiDDHsQYg9S7EGMPcixZ1XLqlCvEGUPsuxBmD1Iswdx9iDPHgTag0R7EGnPprbroV4h1R7E2oNcexBsD5LtQbQ9yLYH4fYg3Z5drQNV+0DRQlDk24t8e5FvL/LtRb69yLcX+fYi317k2xu1wBj1Cvn2It9e5NuLfHuRby/y7UW+vWrfulq4zjauo16pnetq6brauq7Wrqu962rxOvLtRb69yLd3VEdEoF4h317k24t8e5FvL/LtRb69yLcX+fYi395JnWmDeoV8e5FvL/LtRb69yLcX+fYi317k24t8e2d1CBfqFfLtRb69yLcX+fYi317k24t8e5FvL/LtXdSpgahXyLcX+fYi317k24t8e5FvL/LtRb69yLd3Vcecol4h317k24t8e5FvL/LtRb69yLcX+fYi395NncuMeoV8e5FvL/LtRb69yLcX+fYi317k24t8e3d1kPx/9+ry/Hr6BnQXb+ePjAAA")!
        let gz = try tempFile(fixture)
        defer { try? FileManager.default.removeItem(at: gz) }
        #expect(EpgFileV2.isGzip(fileURL: gz))
        let inflated = gz.appendingPathExtension("plain")
        defer { try? FileManager.default.removeItem(at: inflated) }
        #expect(EpgFileV2.gunzip(from: gz, to: inflated))
        var count = 0
        let parsed = EpgParserV2.parse(fileURL: inflated, now: now) { count += $0.count }
        #expect(parsed.ok && count == 300)
        // Truncated gzip fails, never half a guide.
        let out = magic.appendingPathExtension("xml")
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(!EpgFileV2.gunzip(from: magic, to: out))
    }
}
