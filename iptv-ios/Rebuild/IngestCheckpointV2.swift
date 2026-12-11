// IngestCheckpointV2.swift
//
// A load that survives real life (Eric, Dec 10, 2026:
// "if we quit midload it can't pick back up when come
// back later?"). Before this file the answer was: the
// committed 5,000-entry chunks survived, but nothing on
// disk said a load had been interrupted — a first load
// read "Not loaded" (lastFetchedAt is stamped only on
// success), an interrupted REFRESH read "Loaded" under
// its old stamp, and the next attempt re-downloaded and
// re-parsed the whole 1.2-million-entry file, diffing
// chunk by chunk against what was already in.
//
// Now every playlist load leaves a checkpoint behind
// while it runs, in the app sandbox:
//
//   - a MARKER (small JSON, rewritten atomically at load
//     start and after every committed chunk): which
//     playlist, which work (playlist / guide), the
//     phase, entries done of entries total, the byte
//     offset the next chunk starts at, when the payload
//     was fetched, and a HASH of the playlist's fetch
//     identity (address + kind + sign-in name) — the
//     address itself, which can carry a panel sign-in in
//     its query, is never written here;
//   - the downloaded PAYLOAD, when it fits the size cap,
//     so a resume re-reads no network and re-parses no
//     committed chunk. The payload DOES contain the
//     panel's stream addresses, sign-in segments and
//     all — exactly as the stored catalog rows do — so
//     it lives only in the sandbox, under a hashed
//     filename (no slug, no host, nothing readable in a
//     directory listing), with file protection on iOS,
//     and it is deleted the moment the load completes,
//     is cancelled, or the source is cleared/removed.
//     It is never synced, exported, or logged;
//   - the SEEN KEYS, appended one JSON line per committed
//     chunk. This is the part that makes resume CORRECT
//     rather than merely fast: the diff's deletion pass
//     (finish()) deletes every stored key the refresh did
//     not see, and its duplicate handling distinguishes a
//     key's first sighting (replace this playlist's
//     sources/origins) from a cross-chunk duplicate
//     (merge/union). Skipping committed chunks without
//     their keys would make finish() delete the very rows
//     the interrupted load committed. The marker records
//     the seen file's byte length at checkpoint time, and
//     a resume reads exactly that prefix — so a kill
//     between the seen append and the marker write replays
//     one chunk cleanly instead of trusting half a line.
//
// Order per chunk, and why: rows commit (SwiftData save),
// then seen keys append, then the marker moves. A kill
// anywhere in that sequence resumes at or before the
// chunk, never past rows that did not land.
//
// Stale rule: a payload older than a day is not resumed —
// panel addresses rotate, and finishing yesterday's file
// would stamp it as today's load. The load re-downloads
// and says so. Panel drift INSIDE the window is fine:
// the next refresh reconciles, as it always has. A
// playlist whose address/kind/sign-in changed since the
// marker was written discards the checkpoint outright.
//
// The guide (EPG) gets a marker only, no payload: EPG
// ingest is all-or-nothing per playlist by design
// (coverage, then delete-then-insert programmes), so an
// interrupted guide load is DETECTED and re-run whole,
// and the UI says that plainly instead of leaving
// partial programmes standing under an old stamp.
//
// Everything here is nonisolated value/file work: the
// ingest actor writes checkpoints on its own executor,
// the runner reads markers (small) on the main actor and
// loads a resume payload (large) off it.

import CryptoKit
import Foundation
import SwiftData

/// One diff session's checkpointed counters, so a resumed
/// load's report and empty-parse guard describe the whole
/// load, not just the part after the interruption.
nonisolated struct IngestSessionCheckpointV2: Codable, Equatable, Sendable {
    var added: Int = 0
    var updated: Int = 0
    var processed: Int = 0
    /// Whether rows were stored BEFORE this load began
    /// (nil until the session has prepared). Restored on
    /// resume: re-asking the store would call a first load
    /// "incremental" because its own committed chunks are
    /// in there now.
    var wasIncremental: Bool? = nil
    /// What the source held when the load began, for the
    /// load screen's "already stored" line.
    var storedAtStart: Int? = nil
}

/// The in-progress marker: one per playlist, on disk only
/// while a load is running or interrupted. Its presence
/// at launch IS the interruption detection — a clean
/// finish, a failure, and an explicit Cancel all remove
/// it; a quit or a kill runs no code, so it stays.
nonisolated struct IngestCheckpointV2: Codable, Equatable, Sendable {
    nonisolated enum Work: String, Codable, Sendable {
        case playlist
        case guide
    }

    var version: Int = 1
    var slug: String
    var work: Work
    /// SourceLoadPhaseV2's name at checkpoint time
    /// ("downloading" / "preparing" / "reading" /
    /// "finishing"; "guide" for guide work). A string, so
    /// this file never has to know the centre's enums.
    var phase: String
    /// SHA-256 of the fetch identity (see
    /// IngestCheckpointStoreV2.identityHash). Never the
    /// address itself.
    var identityHash: String
    var startedAt: Date
    /// When the payload was downloaded; nil while the
    /// download itself is the interrupted part.
    var fetchedAt: Date? = nil
    var entriesTotal: Int = 0
    var entriesDone: Int = 0
    /// Byte offset into the payload where the next
    /// uncommitted chunk starts.
    var byteOffset: Int = 0
    var payloadBytes: Int = 0
    var hasPayload: Bool = false
    /// Byte length of the seen-keys file at this
    /// checkpoint (see the file header).
    var seenBytes: Int = 0
    var channels = IngestSessionCheckpointV2()
    var films = IngestSessionCheckpointV2()
    /// True when this marker was SYNTHESISED on the first
    /// launch of the checkpoint build, from a store a
    /// pre-checkpoint build left mid-load (Eric's device,
    /// Dec 10: quit, came back, loading simply never
    /// continued). There is no payload and no offset to
    /// resume from — the stored counts in the session
    /// checkpoints are what the interrupted load left,
    /// and Resume re-downloads and diffs against them.
    var unmarked: Bool = false
    /// The favourites-first pass (FavoritesFirstV2) has
    /// committed for this payload: its keys are in the
    /// seen file, its rows are in the store, and a resume
    /// must not scan the file for the stars again. Nil
    /// when the pass has not run — including every marker
    /// a pre-favourites build wrote, whose resume
    /// therefore runs the pass over the kept payload
    /// before its next chunk, which is safe for the same
    /// reason the pass itself is: the general chunks
    /// still apply every entry. Optional, so an older
    /// marker's JSON (which has no such key) still decodes.
    var favoritesFirstDone: Bool? = nil
    /// Load attempts that ENDED in an error at this
    /// checkpoint (Dec 10, 2026 — Eric's flashing banner:
    /// a checkpoint that fails the same way every launch
    /// must not be auto-resumed forever). Nil on markers
    /// older builds wrote. At the cap the checkpoint is
    /// discarded plainly and the next load downloads
    /// fresh; the error stands on the playlist row either
    /// way, so the stop is never silent.
    var failedAttempts: Int? = nil

    /// Attempts allowed at one checkpoint before it is
    /// discarded rather than resumed again.
    nonisolated static let failedAttemptCap = 3

    /// Whether the marker's own numbers can describe a
    /// real interrupted load. The invariants the ingest
    /// loop maintains by construction: the count never
    /// passes the total, the byte offset never passes
    /// the payload, count and offset move together (the
    /// favourites pass moves neither), and committed
    /// chunks always left seen keys. A marker breaking
    /// one was torn, hand-mangled, or written by a build
    /// whose checkpoint died mid-load — resuming it is
    /// how a load re-chews the same chunks at every
    /// launch and calls it progress.
    var isConsistent: Bool {
        guard entriesDone >= 0, entriesTotal >= 0,
              byteOffset >= 0, seenBytes >= 0, payloadBytes >= 0,
              entriesDone <= entriesTotal
        else { return false }
        guard hasPayload else { return true }
        return payloadBytes > 0 && entriesTotal > 0
            && byteOffset <= payloadBytes
            && (entriesDone == 0) == (byteOffset == 0)
            && (entriesDone == 0 || seenBytes > 0)
    }

    /// The plain sentence the load surfaces show for this
    /// interruption. Counts when there are counts; the
    /// honest general form when the download itself was
    /// cut off or the work is a guide.
    var interruptedText: String {
        switch work {
        case .guide:
            return "Guide load was interrupted — it will reload the guide whole."
        case .playlist:
            if unmarked {
                let stored = (channels.storedAtStart ?? 0)
                    + (films.storedAtStart ?? 0)
                return "A load was interrupted before checkpoints existed — \(stored.formatted()) rows already stored. Resume downloads the playlist again and picks up by diffing against them."
            }
            if entriesTotal > 0, entriesDone > 0 {
                return hasPayload
                    ? "Load interrupted at \(entriesDone.formatted()) of \(entriesTotal.formatted()) entries — Resume picks up there, no re-download."
                    : "Load interrupted at \(entriesDone.formatted()) of \(entriesTotal.formatted()) entries — the file was too large to keep, so Resume downloads it again."
            }
            return "Load was interrupted before the playlist finished downloading."
        }
    }
}

/// What a marker means when a load for its playlist is
/// asked for again. Pure, so the tests pin the table.
nonisolated enum IngestResumeDecisionV2: Equatable, Sendable {
    /// Payload + checkpoint are usable: pick up at the
    /// byte offset, no network.
    case resume
    /// The payload is older than the window: download
    /// fresh, and say so.
    case restartStale
    /// No usable payload (download was interrupted, the
    /// file was over the cap, or the cache was purged /
    /// corrupt): download fresh, and say so.
    case restartNoPayload
    /// The playlist's address/kind/sign-in changed: the
    /// checkpoint describes a different load. Discard it
    /// silently — the user edited the source, that is the
    /// explanation.
    case discardIdentityChanged
    /// The marker's numbers cannot describe a real load,
    /// or this checkpoint already failed its bounded
    /// attempts: discard it whole, download fresh, and
    /// say so. Never resume it again hoping.
    case restartUnusable

    nonisolated static func decide(
        marker: IngestCheckpointV2, identityHash: String,
        payloadUsable: Bool, now: Date
    ) -> IngestResumeDecisionV2 {
        guard marker.identityHash == identityHash else {
            return .discardIdentityChanged
        }
        guard marker.isConsistent,
              (marker.failedAttempts ?? 0)
                < IngestCheckpointV2.failedAttemptCap
        else { return .restartUnusable }
        guard marker.hasPayload, payloadUsable,
              let fetchedAt = marker.fetchedAt
        else { return .restartNoPayload }
        guard now.timeIntervalSince(fetchedAt)
            <= IngestCheckpointStoreV2.resumeWindow
        else { return .restartStale }
        return .resume
    }
}

/// The checkpoint directory and its file work. A value:
/// the runner owns one (injectable, so tests use a temp
/// directory and never touch the app's), and hands it to
/// the ingest actor inside the plan below.
nonisolated struct IngestCheckpointStoreV2: Sendable {
    /// A payload this old is re-downloaded, not resumed.
    nonisolated static let resumeWindow: TimeInterval = 24 * 60 * 60
    /// Payloads over this are not kept (the marker still
    /// tracks progress; Resume re-downloads and says so).
    /// A 1.2-million-entry panel file is a few hundred
    /// megabytes; this leaves generous headroom without
    /// letting one interrupted load squat on the device.
    nonisolated static let payloadCapBytes = 768 * 1024 * 1024

    var directory: URL

    /// The default for a container: the live directory for
    /// the app's store, a throwaway one for an in-memory
    /// store — a test (or preview) must never see, heal, or
    /// clear the real device's checkpoints, and the orphan
    /// sweep would otherwise read "playlist not in this
    /// container" as "playlist gone".
    nonisolated static func `default`(for container: ModelContainer)
        -> IngestCheckpointStoreV2 {
        if container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            return IngestCheckpointStoreV2(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent(
                        "IngestCheckpoints-" + UUID().uuidString,
                        isDirectory: true))
        }
        return .live
    }

    /// Application Support on iOS; Caches on tvOS, whose
    /// sandbox offers little else writable (a purge there
    /// degrades to restartNoPayload, never to a wrong
    /// resume).
    nonisolated static var live: IngestCheckpointStoreV2 {
        #if os(tvOS)
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
        #else
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        #endif
        let root = base ?? FileManager.default.temporaryDirectory
        return IngestCheckpointStoreV2(
            directory: root.appendingPathComponent(
                "IngestCheckpoints", isDirectory: true))
    }

    /// The fetch identity, hashed: address + kind + sign-in
    /// name. Editing any of them makes a checkpoint a
    /// different load's. The secret is not an input — it
    /// lives in the Keychain and never enters a file, even
    /// hashed by us.
    nonisolated static func identityHash(
        address: String, kindRaw: String, authUsername: String
    ) -> String {
        sha256Hex(address + "\u{1}" + kindRaw + "\u{1}" + authUsername)
    }

    nonisolated static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Paths (hashed: a listing names no source)

    private func stem(slug: String) -> String {
        Self.sha256Hex(slug)
    }
    private func markerURL(slug: String) -> URL {
        directory.appendingPathComponent(stem(slug: slug) + ".marker.json")
    }
    func payloadURL(slug: String) -> URL {
        directory.appendingPathComponent(stem(slug: slug) + ".payload")
    }
    private func seenURL(slug: String) -> URL {
        directory.appendingPathComponent(stem(slug: slug) + ".seen")
    }

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
    }

    /// Sandbox file protection where the platform has it:
    /// readable after first unlock (a background resume
    /// must not find its own payload locked), encrypted at
    /// rest before it. tvOS has no file-protection classes.
    private var writingOptions: Data.WritingOptions {
        #if os(iOS)
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        return [.atomic]
        #endif
    }

    // MARK: Marker

    /// Write the marker, bounded retries, and SAY whether
    /// it landed. This used to be a silent `try?` (Dec 10,
    /// 2026): a checkpoint write that failed left the
    /// marker frozen where it was — at 0, for Eric — while
    /// the load ran on in memory, so every relaunch
    /// "resumed" at 0 and re-chewed the same chunks. A
    /// caller checkpointing a load must now stop plainly
    /// when this is false, never run uncheckpointed.
    @discardableResult
    func save(_ marker: IngestCheckpointV2) -> Bool {
        ensureDirectory()
        guard let data = try? JSONEncoder().encode(marker) else { return false }
        for _ in 0..<3 {
            if (try? data.write(to: markerURL(slug: marker.slug),
                                options: writingOptions)) != nil {
                return true
            }
        }
        return false
    }

    func marker(slug: String) -> IngestCheckpointV2? {
        guard let data = try? Data(contentsOf: markerURL(slug: slug)),
              let marker = try? JSONDecoder().decode(
                IngestCheckpointV2.self, from: data),
              marker.version == 1, marker.slug == slug
        else { return nil }
        return marker
    }

    /// Every interrupted load on disk, oldest first — the
    /// launch detection. Markers are small and few (one
    /// per playlist at most); a corrupt one is skipped,
    /// never guessed at.
    func allMarkers() -> [IngestCheckpointV2] {
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: directory.path)) ?? []
        return names
            .filter { $0.hasSuffix(".marker.json") }
            .compactMap { name -> IngestCheckpointV2? in
                guard let data = try? Data(
                        contentsOf: directory.appendingPathComponent(name)),
                      let marker = try? JSONDecoder().decode(
                        IngestCheckpointV2.self, from: data),
                      marker.version == 1
                else { return nil }
                return marker
            }
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// Remove a playlist's checkpoint whole: marker,
    /// payload, seen keys. Completion, failure, explicit
    /// Cancel, Clear catalog and Remove all land here.
    func clear(slug: String) {
        for url in [markerURL(slug: slug), payloadURL(slug: slug),
                    seenURL(slug: slug)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: The one-time unmarked heal

    /// Whether the pre-checkpoint store has already been
    /// examined. One time only, by design: every later
    /// interruption leaves a marker, and re-running the
    /// heuristic would resurrect loads the user explicitly
    /// cancelled (a cancel clears the marker but the
    /// partial rows it committed look exactly like an
    /// unmarked interruption).
    var unmarkedHealDone: Bool {
        FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("unmarked-heal-done").path)
    }

    func markUnmarkedHealDone() {
        ensureDirectory()
        FileManager.default.createFile(
            atPath: directory.appendingPathComponent("unmarked-heal-done").path,
            contents: Data())
    }

    // MARK: Payload

    /// Keep the downloaded playlist for a possible resume.
    /// False when it is over the cap or the write failed —
    /// the load itself proceeds either way; only the
    /// resume gets more expensive, and the marker says
    /// which. Called on the ingest actor, never the main
    /// thread: this can be hundreds of megabytes.
    func writePayload(slug: String, text: String) -> Bool {
        let data = Data(text.utf8)
        guard data.count <= Self.payloadCapBytes else { return false }
        ensureDirectory()
        // A fresh load's seen file starts empty, whatever a
        // previous life left beside the old payload.
        try? FileManager.default.removeItem(at: seenURL(slug: slug))
        do {
            try data.write(to: payloadURL(slug: slug),
                           options: writingOptions)
            return true
        } catch {
            return false
        }
    }

    /// The resume inputs for a marker, validated: the
    /// payload text (exact byte count the marker recorded,
    /// valid UTF-8, offset inside it) and the seen keys
    /// (exactly the marker's prefix, every line whole).
    /// Nil on any disagreement — a corrupt checkpoint
    /// restarts the load, it never improvises one. Large
    /// file work: callers run this off the main actor.
    func resumeInputs(for marker: IngestCheckpointV2)
        -> (text: String, channelKeys: Set<String>, filmKeys: Set<String>)? {
        guard marker.hasPayload,
              let data = try? Data(contentsOf: payloadURL(slug: marker.slug)),
              data.count == marker.payloadBytes,
              marker.byteOffset >= 0, marker.byteOffset <= data.count,
              let text = String(data: data, encoding: .utf8),
              let seen = seenKeys(slug: marker.slug, bytes: marker.seenBytes)
        else { return nil }
        return (text, seen.channels, seen.films)
    }

    /// A fresh download owes a fresh seen file.
    func clearSeen(slug: String) {
        ensureDirectory()
        try? FileManager.default.removeItem(at: seenURL(slug: slug))
    }

    /// The resume inputs as a FILE (Dec 10, 2026 jetsam):
    /// the payload validated by size and offset without
    /// ever being read whole, plus the seen keys. Same
    /// distrust as resumeInputs - any disagreement
    /// restarts the load - minus the whole-file String
    /// that used to be the price of resuming.
    func resumeFile(for marker: IngestCheckpointV2)
        -> (url: URL, channelKeys: Set<String>, filmHashes: Set<UInt64>)? {
        let url = payloadURL(slug: marker.slug)
        guard marker.hasPayload,
              PlaylistFileV2.byteCount(of: url) == marker.payloadBytes,
              marker.byteOffset >= 0,
              marker.byteOffset <= marker.payloadBytes,
              let seen = seenForResume(slug: marker.slug, bytes: marker.seenBytes)
        else { return nil }
        return (url, seen.channels, seen.filmHashes)
    }

    /// The seen file, read line by line in windows, film
    /// keys hashed as they pass: resuming a million-entry
    /// load must not rebuild the million-String set the
    /// load itself no longer holds, nor read the seen
    /// file whole. Channels stay exact strings - tens of
    /// thousands, and their session diffs by key.
    private func seenForResume(slug: String, bytes: Int)
        -> (channels: Set<String>, filmHashes: Set<UInt64>)? {
        if bytes == 0 { return ([], []) }
        let url = seenURL(slug: slug)
        guard PlaylistFileV2.byteCount(of: url) >= bytes,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        if PlaylistFileV2.byteCount(of: url) > bytes,
           let writer = try? FileHandle(forWritingTo: url) {
            try? writer.truncate(atOffset: UInt64(bytes))
            try? writer.close()
        }
        var channels = Set<String>()
        var filmHashes = Set<UInt64>()
        var buffer = Data()
        var remaining = bytes
        func take(_ line: Data) -> Bool {
            if line.isEmpty { return true }
            guard let chunk = try? JSONDecoder().decode(
                SeenChunk.self, from: line) else { return false }
            channels.formUnion(chunk.c)
            for key in chunk.f { filmHashes.insert(KeyHashV2.hash(key)) }
            return true
        }
        while remaining > 0 {
            guard let window = try? handle.read(
                upToCount: min(1024 * 1024, remaining)),
                !window.isEmpty else { return nil }
            remaining -= window.count
            buffer.append(window)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer = Data(buffer.dropFirst(newline + 1))
                guard take(line) else { return nil }
            }
        }
        guard take(buffer) else { return nil }
        return (channels, filmHashes)
    }

    // MARK: Seen keys

    /// One committed chunk's keys, as a JSON line. Keys are
    /// title/id-derived and can carry almost any character
    /// a playlist line can, so they are encoded, never
    /// delimiter-joined.
    private nonisolated struct SeenChunk: Codable {
        var c: [String]
        var f: [String]
    }

    /// Append one committed chunk's keys and return the
    /// file's new byte length — the number the marker then
    /// records. Nil when the append failed; the caller
    /// then stops checkpointing this load rather than
    /// recording a checkpoint whose keys are not there.
    func appendSeen(slug: String, channelKeys: [String],
                    filmKeys: [String]) -> Int? {
        // Bounded retries, then nil — and nil is now a
        // terminal, plainly-reported stop in the ingest,
        // not a silent end to checkpointing (Dec 10: the
        // silent version froze Eric's marker at 0 while
        // chunks committed in memory, so no relaunch ever
        // kept the progress). A retry after a write that
        // landed but failed to sync duplicates one line;
        // the resume unions keys, so that is harmless.
        for _ in 0..<3 {
            if let bytes = appendSeenOnce(
                slug: slug, channelKeys: channelKeys,
                filmKeys: filmKeys) {
                return bytes
            }
        }
        return nil
    }

    private func appendSeenOnce(slug: String, channelKeys: [String],
                                filmKeys: [String]) -> Int? {
        ensureDirectory()
        let url = seenURL(slug: slug)
        if !FileManager.default.fileExists(atPath: url.path) {
            #if os(iOS)
            FileManager.default.createFile(
                atPath: url.path, contents: nil,
                attributes: [.protectionKey:
                    FileProtectionType.completeUntilFirstUserAuthentication])
            #else
            FileManager.default.createFile(atPath: url.path, contents: nil)
            #endif
        }
        guard var line = try? JSONEncoder().encode(
                SeenChunk(c: channelKeys, f: filmKeys)),
              let handle = try? FileHandle(forWritingTo: url)
        else { return nil }
        line.append(0x0A)
        do {
            let end = try handle.seekToEnd()
            try handle.write(contentsOf: line)
            // The marker is about to claim these bytes; a
            // kill must not find the claim ahead of the file.
            try handle.synchronize()
            try handle.close()
            return Int(end) + line.count
        } catch {
            try? handle.close()
            return nil
        }
    }

    /// The seen keys in exactly the first `bytes` of the
    /// file. A longer file (a kill between append and
    /// marker) is truncated back to the checkpoint, so the
    /// replayed chunk appends its keys once, not twice.
    private func seenKeys(slug: String, bytes: Int)
        -> (channels: Set<String>, films: Set<String>)? {
        if bytes == 0 { return ([], []) }
        let url = seenURL(slug: slug)
        guard let data = try? Data(contentsOf: url), data.count >= bytes
        else { return nil }
        if data.count > bytes,
           let handle = try? FileHandle(forWritingTo: url) {
            try? handle.truncate(atOffset: UInt64(bytes))
            try? handle.close()
        }
        var channels = Set<String>()
        var films = Set<String>()
        for line in data.prefix(bytes).split(separator: 0x0A) {
            guard let chunk = try? JSONDecoder().decode(
                SeenChunk.self, from: Data(line))
            else { return nil }
            channels.formUnion(chunk.c)
            films.formUnion(chunk.f)
        }
        return (channels, films)
    }
}

/// What the ingest actor needs to checkpoint one load: the
/// store, the marker as it stands, and — on a resume —
/// the seen keys the committed chunks already accounted
/// for. Nil plan (the default) is the pre-checkpoint
/// behaviour, which is what direct service tests and any
/// caller without a load lifecycle get.
nonisolated struct IngestCheckpointPlanV2: Sendable {
    var store: IngestCheckpointStoreV2
    var marker: IngestCheckpointV2
    /// True when the text handed to ingest is the kept
    /// payload and the marker's offset/keys/counters
    /// describe committed work to skip.
    var resumed: Bool = false
    var seenChannelKeys: Set<String> = []
    var seenFilmKeys: Set<String> = []
    /// The production resume's film keys, hashed in the
    /// streaming seen read; seenFilmKeys above is the
    /// text/test path and is hashed on restore.
    var seenFilmHashes: Set<UInt64> = []
    /// Test seam: stop as if the app died, right after the
    /// checkpoint that reaches this many entries — rows
    /// committed, marker moved, no cleanup of any kind.
    /// Nil in production; a real kill needs no hook.
    var interruptionAfterEntries: Int? = nil
    /// Test seam, the favourites-first pass's two deaths:
    /// killed with its rows committed but its checkpoint
    /// not yet written (the resume must re-run the pass
    /// over rows already there), and killed right after
    /// the checkpoint (the resume must not re-run it).
    /// Nil in production.
    var favoritesInterruption: FavoritesInterruptionV2? = nil
}

/// Where the favourites-first test seam dies (see the
/// plan above).
nonisolated enum FavoritesInterruptionV2: Sendable {
    case beforeCheckpoint
    case afterCheckpoint
}

/// A checkpoint write failed its bounded retries. The
/// load stops HERE, with this sentence on the playlist
/// row, instead of the Dec 10, 2026 behaviour: silently
/// stop checkpointing, keep committing chunks in memory,
/// and let every relaunch resume from the frozen marker
/// ("Resumed at 0") and re-chew them. Committed rows
/// stay; the checkpoint still describes the last whole
/// chunk that landed, and the runner counts the failed
/// attempt against it.
nonisolated struct IngestCheckpointError: LocalizedError {
    var entriesDone: Int
    var errorDescription: String? {
        "The load stopped at \(entriesDone.formatted()) entries because its checkpoint could not be written after repeated tries — stored rows are kept, and the next attempt picks up at the last whole chunk instead of silently starting over. Check free space on the device, then try again."
    }
}
