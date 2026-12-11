// EpgParsing.swift
//
// XMLTV guide parsing for the v2 store — Milestone 8 of
// the rebuild (docs/REBUILD.md B.7): the pure half of the
// EPG layer, v1's EpgParser ported rule for rule (Part
// A.6's EPG semantics, which carry over verbatim):
//
//   - a <programme> carries start / stop / channel
//     attributes and <title> / <desc> children;
//   - the channel id is normalised by stripping any "@…"
//     suffix, so a guide's "ABC.us@SD" matches a channel
//     whose tvg-id is "ABC.us";
//   - only the useful window is kept — programmes that
//     ended within the last hour or start within the next
//     12 hours — so a full guide's tens of thousands of
//     programmes never sit in memory or in the store;
//   - the channel-index pass stream-parses ONLY the
//     <channel> elements and aborts at the first
//     <programme> (XMLTV declares its channels first), so
//     coverage is known from the head of the file alone;
//   - guides are often gzip files: the magic bytes are
//     detected and the data inflated with the system zlib
//     (the same call v1 made — if Xcode ever reports it
//     cannot find the zlib module, add libz.tbd under the
//     target's "Link Binary With Libraries").
//
// Everything here is a pure function of bytes and a
// clock: no store, no network. The ingest service
// (EpgIngestService) is the half that fetches and stores.
// The one deliberate difference from v1's spelling: the
// normalisation rule itself is NOT spelled a second time
// here — normalizeChannelId IS IngestProjection.tvgKey,
// the one spelling of the rule in the v2 layer (M2's
// comment: "M8's ingest must use the same rule"), so the
// parser's ids and the channels' stored tvgKey can never
// drift apart.

import Foundation
import zlib

/// One programme from an XMLTV guide, ready to store.
nonisolated struct EpgProgrammeEntryV2: Equatable, Sendable, Codable {
    /// Channel id normalised (any "@…" suffix stripped).
    var channelId: String
    var title: String
    var desc: String
    var start: Date
    var end: Date
}

/// `nonisolated`, delegates included (M11e): under the
/// targets' default MainActor isolation this parser was
/// MainActor-isolated, so the EpgIngestService actor
/// would hop to main for a whole XMLTV parse — the exact
/// trap Eric's Dec 10 trace proved for the playlist
/// parsers (90.2 s severe hang), waiting at the end of
/// the Riverman load.
nonisolated enum EpgParserV2 {

    /// Parse XMLTV data into programmes in the useful
    /// window. `data` may be plain XML or gzip; gzip is
    /// detected by its magic bytes and decompressed first.
    /// Returns an empty array (never throws) when the data
    /// is not a usable guide.
    static func parse(data: Data, now: Date = Date()) -> [EpgProgrammeEntryV2] {
        let xml: Data
        if isGzip(data) {
            guard let unzipped = gunzip(data) else { return [] }
            xml = unzipped
        } else {
            xml = data
        }
        let delegate = EpgXmlDelegateV2(now: now)
        let parser = XMLParser(data: xml)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        guard parser.parse() else { return [] }
        return delegate.programmes
    }

    /// The channel-index pass: stream-parse ONLY the
    /// XMLTV <channel> elements and return the set of
    /// channel ids the guide covers, normalised exactly
    /// as programme matching normalises them
    /// (normalizeChannelId). XMLTV lists its channels
    /// before its programmes, so the delegate aborts the
    /// parse at the first <programme> — the pass reads the
    /// head of the file only, holds nothing but a
    /// Set<String>, and never builds a DOM. Gzip is
    /// handled the same way as the programme parse (magic
    /// bytes, system zlib). Returns an empty set (never
    /// throws) when the data is not a usable guide.
    static func parseChannelIds(data: Data) -> Set<String> {
        Set(parseChannelIndex(data: data).map(\.id))
    }

    /// The channel index WITH each channel's first
    /// <display-name> (Dec 10, 2026: the verdict read
    /// "Guide matched 2,128 of 23,596" and the names were
    /// being thrown away - they are the only bridge to a
    /// channel whose playlist gave it no tvg-id, or a
    /// differently-spelled one). Same head-of-file pass,
    /// same abort at the first programme.
    static func parseChannelIndex(data: Data) -> [EpgGuideChannelV2] {
        let xml: Data
        if isGzip(data) {
            guard let unzipped = gunzip(data) else { return [] }
            xml = unzipped
        } else {
            xml = data
        }
        let delegate = EpgChannelIndexDelegateV2()
        let parser = XMLParser(data: xml)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        // The delegate aborts at the first <programme>,
        // which makes parse() return false — that is the
        // success path here, so the return value is
        // deliberately ignored and whatever the head of
        // the file declared is the answer.
        _ = parser.parse()
        return delegate.channels
    }

    /// The channel index from a FILE (Dec 10, 2026
    /// EPG streaming): XMLParser over a stream, the same
    /// head-of-file abort, the payload never in memory.
    /// The file is plain XML by then - gunzip happened
    /// window by window on the way to disk.
    static func parseChannelIndex(fileURL: URL) -> [EpgGuideChannelV2] {
        guard let stream = InputStream(url: fileURL) else { return [] }
        let delegate = EpgChannelIndexDelegateV2()
        let parser = XMLParser(stream: stream)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        _ = parser.parse()
        return delegate.channels
    }

    /// Programmes from a file, in batches, nothing held:
    /// returns whether the XML parsed whole and how many
    /// in-window programmes were handed out. A false here
    /// means the file was corrupt or truncated - the
    /// caller keeps yesterday's programmes rather than
    /// blanking the Guide for a bad download.
    static func parse(
        fileURL: URL, now: Date = Date(), batchSize: Int = 1_000,
        onBatch: @escaping ([EpgProgrammeEntryV2]) -> Void
    ) -> (ok: Bool, count: Int) {
        guard let stream = InputStream(url: fileURL) else { return (false, 0) }
        let delegate = EpgXmlDelegateV2(now: now)
        delegate.onBatch = onBatch
        delegate.batchSize = max(1, batchSize)
        let parser = XMLParser(stream: stream)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        let ok = parser.parse()
        if ok { delegate.flushBatch() }
        return (ok, delegate.totalCount)
    }

    /// XMLTV timestamps look like "20261206000000 +0000" —
    /// 14 digits plus an optional numeric zone offset.
    /// Returns nil when the string does not parse.
    static func parseTimestamp(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return timestampFormatter.date(from: trimmed)
            ?? noZoneFormatter.date(from: trimmed)
    }

    /// Channel id with any "@…" suffix stripped, so a
    /// guide's "ABC.us@SD" matches a channel whose tvg-id
    /// is "ABC.us". This is IngestProjection.tvgKey — the
    /// one spelling of the rule in the v2 layer, shared
    /// with the channel ingest that stamps ChannelV2.tvgKey.
    static func normalizeChannelId(_ raw: String) -> String {
        IngestProjection.tvgKey(tvgId: raw)
    }

    // MARK: - Gzip

    static func isGzip(_ data: Data) -> Bool {
        data.count > 2 && data[0] == 0x1f && data[1] == 0x8b
    }

    /// Gunzip with the system zlib. windowBits 47 asks
    /// inflate to auto-detect a gzip or zlib wrapper, so
    /// no header parsing of our own is needed. Returns nil
    /// on any decode failure.
    static func gunzip(_ data: Data) -> Data? {
        guard isGzip(data) else { return data }
        var output = Data()
        let chunkSize = 1 << 16
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        let ok: Bool = data.withUnsafeBytes { srcRaw in
            guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            var stream = z_stream()
            stream.next_in = UnsafeMutablePointer(mutating: src)
            stream.avail_in = uInt(data.count)
            guard inflateInit2_(&stream, 47, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                return false
            }
            defer { inflateEnd(&stream) }
            while true {
                var produced = 0
                var status: Int32 = Z_OK
                chunk.withUnsafeMutableBufferPointer { outBuf in
                    guard let base = outBuf.baseAddress else { return }
                    stream.next_out = base
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(base, count: produced)
                    }
                }
                if status == Z_STREAM_END { return true }
                if status != Z_OK && status != Z_BUF_ERROR { return false }
                // No progress and no input left, or a buffer
                // error with no progress: the stream is
                // truncated or corrupt.
                if produced == 0 && (stream.avail_in == 0 || status == Z_BUF_ERROR) { return false }
            }
        }
        return ok ? output : nil
    }

    // MARK: - Timestamp formatters

    /// "yyyyMMddHHmmss Z" parses "20261206000000 +0000",
    /// honouring the zone offset. One shared formatter:
    /// DateFormatter is not cheap to build, and this runs
    /// once per programme.
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMddHHmmss Z"
        return formatter
    }()

    /// Fallback for timestamps with no zone offset — read
    /// as UTC.
    private static let noZoneFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter
    }()
}

/// Streaming channel-index parser: collects the
/// normalised id of every <channel> element, then aborts
/// at the first <programme> (XMLTV declares its channels
/// first). Ids only — a Set<String> is all this pass ever
/// holds.
private nonisolated final class EpgChannelIndexDelegateV2: NSObject, XMLParserDelegate {
    private(set) var channels: [EpgGuideChannelV2] = []
    private var seen = Set<String>()
    private var currentId: String?
    private var currentName = ""
    private var capturingName = false

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "programme" {
            parser.abortParsing()
        } else if elementName == "channel" {
            let id = EpgParserV2.normalizeChannelId(attributeDict["id"] ?? "")
            currentId = id.isEmpty ? nil : id
            currentName = ""
        } else if elementName == "display-name", currentId != nil,
                  currentName.isEmpty {
            // First display-name only: later ones are usually
            // alternate spellings or numbers, and a match rule
            // fed every alias is a match rule that guesses.
            capturingName = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturingName { currentName += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "display-name" {
            capturingName = false
        } else if elementName == "channel" {
            if let currentId, seen.insert(currentId).inserted {
                channels.append(EpgGuideChannelV2(
                    id: currentId,
                    displayName: currentName.trimmingCharacters(
                        in: .whitespacesAndNewlines)))
            }
            currentId = nil
            currentName = ""
            capturingName = false
        }
    }
}

/// Streaming XMLTV parser: only <programme> elements are
/// kept, and only ones inside the useful window, so a
/// 60k-programme guide never has to sit in memory whole.
private nonisolated final class EpgXmlDelegateV2: NSObject, XMLParserDelegate {
    private let now: Date
    private let windowStart: Date
    private let windowEnd: Date
    private(set) var programmes: [EpgProgrammeEntryV2] = []
    /// Streaming mode (Dec 10, 2026): batches leave as
    /// they fill and nothing accumulates. Nil = the
    /// in-memory parse the tests and small fixtures use.
    var onBatch: (([EpgProgrammeEntryV2]) -> Void)?
    var batchSize = 1_000
    private(set) var totalCount = 0

    func flushBatch() {
        guard let onBatch, !programmes.isEmpty else { return }
        let batch = programmes
        programmes = []
        onBatch(batch)
    }

    private var currentChannel = ""
    private var currentStart: Date?
    private var currentEnd: Date?
    private var currentTitle = ""
    private var currentDesc = ""
    private var capturing: String?

    init(now: Date) {
        self.now = now
        self.windowStart = now.addingTimeInterval(-3600)
        self.windowEnd = now.addingTimeInterval(12 * 3600)
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "programme" {
            currentChannel = EpgParserV2.normalizeChannelId(attributeDict["channel"] ?? "")
            currentStart = attributeDict["start"].flatMap(EpgParserV2.parseTimestamp)
            currentEnd = attributeDict["stop"].flatMap(EpgParserV2.parseTimestamp)
            currentTitle = ""
            currentDesc = ""
            capturing = nil
        } else if elementName == "title" || elementName == "desc" {
            capturing = elementName
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let capturing else { return }
        if capturing == "title" {
            currentTitle += string
        } else if capturing == "desc" {
            currentDesc += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "title" || elementName == "desc" {
            capturing = nil
        } else if elementName == "programme" {
            defer {
                currentChannel = ""
                currentStart = nil
                currentEnd = nil
                currentTitle = ""
                currentDesc = ""
                capturing = nil
            }
            guard let start = currentStart,
                  let end = currentEnd,
                  !currentChannel.isEmpty,
                  end > windowStart, start < windowEnd
            else { return }
            let title = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return }
            programmes.append(EpgProgrammeEntryV2(
                channelId: currentChannel,
                title: title,
                desc: currentDesc.trimmingCharacters(in: .whitespacesAndNewlines),
                start: start,
                end: end
            ))
            totalCount += 1
            if onBatch != nil, programmes.count >= batchSize { flushBatch() }
        }
    }
}

// MARK: - Matching a guide to a playlist (Dec 10, 2026)

/// One <channel> the guide lists.
nonisolated struct EpgGuideChannelV2: Equatable, Sendable {
    var id: String
    var displayName: String
}

/// One stored channel, as values the matcher needs.
nonisolated struct EpgChannelCandidateV2: Equatable, Sendable {
    var key: String
    var name: String
    /// Stored tvgKey; "" when the playlist gave no tvg-id.
    var tvgKey: String
    /// Padded category keys, for the wanted-channel rule
    /// (EpgWantedLogicV2); the matcher itself ignores it.
    var categoryKeys: String = ""
}

/// What one match pass decided, with the counts the
/// verdict line needs to explain itself.
nonisolated struct EpgMatchResultV2: Equatable, Sendable {
    /// Channel key -> guide channel id.
    var guideIdByChannelKey: [String: String] = [:]
    var exactCount = 0
    var idVariantCount = 0
    var byNameCount = 0
    /// Channels the playlist gave a tvg-id at all.
    var channelsWithId = 0
    var guideChannelCount = 0
}

/// Guide-to-playlist matching, three stages, conservative
/// on purpose: wrong programmes are worse than Unknown.
///
///   1. Exact stored tvgKey - what v2 always did, and for
///      an Xtream panel this is most of what the panel
///      itself assigned (get.php tvg-id and xmltv.php id
///      are the same panel field). A 9% headline is
///      therefore mostly channels the PANEL never gave a
///      guide id - 24/7, PPV, international bulk - not a
///      matching failure, and the verdict now says which.
///   2. Id variants: case, spacing and punctuation only
///      ("ABC.us" / "abc-us" / " abc us "). Country
///      suffixes are NEVER stripped - abc.us is not abc.ca.
///      Accepted only when the variant names exactly one
///      unmatched guide id and one unmatched tvgKey.
///   3. Display name: the guide's <display-name> against
///      the channel name, both folded the same way (case,
///      accents, punctuation, quality tokens like HD/4K, a
///      leading country code like "US"). Accepted only
///      when the folded name is unique on BOTH sides among
///      the still-unmatched - "US ABC" and "CA ABC" fold
///      together, collide, and neither is guessed. East /
///      West / Backup are real distinctions and stay.
///
/// A guide id claimed by an earlier stage is never reused,
/// so a name match can never steal an exact match's guide.
nonisolated enum EpgMatchLogicV2 {

    static func match(
        channels: [EpgChannelCandidateV2],
        guide: [EpgGuideChannelV2]
    ) -> EpgMatchResultV2 {
        var result = EpgMatchResultV2(
            channelsWithId: channels.filter { !$0.tvgKey.isEmpty }.count,
            guideChannelCount: guide.count)
        let guideIds = Set(guide.map(\.id))
        var claimedGuide = Set<String>()

        // 1. Exact. Channels sharing a tvgKey (an @SD and an
        // @HD spelling of one id) all match; programmes are
        // stored once under that key and serve both.
        for channel in channels
        where !channel.tvgKey.isEmpty && guideIds.contains(channel.tvgKey) {
            result.guideIdByChannelKey[channel.key] = channel.tvgKey
            claimedGuide.insert(channel.tvgKey)
            result.exactCount += 1
        }

        // 2. Id variants, unambiguous both ways. Channels are
        // grouped by tvgKey first, so @SD/@HD siblings are
        // one candidate, not a collision with each other.
        var guideByVariant: [String: [String]] = [:]
        for entry in guide where !claimedGuide.contains(entry.id) {
            let variant = canonicalId(entry.id)
            if !variant.isEmpty { guideByVariant[variant, default: []].append(entry.id) }
        }
        var keysByTvgKey: [String: [String]] = [:]
        for channel in channels
        where result.guideIdByChannelKey[channel.key] == nil && !channel.tvgKey.isEmpty {
            keysByTvgKey[channel.tvgKey, default: []].append(channel.key)
        }
        var tvgKeysByVariant: [String: [String]] = [:]
        for tvgKey in keysByTvgKey.keys {
            let variant = canonicalId(tvgKey)
            if !variant.isEmpty { tvgKeysByVariant[variant, default: []].append(tvgKey) }
        }
        for (variant, guideCandidates) in guideByVariant
        where guideCandidates.count == 1 {
            guard let tvgKeys = tvgKeysByVariant[variant], tvgKeys.count == 1,
                  let guideId = guideCandidates.first, let tvgKey = tvgKeys.first
            else { continue }
            for key in keysByTvgKey[tvgKey] ?? [] {
                result.guideIdByChannelKey[key] = guideId
                result.idVariantCount += 1
            }
            claimedGuide.insert(guideId)
        }

        // 3. Display name, unique on both sides.
        var guideByName: [String: [String]] = [:]
        for entry in guide where !claimedGuide.contains(entry.id) {
            let name = foldedName(entry.displayName)
            if !name.isEmpty { guideByName[name, default: []].append(entry.id) }
        }
        var channelsByName: [String: [String]] = [:]
        for channel in channels
        where result.guideIdByChannelKey[channel.key] == nil {
            let name = foldedName(channel.name)
            if !name.isEmpty { channelsByName[name, default: []].append(channel.key) }
        }
        for (name, guideCandidates) in guideByName
        where guideCandidates.count == 1 {
            guard let keys = channelsByName[name], keys.count == 1,
                  let guideId = guideCandidates.first, let key = keys.first
            else { continue }
            result.guideIdByChannelKey[key] = guideId
            result.byNameCount += 1
            claimedGuide.insert(guideId)
        }
        return result
    }

    /// Guide id -> the stored keys its programmes land
    /// under. A channel with its own tvgKey keeps it (the
    /// programmes are rewritten to the key the grid looks
    /// up); a channel with none takes the guide id itself,
    /// which the ingest stamps onto the row - an empty key
    /// can hold no programmes, and this channel now has a
    /// guide identity worth storing.
    static func storedKeysByGuideId(
        channels: [EpgChannelCandidateV2], result: EpgMatchResultV2
    ) -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for channel in channels {
            guard let guideId = result.guideIdByChannelKey[channel.key]
            else { continue }
            map[guideId, default: []].insert(
                channel.tvgKey.isEmpty ? guideId : channel.tvgKey)
        }
        return map
    }

    /// Case, spacing and punctuation removed; every letter
    /// and digit kept, country suffix included.
    static func canonicalId(_ raw: String) -> String {
        String(raw.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        })
    }

    private static let qualityTokens: Set<String> = [
        "hd", "fhd", "uhd", "sd", "4k", "8k", "1080p", "720p",
        "480p", "hevc", "h265", "h264", "60fps", "raw", "hq",
    ]
    private static let countryTokens: Set<String> = [
        "us", "usa", "uk", "gb", "ca", "au", "nz", "ie", "de",
        "fr", "es", "it", "nl", "be", "ch", "at", "se", "no",
        "dk", "fi", "pl", "pt", "br", "mx", "ar", "cl", "co",
        "pe", "in", "pk", "bd", "ae", "sa", "qa", "eg", "za",
        "ng", "ke", "tr", "gr", "ro", "hu", "cz", "sk", "hr",
        "rs", "bg", "ua", "ru", "il", "sg", "my", "id", "ph",
        "th", "vn", "jp", "kr", "cn", "hk", "tw",
    ]

    /// One name, folded for comparison. "" when nothing
    /// distinctive survives (a channel called "HD" matches
    /// nothing, correctly).
    static func foldedName(_ raw: String) -> String {
        let folded = raw.folding(
            options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        var tokens = folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !qualityTokens.contains($0) }
        if tokens.count > 1, let first = tokens.first,
           countryTokens.contains(first) {
            tokens.removeFirst()
        }
        // One short token is not an identity ("ABC" alone
        // could be any city); require some substance.
        let joined = tokens.joined(separator: " ")
        return joined.count >= 4 ? joined : ""
    }
}
