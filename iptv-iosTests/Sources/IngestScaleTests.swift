// IngestScaleTests.swift
//
// M11d scale fix, Eric's 1,215,433-entry panel at
// CI size: chunking and progress move, a first load
// into an empty store and a no-op refresh agree, a
// cancelled run keeps committed chunks and resumes,
// and nothing runs on the main thread — the stored
// check included (the sessions' probes record it).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct IngestScaleTests {
    /// Live + film entries, more than two chunks.
    private func bigText(channels: Int, films: Int) -> String {
        var text = "#EXTM3U\n"
        for i in 0..<channels {
            text += "#EXTINF:-1 tvg-id=\"ch\(i).example\" group-title=\"News\",Channel \(i)\n"
            text += "https://edge.example/live/\(i).m3u8\n"
        }
        for i in 0..<films {
            text += "#EXTINF:-1 group-title=\"Movies\",Film \(i) (2001)\n"
            text += "https://cdn.example/movie/\(i).mp4\n"
        }
        return text
    }

    private func input() -> IngestPlaylistInput {
        IngestPlaylistInput(slug: "panel", kind: .both)
    }

    @Test("Chunks commit with moving progress; refresh is a no-op diff")
    func chunksAndNoOp() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = IngestService(container: container)
        let text = bigText(channels: 12_000, films: 12_000)
        let box = ProgressBox()
        let first = try await service.refresh(
            input: input(), text: text,
            progress: { box.record($0) })
        #expect(first.channels.added == 12_000)
        #expect(first.films.added == 12_000)
        #expect(!first.channels.wasIncremental)
        #expect(!first.ranOnMainThread)
        let readings = box.values.filter { $0.phase == .reading }
        #expect(readings.count >= 3)
        #expect(readings.last?.entriesDone == 24_000)
        #expect(readings.last?.entriesTotal == 24_000)
        #expect(box.values.first?.phase == .preparing)
        #expect(box.values.last?.phase == .finishing)

        let second = try await service.refresh(input: input(), text: text)
        #expect(second.channels.added == 0)
        #expect(second.channels.updated == 0)
        #expect(second.channels.removed == 0)
        #expect(second.films.added == 0)
        #expect(second.films.removed == 0)
        #expect(second.channels.wasIncremental)
        #expect(!second.ranOnMainThread)
    }

    @Test("A partial ingest resumes, and the load says what it found")
    func messyMiddle() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = IngestService(container: container)
        // A killed build's partial catalog: some rows,
        // no stamp anywhere ingest can see.
        _ = try await service.refresh(
            input: input(), text: bigText(channels: 300, films: 200))
        let box = ProgressBox()
        let report = try await service.refresh(
            input: input(), text: bigText(channels: 500, films: 500),
            progress: { box.record($0) })
        let reading = box.values.first { $0.phase == .reading }
        #expect(reading?.storedChannelsAtStart == 300)
        #expect(reading?.storedFilmsAtStart == 200)
        #expect(report.channels.added == 200)
        #expect(report.films.added == 300)
        #expect(report.channels.removed == 0)
        // The words a screenshot carries.
        var snap = SourceLoadSnapshotV2(stage: .loadingChannels)
        #expect(SourceLoadPresentationV2.storedText(for: snap) == nil)
        snap.storedChannelsAtStart = 0
        snap.storedFilmsAtStart = 0
        #expect(SourceLoadPresentationV2.storedText(for: snap)?
            .contains("First load") == true)
        snap.storedChannelsAtStart = 300
        #expect(SourceLoadPresentationV2.storedText(for: snap)?
            .contains("300 channels") == true)
    }

    @Test("A smaller refresh removes exactly the vanished keys")
    func staleByKeys() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = IngestService(container: container)
        _ = try await service.refresh(
            input: input(), text: bigText(channels: 100, films: 100))
        let report = try await service.refresh(
            input: input(), text: bigText(channels: 60, films: 40))
        #expect(report.channels.removed == 40)
        #expect(report.films.removed == 60)
        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<ChannelV2>()) == 60)
        #expect(try context.fetchCount(FetchDescriptor<FilmV2>()) == 40)
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [IngestProgressV2] = []
    var values: [IngestProgressV2] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
    func record(_ value: IngestProgressV2) {
        lock.lock(); stored.append(value); lock.unlock()
    }
}
