// SampleCatalogueV2.swift
//
// Every source from Eric's web IPTV app, in the sample
// list (M11d, Eric Dec 10 2026: "we also need the
// ability to remove a source" arrived the same hour —
// a loaded sample opens its detail, where Remove is).
// Inventory from evidence: the web app's
// config/playlists.json (42 playlists) plus its On
// Demand catalogue, which the app already carried as
// KnownOnDemandSources (nine Internet Archive
// collections and NASA).
//
// Verified Dec 10, 2026, every playlist fetched from
// the build VM: 41 of 42 answered 200 with the entry
// counts the rows show, and every published guide
// answered too. Left out, dead that day:
// iPTV-FREE-LIST (dzh0ni) — 404. Not resurrected from
// older lists: jromero88, i.mjh.nz Stirr/PBS, nocords,
// Redbox, guessed DistroTV, Free-TV vod.m3u were dead
// Dec 5 and are not in the web config. Public Domain
// Series is in with its honest count: one title.
// Channel-level playback is NOT claimed from the VM:
// jmp2.uk (Pluto, Roku) and several FAST stitchers
// block or time out datacenter egress, so the first
// on-device play is the channel check, exactly as
// Pluto's was. No header overrides are preset — the
// web config carried none per source; per-channel
// headers ride the playlists themselves and the proxy
// already honours them. Web-only machinery stays out:
// server transcode (WEBM remains unplayable locally),
// scrapers, and the proxy's CORS workarounds have no
// local-only equivalent and need none.
//
// Shape: each source its own opt-in, idempotent row,
// grouped so fifty rows are browsable with a remote —
// FAST services, aggregators and countries, On Demand,
// and Adult (18+) as its own clearly labelled group,
// never seeded, never auto-loaded. Free-TV, Pluto and
// the Archive feature films keep their existing slugs
// and loaded state; the launch seed is unchanged
// (Free-TV + Archive, both-empty only). Presence is by
// slug OR address, so a source that arrived by config
// import reads Loaded instead of duplicating.
//
// Caveat, unchanged and louder at this size: personal
// testing convenience. The app's submission posture is
// a generic player with no bundled sources; this
// catalogue comes out before any App Store submission.

import Foundation

enum SampleGroupV2: String, CaseIterable, Equatable, Sendable {
    case fast, aggregators, onDemand, adult

    var title: String {
        switch self {
        case .fast: return "FAST services"
        case .aggregators: return "Aggregators and countries"
        case .onDemand: return "On Demand"
        case .adult: return "XXX Adult (18+)"
        }
    }

    var subtitle: String {
        switch self {
        case .fast: return "Pluto, Samsung, Plex, Roku, Tubi and the TV makers"
        case .aggregators: return "iptv-org and its subsets, Free-TV, and the big lists"
        case .onDemand: return "Free films, the Internet Archive, NASA"
        case .adult: return "Opt-in only; the adult filter still governs the Guide"
        }
    }
}

/// One catalogue row: a playlist definition, or a known
/// On Demand source by id (KnownOnDemandSources owns
/// those definitions; this list does not copy them).
struct SampleCatalogueEntryV2: Identifiable, Equatable, Sendable {
    var id: String
    var group: SampleGroupV2
    var label: String
    var detail: String
    var slug: String = ""
    var name: String = ""
    var url: String = ""
    var kindRaw: String = "live"
    var country: String = ""
    var category: String = ""
    var epgURL: String = ""
    var epgLabel: String = ""
    var knownSourceId: String? = nil

    var isPlaylist: Bool { knownSourceId == nil }

    static func playlist(
        id: String, group: SampleGroupV2, label: String, detail: String,
        slug: String, name: String, url: String, kindRaw: String,
        country: String, category: String, epgURL: String, epgLabel: String
    ) -> SampleCatalogueEntryV2 {
        SampleCatalogueEntryV2(
            id: id, group: group, label: label, detail: detail, slug: slug,
            name: name, url: url, kindRaw: kindRaw, country: country,
            category: category, epgURL: epgURL, epgLabel: epgLabel)
    }

    /// Loaded means the row exists — by slug, by the same
    /// address under another slug (a config import), or
    /// for the Archive feature films under either of its
    /// two historical ids.
    func isPresent(playlistSlugs: Set<String>, playlistURLs: Set<String>,
                   sourceIds: Set<String>) -> Bool {
        if let knownSourceId {
            if sourceIds.contains(knownSourceId) { return true }
            return knownSourceId == "ia-feature"
                && sourceIds.contains(SampleSeedV2.archiveSourceId)
        }
        return playlistSlugs.contains(slug) || playlistURLs.contains(url)
    }
}

enum SampleCatalogueV2 {
    /// The samples' adult category (Eric, Dec 10, 2026:
    /// "for our Sample Playlists can we update our
    /// Category from Adult to XXX Adult too?") - the
    /// name Riverman uses, so sample and panel channels
    /// group together instead of splitting across
    /// "Adult" and "XXX Adult". Samples only: a user
    /// playlist's categories are its panel's words.
    nonisolated static let adultCategoryName = "XXX Adult"
    nonisolated static let adultSampleSlugs: Set<String> = [
        "sample-adult", "sample-m3uclxxx",
    ]

    /// An existing store's heal: a sample row still
    /// carrying the old category takes the new name at
    /// its next load (GuideLoadRunner), hidden-category
    /// entries rewritten with it; anything Eric changed
    /// himself, and every non-sample playlist, is left
    /// exactly as stored.
    nonisolated static func healedCategory(slug: String, stored: String) -> String {
        adultSampleSlugs.contains(slug) && stored == "Adult"
            ? adultCategoryName : stored
    }

    static var all: [SampleCatalogueEntryV2] {
        playlists + KnownOnDemandSources.all.map { entry in
            SampleCatalogueEntryV2(
                id: entry.id, group: .onDemand, label: entry.name,
                detail: "On Demand · \(entry.kindLabel)",
                knownSourceId: entry.id)
        }
    }

    static func entries(in group: SampleGroupV2) -> [SampleCatalogueEntryV2] {
        all.filter { $0.group == group }
    }

    /// The web config's playlists, verified Dec 10 2026
    /// (counts in the details are that day's).
    static let playlists: [SampleCatalogueEntryV2] = [
        .playlist(id: "iptvorg", group: .aggregators, label: "iptv-org",
                  detail: "Live TV · 11,403 channels when checked · guide", slug: "sample-iptvorg",
                  name: "iptv-org", url: "https://iptv-org.github.io/iptv/index.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "https://epg.kanya.io/us/guide.xml.gz",
                  epgLabel: "iptv-org US guide"),
        .playlist(id: "iptvus", group: .aggregators, label: "iptv-org · US",
                  detail: "Live TV · 1,531 channels when checked", slug: "sample-iptvus",
                  name: "iptv-org · US", url: "https://iptv-org.github.io/iptv/countries/us.m3u",
                  kindRaw: "live", country: "us",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvuk", group: .aggregators, label: "iptv-org · UK",
                  detail: "Live TV · 269 channels when checked", slug: "sample-iptvuk",
                  name: "iptv-org · UK", url: "https://iptv-org.github.io/iptv/countries/uk.m3u",
                  kindRaw: "live", country: "uk",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvca", group: .aggregators, label: "iptv-org · Canada",
                  detail: "Live TV · 258 channels when checked", slug: "sample-iptvca",
                  name: "iptv-org · Canada", url: "https://iptv-org.github.io/iptv/countries/ca.m3u",
                  kindRaw: "live", country: "ca",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvau", group: .aggregators, label: "iptv-org · Australia",
                  detail: "Live TV · 79 channels when checked", slug: "sample-iptvau",
                  name: "iptv-org · Australia", url: "https://iptv-org.github.io/iptv/countries/au.m3u",
                  kindRaw: "live", country: "au",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvde", group: .aggregators, label: "iptv-org · Germany",
                  detail: "Live TV · 284 channels when checked", slug: "sample-iptvde",
                  name: "iptv-org · Germany", url: "https://iptv-org.github.io/iptv/countries/de.m3u",
                  kindRaw: "live", country: "de",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvfr", group: .aggregators, label: "iptv-org · France",
                  detail: "Live TV · 228 channels when checked", slug: "sample-iptvfr",
                  name: "iptv-org · France", url: "https://iptv-org.github.io/iptv/countries/fr.m3u",
                  kindRaw: "live", country: "fr",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptveng", group: .aggregators, label: "iptv-org · English",
                  detail: "Live TV · 2,939 channels when checked", slug: "sample-iptveng",
                  name: "iptv-org · English", url: "https://iptv-org.github.io/iptv/languages/eng.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvnews", group: .aggregators, label: "iptv-org · News",
                  detail: "Live TV · 1,071 channels when checked", slug: "sample-iptvnews",
                  name: "iptv-org · News", url: "https://iptv-org.github.io/iptv/categories/news.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvsports", group: .aggregators, label: "iptv-org · Sports",
                  detail: "Live TV · 506 channels when checked", slug: "sample-iptvsports",
                  name: "iptv-org · Sports", url: "https://iptv-org.github.io/iptv/categories/sports.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvmovies", group: .aggregators, label: "iptv-org · Movies",
                  detail: "Live TV · 735 channels when checked", slug: "sample-iptvmovies",
                  name: "iptv-org · Movies", url: "https://iptv-org.github.io/iptv/categories/movies.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvmusic", group: .aggregators, label: "iptv-org · Music",
                  detail: "Live TV · 777 channels when checked", slug: "sample-iptvmusic",
                  name: "iptv-org · Music", url: "https://iptv-org.github.io/iptv/categories/music.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvkids", group: .aggregators, label: "iptv-org · Kids",
                  detail: "Live TV · 441 channels when checked", slug: "sample-iptvkids",
                  name: "iptv-org · Kids", url: "https://iptv-org.github.io/iptv/categories/kids.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptveur", group: .aggregators, label: "iptv-org · Europe",
                  detail: "Live TV · 4,325 channels when checked", slug: "sample-iptveur",
                  name: "iptv-org · Europe", url: "https://iptv-org.github.io/iptv/regions/eur.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvlatam", group: .aggregators, label: "iptv-org · Latin America",
                  detail: "Live TV · 2,621 channels when checked", slug: "sample-iptvlatam",
                  name: "iptv-org · Latin America", url: "https://iptv-org.github.io/iptv/regions/latam.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvspa", group: .aggregators, label: "iptv-org · Spanish",
                  detail: "Live TV · 2,463 channels when checked", slug: "sample-iptvspa",
                  name: "iptv-org · Spanish", url: "https://iptv-org.github.io/iptv/languages/spa.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "freetv", group: .aggregators, label: "Free-TV",
                  detail: "Live TV · 2,190 channels when checked", slug: "sample-freetv",
                  name: "Free-TV", url: "https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "freetvus", group: .aggregators, label: "Free-TV USA",
                  detail: "Live TV · 28 channels when checked", slug: "sample-freetvus",
                  name: "Free-TV USA", url: "https://raw.githubusercontent.com/Free-TV/IPTV/master/playlists/playlist_usa.m3u8",
                  kindRaw: "live", country: "us",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "plutous", group: .fast, label: "Pluto TV US",
                  detail: "Live TV · 458 channels when checked · guide", slug: "sample-pluto",
                  name: "Pluto TV US", url: "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/plutotv_us.m3u",
                  kindRaw: "live", country: "us",
                  category: "", epgURL: "https://github.com/matthuisman/i.mjh.nz/raw/master/PlutoTV/us.xml.gz",
                  epgLabel: "Pluto TV US guide"),
        .playlist(id: "plutoall", group: .fast, label: "Pluto TV · all regions",
                  detail: "Live TV · 3,125 channels when checked", slug: "sample-plutoall",
                  name: "Pluto TV · all regions", url: "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/plutotv_all.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "samsungus", group: .fast, label: "Samsung TV Plus US",
                  detail: "Live TV · 593 channels when checked · guide", slug: "sample-samsungus",
                  name: "Samsung TV Plus US", url: "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/samsungtvplus_us.m3u",
                  kindRaw: "live", country: "us",
                  category: "", epgURL: "https://github.com/matthuisman/i.mjh.nz/raw/master/SamsungTVPlus/us.xml.gz",
                  epgLabel: "Samsung TV Plus guide"),
        .playlist(id: "plexus", group: .fast, label: "Plex US",
                  detail: "Live TV · 699 channels when checked · guide", slug: "sample-plexus",
                  name: "Plex US", url: "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/plex_us.m3u",
                  kindRaw: "live", country: "us",
                  category: "", epgURL: "https://github.com/matthuisman/i.mjh.nz/raw/master/Plex/us.xml.gz",
                  epgLabel: "Plex guide"),
        .playlist(id: "plexall", group: .fast, label: "Plex · all regions",
                  detail: "Live TV · 2,876 channels when checked", slug: "sample-plexall",
                  name: "Plex · all regions", url: "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/plex_all.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "roku", group: .fast, label: "Roku Channel",
                  detail: "Live TV · 255 channels when checked · guide", slug: "sample-roku",
                  name: "Roku Channel", url: "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/roku_all.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "https://github.com/matthuisman/i.mjh.nz/raw/master/Roku/all.xml.gz",
                  epgLabel: "Roku Channel guide"),
        .playlist(id: "tubi", group: .fast, label: "Tubi",
                  detail: "Live TV · 179 channels when checked", slug: "sample-tubi",
                  name: "Tubi", url: "https://raw.githubusercontent.com/BuddyChewChew/app-m3u-generator/main/playlists/tubi_all.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "lgus", group: .fast, label: "LG Channels US",
                  detail: "Live TV · 459 channels when checked", slug: "sample-lgus",
                  name: "LG Channels US", url: "https://www.apsattv.com/uslg.m3u",
                  kindRaw: "live", country: "us",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "vizio", group: .fast, label: "Vizio WatchFree",
                  detail: "Live TV · 482 channels when checked", slug: "sample-vizio",
                  name: "Vizio WatchFree", url: "https://www.apsattv.com/vizio.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "xumo", group: .fast, label: "Xumo",
                  detail: "Live TV · 389 channels when checked", slug: "sample-xumo",
                  name: "Xumo", url: "https://www.apsattv.com/xumo.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "localnow", group: .fast, label: "Local Now",
                  detail: "Live TV · 542 channels when checked", slug: "sample-localnow",
                  name: "Local Now", url: "https://www.apsattv.com/localnow.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "firetv", group: .fast, label: "Amazon Fire TV",
                  detail: "Live TV · 122 channels when checked", slug: "sample-firetv",
                  name: "Amazon Fire TV", url: "https://www.apsattv.com/firetv.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "whaletv", group: .fast, label: "Whale TV Plus",
                  detail: "Live TV · 360 channels when checked", slug: "sample-whaletv",
                  name: "Whale TV Plus", url: "https://www.apsattv.com/whaletvplus_all.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "xiaomi", group: .fast, label: "Xiaomi TV+",
                  detail: "Live TV · 254 channels when checked", slug: "sample-xiaomi",
                  name: "Xiaomi TV+", url: "https://www.apsattv.com/xiaomi.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "tcl", group: .fast, label: "TCL Channel",
                  detail: "Live TV · 593 channels when checked", slug: "sample-tcl",
                  name: "TCL Channel", url: "https://www.apsattv.com/tcl.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "shovo", group: .aggregators, label: "IPTV-By-Shovo",
                  detail: "Live TV · 13,472 channels when checked", slug: "sample-shovo",
                  name: "IPTV-By-Shovo", url: "https://shovo127.github.io/IPTV-By-Shovo/index.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "worldiptv", group: .aggregators, label: "world_ip_tv",
                  detail: "Live TV · 14,147 channels when checked", slug: "sample-worldiptv",
                  name: "world_ip_tv", url: "https://romaxa55.github.io/world_ip_tv/output/index.m3u",
                  kindRaw: "live", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "tdt", group: .aggregators, label: "TDTChannels (Spain)",
                  detail: "Live TV · 574 channels when checked · guide", slug: "sample-tdt",
                  name: "TDTChannels (Spain)", url: "https://www.tdtchannels.com/lists/tv.m3u8",
                  kindRaw: "live", country: "es",
                  category: "", epgURL: "https://www.tdtchannels.com/epg/TV.xml.gz",
                  epgLabel: "TDTChannels guide (Spain)"),
        .playlist(id: "adult", group: .adult, label: "Adult (18+)",
                  detail: "Live TV · 46 channels when checked", slug: "sample-adult",
                  name: "Adult (18+)", url: "https://raw.githubusercontent.com/starottbdofficial/Adult-/refs/heads/main/playlist.m3u",
                  kindRaw: "live", country: "us",
                  category: "XXX Adult", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "m3uclxxx", group: .adult, label: "m3u.cl Adult (18+)",
                  detail: "Live TV · 27 channels when checked", slug: "sample-m3uclxxx",
                  name: "m3u.cl Adult (18+)", url: "https://m3u.cl/lista/XXX.m3u",
                  kindRaw: "live", country: "us",
                  category: "XXX Adult", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "iptvxxx", group: .adult, label: "IPTV XXX (18+)",
                  detail: "Live TV", slug: "sample-iptvxxx",
                  name: "IPTV XXX (18+)", url: "https://iptvmate.net/files/xxx.m3u",
                  kindRaw: "live", country: "us",
                  category: "XXX Adult", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "biskyt", group: .onDemand, label: "Free Movies (biskyt)",
                  detail: "On Demand · 912 titles when checked", slug: "sample-biskyt",
                  name: "Free Movies (biskyt)", url: "https://biskyt.github.io/legalFreeIPTVplaylist/movies.m3u",
                  kindRaw: "vod", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "pubdom", group: .onDemand, label: "Public Domain Movies",
                  detail: "On Demand · 29 titles when checked", slug: "sample-pubdom",
                  name: "Public Domain Movies", url: "https://raw.githubusercontent.com/onlinem3u/publicdomainm3u/main/movies.m3u",
                  kindRaw: "vod", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
        .playlist(id: "pubdoms", group: .onDemand, label: "Public Domain Series",
                  detail: "On Demand · 1 titles when checked", slug: "sample-pubdoms",
                  name: "Public Domain Series", url: "https://raw.githubusercontent.com/onlinem3u/publicdomainm3u/main/series.m3u",
                  kindRaw: "vod", country: "",
                  category: "", epgURL: "",
                  epgLabel: ""),
    ]
}
