# IPTV iOS

A native iOS TV guide and player, in SwiftUI — the iOS version of the
[IPTV Proxy web app](https://github.com/CoderCookE/iptv).

It has the same three tabs as the web app — a channel **Guide**, an
**On Demand** film library, and **Settings** — with a native AVPlayer,
a local proxy running on the device, and all data (playlists, settings,
favorites, recently watched, resume positions) stored on the device
with SwiftData.

## It ships with no playlists

This is deliberate, and it is the reason the app can exist at all: a
player app that ships with channels in it is treated by App Store
review as a streaming service and asked to prove licences for every
stream. A player that ships empty — like VLC — is a tool.

So this repository contains **no bundled playlists and no config file
listing any**. On a fresh install the Guide and On Demand tabs are
empty. You add your own playlists in Settings:

- **Add Playlist** — paste a name and a `.m3u` / `.m3u8` URL. The app
  fetches it and only saves it if it answers HTTP 200 with a real
  `#EXTM3U` playlist. If the playlist needs sign-in, pick it in the
  sheet's Sign-in section first — username + password (HTTP Basic
  auth) or a bearer token (or a full `Authorization` header value).
  The URL is validated with those credentials, and the password /
  token is saved in the Keychain on the device — never in the
  playlist, never shown again. The local proxy then sends it when
  fetching that playlist and its streams and segments; the proxy
  log records host and path only, never credentials. Deleting the
  playlist deletes its Keychain secret with it.
- **On Demand sources** — Settings → On Demand sources lists every
  On Demand source you have added, one toggle per source with a
  combined All on/off and its title count: the M3U (VOD) playlists
  plus the Internet Archive collections and the NASA library from
  the config file. A source switched off drops its titles from the
  On Demand grid, rails, search, Continue Watching, and counts, and
  its files are no longer tried at play time; switching it back on
  restores them without re-downloading. Add a playlist with
  **Add VOD playlist** (same validation, kind preset to On Demand),
  or import the whole list at once:
- **Import config file (playlists.json)…** — in Settings → On Demand
  sources. Copy `config/playlists.json` from the
  [IPTV web app repo](https://github.com/CoderCookE/iptv) to the
  phone and import it here. It holds the web app's playlists plus
  the 13 On Demand sources — Free Movies (biskyt), Public Domain
  Movies, and Public Domain Series (M3U playlists), 9 Internet
  Archive collections, and the NASA Image & Video Library. Archive
  titles are loaded from archive.org's advancedsearch + metadata
  APIs (public-domain filtered per the config, MP4 preferred) and
  NASA titles from the NASA image library API's seed queries, then
  merged into the one On Demand catalog — the same title from
  several sources is one card. A phone can't ingest whole
  collections (feature_films alone is ~30k titles), so each
  Archive collection loads its 50 most-downloaded titles per load
  and NASA loads the first 50 results per seed query; pull to
  refresh re-runs the same first page and only resolves titles it
  hasn't stored yet. Imported entries are your own sources;
  nothing is bundled in the app itself. A config entry can carry
  an `auth` block — `{ "kind": "basic", "username": "…",
  "password": "…" }` or `{ "kind": "bearer", "token": "…" }` —
  and on import the secret is moved to the Keychain and only the
  kind and username stay on the playlist. The config file itself
  is plain text, so credentials in it are plain text there: delete
  the file from the phone after importing.
- **Export config…** — in Settings → On Demand sources, next to
  Import. Writes the current playlists and On Demand sources back
  out as a version-2 `playlists.json` and opens the share sheet,
  so it can be saved to Files or copied to another phone;
  re-importing it on a clean install restores the same playlists
  and source toggles. A playlist that needs a sign-in is marked
  with an `auth` flag only (`{ "kind": "basic" }` or
  `{ "kind": "bearer" }`) — the password / token is never written
  out, so re-enter the sign-in after re-importing. The TMDB key,
  favourites, and resume positions are never exported.
- **Download guide as .m3u** — in the Guide's options menu
  (top right). Writes the channels currently shown in the Guide —
  enabled sources for the active profile, with the Guide's
  country / category / search / toggle filters in force — as a
  plain `guide.m3u` (`#EXTINF` with tvg-id, tvg-logo and
  group-title, one entry per channel, first origin only, plus the
  `#EXTVLCOPT` Referer / User-Agent lines a header-gated channel
  needs) and opens the share sheet, so it can be saved to Files
  or opened in another player like VLC. No sign-in is ever
  written: a channel that needs one will need it added again in
  the other player. An empty Guide says so plainly instead of
  exporting an empty file.

## TMDB key

Film details (summaries, posters, where to watch) come from TMDB, which
asks each user to have their own free key:

1. Create a free account at [themoviedb.org](https://www.themoviedb.org).
2. Open **Settings → API** and request a free Developer key.

Enter it in this app's **Settings → TMDB API key**. It is
stored in the Keychain on your device. The app only ever shows that a
key is present and its last 4 characters — **never put the key in the
code or commit it**.

## What syncs, and what never does

Settings sync through Apple's iCloud Key-Value Storage
(`NSUbiquitousKeyValueStore`, in `ICloudSettingsSync.swift`) — no
server, local-only by design.

**Syncs:** the Guide and On Demand toggles and defaults
(Favorites only, Only guide data, Adult visibility, Local only,
Hide WEBM-only, Hide no-playable-source, the film-detail toggles,
Trending / Suggestions, Movies-or-TV, the default country /
category), the active profile and every profile's settings
(including each profile's per-source on/off map), and each
playlist's VPN-only flag.

**Never syncs:** passwords and tokens (they stay in the Keychain
on the device that entered them), the TMDB key, playlist contents,
favourites, and resume positions.

**Merge policy:** while the app is running, a change from another
device wins for toggles and VPN-only flags. On launch, local state
is kept and then pushed — toggles are adopted from the cloud only
when never set locally, profiles are only created when missing,
VPN-only flags are not adopted. A change made offline can be
overwritten by the cloud value on the next launch or external
change; CloudKit record-level merging is the follow-up if that
ever matters.

**Setup:** the iCloud capability is wired in the project
(`iptv-ios/iptv-ios.entitlements` via `CODE_SIGN_ENTITLEMENTS` in
the app target's Debug and Release configs). In Xcode, check
Signing & Capabilities → iCloud → Key-Value Storage is on, and
sign in to iCloud on the device. Without the capability or an
iCloud account, the store silently does nothing and the app stays
local-only — Settings → Sync says "Not available" instead of
pretending to sync.

## Building it

The app has one third-party dependency — MobileVLCKit, the VLC
player for the formats AVPlayer can't decode (MKV, TS, AVI, MPEG,
WEBM) — managed with CocoaPods (see `Podfile`). On a Mac:

1. `pod install` (once, and again whenever the Podfile changes).
2. Open **`iptv-ios.xcworkspace`** in Xcode — *not* the
   `.xcodeproj`; opening the project file directly leaves the pod
   unlinked and the build fails on `import MobileVLCKit`.
3. Run it on your iPhone or the simulator.

`Pods/` and `Podfile.lock` are gitignored and never committed;
`pod install` regenerates them. The tvOS target has no pod — VLC
code is compiled out there.

This repository was written on a machine with no Xcode and no
CocoaPods, so **it has not been compiled here** — Swift syntax was
checked by inspection only. The first thing to do on a Mac is build
it and fix whatever Xcode reports.

## Checkpoints

Work lands in small checkpoints, one piece at a time, so progress is
visible:

- **Checkpoint 1** — app shell (Guide / On Demand / Settings tabs),
  empty state everywhere, local SwiftData data layer, Add Playlist
  with `#EXTM3U` validation, config-file import, TMDB key in the
  Keychain. No playback yet.
- **Checkpoint 2** — M3U parsing and Guide channel loading, with the
  pinned channel column and time ruler. Channels are parsed from the
  user's own playlists (name, tvg-id, logo, group, country resolved
  from the playlist / group label / tvg-id suffix, per-channel
  #EXTVLCOPT headers) and stored in SwiftData, so the Guide loads
  without re-downloading. No guide data yet — every programme slot
  says so, and "Only guide data" hides everything until the EPG
  checkpoint. No playback yet.
- **Checkpoint 3** — native AVPlayer playback with the local proxy
  (header-gated streams, origin retry). The player talks only to a
  small HTTP server on the device (loopback, ephemeral port), which
  relays the stream with each origin's Referer / User-Agent, rewrites
  HLS playlists through the proxy, keeps a master playlist's separate
  audio rendition instead of flattening it (flattening is what made
  the web proxy's 90's Kids stream fail with media error 4), and
  tail-trims live DVR windows. Duplicate listings of a channel merge
  into one channel with several origins; a failed origin falls
  through to the next and the player says so. AirPlay is on, with an
  in-player Stop. No bundled playlists, no YouTube extraction.
- **Checkpoint 4** — On Demand rails, search, and resume. The user's
  VOD playlists are parsed into films (title, year from a `year="…"`
  attribute or a trailing "(YYYY)", runtime from the #EXTINF
  duration, poster, group) and stored locally; the same title in
  several sources is one card, MP4 preferred, with the other sources
  kept for fall-through. The tab is Continue Watching (from the
  stored resume rows), one rail per genre group, then an
  alphabetical All titles grid; search collapses the rails into one
  flat grid of matches. Films play in the native player through the
  same local proxy, with Resume / From start and the position saved
  about once a second (a film watched to within 10 seconds of the
  end leaves Continue Watching). Removing from Recently Watched:
  swipe left on a film or video in Continue Watching's View all
  (long-press a rail card, or use Remove from Continue Watching in
  its details — the title stays in the library); live channels are
  listed in Settings → Recently Watched, with the same
  swipe-to-delete and a Clear all that asks first. Removing only
  deletes the history / resume row — never the title, channel,
  favourite, or playlist. No on-device transcode: Local only
  filters to titles the native player can decode, Hide WEBM-only
  hides WEBM-only titles, and WEBM-only titles are badged
  "WEBM · MAY NOT PLAY ON iPHONE" before anyone taps Play.
- **Checkpoint 5** — TMDB metadata, watch providers, and settings
  polish. Film details (synopsis, cast, director, genres, rating,
  poster) come from TMDB with the user's own key from the Keychain;
  every response is cached in SwiftData before it is shown (30 days
  metadata, 7 days watch providers / directory / recommendations),
  cache-first, throttled, with a 429 back-off to cached data.
  Titles are cleaned before searching and tried with the title year,
  then the playlist year, then no year, so paid providers don't go
  missing. Where to watch lists every enabled provider by category
  (Free, Free with ads, Subscription, Rent, Buy), linking to the
  service itself, TMDB only as a labelled last resort; a provider
  carried as paid is never also listed as free. Providers are
  individually toggleable in Settings, grouped by category with All
  on/off headers. "You might also like" mixes TMDB recommendations
  with library titles sharing genre/decade and hides when empty.
  In-app Play is always first. Settings also gains Show TMDB details
  and Show Where to watch toggles; Hide titles with no playable
  source stays on by default. No bundled playlists, no key in the code.
- **Checkpoint 6** — EPG guide data. Each playlist's own XMLTV guide
  URL (declared by the playlist itself, never bundled) is downloaded
  and parsed into SwiftData programmes — channel id, title, start,
  end, description — with gzip decompressed via the system zlib and
  a plain-XML retry for ".gz" URLs that serve one. Only programmes
  in the useful window are kept (started within the last hour,
  starting within the next 12 hours), auto-refresh is throttled to
  once per 30 minutes per playlist, pull-to-refresh forces a fresh
  download, and a failed fetch never wipes stored programmes. The
  Guide grid shows the programme playing now with a progress bar
  and minutes left, the next programme when nothing is on yet,
  "Loading…" while a guide is still downloading, and "Unknown" when
  a playlist declares no guide; "Only guide data" now hides exactly
  the channels with no programme data. If Xcode reports it cannot
  find the zlib module, add libz.tbd under the target's "Link Binary
  With Libraries" build phase.
- **Checkpoint 7** — YouTube & Vimeo import and playback. Paste a
  single video, playlist, or channel URL in Settings → YouTube &
  Vimeo; title, thumbnail, and duration come from the platforms'
  public oEmbed endpoints (and the public playlist page for
  playlists/channels), with no API key and no sign-in. Imports are
  stored in SwiftData, shown as a "YouTube & Vimeo" rail in On
  Demand (and in search), and managed in Settings — remove one
  video or a whole playlist at once. Playback is native AVPlayer
  through the local proxy, exactly like a channel: the video is
  resolved to a direct stream at play time (Vimeo's player config;
  YouTube's player API with several public client profiles, direct
  itag 22/18 MP4 preferred, signature-ciphered formats skipped),
  and the resolved URL is never stored, because direct stream links
  expire — every Play and every Retry re-resolves fresh. The proxy
  runs on the device, so requests come from the user's own IP,
  which should avoid the web app's YouTube datacenter bot-wall
  ("Sign in to confirm you're not a bot"). Where a platform won't
  give this device a stream — the bot wall, a private video, Vimeo
  DRM-only streams — the player says so plainly, with a Retry
  button. YouTube only: when resolving a direct stream fails, the
  video falls back to YouTube's privacy-enhanced embed (the Duck
  Player approach — a youtube-nocookie WKWebView), the UI says
  plainly that the embed is being used and why, and Retry always
  re-resolves through the proxy first. Vimeo has no embed fallback.
- **On Demand sources** — Settings gains an "On Demand sources"
  section at the top: every VOD playlist with its own toggle, a
  combined All on/off, its title count, Add VOD playlist (kind preset
  to On Demand), and Import config file (playlists.json)… for copying
  the web app's `config/playlists.json` in. The On Demand catalog now
  honours the toggles — a switched-off source's titles leave the grid,
  rails, search, Continue Watching, and counts, "You might also like"
  stops offering them, and the player no longer tries their files;
  switching a source back on restores its titles without
  re-downloading. Still no bundled playlists and no bundled config:
  the app ships empty and the config file stays user-imported.
- **Archive & NASA On Demand sources** — the config file's
  `onDemandSources` (version 2) is parsed on import: the 3 M3U
  entries stay VOD playlists, and the 9 Internet Archive
  collections plus the NASA Image & Video Library become On Demand
  sources in the same Settings section, with their own toggles
  that filter the catalog exactly like the playlist toggles.
  Archive titles load from archive.org's advancedsearch API
  (collection + mediatype, plus the config's exact licence clause
  where it has one) with each item resolved to its playable file
  via the metadata API, MP4 preferred; NASA titles load from the
  NASA image library API's seed queries with each asset resolved
  via its collection.json, ~medium MP4 preferred. The same title
  from several sources is one card. Bounded per load — 50
  most-downloaded titles per Archive collection, first 50 per NASA
  seed query — and a refresh only resolves titles not already
  stored. No playlist URLs are invented for Archive sources.
- **Authenticated endpoints** — a playlist can carry sign-in:
  username + password (HTTP Basic auth) or a bearer token, entered
  in Add Playlist or in a config file's `auth` block. The secret is
  saved in the Keychain on the device — never in SwiftData, never
  logged, never shown — and the local proxy sends it when fetching
  that playlist and its streams and segments. Deleting the playlist
  deletes its secret. The config file itself is plain text, so
  delete it from the phone after importing.
- **VPN-only sources** — a playlist can be restricted to "Only when
  VPN is connected" (Add Playlist, or its detail sheet in Settings).
  While no VPN is detected its channels show a lock in the Guide
  and its films show as locked in On Demand, and Play is disabled
  with the plain message "This source is restricted to VPN —
  connect to a VPN to play it" instead of failing silently. Settings
  → VPN shows the current detection state. Detection is a heuristic,
  not a guarantee: iOS has no API that reports whether any VPN is
  connected, so the app looks for the tunnel interfaces a VPN brings
  up (utun / tun / ppp / ipsec), with the system proxy settings as a
  secondary signal. NEVPNManager only reports the app's own VPN
  profiles, and this app has none — no Network Extension
  entitlement, no VPN of its own.
- **Sources list** — Settings opens with a Sources section listing
  every endpoint in one place: name, kind, sign-in state, VPN-only
  state, and whether it is switched on, with a lock while a VPN-only
  source has no VPN detected. Tap one for its detail sheet — on/off,
  change or remove its sign-in (a blank secret field keeps the saved
  one), the VPN-only toggle, and delete. The Live TV and On Demand
  sections below stay the working toggles.
- **Viewing profiles** — Settings → Profile. Profiles share the
  playlists: a profile only remembers which sources are shown and
  which filters are on (source toggles, Favorites only, Only guide
  data, Adult visibility, Local only, the film-detail toggles, the
  Movies-or-TV pick, and the default country / category). Switching
  a profile applies its settings; playlists, films, and favourites
  stay the same for every profile. Add, rename, and delete profiles
  there — the last profile can't be deleted, and deleting the active
  one falls back to the oldest remaining profile. On first launch the
  app asks which profile to use before showing the Guide; once
  picked it opens straight into the app on later launches.
- **iCloud settings sync** — Settings → Sync. Toggles and defaults,
  the active profile and every profile's settings, and each
  playlist's VPN-only flag sync through Apple's iCloud Key-Value
  Storage (see "What syncs, and what never does" below). No server
  of ours, and no server of anyone's: the app is local-only, and
  iCloud is Apple's own storage. It needs the iCloud capability
  (`iptv-ios.entitlements`, wired in the project) and an iCloud
  account signed in; without either, settings stay on the device
  and Settings says so. CloudKit / SwiftData CloudKit sync is the
  follow-up if key-value storage outgrows its job.
- **Checkpoint 8 — Apple TV (tvOS)** — a second target, `iptv-tv`,
  shares the iPhone target's sources (the `iptv-ios` synchronised
  group is in both targets' membership) and adds a first TV UI in
  `iptv-tv/`: a TV Guide navigable with the Siri Remote only (up /
  down in the channel list, right onto Play, left back, Select to
  play), with the same channels, programmes, local proxy, and
  AVPlayer playback as the iPhone Guide, plus a minimal Add source
  form and a Sources list so the TV — which keeps its own store,
  the iPhone's playlists do not sync to it — can ever show a
  channel at all. iOS-only UI (Guide / On Demand / Settings tabs,
  player sheets, share sheet, WKWebView Duck Player embed, "open
  in Safari") is compiled out on tvOS with `#if os(iOS)`; the TV
  entry point is `iptv-tv/TVApp.swift` and the iPhone's `@main` is
  compiled out there. VPN-only sources stay locked on TV: tvOS
  has no VPN-detection API, so `VpnMonitor` is a stub there that
  always reports no VPN. On Demand, Settings, search, and playlist
  sign-in are iPhone / iPad-only for now, and the TV UI says so
  where it matters. No bundled playlists on TV either — it ships
  empty, same as the iPhone app. See "Apple TV (tvOS)" below for
  what Eric still has to do in Xcode.
- **UI polish + performance** — one shared `DesignSystem.swift`:
  posters/logos load through a memory-cached `CachedPosterImage`
  instead of bare `AsyncImage`, so scrolling never re-downloads or
  flashes placeholders. The Guide is a real grid now: each
  programme is a block positioned by its start time and sized by
  its duration, with the programme on now highlighted with progress
  and minutes left, and the time drag lives in its own
  `GuideGridView`, so a drag frame re-renders only the grid instead
  of re-filtering every channel; the programme grouping is built
  once per render instead of once per channel; genre rails are built
  in one pass instead of twelve filters+sorts; TMDB genre enrichment
  saves once at the end instead of once per film; Settings counts
  titles once per render instead of once per source row. Grid cards
  fill their column (they were always 120pt wide in a flexible grid),
  rails share one header style, warnings are small pills, and long
  Settings explanations live in section footers.

## Apple TV (tvOS)

The `iptv-tv` target builds the same app for Apple TV. It shares
the `iptv-ios/` sources — the synchronised group is a member of
both targets — so a new Swift file in `iptv-ios/` is picked up by
both targets automatically. That is also the rule to remember:
**any new iOS-only file must be wrapped in `#if os(iOS)`**
(whole file, like the Guide / Settings / player sheets are now),
or the tvOS target will not compile. Shared logic (models, M3U /
EPG parsers, playlist loader, local proxy, TMDB service, auth /
VPN logic, profiles, iCloud settings sync) compiles on both with
no guards; `VpnMonitor` is the one split file — real detection on
iOS, a "no VPN" stub on tvOS.

What runs on Apple TV now: the TV Guide (channels, now / next
with progress, favourites, refresh), Add source, Sources
(remove), and full-screen playback through the local proxy. What
is still iPhone / iPad-only: On Demand, Settings, search, the
time-grid, playlist sign-in, the share sheet, the WKWebView
embed, and "open in Safari". VPN-only sources stay locked on TV.
Leaving the player stops playback — there is no mini-player on
TV yet.

To build it in Xcode (first time):

- Open `iptv-ios.xcodeproj`. Xcode should offer an `iptv-tv`
  scheme for the new target; if it does not, Product → Scheme →
  New Scheme and pick `iptv-tv`.
- Pick an Apple TV simulator (or a real Apple TV) as the run
  destination and build. This repository was written on a
  machine with no Xcode, so **it has not been compiled here** —
  Swift syntax was checked by inspection only, and the
  hand-edited `project.pbxproj` target is the first thing to
  verify: check that `iptv-tv` lists both the `iptv-ios` and
  `iptv-tv` synchronised groups under Target Membership, and
  that the iPhone target is untouched.
- Before any App Store submission, add a tvOS App Icon (and a
  Top Shelf image) to the project and set the target's
  App Icon in Signing & Capabilities — the target deliberately
  sets no `ASSETCATALOG_COMPILER_APPICON_NAME` yet, because
  there is no tvOS icon set in the repo, so it builds without
  an icon for now. The bundle id is `codercooke.iptv-tv` with
  the same team as the iPhone app; the entitlements file is
  `iptv-tv/iptv-tv.entitlements` (iCloud Key-Value Storage
  only, its own per-app store id).

## What NOT to do

- **Do not commit a TMDB key** or any password, in any file, ever.
- **Do not add bundled playlists** to this repository — that is what
  keeps it a player rather than a streaming service.
- **Do not commit the database** — no file ending in `.db` or
  `.sqlite`. SwiftData's store lives on the device and is private.
