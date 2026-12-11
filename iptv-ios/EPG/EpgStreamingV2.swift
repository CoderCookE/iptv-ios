// EpgStreamingV2.swift
//
// The guide file is a file (Dec 10, 2026, the next
// jetsam candidate named the same night the playlist
// load got this treatment). Before: whole Data, a
// whole gunzip copy beside it, XMLParser(data:) twice,
// every in-window programme accumulated in one array,
// then a second partitioned copy by tier - a big guide
// plausibly 100-300 MB of XML plus programme values on
// top of whatever the Guide held, on a 2 GB TV, in a
// stale-guide refresh right after a load.
//
// Now: the download lands on disk, gzip inflates window
// by window to a second file, the channel index and the
// programmes stream off that file, and programmes spill
// to one small file per commit tier as they are parsed.
// The spill is what keeps favorites-first honest without
// holding the guide: XMLTV order is the panel's, commit
// order is Eric's, and disk is where the difference
// lives. Peak here is a parse batch, a tier buffer and
// two file windows - single-digit megabytes, whatever
// the panel sends (estimate; the shape is the point).
//
// No checkpoint, stated plainly: a guide is one file on
// a 30-minute throttle, a kill mid-parse leaves the old
// programmes whole (nothing is deleted until the parse
// has succeeded and a tier commits), a kill mid-commit
// leaves committed tiers new and unreached tiers
// yesterday's, and the next refresh re-downloads. That
// is the resume honesty a guide needs; byte-offset
// resume inside XMLTV would be machinery for its own
// sake.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only. The zlib loop is the in-memory
// gunzip's, windowed - it is the piece to watch in the
// first real build.

import Foundation
import zlib

nonisolated enum EpgFileV2 {
    static let windowBytes = 256 * 1024

    /// Gzip magic off the head of the file, two bytes.
    static func isGzip(fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 2)) ?? Data()
        return head.count == 2 && head[0] == 0x1f && head[1] == 0x8b
    }

    /// Inflate file to file in windows. Returns false on
    /// any decode or IO failure, leaving the caller to
    /// keep yesterday's guide.
    static func gunzip(from source: URL, to destination: URL) -> Bool {
        guard let input = try? FileHandle(forReadingFrom: source) else {
            return false
        }
        defer { try? input.close() }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let output = try? FileHandle(forWritingTo: destination) else {
            return false
        }
        defer { try? output.close() }

        var stream = z_stream()
        guard inflateInit2_(
            &stream, 47, ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
        defer { inflateEnd(&stream) }

        var inData = Data()
        var inOffset = 0
        var inputDone = false
        var outChunk = [UInt8](repeating: 0, count: windowBytes)
        while true {
            if stream.avail_in == 0, !inputDone {
                inData = (try? input.read(upToCount: windowBytes)) ?? Data()
                inOffset = 0
                if inData.isEmpty { inputDone = true }
                stream.avail_in = uInt(inData.count)
            }
            if stream.avail_in == 0, inputDone { return false }
            var produced = 0
            var status: Int32 = Z_OK
            let consumedBefore = Int(stream.avail_in)
            inData.withUnsafeBytes { srcRaw in
                guard let src = srcRaw.baseAddress?
                    .assumingMemoryBound(to: UInt8.self) else { return }
                stream.next_in = UnsafeMutablePointer(
                    mutating: src.advanced(by: inOffset))
                outChunk.withUnsafeMutableBufferPointer { outBuf in
                    guard let base = outBuf.baseAddress else { return }
                    stream.next_out = base
                    stream.avail_out = uInt(windowBytes)
                    status = inflate(&stream, Z_NO_FLUSH)
                    produced = windowBytes - Int(stream.avail_out)
                }
            }
            inOffset += consumedBefore - Int(stream.avail_in)
            if produced > 0 {
                output.write(Data(outChunk[0..<produced]))
            }
            if status == Z_STREAM_END { return true }
            if status != Z_OK && status != Z_BUF_ERROR { return false }
            if produced == 0, stream.avail_in == 0, inputDone { return false }
            if produced == 0, status == Z_BUF_ERROR, inputDone { return false }
        }
    }
}

/// One commit tier's programmes, on disk: JSON batches,
/// one per line, appended as the parser hands them out
/// and read back a window at a time at commit. A tier
/// nobody wrote has no file.
nonisolated final class EpgTierSpillV2 {
    let directory: URL
    private var buffers: [Int: [EpgProgrammeEntryV2]] = [:]
    private var handles: [Int: FileHandle] = [:]
    private let encoder = JSONEncoder()
    static let flushAt = 1_000

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("epg-spill-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
    }

    func fileURL(tier: Int) -> URL {
        directory.appendingPathComponent("tier-\(tier).jsonl")
    }

    func add(_ entry: EpgProgrammeEntryV2, tier: Int) {
        buffers[tier, default: []].append(entry)
        if buffers[tier]?.count ?? 0 >= Self.flushAt { flush(tier: tier) }
    }

    func finishWriting() {
        for tier in Array(buffers.keys) { flush(tier: tier) }
        for handle in handles.values { try? handle.close() }
        handles = [:]
    }

    private func flush(tier: Int) {
        guard let batch = buffers[tier], !batch.isEmpty else { return }
        buffers[tier] = []
        if handles[tier] == nil {
            FileManager.default.createFile(
                atPath: fileURL(tier: tier).path, contents: nil)
            handles[tier] = try? FileHandle(forWritingTo: fileURL(tier: tier))
        }
        guard let handle = handles[tier],
              let data = try? encoder.encode(batch) else { return }
        handle.write(data)
        handle.write(Data([0x0A]))
    }

    /// A tier's batches, read in windows so a batch line
    /// straddling a window is carried, never cut.
    func readBatches(
        tier: Int, windowBytes: Int = EpgFileV2.windowBytes,
        _ body: ([EpgProgrammeEntryV2]) throws -> Void
    ) throws {
        guard let handle = try? FileHandle(
            forReadingFrom: fileURL(tier: tier)) else { return }
        defer { try? handle.close() }
        let decoder = JSONDecoder()
        var carry = Data()
        while true {
            let window = (try? handle.read(upToCount: windowBytes)) ?? Data()
            if window.isEmpty { break }
            carry.append(window)
            while let newline = carry.firstIndex(of: 0x0A) {
                let line = carry[carry.startIndex..<newline]
                carry.removeSubrange(carry.startIndex...newline)
                if !line.isEmpty,
                   let batch = try? decoder.decode(
                       [EpgProgrammeEntryV2].self, from: Data(line)) {
                    try body(batch)
                }
            }
        }
        if !carry.isEmpty,
           let batch = try? decoder.decode(
               [EpgProgrammeEntryV2].self, from: carry) {
            try body(batch)
        }
    }

    func discard() {
        for handle in handles.values { try? handle.close() }
        handles = [:]
        try? FileManager.default.removeItem(at: directory)
    }
}
