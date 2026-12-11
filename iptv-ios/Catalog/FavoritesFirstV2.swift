// FavoritesFirstV2.swift
//
// Favourites first (Eric, Dec 10, 2026: "is it possible
// to have it fetch the favorites first?" — "Both —
// favorites first everywhere"). The honest caveat he was
// told first, because it shapes everything here: a
// playlist is ONE file in panel order and an XMLTV guide
// is one file too, so favourites cannot be downloaded
// separately or earlier. Prioritisation starts the
// moment the payload lands: the favourite channels are
// found in the bytes, parsed and committed before the
// first general chunk, the guide's favourite programmes
// commit before the rest, and a source that holds
// favourites loads before one that does not.
//
// Scope, decided and stated: favourites are CHANNELS
// (FavoriteV2 — films cannot be starred anywhere in the
// app, iPhone or TV). They are per profile since Dec 11,
// 2026 (FavoritesProfileV2), and the scan still takes
// every profile's stars for the slug, de-duplicated by
// channel — the catalog is shared, and another profile's
// star is still somebody's favourite. Which SOURCE loads
// first is the current profile's call (LoadOrderingV2);
// what lands early inside a source is everyone's. Film ingest and the TMDB warm have no
// favourites to put first; inventing a proxy (resume
// positions, say) would be a different feature wearing
// this one's name.
//
// THE SCAN, and what it costs. A full extra parse pass
// over Riverman's 1.2 million entries to find a few dozen
// stars would be the load done twice, so this never
// parses the file. A channel's identity is readable from
// its #EXTINF line alone (slug + tvg-id, else slug +
// cleaned name — ChannelParserV2.ChannelMergeKey), and
// the stars are known strings, so the payload is searched
// BY NEEDLE in bytes, with Foundation's own byte search
// (optimised C, Debug build or not — the same reason the
// chunker and the entry counter scan bytes):
//
//   - a star with a tvg-id: the needle is the exact
//     attribute text the parser itself requires,
//     `tvg-id="<id>"`. Every listing of that channel
//     carries it — if the panel dropped the attribute,
//     the channel's key changed and it is not that star
//     any more, in the general ingest either;
//   - a name-only star: its cleaned name, plus the
//     name's longest word when that differs (a quality
//     tag inside the raw name — "ESPN (1080p) HD" — breaks
//     the full-name needle, never every word of it).
//
// Cost is therefore one optimised byte search of the
// payload per needle — dozens of needles over a few
// hundred megabytes, in C, against a general ingest that
// parses and stores 1.2 million entries in Swift. No
// stars, no needles, no scan at all: a first load pays
// nothing. A needle that hits absurdly often (a common
// word) is abandoned at a cap rather than verified line
// by line to the end of the file.
//
// THE SAFETY RULE, which is what makes a heuristic scan
// allowed at all: the first pass only ever ADDS work
// early, it never removes work from the general pass.
// Every candidate line is verified by computing its
// exact merge key with the parser's own helpers, and
// only exact stars are extracted — but the general
// chunks still parse and apply EVERY entry, favourites
// included. A listing the scan missed (a duplicate under
// a differently-cased name, a capped needle, a
// pathological line shape) lands in its chunk exactly as
// it always did, merging into the row the first pass
// wrote; a listing the scan found meets its own row
// again and merges as a no-op. The catalog a
// favourites-first load lands is the catalog the plain
// load lands — that equivalence is the test, not a hope.
// The price of the rule is one small parse of the
// extracted entries, and it buys never having to prove
// the scan complete.
//
// Nothing here logs a line of the file: Xtream address
// lines carry the sign-in (the diagnostics law), and the
// extracted text goes from the payload in memory to the
// parser in memory, nowhere else.

import Foundation

/// One star, as plain values: the channel key, and the
/// name / tvg-id the star row kept so the favourite is
/// identifiable on its own (FavoriteV2). The stream
/// address is deliberately not carried — the scan finds
/// channels by identity, and an old address is exactly
/// what a refresh may be replacing.
nonisolated struct FavoriteChannelRefV2: Equatable, Sendable {
    var key: String
    var name: String
    var tvgId: String
}

/// Which stars belong to which source, and the
/// favourites-bearing-sources-first order. Pure, so the
/// tests pin the slug rule and the stable partition.
nonisolated enum FavoritesScopeV2 {

    /// The playlist slug a channel key belongs to: keys
    /// are "<slug>|<tvg-id or name>"
    /// (ChannelParserV2.ChannelMergeKey) and slugs carry
    /// no "|" (user-<uuid>, sample-…), so the first
    /// separator is the boundary.
    static func slug(ofChannelKey key: String) -> String? {
        guard let separator = key.firstIndex(of: "|"),
              separator != key.startIndex
        else { return nil }
        return String(key[..<separator])
    }

    /// This playlist's stars, from the one global star
    /// table (see the file header for the scope call).
    static func favorites(
        _ all: [FavoriteChannelRefV2], forSlug slug: String
    ) -> [FavoriteChannelRefV2] {
        all.filter { self.slug(ofChannelKey: $0.key) == slug }
    }

    /// Slugs holding at least one star.
    static func slugsWithFavorites(
        _ all: [FavoriteChannelRefV2]
    ) -> Set<String> {
        Set(all.compactMap { slug(ofChannelKey: $0.key) })
    }

    /// A load's targets with the favourites-bearing ones
    /// first, each half in the order it arrived in. A
    /// stable partition, never a sort: the user's source
    /// order is still the order inside each half, and a
    /// load with no stars anywhere is the load it always
    /// was, target for target.
    static func favoritesFirst<T>(
        _ items: [T], favoriteSlugs: Set<String>,
        slug: (T) -> String
    ) -> [T] {
        guard !favoriteSlugs.isEmpty else { return items }
        var starred: [T] = []
        var rest: [T] = []
        for item in items {
            if favoriteSlugs.contains(slug(item)) {
                starred.append(item)
            } else {
                rest.append(item)
            }
        }
        return starred + rest
    }
}

/// Load order by the person watching (Eric, Dec 10, 2026,
/// "lets work through" the feature list; guide flows already
/// put the current profile first, channel loads did not).
/// One stable rule for every flow - missing load, full
/// refresh, interrupted resume, guide, stale and owed:
/// the current profile's sources holding favorites, then
/// its other sources, then everyone else's favorites, then
/// the rest. Nothing is dropped or cancelled to re-sort: a
/// load already downloading finishes, and the NEXT flow
/// reads the profile fresh. Pure, so the order is tested
/// without a store.
nonisolated enum LoadOrderingV2 {
    static func ordered<T>(
        _ items: [T], isCurrentProfiles: (T) -> Bool,
        favoriteSlugs: Set<String>, slug: (T) -> String,
        currentFavoriteSlugs: Set<String>? = nil
    ) -> [T] {
        // Per-profile stars (Dec 11, 2026): the first
        // bucket is sources holding the CURRENT profile's
        // favorites - a source only someone else starred
        // on no longer jumps the current profile's queue
        // just for being switched on. Everyone else's
        // favorites still lead the rest: current first,
        // never current only, nothing dropped. Nil keeps
        // the old shared-table reading for callers with no
        // profile to name.
        let mine = currentFavoriteSlugs ?? favoriteSlugs
        var buckets: [[T]] = [[], [], [], []]
        for item in items {
            let rank: Int
            if isCurrentProfiles(item) {
                rank = mine.contains(slug(item)) ? 0 : 1
            } else {
                rank = favoriteSlugs.contains(slug(item)) ? 2 : 3
            }
            buckets[rank].append(item)
        }
        return buckets.flatMap { $0 }
    }
}

/// The byte scan: known stars in, the extracted entries'
/// text out — in file order, ready for the ordinary
/// channel parser. nonisolated throughout (the Dec 10
/// trace law): this runs on the ingest actor's executor,
/// and the probe rides in so the probe tests would catch
/// a hop to main where it happens.
nonisolated enum FavoritesFirstScanV2 {

    /// Hits verified per needle before the needle is
    /// abandoned. A tvg-id needle hits a channel's
    /// listings; a name word common enough to hit this
    /// often is not identifying anything, and the star
    /// simply lands in its general chunk instead (the
    /// safety rule in the file header).
    nonisolated static let hitsPerNeedleCap = 8_192
    /// A line longer than this is not an entry line anyone
    /// wrote; the candidate is skipped and the general
    /// pass, which splits the file properly, decides.
    nonisolated static let lineBytesCap = 65_536

    struct Result: Equatable, Sendable {
        /// The extracted entries as playlist text, file
        /// order, "" when nothing matched.
        var text = ""
        /// Entry blocks extracted (listings, not channels:
        /// a channel listed twice is two blocks, and the
        /// parser merges them as it merges any chunk).
        var entries = 0
        /// Star keys at least one extracted listing
        /// verified as.
        var matchedKeys: Set<String> = []
        /// Needles actually searched — zero is the
        /// no-stars fast path, asserted by the tests.
        var needlesScanned = 0
        /// Needles abandoned at the hit cap.
        var needlesAbandoned = 0
    }

    /// The needles for a set of stars, de-duplicated (see
    /// the file header). A star with neither a tvg-id nor
    /// a name contributes none — there is nothing in the
    /// bytes to look for, and its channel lands in the
    /// general pass.
    static func needles(for favorites: [FavoriteChannelRefV2]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ needle: String) {
            guard !needle.isEmpty, seen.insert(needle).inserted else { return }
            out.append(needle)
        }
        for favorite in favorites {
            if !favorite.tvgId.isEmpty {
                // The exact attribute text the parser's own
                // attribute() requires — spacing the parser
                // would not read is spacing not searched for.
                add("tvg-id=\"\(favorite.tvgId)\"")
                continue
            }
            let name = favorite.name
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            add(name)
            // The longest word, when it is not the whole
            // name and is long enough to identify anything:
            // the needle that survives a tag or a quality
            // suffix sitting inside the raw name.
            let words = name.split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            if let longest = words.max(by: { $0.utf8.count < $1.utf8.count }),
               longest.utf8.count >= 4 {
                add(longest)
            }
        }
        return out
    }

    /// Find the stars' listings in the payload. Throws
    /// CancellationError when the load is cancelled
    /// between needles — a Cancel during the scan stops
    /// the scan, it does not wait for every needle.
    static func scan(
        text: String, slug: String,
        favorites: [FavoriteChannelRefV2],
        probe: ExecutorProbe? = nil
    ) throws -> Result {
        probe?.record()
        var result = Result()
        let wanted = Set(favorites.map(\.key))
        let needles = needles(for: favorites)
        guard !wanted.isEmpty, !needles.isEmpty else { return result }
        let data = Data(text.utf8)
        guard !data.isEmpty else { return result }

        // Verified entry lines, by their byte offset: two
        // needles hitting one listing (the name and its
        // longest word) extract it once.
        var verified: [Int: String] = [:]   // line start -> star key
        for needle in needles {
            try Task.checkCancellation()
            result.needlesScanned += 1
            let needleData = Data(needle.utf8)
            var searchFrom = 0
            var hits = 0
            while searchFrom < data.count,
                  let found = data.range(
                    of: needleData, in: searchFrom..<data.count) {
                searchFrom = found.upperBound
                hits += 1
                if hits > hitsPerNeedleCap {
                    result.needlesAbandoned += 1
                    break
                }
                guard let line = lineBounds(in: data, around: found.lowerBound),
                      verified[line.lowerBound] == nil,
                      isEntryLine(data, line)
                else { continue }
                let lineText = String(decoding: data[line], as: UTF8.self)
                // The exact identity, by the parser's own
                // helpers — a needle only ever proposes a
                // line; the merge key decides.
                guard let key = ChannelParserV2.mergeKey(
                        forExtinfLine: lineText, slug: slug),
                      wanted.contains(key)
                else { continue }
                verified[line.lowerBound] = key
            }
        }
        guard !verified.isEmpty else { return result }

        // File order, so the parser meets a channel's
        // listings in the panel's order — first listing's
        // fields, origins in playlist order, exactly as
        // the general pass would have written them.
        var blocks: [String] = []
        for lineStart in verified.keys.sorted() {
            guard let block = entryBlock(in: data, extinfStart: lineStart)
            else { continue }
            blocks.append(block)
            if let key = verified[lineStart] {
                result.matchedKeys.insert(key)
            }
        }
        result.entries = blocks.count
        result.text = blocks.joined(separator: "\n")
        return result
    }

    // MARK: - Bytes (candidates only — never a walk of the file)

    /// The line holding `index`, newline bytes excluded,
    /// or nil when the line is past the cap. Walked in
    /// bytes, so CRLF, LF and CR files all bound the same
    /// way — bytes have no graphemes (the Dec 10 CRLF
    /// lesson; the String line splitter is the parser's,
    /// over the small extracted text).
    private static func lineBounds(
        in data: Data, around index: Int
    ) -> Range<Int>? {
        var start = index
        while start > 0, data[start - 1] != 0x0A, data[start - 1] != 0x0D {
            start -= 1
            if index - start > lineBytesCap { return nil }
        }
        var end = index
        while end < data.count, data[end] != 0x0A, data[end] != 0x0D {
            end += 1
            if end - start > lineBytesCap { return nil }
        }
        return start..<end
    }

    /// The line after `line` (its newline run skipped), or
    /// nil at the end of the file.
    private static func nextLine(
        in data: Data, after line: Range<Int>
    ) -> Range<Int>? {
        var start = line.upperBound
        while start < data.count, data[start] == 0x0A || data[start] == 0x0D {
            start += 1
        }
        guard start < data.count else { return nil }
        return lineBounds(in: data, around: start)
    }

    /// The line before `line`, or nil at the head of the
    /// file.
    private static func previousLine(
        in data: Data, before line: Range<Int>
    ) -> Range<Int>? {
        var end = line.lowerBound
        while end > 0, data[end - 1] == 0x0A || data[end - 1] == 0x0D {
            end -= 1
        }
        guard end > 0 else { return nil }
        return lineBounds(in: data, around: end - 1)
    }

    /// A line's content start: spaces, tabs, and a
    /// byte-order mark at the head of the file skipped —
    /// the parser's line trim, in bytes.
    private static func contentStart(_ data: Data, _ line: Range<Int>) -> Int {
        var start = line.lowerBound
        if line.upperBound - start >= 3,
           data[start] == 0xEF, data[start + 1] == 0xBB, data[start + 2] == 0xBF {
            start += 3
        }
        while start < line.upperBound, data[start] == 0x20 || data[start] == 0x09 {
            start += 1
        }
        return start
    }

    private static func lineHasPrefix(
        _ data: Data, _ line: Range<Int>, _ prefix: String
    ) -> Bool {
        let start = contentStart(data, line)
        let bytes = Data(prefix.utf8)
        guard line.upperBound - start >= bytes.count else { return false }
        return data[start..<(start + bytes.count)] == bytes
    }

    private static func isEntryLine(_ data: Data, _ line: Range<Int>) -> Bool {
        lineHasPrefix(data, line, "#EXTINF:")
    }

    /// One listing as text: a pending #EXTGRP line
    /// immediately before it (the group travels with the
    /// entry, as the chunker keeps it), the #EXTINF line,
    /// its #EXTVLCOPT header lines, and its address line.
    /// Nil when no address follows before the next entry
    /// or group — a shape the general pass still handles
    /// its own way; the scan extracts only what it can
    /// carry whole, and never a trailing #EXTGRP, which
    /// in the extracted text would set the group of
    /// whatever star came next.
    private static func entryBlock(
        in data: Data, extinfStart: Int
    ) -> String? {
        guard let extinf = lineBounds(in: data, around: extinfStart)
        else { return nil }
        var lines: [Range<Int>] = []
        // The pending group, the parser's own way: an
        // #EXTGRP stands until an #EXTINF consumes it,
        // across blanks and comments alike — so the walk
        // back stops at the previous entry, not at the
        // previous line. This matters more than it looks:
        // the first pass writes the row's FIELDS, and the
        // general pass meeting that key again only merges
        // origins, so a group lost here would be a group
        // lost for the whole load. (Bounded, as every walk
        // here is; a group stated further back than this
        // is a file shape nobody writes.)
        var back = extinf
        for _ in 0..<512 {
            guard let line = previousLine(in: data, before: back) else { break }
            back = line
            if isEntryLine(data, line) { break }
            if lineHasPrefix(data, line, "#EXTGRP:") {
                lines.append(line)
                break
            }
        }
        lines.append(extinf)
        var cursor = extinf
        // Header lines and blanks, then the address. The
        // walk is bounded by construction: it stops at the
        // first address, entry or group line, and a file of
        // nothing but comments under one entry is capped
        // rather than walked.
        for _ in 0..<64 {
            guard let line = nextLine(in: data, after: cursor) else { return nil }
            cursor = line
            let start = contentStart(data, line)
            if start >= line.upperBound { continue }        // blank
            if lineHasPrefix(data, line, "#EXTVLCOPT:") {
                lines.append(line)
                continue
            }
            if data[start] == 0x23 {                        // "#"
                if isEntryLine(data, line)
                    || lineHasPrefix(data, line, "#EXTGRP:") {
                    return nil
                }
                continue                                    // other comments
            }
            lines.append(line)                              // the address
            return lines
                .map { String(decoding: data[$0], as: UTF8.self) }
                .joined(separator: "\n")
        }
        return nil
    }
}
