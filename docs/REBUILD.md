# The Rebuild: design contract and institutional memory

**Status:** active. **Branch:** `rebuild`, created 2026-12-08 from
`main` at `4624f202`.
**Decision:** Eric, Dec 8, 2026, 23:03 EST — after four days of
performance-tuning rounds on the first architecture: *"create a
branch on this repo, write a detailed document with everything
we've learned and the design, and let's start over, making better
decisions for scale and performance."*

This document is the rebuild's contract. Part A is everything the
first build (v1, on `main`) taught us, each lesson with the
evidence that taught it, in the codebase's own terms. Part B is
the new design — decisions, not options. A future session, or
Eric, should be able to build from Part B without the
conversation that produced it, and Part A exists so the new build
never has to re-learn any of it the expensive way.

`main` stays untouched as the working reference build for the
whole rebuild. All rebuild work lands on `rebuild`, in small
incremental commits, one milestone at a time (Part B.7). The
v2 types carry a `V2` suffix in code (`FilmV2`, `FilmSourceV2`, …)
because they must coexist with the v1 types in one module until
cutover; the suffix is permanent — it is honest versioning of the
store schema, and the v2 store file is named for it.

---

# Part A — Everything we've learned

## A.0 Scale facts (the ground every lesson stands on)

- Eric's main playlist is an Xtream panel export of **~103,000
  entries**, kind `both`. A partial load put **29,379 channels**
  in the store; the film catalog is **~30,000 films**. Design
  numbers: **100k playlist entries, 30k films, 30k channels**,
  several sources per film. Anything O(catalog) is O(30k–100k);
  anything O(catalog) *per view render* is a freeze.
- The catalog is a **cache of remote data**: every channel, film,
  source and programme can be re-imported from the user's
  playlists. The user data worth preserving across a rebuild
  *would* be small and key-addressable. Eric's calls (Dec 8,
  23:15 and 23:16 EST) split it: the **catalog and activity
  data** (channels, films, programmes, favourites, resume,
  recently-watched) need no preservation and start fresh,
  while **setup data** (playlist definitions, config,
  profiles) carries over — he should never have to set the
  app up again. B.6 is written to those decisions and
  supersedes this framing.
- The app is local-only by Eric's standing rule: no custom
  server, no server-side proxy or transcode for iOS. The only
  network the data layer touches is the user's own playlist /
  EPG / TMDB endpoints, plus Apple iCloud Key-Value sync for
  settings and profiles (never credentials, never catalog data).

## A.1 SwiftData lessons

**L1. `@Model` objects are individually observable; materialising
the catalog on the main context is the original sin.** v1's first
Guide and On Demand loaded *every* `GuideChannel` / `VodFilm`
through `@Query` — 100k+ observable objects faulted in on the
main context — and filtered them in memory. No amount of caching
fixed first open: the fault-in itself was the cost. Every later
freeze (A.3) is this lesson recurring in a new place. Rule:
catalog tables are read only by background actors, in pages,
through `propertiesToFetch` limited to the fields the pass needs,
and cross the actor boundary as **plain value structs**.

**L2. Predicates are a straitjacket; design for it, don't fight
it.** Multi-condition `#Predicate` expressions timed out Eric's
type-checker, and `&&` does not combine `Predicate` values in
this toolchain. Working code uses **single-condition predicates
plus plain-Swift filtering over light projections**. A
`#Predicate` may compare only against **scalar values captured as
constants** — never against a property of a captured non-model
struct. That one bit hard: `FilmDedupe` compared
`$0.key == entry.finalKey` (a key path into a captured struct)
and produced a predicate the store could not evaluate; the fix
(`cd026e43`) hoisted the value to a local `let` first. A full-repo
sweep (86 files, 49 predicate sites) found exactly one instance —
it is a class of bug you grep for, not one you remember.

**L3. Indexes are not optional on the big tables.** `VodFilm`
had no index on `title`; the catalog's paging sorts by title, so
every 2,000-film page forced SQLite to sort the whole ~30k table
through a temporary sorter B-tree — on the main thread. Eric's
Instruments capture showed it plainly: `sqlite3BtreeInsert`
4.57s under `FilmCatalog.fetchPage`, Main Thread 14.63s of
14.66s, Severe Hang. The "inserts" were the sorter's. Fix
(`ef692278` + `#Index<VodFilm>([\.title])`): the scan moved to a
background actor (`FilmCatalogStore`) returning keys, and the
index lets the sort read in index order. `EpgProgramme` carries
`#Index([\.channelId, \.start])` for the same reason: the
programme window fetch walks each channel's programmes in start
order instead of scanning the table. Adding an index is a
lightweight, non-destructive schema evolution — Core Data builds
it in place over the existing store.

**L4. A unique key that isn't namespaced will collide silently.**
`TmdbCacheEntry.key` was `@Attribute(.unique)` across *all*
cache kinds, while three kinds (metadata, providers, trending)
share one title key. The second kind's insert failed *silently*
and wedged later saves; trending and curated data never
persisted, and the symptom (rails empty on relaunch) pointed
nowhere near the cause. Fix (`92ba4ebc`): the stored key is
`"<kind>|<key>"`. Rule: **a unique key encodes every dimension
of its identity, from the first schema, not after the collision.**

**L5. A `ModelContext` is not a thread.** v1's audit spent a
round on "is this context the main one?" before Instruments
refuted it: `ProjectionBackfillStore` was a proper actor all
along, and the freeze was the unindexed sort (L3). The questions
that matter are (a) is the worker an *actor* (own executor) or a
plain class called synchronously, and (b) is the function
`@concurrent` / `nonisolated async` (generic executor). Tests
therefore assert **executors** — work records
`Thread.isMainThread` in an `ExecutionProbe`, tests assert it is
`false` — never context identity. (A.2 is this lesson's sharp
edge.)

**L6. Small tables are not the enemy.** Playlists, profiles,
favourites, resume rows and provider prefs are bounded by user
actions, not by playlist size. `@Query` over *those* was never
indicted by any trace. The discipline in Part B is scoped to
catalog-scale tables; banning `@Query` everywhere would be
superstition, not engineering.

**L7. Model-layer hygiene.** Two v1 smells the rebuild does not
repeat: `UserPlaylist.hasAuthSecret` performs a **Keychain call
inside a model getter** (a side effect hiding in a property —
harmless at playlist scale, wrong in principle), and two catalog
models persist a **credential-derived value**: `StreamOrigin`
and `VodFilmSource` each carry an `authorization` field — the
playlist's `Authorization` header value, copied into every
stored channel origin (`originsJSON`) and film source
(`sourcesJSON`). That contradicts the app's own stated contract
on `PlaylistAuthKind` — *"the password / token lives in the
Keychain, never in SwiftData, never in a file"* — in spirit if
not in letter: the raw secret stays in the Keychain, but a value
that *is* a bearer credential for the panel sits in the catalog
store, once per source, at 100k-row scale. Part B reverses it
(B.8.2): catalog rows carry no credential material; playback
resolves auth from the playlist + Keychain at play time.

## A.2 The executor trap (the Dec 8 headline)

The project builds with **`SWIFT_DEFAULT_ACTOR_ISOLATION =
MainActor`** (app and test targets, in `project.pbxproj`) and
`SWIFT_VERSION = 5.0` language mode under a Swift 6.2 compiler —
which means **SE-0461 semantics**: under default MainActor
isolation, a merely `nonisolated` async function called from a
MainActor context **inherits the caller's executor**. Only
**`@concurrent`** forces the global concurrent executor.

Evidence, from Eric's second Guide trace (Dec 8, 22:36 EST,
~27s, 53,797 samples, recorded on the post-`238d9292` build):
18 hangs totalling **20.3s**, in a metronome of 0.6–1.3s pulses.
The main thread's top chain was `GuideView.body` →
`GuideView.rebuildDerived()` (6,393ms) → `GuideCatalog.scan`
(6,364ms) → the scan's chunk closure inside `autoreleasepool`
(6,064ms): `scan` was declared `nonisolated static func … async`
— verified at an older head and trusted — and its 5,000-row
chunk mapping ran **on the main thread**, one chunk ≈ one hang.
The scan had no `ExecutionProbe`, which is why the trap went
unnoticed; neighbouring functions (`countryCodes`, the
programme search) had probes and were genuinely off-main.

Fix (`bb47b09b`): `@concurrent` on `GuideCatalog.scan`,
`GuideCatalog.countryCodes`, `GuideProgrammeWindow.fetch` /
`searchMatchingChannelIds`, and all five `EpgLoader` background
ingest functions — the same trap, in every place a "background"
function was one keyword short. Each gained a probe, and the
tests call them **from `@MainActor` suites** and assert the probe
read `false`, mirroring the real callers.

Companion trap, same project setting: statics on default-isolated
types can't be referenced from nonisolated contexts. The Dec 8
compile-error family (`AppPreload` 'live', `FilmCatalog`
'pageSize', `GuideProgrammeWindow` 'chunkSize') was one class —
the fix pattern is `nonisolated static let` for constants, never
dragging call sites onto the MainActor (which would re-create
the freezes at compile time's invitation).

## A.3 View discipline (three trace-indicted instances)

The rule, bought three times: **no whole-catalog work on any
body / getter path — ever.** Views render cached plain values
held in `@State`; every derivation happens in a background actor
at a load boundary.

1. **FilmDetailView related films — 7,396ms on the main thread**
   (Dec 8 trace, 38s run). The detail view held an `@Query` over
   all ~30k `VodFilm`s and re-filtered the whole library *inside
   body evaluation*, per pass — decoding each film's sources JSON
   and calling the string-matching `mediaKind` getter per film.
   Fixed (`1e89afa3`) by `RelatedFilmsStore`, a background actor
   returning plain values; the view caches `[RelatedItem]` in
   `@State`.
2. **GuideCatalog.scan chunk mapping — 6,064ms on main** (A.2).
3. **SettingsView title counts — two hangs totalling 29.8s of a
   35s trace** (Dec 8, 22:50 EST). `SettingsView.body` →
   `unloadedEnabledSources` (10,876ms) → `vodTitleCounts`
   (10,870ms) → `films` (7,037ms) → `VodFilm.sources` getter →
   `VodFilmSource.init(from:)` (1,549ms): Settings materialised
   the whole catalog through an `@Query` and **JSON-decoded every
   film's sources inside a body getter**, on every body pass.
   Fixed (`16d6d236`) by a stored projection
   (`VodFilm.sourceSlugs`) plus `SettingsCatalogCountsStore`, an
   actor doing one paged pass over stored fields — no decodes.

Supporting rules from the same rounds:

- **A state-writing change signature must exclude per-keystroke
  inputs.** GuideView's `onChange(of: filterSignature)` embedded
  the search text, so every keystroke wrote `@State` and reset
  the grid. Fixed (`56dd9f17`) with `GuideFilterSignature` — the
  signature minus search text drives resets; search drives only
  fetches.
- **Derived keys must never include the rebuild's own outputs.**
  `applyScanResult` assigned `totalLiveChannels`, which was
  itself an input to `derivedKey` — every rebuild re-keyed
  itself and **scanned twice**. A favourite toggle in the detail
  sheet likewise changed `favorites.count` and forced a full
  rescan on dismissal with the favourites filter off. Fixed
  (`4d3a569e`) by removing outputs from the key and adding
  `GuideScanCache`, keyed by the scan's *true* input set
  (favourite keys included only when `favoritesOnly` is on).
- **Appearance-load gating.** Tab switches and sheet dismissals
  must never re-run catalog work: `AppearanceLoadGate`
  (`a00c5a6c`, `b359dfc2`) runs appearance loads once per
  data-version; reloads never blank content already on screen.
- **Equatable gating for grids** (`8ba65ff2`): grid content is
  wrapped so progress ticks and unrelated state changes don't
  re-evaluate every cell.
- **Frozen rails (RailFreeze, `6cf7e0c4`) were right and are
  kept** (B.4): the six rail groups freeze once on screen;
  background arrivals apply only at load-sequence boundaries.
  Named exceptions: the visible A–Z list and Continue Watching
  read live.

## A.4 The sourcesJSON lesson

`VodFilm.sourcesJSON` and `GuideChannel.originsJSON` store each
row's sources as a JSON-encoded string, decoded by a computed
getter (`var sources: [VodFilmSource]`) that builds a **fresh
`JSONDecoder` on every access**. For one film on a detail page
that is nothing. As a habit it became the app's most expensive
one: every catalog-scale question — playable? which playlist?
which slugs for the counts? — was answered by decoding JSON in a
loop, or by working around the decode:

- `hasSource(fromSlug:)` answers by **substring-matching the
  serialised JSON** for `"playlistSlug":"<slug>"`. It works only
  because the stock `JSONEncoder` emits no spaces — a query
  mechanism built on a serialisation detail. Any encoder change
  silently breaks filtering everywhere.
- The projection era (CatalogProjection.swift) patched the blob
  with stored scalar fields computed at write time — padded key
  strings (`;News;Sports;`, where the padding is what makes a
  `contains` test exact), `kindStored`, `sourceSlugs`,
  `isPlayableStored`, `nameSearch` — plus a backfill actor to
  stamp rows stored before each field existed. It worked, and it
  is a cache maintained by discipline next to a source of truth
  that fights every query.

The lesson, as a schema rule: **a JSON blob per row is fine for
one row and a tax on every catalog question. If a value is
computed from decoded JSON in a loop, the schema is wrong.**
Sources are queried per-source, per-playlist, per-format and
per-engine at catalog scale — so in v2, sources are records
(B.1), and the only blobs left are ones no code path ever needs
to look inside for more than one row at a time (B.1, "What stays
a blob").

## A.5 Loading discipline

Eric's principle (Dec 8, 11:18 EST): *"make sure we are using
that loading time if there is any work to do — we seem to skip
it sometimes then land on a page that has a CPU spike and
loading that needs to be done."* Entry must never land on a page
that still owes load work the preload could have absorbed.

- **An entry cap must be a real race.** `AppPreload.waitForEntry`
  raced the preload inside a `withTaskGroup` — and **a task
  group cannot exit until every child completes**, so the 6s cap
  was cosmetic: entry waited for the entire preload, and Eric's
  loading screen hung on "Loading your guide…" indefinitely.
  Fixed (`a45847d7`) with a continuation race (`EntryWaitRace`):
  nothing awaits the preload on the way out; the test uses a
  fake step that *never returns and ignores cancellation* and
  asserts entry still releases at the cap.
- **Preload does local reads only.** The gate behind the profile
  picker runs: projection backfill → Guide scan → first Guide
  page → first film page → **cache-only** TMDB warm
  (`ba31d80e` — cache-only *by construction*, the warm step has
  no network path). Adoption is signature-keyed; the gate never
  delays entry past its cap.
- **Store-writing passes are sequenced, single-flight, and run
  after entry.** Dedupe had crept into the awaited preload chain
  as step one — invisible to `pendingWork()` — thousands of
  merges, each with fetches and **its own `save()`**. It now runs
  after entry (`a45847d7`), saves are batched (1 per 50 entries,
  zero for a no-op pass, `af001587`), and the deferred TMDB
  enrichment pass **awaits the single-flight dedupe** before
  `enrichGenres()` (`1fd1faeb`) — two store-writing passes never
  run concurrently. Refresh is single-flight per slug
  (`runOncePerSlug` / `BackfillCoordinator.runOnce`).
- **Dedupe completion is a load-sequence boundary.** A dedupe
  pass that merged rows now republishes (re-page + rebuild
  inside a RailFreeze begin/end sequence, `53bbfd3a`'s
  `FilmDedupeCompletion`): duplicates self-correct in the same
  visit instead of only on next launch.
- **Progress is published on a leash.** `SourceLoadCenter`
  publishes at most once per 0.25s per source, change-only, with
  stage changes immediate (`310b3d9b`); the Guide's load bar and
  Settings' per-source labels read the same centre. The Dec 8
  trace cleared the load-status machinery as a freeze cause —
  ≤4 body passes/sec against an Equatable-gated grid — *because*
  of the leash, not by luck.

## A.6 Data semantics (keep these verbatim — they are correct)

**Film identity and merge.** A film's key is
`VodParser.mergeKey`: `"vod|<lowercased title>|<year>"` plus an
episode-marker suffix when the title carries one. Dedupe groups
by **normalised title + media kind** (`groupKey`: whitespace
collapsed, lowercased), then resolves years: a year-0 row (no
year metadata) joins the title's known-year entry **only when
the title has exactly one known year** — a 1989 and a 2008
series of the same name stay separate, and the year-0 row stays
its own entry between them. Survivor preference, in order:
**canonical year → whitespace-clean title → most sources →
smallest key**. Sources union by URL; genres union; `VodResume`
rows migrate to the survivor, newest position wins. Kind keeps a
film and a series of the same name and year apart. Episodes are
never dedupe candidates: the marker is in the merge key.

**Kind classification** (`FilmProjection.kind`, `238d9292`) —
decided once, stored, read everywhere. Precedence:
1. **URL structure** — any `/series/` source → `tv`; any
   `/movie/` source → `movies`; series wins disagreements.
2. **Group metadata** — label contains tv / series / show /
   episode / season → `tv`.
3. **Title heuristics** — episode marker, contiguous (`S01E04`)
   or spaced (`S01 E04`) → `tv`.
4. **Fallback `movies`** — the named error direction: a
   signalless series is shelved as a film (visible, playable,
   wrong tab) rather than films leaking into TV on a guess.
The bug this fixed: "A Pillow Case of Mystery" episodes —
spaced markers, an "Adventure" genre group, `/series/` URLs
nobody read — were classified as films, filled the Movies tab,
and read as duplicates.

**Episode markers live at the END of titles.**
`VodParser.episodeLabel(in:)` extracts the display label
(canonical `"S01 E04"`) from spaced or contiguous markers; it
is **display-only** — FilmCard's meta line leads with it (the
card's 2-line truncation was cutting the marker, which is what
made five episodes look like five copies of one film,
`53bbfd3a`). Identity functions are untouched by it.

**EPG.** Channels and programmes are separate loads. Programmes
come from the playlist's XMLTV URL, matched by **normalised
tvg-id** (`EpgParser.normalizeChannelId` — "@…" suffix stripped).
A channel with no tvg-id can never get guide data. Since the
channel-index pass (`c41b3817`, `EpgParser.parseChannelIds`),
coverage is known up front: `hasGuideData` means *the playlist's
guide lists this channel's id*, and programmes with unknown ids
are **skipped at ingest**, never stored. Ingest is
all-or-nothing per playlist (minus unknown ids); a failed fetch
never wipes stored programmes; refresh is throttled (30 min);
only the useful window is stored (started within the last hour,
starting within the next 12 hours), stale programmes pruned on
refresh.

**Playlist kinds.** `live` / `vod` / `both`
(`PlaylistEntryClassifier`, `042c68dc`, `9b0be7a2`): a `both`
playlist's entries split by URL — a direct video file is a film;
an Xtream `/movie/` URL is a film *whatever its extension*
(including `.m3u8`, `.ts`, extensionless); anything else is a
live channel (so a non-Xtream `.m3u8` in a `both` playlist is
always a channel). One switch per playlist, shared by Guide and
On Demand. Xtream specifics: `get.php` URLs are recognised
(credentials in the query, no Basic header needed); a bare
server URL + Basic sign-in constructs the `get.php` URL
(`a94c0e54`); `player_api.php` is rejected plainly (JSON API
parsing was never built). Auth re-adds the `Authorization`
header on **same-host redirects only**, never cross-host
(`AuthenticatedFetch`) — deliberate, keep it.

**Refresh and dedupe fetch patterns.** Refresh is an
**incremental diff keyed by stable identity**: unchanged rows
are never re-created, so favourites and resume survive a
refresh; each refresh still downloads and parses the whole file
(no delta feed exists). Dedupe's first implementation fetched
per entry (members + holders + resumes, ×2 each) — in the Dec 8
trace it was ~30s of diffuse small operations across a
background thread. Fixed (`c76c64c0`): **bulk chunked reads up
front** (5,000-key chunks: all member rows, all canonical-key
holders, all resumable rows), the apply phase in memory with the
holder set maintained as entries apply (kind-twin skip
semantics identical), same batched saves. The diff sessions are
actors with their own contexts and a `ranOnMainThread` result
field asserted false in tests (`d8a080c3`).


## A.7 Playback lessons

**The local proxy is the playback foundation; keep its contract
exactly.** `LocalProxyServer` (loopback only) exists because
browsers/AVPlayer can't set Referer/User-Agent and some origins
gate on them. Proven rules: playlist fetches **never forward a
Range header** (the Range-probe fix, `73ad5d2e` — forwarding it
broke channel starts); Pluto's jmp2.uk gets a **414 retry with
the query stripped once**, and a CODECS-less master gets its
**CODECS sniffed from the first segment** (`9a29a8b8`); every 502
is logged; the proxy log holds the last 200 entries and is
user-visible in Settings → Tools. Playback goes through proxy
URLs only, with per-origin fall-through and a per-play
`PlayDiagnostic` record ("Details — what happened" + Copy
diagnostics in both player sheets; `-16848` in a play means
proxy HTTP 502).

**One routing table, one "playable" definition.**
`PlaybackRouting` (Models.swift) decides film sources:
AVPlayer for `mp4 / m3u8 / mov / m4v` plus extensionless Xtream
`/movie/` URLs; VLC for `mkv / ts / avi / mpg / mpeg / webm`;
neither for `ogv` / unknown. `LivePlaybackRouting` decides live:
path ends `.ts` → VLC, else AVPlayer — **path only**, query
tokens can't flip it. Every surface (load filter, detail Play
rows, the not-playable note, the stored `isPlayable` projection)
reads the same verdict, so they can never disagree. AVPlayer
keeps full native AirPlay video; that is a product feature, not
an implementation detail.

**VLC facts (MobileVLCKit 3.7.5, landed Dec 8: VOD `5fbe9fcd`,
live `.ts` `5ec00b4a`).**
- `VLCMediaPlayer.play()` returns **Void**. Reading it as a Bool
  refusal signal was Eric's `VlcPlayback.swift:269` compile
  error, fixed in `4624f202` — the last commit on `main` and
  this branch's base.
- **No `addOption` anywhere** in the playing path (audit,
  `56f6b828`): no forced codec, no vout override, no deinterlace,
  no network-caching override. libvlc defaults → VideoToolbox
  hardware decode whenever codec/profile is supported. The codec
  probe (B1, below) is a separate `VLCMedia.parse`, never an
  option on playing media.
- **Software decode is the ~300% CPU suspect class.** H.264 is
  hardware everywhere; HEVC Main/Main10 on A10+ (exotic profiles
  can fall back); AV1 hardware only on A17 Pro / M3+ (Eric's
  iPhone 15 Pro has the silicon; libvlc 3.7's VideoToolbox
  routing for AV1 is uncertain); **VP9 is software on most
  devices**; MPEG-4 Part 2 / VP8 software but usually low
  bitrate. When a title spikes, its B1 probe line names the
  codec and settles hardware-vs-software — no player tuning
  fixes a software-decoded codec; the remedy is the native
  handoff where bridgeable (B2/B3, still Eric's open decision).
- **No AirPlay video API exists in MobileVLCKit** — it renders
  into its own drawable; there is no `allowsExternalPlayback`
  equivalent. VLC-routed titles reach a TV only by iOS Screen
  Mirroring. (Metal has the same wall: AirPlay video is an
  AVFoundation feature; FFmpegKit was retired in early 2025.)
  TVVLCKit 3.7.5 gives the Apple TV app its own VLC player
  (live only), which is why phone AirPlay for VLC titles matters
  less.
- **VLC cannot resolve YouTube page URLs** in MobileVLCKit (no
  Lua resolvers). It *can* play a direct resolved
  `googlevideo.com` stream URL, including VP9/WEBM. The designed
  fallback order — resolve → AVPlayer → VLC (resolved but
  AVPlayer-incompatible) → embed (resolution itself failed) —
  is Part B.5's carry-over design, not yet built.
- **Startup discipline** (`f3fb9f53`, from the "2 Guns"
  diagnostics paste: a record that ended at "Trying source 1 of
  1" with no origin attempt, no error, no state step): fall-
  through was driven *exclusively* by `.error`, but libvlc
  reports some failed opens as `.stopped` / `.ended`. The pure
  `VlcStartupPolicy` now decides: `.stopped` / `.ended` *before*
  the first `.playing` is a startup failure and falls through;
  after real playback they keep their old meaning. A per-origin
  **30s watchdog** (generation-guarded, cancelled by `.playing`)
  fails a stalled origin through the same path. **Every** player
  state change is a diagnostics step, media parse results are
  steps, and the record's proxy-log section stays current
  *during* the play — the next failing play is self-explaining
  from one paste. The AVPlayer view models share the older,
  thinner diagnostics pattern; the Dec 8 sweep flagged that gap
  and Part B closes it.
- **Resume parity for VLC:** the VLC film player saves
  `VodResume` on a cadence (throttled to 5s periodic, with
  `stop()` force-saving so exit points are exact — the original
  ~1/sec fetch+save on the view's *main* context for the whole
  playback was itself indicted and fixed in `56f6b828`), seeks
  on Resume, and deletes the row within 10s of the end. Imported
  YouTube/Vimeo videos reuse the same rows under `yt|…` /
  `vimeo|…` keys. No double-writers: one model owns each row's
  writes.

**The bridge (B1 landed; B2/B3 not built).** `NativePlayerBridge`
probes a VLC-routed title's codecs and classifies a verdict —
`.nativeCopy` (h264/hevc video + aac audio), `.audioTranscode`
(audio is ac3/eac3/dts/mp3), `.cannotBridge(reason)` — surfaced
as a "Native player handoff" line in the VLC sheets' Details.
B2/B3 (actually remuxing into AVPlayer) are **stopped**:
MobileVLCKit 3.7 has no documented stream-output API (VideoLAN
scopes sout to macOS VLCKit); the only conceivable route is the
undocumented `addOption(":sout=…")`. Whether to attempt it is
**Eric's open decision** — this document does not settle it
(B.9).

## A.8 Process lessons

- **Small incremental commits, reported SHAs, tests per
  milestone** — Eric's standing rule since Dec 6, restated Dec 8
  with "natural commit milestones" and "add some testing". New
  machinery goes in its own well-named files; views stay thin;
  tests land in the existing `iptv-iosTests` target in the
  existing style (Swift Testing, `@Suite(.serialized)`,
  `@MainActor` suites for executor assertions); **never weaken a
  test to make it pass by inspection** — a red test in Eric's
  Xcode means stop and report.
- **Traces over guesses.** Two Instruments exports (Dec 8)
  decided what three code audits couldn't: the unindexed title
  sort, the detail view's `@Query`, the executor inheritance.
  The export workflow is `xctrace export` on Eric's Mac (TOC +
  `time-profile` + `potential-hangs` tables as XML, zipped);
  `.trace` bundles can't be decoded on the Linux VM. When Eric
  reports a freeze, ask for the trace *and* start the code-side
  suspect list in parallel — the trace then convicts or clears
  each suspect in one pass.
- **Never assert a network block from this VM's egress.** The
  Dec 6 Riverman 403 saga: the VM saw a Cloudflare block page
  and the diagnosis was "zone-wide block"; the cause was Eric's
  wrong URL, and his phone's IP was never blocked. VM-side
  network evidence describes the VM's network, not the user's.
- **The Mac rules.** Always open `iptv-ios.xcworkspace`, never
  the standalone `.xcodeproj` (no Pods linked there — the
  recurring "No such module 'MobileVLCKit'" was a SourceKit
  diagnostic from the wrong file, never a build failure; the one
  dyld crash-on-open scare was the same cause). When Xcode
  errors against a verified-on-GitHub fix, **Shift-Cmd-K**
  (Clean Build Folder) first. `pod install` regenerates the
  pbxproj Pods integration: on a pull collision, the remedy is
  `git checkout -- iptv-ios.xcodeproj/project.pbxproj` → pull →
  `pod install` (the integration comes back; committed build
  settings survive). `ENABLE_USER_SCRIPT_SANDBOXING = NO` on the
  app and TV targets is a *deliberate* committed setting (the
  CocoaPods Embed Frameworks rsync sandbox failure), not drift.
- **Project mechanics that bite:** the targets use
  filesystem-synchronized groups — new Swift files under
  `iptv-ios/` are picked up with no pbxproj edit, and they
  compile into **both** the iOS app and the tvOS app (the TV
  target shares the folder), so iOS-only files are wrapped
  whole-file in `#if os(iOS)`. The project builds with
  MemberImportVisibility: every file imports what it uses,
  explicitly. Push discipline: the connected GitHub app's
  `push-files` only — never the `gh` CLI device-code flow, which
  does not work from this machine. Code only in pushes: no
  databases, Pods, or build products, ever.
- **Verification honesty.** Nothing in this repo compiles on the
  agent's machine (no Xcode, no CocoaPods there). Every commit
  is verified by Swift inspection; Eric's Xcode build is the
  real check, and his one-at-a-time error reports are part of
  the loop, not an embarrassment. Say plainly, every time, what
  was checked in code versus on device.

---

# Part B — The new design

## B.0 Principles

1. **The schema is designed from the queries.** Every
   catalog-scale question the app asks is a scalar, indexed read
   over stored fields. If a question needs decoded JSON or a
   computed property in a loop, the schema is wrong (A.4).
2. **Value structs are the only currency** between the store
   layer and views (A.1/L1). `@Model` objects never cross an
   actor boundary into a view.
3. **Every catalog entry point is provably off-main** — an
   actor, or `@concurrent`, with an executor probe in its result
   and a test that would fail if it regressed (A.2).
4. **Views render; they never derive** (A.3). All derivation
   happens in background actors at load boundaries and is cached
   in `@State` as plain values.
5. **Loading time is spent, not waited through** (A.5): preload
   absorbs what pages would otherwise owe; entry caps are real
   races; store-writing passes are sequenced single-flight.
6. **Playback is not redesigned.** The proxy, the routing table
   and the VLC discipline were validated by traces and on-device
   use; they carry over (B.5). The rebuild is about the data
   layer and view layer that kept freezing.

## B.1 Data model

Design rules applied to every entity: identity is a **namespaced
unique key** (L4); every field a filter, sort, count or search
touches is a **stored scalar**; sources and origins are
**records**, not JSON; there are **no `@Relationship`s** — v1
proved key-based references (slug / filmKey / channelKey) work,
and relationships add faulting and inverse-maintenance costs at
100k scale while complicating the actor/context story. Every
join in v2 is an indexed fetch by key. Field lists below are the
contract; M1 implements exactly this.

**PlaylistV2** (v1: `UserPlaylist` — the shape was right; kept).
Unique: `slug`. Fields: `name`, `url`, `kindRaw` (live/vod/both),
`isEnabled`, `country`, `category`, `epgURL`, `epgLabel`,
`authKindRaw`, `authUsername`, `vpnOnly`, `createdAt`,
`lastFetchedAt`, `lastFetchError`, `epgLastFetchedAt`,
`epgLastFetchError`. Secrets: kind + username only — the secret
itself lives in the Keychain under the slug, full stop (L7).
No index beyond the unique key; the table is user-scale.

**OnDemandSourceV2** (v1: `OnDemandSource`). Unique: `id`.
Fields as v1 (`typeRaw`, `name`, `isEnabled`, `mediaType`,
`licenseFilter`, `licenseFilterQuery`, `notes`, `playlistId`,
`collection`, `kind`, `apiBaseUrl`, `seedQueriesJSON`,
`createdAt`, `lastFetchedAt`, `lastFetchError`). Only Archive /
API sources are rows; `m3u` entries remain PlaylistV2 rows, and
films reference the one combined set of source ids (A.6).

**ChannelV2** (v1: `GuideChannel`). Unique: `key` (the merged
channel identity from the parser). Fields: `playlistSlug`,
`name`, `rawName`, `tvgId`, `logoURL`, `country`, `quality`,
`primaryStreamURL`, `primaryReferer`, `primaryUserAgent`
(denormalised from origin rank 0 so list rendering never joins),
`hasGuideData`, `fetchedAt`, and the stored filter fields
`isPlayable`, `categoryKeys` (padded `;News;Sports;`),
`nameSearch` (lowercased name), `tvgKey` (normalised tvg-id).
Index: `#Index([\.playlistSlug])` — per-playlist replace,
coverage marking and deletion are equality fetches. **No
originsJSON**: origins are ChannelOriginV2 records.

**ChannelOriginV2** (new — replaces `originsJSON`). Unique:
`id` = `"<channelKey>#<rank>"`. Fields: `channelKey`, `url`,
`referer`, `userAgent`, `rank`. Index:
`#Index([\.channelKey])`. Fetched for exactly one channel at
detail/play time — bounded by construction. **No `authorization`
field** (B.8.2): the proxy resolves the header from the origin's
playlist + Keychain when the play starts.

**FilmV2** (v1: `VodFilm`). Unique: `key` — the merge identity
(A.6: `vod|<lowercased title>|<year>` + episode suffix). v1 and
v2 keys agree because the identity rules do not change — that
keeps dedupe/refresh semantics comparable between the reference
build and v2; it is *not* a data-migration mechanism (nothing
migrates, B.6). Fields: `title`, `year`, `group`, `durationSec`,
`posterURL`, `kind` (**always stamped at ingest** — the
classifier runs there; there is no unstamped state and no
read-time fallback, B.8.11), `genreKeys` (padded canonical
genres — this *is* the storage: the canonical set is closed at
twelve, so the padded string is a complete representation, not
a projection of a blob; `genresJSON` does not exist in v2),
`nameSearch`, `isPlayable`, `isWebmOnly`, `primaryURL`,
`primaryFormat` (denormalised from the best-ranked source so
cards never join), `fetchedAt`. Indexes:
`#Index([\.title])` (the A–Z paging sort — L3) and
`#Index([\.kind, \.title])` (the mode-filtered paging path is
the app's primary one). The write cost of two indexes is paid
once, batched, in background ingest; the read cost they remove
was user-facing. Deliberately *not* stored: `sourceSlugs` —
with FilmSourceV2 records, per-source counts are an indexed
group-by over the source table (B.2); the padded string existed
only because sources were trapped in JSON.

**FilmSourceV2** (new — replaces `sourcesJSON`; the centre of
the redesign). Unique: `id` = `"<filmKey>#<url>"`. Fields:
`filmKey`, `url`, `format`, `sourceSlug` (playlist slug or
Archive/API source id), `posterURL`, `durationSec`,
`userAgent`, `referer`, `rank` (the v1 rank order: mp4 → m3u8 →
mov/m4v → webm → ogv → mkv → other), `engineRaw` — the
`PlaybackRouting` verdict stored at ingest (`"avPlayer"` /
`"vlc"` / `""`), so playability per source is a scalar read and
FilmV2.isPlayable is its stored roll-up. Indexes:
`#Index([\.filmKey])` (a film's sources, one fetch) and
`#Index([\.sourceSlug])` (per-source counts, per-playlist
deletion, source filtering). **No `authorization` field**
(B.8.2).

**ProgrammeV2** (v1: `EpgProgramme`). Unique: `key`
(`"<channelId>|<start epoch>"`). Fields: `channelId`, `title`,
`desc`, `start`, `end`, `fetchedAt`. Index:
`#Index([\.channelId, \.start])` — carried from v1 verbatim; it
was proven by the window fetch.

**TmdbCacheEntryV2**. Unique: `key` = **`"<kind>|<key>"` from
day one** (L4). Fields: `kind`, `json`, `fetchedAt`. The `json`
payload is a justified blob (below).

**FavoriteV2** — unique `key` (merged channel key); `name`,
`tvgId`, `streamURL`, `createdAt`. **RecentlyWatchedV2** —
unique `key`; `name`, `watchedAt`. **ResumePositionV2** (v1:
`VodResume`) — unique `key` (film key, or `yt|…` / `vimeo|…`);
`positionSeconds`, `durationSeconds`, `updatedAt`, and the
Continue Watching display record as **scalars**: `title`,
`year`, `posterURL`, `group` (v1's `itemJSON` blob is deleted —
B.8.9; scalars do the render-before-catalog job better).
**ViewingProfileV2** — unique `id`; `name`, `createdAt`,
`settingsJSON` (justified blob, below). **WatchProviderPrefV2**
— unique `providerId` (Int); `name`, `isEnabled`,
`lastSeenCategory`. **ImportedVideoV2** — unique `key`
(`yt|<id>` / `vimeo|<id>`); all-scalar fields as v1.

**What stays a blob, and why it's safe.** Three blobs survive,
each passing the rule *no code path ever needs to look inside
it for more than one row at a time*:
- `TmdbCacheEntryV2.json` — a keyed document cache. Lookups are
  by exact key; the payload is one title's TMDB document, read
  whole, at detail scale. TTLs as v1 (30d metadata / 7d
  providers / 24h trending, stale fallback).
- `ViewingProfileV2.settingsJSON` — profiles are O(5) rows,
  read whole on switch, written whole on change. The settings
  contain a per-source visibility *map*, which does not flatten
  into scalars honestly.
- `OnDemandSourceV2.seedQueriesJSON` — a settings-scale list on
  a user-scale table, read whole per source load.
Everything else that v1 kept in JSON — film sources, channel
origins, resume display records, genre lists — is records or
scalars in v2.

## B.2 Read model

**Value projections are the only currency.** The store layer
returns plain `Sendable` structs — `ChannelRow`, `FilmRow`,
`FilmSourceRow`, `ProgrammeRow`, count structs — never `@Model`
objects. A view that needs a film holds a `FilmRow`; the one
place `@Model` objects are materialised outside an actor is the
small user-scale tables (L6), and the detail/play paths that
fetch *one* film's sources by indexed key.

**Catalog services** (all actors, each owning a
`ModelContext(container)` created inside the actor):
- `GuideCatalogService` — stage-1 scan (filter → ordered light
  rows + **counts as byproducts**: per-category and per-country
  counts ride the scan result; nothing recounts), stage-2 paging
  over a cached key list, programme window fetch, programme-title
  search. Scan results are cached keyed by the scan's true input
  set (the `GuideScanCache` rule, A.3).
- `FilmCatalogService` — filtered paging returning **keys**,
  materialisation by keys (indexed IN-fetch, no sort), search,
  per-source counts via `FilmSourceV2.sourceSlug` group-by,
  decade counts — Settings' numbers come from here, never from a
  view-side pass of its own.
- `RelatedFilmsService` — the A.3.1 rule (same kind; same group
  or |Δyear| ≤ 10; never itself) computed in one paged pass over
  light projections, plus library matches for TMDB
  recommendation merge keys.
- `DedupeService`, `EpgIngestService`, `EnrichmentService`,
  `IngestService` — the write-side services (B.3 sequences them).

**Paging is the only read shape for catalog tables.** Every
catalog fetch is offset/limit paged (5,000-row internal chunks
for whole-table passes, page-sized for UI), `propertiesToFetch`
limited to the fields the pass reads, cancellation-aware
between chunks, and every whole-table pass runs inside an
`autoreleasepool` per chunk (the v1 chunk shape — it was the
executor, not the chunking, that was wrong).

**Offset bookkeeping is per row processed** (M3 amendment,
found while porting the film paging): a filtered slice's
`nextOffset` counts the raw rows the slice actually
processed, so a slice that fills mid-page resumes exactly
there. v1's scan advanced its offset by the whole raw page
before walking it, so a mid-page fill skipped that page's
unprocessed tail in every later slice — those films never
appeared, and v1's own paging test expected them (the two
could not both hold; the bookkeeping was the wrong side).
Filter *semantics* port verbatim; the bookkeeping is
corrected, and M3's tests pin completeness / non-overlap
including the mid-page-fill case.

## B.3 Concurrency rules (project law)

1. **Every store-touching entry point callable from a view is
   an actor method or `@concurrent`.** `nonisolated` alone is
   banned for async store work — under this project's default
   MainActor isolation it does not mean what it says (A.2).
2. **Every catalog result carries `ranOnMainThread`**, recorded
   by an `ExecutorProbe` inside the work, and every service has
   a probe test invoked from a `@MainActor` suite asserting
   `false`. A service without a probe test is unfinished.
3. **One context per actor**, created from the container inside
   the actor. The view (main) context serves only user-scale
   tables and single-row fetches by key.
4. **Single-flight coordinators** for refresh (per slug),
   dedupe, enrichment, EPG ingest and projection maintenance:
   a second caller joins the in-flight run, never starts a
   parallel one. **No two store-writing passes ever run
   concurrently.**
5. **The post-entry sequence is written down and fixed:**
   entry (cap-raced preload, local reads only) → dedupe →
   enrichment (which awaits dedupe) → TMDB cache-only warm.
   Dedupe completion republishes at a RailFreeze boundary.
6. Constants referenced from nonisolated code are
   `nonisolated static let` (A.2's companion trap).

Entry-point inventory (executor × probe test):

| Service entry | Executor | Probe test |
|---|---|---|
| GuideCatalogService.scan / page / window / search | actor | GuideProbeTests |
| FilmCatalogService.page / byKeys / counts | actor | FilmProbeTests |
| RelatedFilmsService.related | actor | RelatedProbeTests |
| IngestService.refresh (per slug) | actor + single-flight | IngestProbeTests |
| DedupeService.run | actor + single-flight | DedupeProbeTests |
| SourceAdminService.purgePlaylist / purgeFilmSources (M6) / channelCounts (M11a) | actor | SourceAdminProbeTests |
| ArchiveSourceService.refresh (M6) | actor + single-flight per source | ArchiveProbeTests |
| EpgIngestService.ingest | actor + single-flight | EpgProbeTests |
| EnrichmentService.run | actor + single-flight | EnrichmentProbeTests |
| RebuildStore.counts (M1 scaffolding) | actor | RebuildStoreTests |

## B.4 View rules

- **The body law:** no fetches, no JSON decodes, no whole-set
  derivations, no computed property that walks a collection —
  in `body` or in any getter a view reads during render. A view
  renders `@State` value caches and small user-scale `@Query`s
  (L6) only.
- **Refresh at load boundaries only:** `.task(id:)` keyed by a
  signature of the derivation's *true inputs* — never its own
  outputs (A.3), and per-keystroke inputs (search text) are
  excluded from any signature that writes state; they drive
  fetches only.
- **Appearance gating:** appearance loads run once per
  data-version; tab switches and sheet dismissals re-run
  nothing; a reload never blanks content already on screen.
- **RailFreeze semantics carry over unchanged:** rail groups
  freeze once on screen; background arrivals apply at
  load-sequence boundaries — appearance reload, explicit
  refresh, missing-sources load completion, **dedupe
  completion**. Exceptions: the visible A–Z grid + search, and
  Continue Watching, read live. Posters load asynchronously
  inside frozen rails.
- **Grid cells are Equatable-gated**; load-status publishing
  stays on the A.5 leash (≤1 per 0.25s per source, change-only).
- **Guide specifics carried over:** categories are the left
  drawer with scan-byproduct counts; the country picker lives
  in Settings only; there is **no "Show everything" reset
  button** in the Guide (Eric, Dec 8) — the empty state is plain
  text naming the active filters.

## B.5 Playback

**Carries over unchanged** (validated; do not redesign):
`LocalProxyServer`'s contract (A.7: loopback, Range rule, 414
retry, CODECS sniffing, 502 logging, 200-entry user-visible
log); `PlaybackRouting` + `LivePlaybackRouting` as the single
routing authority; the one `isPlayableInApp` definition;
`VlcStartupPolicy` + the 30s watchdog + every-state-a-step
diagnostics; resume parity and its save cadence; the
`PlayDiagnostic` record shape; the B1 codec probe and its
verdicts; per-origin fall-through; same-host-only auth header
re-adding on redirects.

**Redesigned (the data-layer seams only):**
- Play and detail read **records**: a film's sources are one
  indexed `FilmSourceV2` fetch by `filmKey`; a channel's origins
  one indexed `ChannelOriginV2` fetch by `channelKey`. No JSON
  decode on any play path.
- **Auth resolves at play time:** the player/proxy takes the
  source's `sourceSlug` → PlaylistV2 → Keychain secret and
  attaches the header to the proxy's origin requests. Nothing
  credential-shaped is stored on a catalog row (B.8.2).
- The AVPlayer view models get the **same diagnostics
  discipline** the VLC models got in `f3fb9f53` (live proxy-log
  section during the play, state steps) — closing the gap the
  Dec 8 sweep flagged.
- The resolved-YouTube fallback lands here as designed (A.7):
  resolve → AVPlayer → VLC (resolved stream, AVPlayer-
  incompatible) → embed (resolution failed). Vimeo unchanged
  (its resolver yields only AVPlayer-compatible streams).

## B.6 Migration / replacement strategy

**The rebuild replaces the store; it never migrates it in
place.** v2 uses its own store (its own `ModelConfiguration`
name — `iptv-v2`), built by the v2 schema. During the milestone
run both containers exist in the app; the new layer reads and
writes only the v2 store, and each screen migrates to it
milestone by milestone (B.7). The v1 store stays readable as
the reference build's data until cutover.

**The two decisions, recorded.** Dec 8, 2026, 23:15 EST —
*"We don't need to preserve existing data if that makes
things easier."* Then the refinement, 23:16 EST: **keep the
playlist sources and config** — he doesn't want to set those
up again. The design goal, in Eric's words: **he should
never have to set the app up again.** So the fresh start
applies to the catalog and activity data, and *not* to setup
data. There is no catalog migration machinery in this design
— no key-mapping layer, no catalog copy — and exactly one
small, bounded setup copy:

**What carries into v2 (setup data — dozens of rows, not
catalog scale):**
- **Playlist definitions** — the `UserPlaylist` rows whole:
  URL, name, kind, enabled state, country / category, EPG
  URL + label, auth kind + username, VPN-only flag, and the
  fetch bookkeeping reset to "never fetched".
- **On Demand sources** — the `OnDemandSource` rows whole.
- **Viewing profiles** — the `ViewingProfile` rows (id, name,
  settings): config-shaped (they define what each profile
  sees), so they carry with the same copy.
- **Watch-provider preferences** — the `WatchProviderPref`
  rows: small user configuration, same copy.

**The mechanism: a one-time copy at first v2 launch,**
reading the v1 store's config rows **read-only** against the
v1 models and writing their v2 counterparts, guarded by a
done-flag so it runs exactly once. It is mechanical, not a
mapping layer: the v2 config entities (B.1) deliberately
mirror v1's fields one-for-one, so the copy is field-by-field
assignment. It is an **M10 (cutover) mechanism, designed
here** — M1's schema already accommodates it unchanged, and
no milestone before cutover builds any of it. The alternative
— the app's existing config-file export/import — was
rejected for this job: it needs manual action in both apps
(the opposite of the goal), and the config format has no
representation for profiles or provider preferences. The
config path remains what it already is: a manual
backup/restore feature, unchanged.

**Secrets never move through any store.** The TMDB key and
the playlist credentials live in the Keychain, outside
SwiftData entirely. Verified in v1's `KeychainHelper.swift`:
service **`com.codercooke.iptv-ios`**, the TMDB key at
account **`tmdb-api-key`**, each playlist's secret at
account **`playlist-auth-<slug>`**. v2's Keychain access
reuses these identifiers **verbatim** — the existing entries
simply work in v2, with zero re-entry and zero migration
code. (And per B.8.2, v2 never writes credential material
into SwiftData in the first place.)

**Settings need no copy at all.** The toggles and defaults
live in UserDefaults under the `AppSettingsKey` names — the
same app binary reads the same defaults domain regardless of
which SwiftData store is active, so they persist across the
swap untouched. The iCloud-KV-synced subset
(`NSUbiquitousKeyValueStore` keys `settings.toggles`,
`activeProfileId`, `profiles`, `playlistVpnOnly` — see
`ICloudSettingsSync`) is likewise store-independent and
keeps syncing as before; credentials and the TMDB key never
sync (v1's rule, kept).

**What still starts fresh** (the 23:15 decision, standing
for these): **the catalog itself** — channels, films,
sources, programmes re-import from the carried-over
playlists on first v2 launch, the normal fresh-install path
for what is, after all, a cache of remote data (A.0) — plus
**favourites, resume positions and recently-watched**, which
re-accumulate through ordinary use, and the TMDB cache and
EPG, which refetch within their normal windows.

**End state:** at cutover the one-time setup copy runs, the
v1 models, stores and views are deleted (via `delete_file`
/ Eric's local git — `push-files` cannot delete), the v1
store file is removed once the copy has run, and `main`'s
role as reference ends. The `V2` suffixes stay (B.1).

## B.7 Milestone plan

Small, ordered, each with its tests, each building on Eric's Mac
before the next starts (his standing rule — a red build or red
test stops the line).

- **M1 — Schema + store foundation.** The B.1 entities,
  `RebuildContainer` (the v2 schema + container factory), the
  `ExecutorProbe` scaffolding and `RebuildStore` (a minimal
  catalog actor proving the pattern: own context, value results,
  probe). Tests: schema round-trips, unique-key behaviour
  (including kind-namespaced TMDB keys), indexed source/origin
  fetches by key, the probe test from a `@MainActor` suite.
  *This milestone lands with this document.*
- **M2 — Ingest.** M3U/Xtream parsing into v2 records; the
  classifier (A.6) and kind classification run at ingest;
  projections computed at write; refresh as an actor diff
  session (bulk reads, stable identity). Tests: classifier
  matrix (incl. `/movie/` / `/series/` / spaced markers), diff
  identity (unchanged rows untouched, user data survives),
  probes.
- **M3 — Catalog services.** GuideCatalogService +
  FilmCatalogService + RelatedFilmsService (B.2), scan cache,
  counts as byproducts. Tests: probe suite, paging completeness
  / non-overlap, parity against v1 semantics on fixtures.
- **M4 — Guide UI** on the new services: drawer, programme
  window, load-status centre, appearance gating.
- **M5 — On Demand UI:** paging, frozen rails, film detail +
  related service, DedupeService, the preload/entry race and
  the B.3 post-entry sequence.
- **M6 — Settings + profiles:** counts from FilmCatalogService,
  source management, config import/export onto v2.
  *Amendments recorded while building M6 (the milestone's own
  commit): (1) Archive / API source loading is part of M6's
  source management — Settings is the surface whose v1 form
  loads those sources ("Load missing titles"), and a v2
  management surface that can never load 10 of its 13 source
  kinds is not the surface B.7 describes. The loader is a port
  of v1's OnDemandSourceLoader fetch/parse semantics onto the
  M2 film-merge path (FilmIngestSession prepare/applyChunk,
  deliberately WITHOUT finish(): v1's Archive refresh is
  additive and never removes a source's stored titles, where
  finish() is the playlist-replace step). (2) The iCloud
  settings-sync engine stays v1-coupled through M6: its
  profile payload and per-playlist VPN-only flags read v1
  rows, so the v2 Settings carries no Sync section; porting
  the sync payload to v2 profiles is M10 cutover work, where
  the v1 layer's deletion forces the reckoning. The
  UserDefaults toggle sync the engine also performs is
  store-independent and keeps working. (3) Sections whose
  data is another milestone's stay with that milestone even
  though v1's Settings showed them: TMDB cache management
  and watch providers (M9), YouTube & Vimeo import (M9), the
  proxy log (M7). The v2 Settings omits them rather than
  pointing them at v1 rows.*
- **M7 — Playback:** proxy wiring to records, AVPlayer + VLC
  models with full diagnostics parity, resume parity, B1 probe.
  *Amendments recorded while building M7: (1) B2/B3 — the
  remux bridge's native-copy and audio-transcode stages — are
  deferred by Eric's decision (Dec 9, 2026): B1's probe and
  verdicts ship in M7, the bridge experiment is tested last,
  after the milestones (B.9 records the scheduling; the
  attempt-or-drop question stays open). (2) The mini-player's
  scroll collapse is NOT re-wired: v1's grid fed it from a
  scroll-offset callback, and the v2 grid (GuideGridViewV2,
  M4) exposes no offset feed — adding one touches the grid's
  Equatable gate, a grid change, not a player change. The
  slot ships with its collapse binding parent-owned and the
  expand-on-new-session rule in place. (3) Imported-video
  playback is not ported in M7: v1's live model also played
  YouTube/Vimeo rows, but v2's live model is channels-only
  and imported playback arrives whole in M9, where the B.5
  resolved-YouTube fallback chain (resolve → AVPlayer → VLC
  → embed) is designed to land. (4) The M7 audit repaired
  PlaylistLoader's dedupe visibility (`abf7b99f`): a
  pre-existing latent tvOS compile break on main — FilmDedupe's
  store types are iOS-gated while shared PlaylistLoader code
  referenced them — repaired with gates and comments only,
  zero v1 logic change.*
- **M8 — EPG:** EpgIngestService, channel-index coverage,
  window + search on ProgrammeV2.
  *Amendments recorded while building M8: (1) The parser's
  channel-id normalisation IS `IngestProjection.tvgKey`
  (M8a): one spelling of the rule for guide ids and stored
  channel keys alike, pinned by a drift-guard test, so
  coverage and programme matching cannot drift apart.
  (2) The ingest service stamps the playlist row's guide
  facts itself (M8b): coverage is marked from the guide's
  channel index BEFORE programmes are stored and stands
  even if the programme ingest then fails (it describes
  coverage, not stored programmes); the programme delete
  is scoped to the playlist's own channel-id set and runs
  only after a successful fetch + parse, so a failed
  refresh never wipes stored programmes. (3) The guide
  phase lives in GuideLoadRunner (M8c), after the channel
  phase of both flows — never-loaded guides in the
  missing flow, forced in a full refresh — with stale
  programmes pruned once per phase and guide-stage
  progress reported into the load centre. Its eligibility
  is read fresh off the rows, and channels-loaded is
  required in both flows: an ingest over zero channels
  would store nothing yet stamp the guide as loaded.
  Guide failures stay on the playlist row (and the load
  bar's failed count); they do NOT set the runner's
  loadError, which remains the channel stage's surface.
  (4) B.7's "window + search on ProgrammeV2" needed no
  new code in M8: the read side was GuideCatalogService's
  in M3; M8 is the write side that finally feeds it, and
  the Guide's loads no longer rest at guidePending.*
- **M9 — TMDB + imported videos:** cache store (namespaced
  keys, TTLs), enrichment sequenced after dedupe, watch
  providers, YouTube/Vimeo incl. the B.5 VLC fallback.
  *Amendments recorded while building M9: (1) The TMDB
  layer landed as TmdbServiceV2 + TmdbCacheStoreV2
  (M9a): the v3 key read from the Keychain per request,
  TTLs as B.1 records (30d metadata / 7d providers and
  directory / 7d recommendations / 24h trending, stale
  fallback), the stored key namespaced "<kind>|<key>"
  from day one (M1's fix of v1's collision), the free
  rule applied at sighting time (a paid carrier is
  never also Free/Ads), and provider preferences as
  WatchProviderPrefV2 rows created lazily — turning a
  provider ON with no row is a deliberate no-op (the
  row's absence IS "on"), where v1 seeded a row per
  directory provider up front. (2) Enrichment is
  EnrichmentService (M9b), sequenced by the post-entry
  sequence AFTER dedupe (B.3.5): a paged light scan,
  cache-batch genres, network details capped at 30 per
  run, provider priming capped at 30 per run, attempt
  claims by film key across runs; its warm(mode:films:)
  is cache-only and is ALSO the On Demand boundary's
  rail source (M9d) — the tab runs it at each rebuild
  boundary over the held rows. (3) Watch providers
  (M9c): Settings sections group directory ∪ prefs by
  last-seen category (a provider with no sighting yet
  groups under Other), per-provider toggles plus
  per-group All on/off, writes through the cache store
  with the scoped providers-only invalidation; film
  detail's Where to watch links to the service itself
  (WatchProviderLinksV2's verified search-URL table),
  TMDB's watch page only as the labelled fallback;
  Settings' key check rewired to TmdbServiceV2. (4)
  The TMDB rails (M9d) fill the frozen rail set at the
  boundary — Featured (first trending), Trending, the
  mode's curated lists, Highest rated from CACHED
  ratings only. For you runs on the genre signal only:
  v1 also scored trending providers, but the v2
  service does not surface per-film provider sightings
  as values, so the rail scores genre overlap with
  what's trending (the genre list bridges trending
  ids to names). TMDB cards open TmdbTitleSheetV2 —
  details + providers, "In your library" with the
  jump when TmdbLibraryMatchV2 matches, the plain
  not-in-library line otherwise; Play lives only in
  the library detail. (5) Imported videos (M9e):
  ImportedVideoImportService (actor, own context,
  executor probe — B.3's inventory gains its row) owns
  inserts/deletes; classification, oEmbed/playlist
  metadata, and the resolvers are network statics
  ported from v1 verbatim, except the resolver now
  returns the stream's mimeType and
  ImportedPlaybackRoutingV2 routes by its codecs —
  B.5's chain in ImportedPlayerModelV2: resolve →
  AVPlayer → VLC (resolved but AVPlayer-incompatible)
  → the embed only when resolution itself failed
  (YouTube only; Vimeo's failures stay honest
  errors). Playback is a one-origin proxy session with
  the models' diagnostic/resume discipline; resume
  rows live under the yt|… / vimeo|… keys, and
  Continue Watching's tap routes those keys to the
  imported player. The On Demand rail's tap opens the
  player directly — v1 interposed a detail view; in
  v2 the player sheet is the detail and management
  lives in Settings. (6) The platform enum's v2 home
  is ImportedVideoServiceV2.swift AT M10: the enum
  cannot be defined twice in one module, and v1's
  ImportedVideo.swift still compiles on this branch,
  so M10 moves the enum definition into the v2 file
  verbatim in the same commit that deletes v1's file —
  it must not delete the file first. (7) The TMDB
  cache Settings section (the M6 amendment's M9
  assignment) landed with M9e: held stats + a clear
  through the cache store.*
- **M10 — TV + cutover:** the TV app on the new layer (its own
  store, as v1), the cutover (B.6 — the one-time setup copy
  runs; no catalog or activity data moves), v1 layer deletion.
  *M10 amendment (Dec 10, 2026, as built):* (1) The setup
  copy reads the legacy store FILE directly via SQLite3
  (read-only, runtime table/column introspection over the
  Core Data Z-layout, defensive throughout), not "read-only
  against the v1 models" as B.6 worded it — the v1 SwiftData
  model classes are deleted in this same release, so there
  are no v1 models left to read through. (2) Collision rule
  (B.6 was silent; conservative reading): an existing v2 row
  always wins — the copy inserts only missing keys and never
  overwrites a row the user has since created or edited. The
  durable done marker is set only after a successful save, so
  an interrupted copy retries whole; the legacy store file
  (plus -wal/-shm) is removed after success. (3) Fetch
  bookkeeping resets to never-fetched: explicit in B.6 for
  playlists, and the same reading was taken for On Demand
  sources, whose titles likewise do not move. Secrets never
  move through any store — the Keychain identifiers are
  shared verbatim. (4) Sequencing: extractions of the shared
  machinery first (SharedTypes, profile definitions, config
  format, loader types, playback/B1-probe types), then the
  iCloud sync port, the TV move, the entry cutover (copy →
  ensure Default → seed → warm, which also closes the
  seed-vs-preload slug-snapshot race), then M10j: the
  ImportedVideoPlatform enum moved verbatim into
  ImportedVideoServiceV2.swift with v1's ImportedVideo.swift
  tombstoned in the same commit (never delete first, never
  duplicate), the tombstone itself removed in the sweep.
  Between M10j and the sweep the tree deliberately does not
  compile as a whole — remaining v1 files reference the
  tombstoned model; all of them are in the deletion set.
  (5) Deletion inventory (M10k): a fresh reference search
  over the 116 keep files (Rebuild/, iptv-tv/, the 15 shared
  root files, 48 surviving test files) against every type
  declared across the 69 delete candidates found only false
  positives (v2 namesake nested types, SetupCopyService's
  SQLite entity-name string literals, a UI string) plus two
  real references, fixed in the prep commit (a KeychainHelper
  overload whose only callers were being deleted; one routing
  test ported to resolved values). Deleted: 42 v1 app files
  (the v1 models, loaders, catalogs, views, player models,
  TMDB layer, and the ConfigExport/NativePlayerBridge/
  ImportedVideo/Item tombstones) and 27 v1-only test suites.
  MiniPlayerView.swift and PlayDiagnostics.swift stay as
  shared foundation, as do the other shared root files
  (DesignSystem, StreamOrigin, LocalProxyServer, …); the
  project uses filesystem-synchronised groups, so no pbxproj
  edit was needed. main remains the untouched v1 reference.
- **M11 — Apple TV UI** *(added Dec 9, 2026, Eric's decision)*:
  bring the TV app from its v1 minimal surface (Guide +
  full-screen player + Add source / Sources) up to a sorted,
  complete UI on the v2 layer: On Demand on TV, Settings /
  source management on TV, search, the time-grid guide,
  sign-in, and the missing App Icon + Top Shelf assets. M10
  stays exactly as scoped above — M11 is the UI parity /
  polish milestone AFTER cutover, not part of it.
  *Early stopgap (Dec 9, 2026):* the TV empty state gained
  the "Load sample sources" button ahead of M11 — it
  inserts the Free-TV live sample as an ordinary v1
  UserPlaylist in the TV's own store (same slug and name
  as the iPhone seed), because typing a playlist URL on
  TV (no paste in the TV simulator) left the demo stuck
  on "No sources yet." The rest of M11 is unchanged.
  *Slice plan (recorded Dec 10, 2026, at M11's start):*
  M11 lands in six slices, each a working TV app, in
  dependency order — shell before surfaces, the Guide's
  catalog fix before any new catalog surface:
  (a) **M11a — navigation shell.** A tvOS `TabView` root
  (`TVRootView`) owning the launch sequence exactly once
  (setup copy → Default profile → iCloud settings sync →
  gated missing load, moved out of the Guide so no tab
  switch can re-run it), the load signals the runner's
  callbacks raise (the TV runner had none — `@Query` was
  hiding that), and full-screen player presentation, so
  every tab plays through one seam. Tabs appear only when
  they work: M11a ships Guide + Settings, where Settings
  absorbs the existing Sources / Add source / sample
  rows unchanged in behaviour (its per-source channel
  count moves off a whole-catalog `@Query` onto a
  counted fetch in `SourceAdminService`). No placeholder
  On Demand tab that looks broken for two slices — the
  tab arrives with its surface in M11c, and Search with
  M11b. The tab enum is the one place M11c slots in.
  (b) **M11b — Guide on v2 services + time-grid +
  search.** The M10 TV Guide's `@Query` over ALL
  `ChannelV2` and `ProgrammeV2` was a catalog-scale
  violation of B.3/B.4 carried over from the v1 minimal
  surface; M11b deletes it. The TV Guide and Search read
  the same plumbing as the iPhone Guide — `GuideCatalog
  Service` scan (counts as byproducts) + paged
  `ChannelRow` values + `GuideWindowStoreV2`'s one
  window fetch, keyed by the stored tvg key — through
  one shared list model, never a fork of the filter or
  paging logic. The grid is 10-foot shaped, not the
  iPhone grid stretched: one focusable row per channel
  (Select plays; programme blocks are not focus stops),
  three visible hours over the shared 12-hour window,
  hour navigation in the header, a now/next detail strip
  following focus, favourites on the row's context menu.
  Search is its own tab (the tvOS idiom) over the same
  scan, channel names and programme titles, debounced.
  Pure grid/window/selection math lives in the shared
  sources (`TVGuideLogic.swift`) so the iOS test target
  pins it; only the SwiftUI is tvOS-gated.
  (c) **M11c — On Demand + film playback on TV.** The
  film catalog services are already shared; the work is
  the TV surface (rails/grid/detail at 10 feet, resume)
  and un-gating or TV-shaping the film player models,
  which are iOS-only today — that gate, not the catalog,
  is the slice's risk.
  (d) **M11d — Settings / source management.** The full
  source surface M11a only absorbed: playlist detail,
  enable/disable, per-playlist Referer/User-Agent
  override editing (the Dec 10 overrides have no TV
  editor until here), Guide defaults (country included —
  M11b deliberately does not apply a country filter the
  TV has no control for), and config import.
  (e) **M11e — sign-in.** Playlist username/password on
  TV (Keychain, the shared auth resolution), closing the
  "sign-in is iPhone-only" copy in Add source.
  (f) **M11f — App Icon + Top Shelf + close.** Assets,
  the milestone bump in `RebuildInfo` (it stays M10
  until M11 as a whole lands), and this section's
  close-out record.
  Standing constraints across all six: playback, error
  screens, ATS, YouTube resolution, pipe headers, header
  overrides and the sample list are done work, not M11
  work; no channel health checks; the remux bridge
  (B2/B3) stays deferred exactly as recorded; every
  catalog surface is paged/windowed values from a
  background service (B.3/B.4 have no TV exemption); the
  focus engine is first-class — predictable tab focus,
  no focus traps, Menu/back and full-screen player
  presentation unchanged.
  *M11a–M11b landed (Dec 10, 2026; not compiled on the
  build machine — Eric's TV build is the check):* the
  shell is `TVRootView` (Guide / Search / Settings,
  launch once, `TVLoadSignals` wiring the runner
  callbacks the TV never had, `TVPlaybackPresenter` as
  the one live-play seam); Settings absorbed Sources /
  Add source / samples with counted channel counts; the
  Guide and Search read `TVChannelListModel` over
  `GuideCatalogService` plus `GuideWindowStoreV2`, and
  no catalog `@Query` remains anywhere in `iptv-tv/`.
  Decisions the later slices inherit: one focusable row
  per channel (blocks are never focus stops), hold
  Select to favourite, three visible hours stepped by
  header buttons inside the shared 12-hour fetch, a
  filter with no TV control is not applied (country and
  only-guide-data wait for M11d), and TV logic lives in
  the shared sources so the iOS tests pin it. For M11c:
  `FilmCatalogService`, `OnDemandViewLogicV2`,
  `PlaybackService.filmPlayData` and the VLC film model
  are already shared; `FilmPlayerModelV2` is iOS-gated
  but UIKit-free (AVFoundation/Combine/Foundation, like
  the already-shared live model), so the gate looks
  like a one-line un-gate plus a TV player view, not a
  port — verify on the first TV build rather than
  assuming. `OnDemandServicesV2` is inside the iOS-gated
  OnDemand view, so the TV tab builds its own holder
  (the TVLoadSignals precedent), and the Archive sample
  row joins Settings/On Demand with the surface that
  can show it.
  *M11c landed (Dec 10, 2026; not compiled on the
  build machine — Eric's TV build is the check, and it
  caught the slice's first lesson live: TVRootView
  declared ObservableObjects without `import Combine`,
  which MemberImportVisibility makes a conformance
  error in the USING file; every iptv-tv file now
  imports Combine itself):* Guide / On Demand / Search
  / Settings. The tab is the LIBRARY, and its one real
  design difference from iPhone is recorded rather than
  drifted into: the iPhone pages the whole visible
  catalog into a held set behind its launch preload;
  the TV has no preload gate and no B.3/B.4 exemption,
  so rails come from `FilmCatalogService.railScan` — a
  bounded walk of light title-ordered pages into an
  accumulator that keeps thirty keys per canonical
  genre/decade, the newest twenty, and true counts
  (iPhone rail rules unchanged) — and the grid pages
  sixty at a time, whole mode or one genre (`page`
  gained a genre narrowing). `TVOnDemandModel` carries
  the channel model's discipline (gates per half, so a
  genre pick never rescans rails; load debounce; never
  blank; superseded pages dropped). Filters only where
  the TV has controls (Movies/TV, genre; unplayable
  always hidden, WEBM visible through VLC; iPhone
  toggles and rail switches wait for M11d). Loading:
  missing film sources are offered on the tab, never
  auto-loaded at launch — the app opens on the Guide
  and a 30k-title Archive fetch must not stand in front
  of it; explicit sample/Add-source loads run at once;
  Archive stamps ride the catalog key; dedupe follows
  film loads. Playback: `FilmPlayerModelV2` un-gated
  after inspection (UIKit-free, every AVPlayer call
  already made by the shared live model on tvOS), one
  cover and one presenter seam for live+film, AVKit
  owns native transport, VLC gained Play/Pause and
  clamped 30-second skips over its resume-seek fraction
  path plus a finished state; Menu stops and the models
  force-save resume exactly as on iPhone. Detail:
  backdrop/poster, Resume-at first, whole-row source
  buttons naming source and player, TMDB details and
  TMDB-aware related, where-to-watch DISPLAY-ONLY (no
  tvOS browser/WebKit), no film favourites invented
  (iPhone has none), no-key degradation stated. Search
  runs both film modes under the same query. Scope cuts,
  for a later slice to pick up deliberately: TMDB rails
  (Featured/Trending/curated/For you/Highest rated —
  the iPhone warm takes the held catalog as input, so
  TV needs a bounded warm and a TMDB title surface
  built properly, not half of M11c) and imported
  YouTube/Vimeo (no TV imported player; resume rows
  untouched, just not posters). For M11d: Settings
  currently lists Archive sources read-only and VOD
  playlists without a title count; the tab's filter
  logic (`TVFilmFilterLogic`) is the one place new
  controls (Local only, Hide WEBM-only, rail toggles,
  country/only-guide-data for the Guide) plug in;
  TMDB key entry belongs there (the detail already
  degrades and says so); source switches must write
  through `ProfileStoreV2` so `TVFilmSurface` and
  `TVChannelSurface` keep reading one truth; config
  import reuses `ConfigTransferV2` (check its gating
  before assuming, as M11c checked the film model).

  *M11d landed (Dec 10, 2026; not compiled on the build
  machine — Eric built intermediate pushes live and caught
  three lessons: a TV Settings root referencing views in the
  NEXT commit is a red build, so every pushed commit must be
  compile-complete; Sendable Codable DTOs under default
  MainActor isolation must be `nonisolated`; and a pushed TV
  screen with zero focusable elements cannot hold focus, so
  Menu exits to the tvOS Home Screen instead of popping —
  every pushed screen now has a focus stop in every state):*
  the slice grew by Eric's calls through the day, in order.

  **Settings redesigned, both platforms, same organization**
  ("just 1 long disorganized list of options"): five sections
  with status subtitles — Sources / Profile / Playback / Data
  / About — each its own screen, source detail its own screen,
  sub-screens for rails and watch-provider categories.
  `SettingsOrganizationV2` holds the full inventory so nothing
  was lost: Sources (playlists, On Demand sources, all on/off,
  Add, missing titles, not imported, samples, playlist and
  source detail, sign-in home, headers, VPN flag, YouTube &
  Vimeo iPhone-only); Profile (who's watching, manage profiles,
  Guide defaults, On Demand filters including the previously
  control-less Local only, rails, film details, watch
  providers, Recently Watched; TMDB rail toggles, curated lists
  and imported rail iPhone-only, matching M11c's cuts);
  Playback (automatic routing stated — no invented switches —
  VPN, and the proxy log v2 Settings never had, with error copy
  corrected to Settings → Playback → Proxy log); Data (config
  import, iPhone export, iCloud, TMDB key/cache, storage);
  About. No app reset exists and none was invented. TV gained
  full source management, header-override editing, profile
  switching, TMDB key entry (secure, presence only), and the
  controls that unlock country / only-guide-data / film toggles
  / rail switches through the one logic place each.
  `ConfigTransferV2` was un-gated after inspection (UIKit had
  already left it) and config import from a typed URL landed
  on both platforms — capped, ephemeral, scheme filled in,
  address never logged, same secret rules; TV export skipped
  (nowhere to export to); a LAN listener deferred as a new
  authenticated surface, not a reuse of the loopback proxy -
  later dropped Dec 11, 2026 at Eric's call (see the 01:04 note
  at the end of this document); not pending work.

  **MP4 on demand fixed** (The Pawnshop and Sita, identical
  -1001s): the proxy relay buffered the upstream body WHOLE
  and only logged and sent on completion, and AVPlayer's
  request after its 2-byte probe is the file — 88 MB at
  Archive's ~2.5 MB/s before the first byte. HLS segments
  never showed it. The media relay now streams delegate
  chunks with backpressure (suspend above 4 MB pending),
  head and log line first, client disconnect cancels the
  download. Shared proxy: iPhone had the same ceiling.

  **Large-playlist loading shows real state**: the centre's
  counts and publish gate always existed; channel ingest fed
  them nothing. Phases at real boundaries (Downloading /
  Checking what's stored / Loading… 40,000 of 103,000 entries
  at committed chunks / Finishing / guide counts), one shared
  loading view, a bar only for a real fraction. Channels
  appear per playlist, not per chunk — re-scanning a growing
  100k catalog would spend the load's CPU on display and set
  TV focus chasing rows; loaded sources stay browsable.

  **iPhone and Apple TV sync** ("we want the iOS and appletv
  app to sync", overriding the separate-stores design): both
  entitlements name the iPhone's KVS identifier, so the TV
  joins the existing store; Xcode must still regenerate both
  profiles with the capability — a plist does not prove
  provisioning, and the Settings text names both causes of
  "Not available". `SetupSyncV2`: source definitions,
  provider prefs, favourites (500) and resume (200) in one KVS
  key beside toggles/profiles; union first sync, tombstoned
  deletions, newest per item, playlist identity by sanitized
  address. Secrets never enter KVS — query passwords are
  stripped, the username becomes the Basic sign-in, and
  fetch-time completion puts the Keychain secret back into
  get.php/xmltv.php. iCloud Keychain deferred (shared access
  group + migration needs two real devices to prove). Catalog,
  programmes and TMDB cache never sync.

  **Removing a source** is reachable everywhere (loaded
  samples were static text on both platforms; they open the
  detail now), the cascade gained its missing programme
  purge with cross-source guide-id survival, and every removal
  pushes its tombstone at once. **All web-app sources** are in
  Sample sources: 41 of 42 config playlists verified live
  Dec 10 with counts (dzh0ni 404, left out), plus the ten
  known On Demand, grouped FAST / aggregators / On Demand /
  Adult (18+) opt-in; channel playback not claimed from the
  VM (jmp2/FAST block datacenter egress). The catalogue comes
  out before any App Store submission.

  *Scale amendment, same day:* Eric's panel is not 103,000
  entries, it is **1,215,433** (#EXTINF markers — live plus
  VOD, truly entries), and "Checking what's already stored"
  froze: prepare() materialised every stored channel, origin,
  the whole film catalog and the playlist's sources as models,
  one context retained every insert for the whole panel,
  Cancel only abandoned the wait while the ingest job ran on,
  and per-playlist visibility meant an empty On Demand for the
  duration. M2's chunking was right; its stored side was not.
  Now: keys-only prepare (propertiesToFetch), chunk-scoped
  bulk IN fetches for the chunk's rows, a fresh context per
  chunk, empty-store reads skipped, owner cancellation
  propagated to the job, visibility boundaries every 100,000
  entries. Incremental commit with resumable idempotent re-run
  is the recorded trade at this scale; finish() still deletes
  stale keys only after every chunk, and EPG stays its own
  phase. Remaining known weight, named not hidden: the
  playlist text itself is one buffered String (hundreds of MB
  at 1.2M entries), each chunk is parsed by both parsers, and
  catalog scans/counts over a million films have not yet met
  this store — Instruments on Eric's device decides which is
  next.

  For M11e: the sign-in home is `TVPlaylistDetailView`'s
  sign-in section (saved kind/username, Keychain-secret
  presence, bare-server state, "sign-in needed on this device"
  for synced definitions). Mirror the iPhone rules exactly —
  none/basic/bearer, blank secret keeps a same-kind saved one,
  secret only in Keychain, save refreshes through the runner —
  and design Add-source sign-in too, since a bare Xtream
  server cannot validate without credentials. Synced and
  config-imported definitions are the test fixtures already on
  the TV.

  *M11e landed, M11f generated but not yet in a build
  (Dec 10, 2026; nothing compiled on the build machine —
  no Xcode):*

  **The Riverman trace, and what it corrected.** Eric's
  14:33 EST Instruments export was the pre-scale-fix
  build (symbols prove it: the old prepare's origins
  predicate at IngestService line 195; the keys-only fix
  has it at 194, and the stored-count commit landed
  mid-trace). Parsed with backtrace references resolved
  (81% of samples — the earlier analyzer dropped them,
  so its inclusive weights were a fifth of the truth),
  the 199 s window says: **main thread, 90.2 s severe
  hang at 100% of main, inside
  `ChannelParserV2.parseThrowing`**, after 6.2 s in
  `PlaylistChunkerV2.next()` — the first 10,000-entry
  chunk, never committed, which is the "0 of 1,215,434
  entries" screenshot in the current build too. Under
  `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` every
  unannotated parsing type was MainActor-isolated, so
  the IngestService actor hopped to main for every chunk;
  the executor probes recorded at the actor's entry and
  in the sessions, never inside a parse, so they passed
  while the law they guard was broken. Not a deadlock,
  lock or unresumed continuation: main at 100% CPU,
  `attribute()` 31.7 s, `isFilm` 28.6 s (URL parsing
  three times per entry), bridged NSString lines
  (characterAtIndex the top leaves), Debug-generic
  Character chunking. Film prepare was 58.3 s in the
  background (the materialisation the scale fix
  replaced; entry counting 0.5 s, channel prepare
  1.2 s). And `DedupeService.perform` burned 140 s of
  background CPU for the whole recording without leaving
  its scan: sorted by key in 5,000-row offset pages, the
  store re-sorted the catalog under a localised compare
  per page. Fixes: every parsing type, the EPG parser
  and delegates, `FilmDedupeV2` and `ExecutorProbe`
  `nonisolated`, the probe riding into each parse; the
  chunker scans bytes with Data's search (CRLF, CR-only,
  #EXTGRP and a marker inside a name pinned); native
  Swift lines; classification and format without URL
  parsing, format once; 5,000-entry chunks; progress
  reports the in-flight chunk before parsing it
  ("reading the next 5,000"), the committed count still
  exact; the dedupe scan unsorted in 50,000-row pages
  (nothing needed the order). Cancel could not work
  while main was blocked; off main it can. The general
  lesson stands beyond ingest: **an unannotated type in
  these targets is MainActor work, whoever calls it** —
  logic an actor runs must say `nonisolated`, and a probe
  must record inside the work, not at its door. Catalog
  scans that sort in the store and page by offset
  (Guide, FilmCatalog) are the next suspects at this
  scale, named not yet touched: the trace showed them at
  2.8 s and ~2 s a pass against dedupe's 140, so they
  wait for their own trace.

  **M11e sign-in.** The rules live once, in
  `PlaylistSignInLogicV2` (shared, tested): none / Basic
  / Bearer, blank keeps a saved secret only for the same
  kind with a secret really in the Keychain (a synced
  Basic + username definition, or any kind change, needs
  it typed), "No sign-in" deletes the secret and clears
  the row, a query-credentialed Xtream address needs no
  separate sign-in, Add refuses a kind with no secret
  before the network and builds the header validation
  runs with. The iPhone detail and sheet were refactored
  onto it (two tightenings: Bearer drops a stale Basic
  username; whitespace-only is blank for the dirty check
  too). TV gained both forms: the detail's sign-in home
  with entry (save refreshes through the runner and
  reports the stamp; a synced sanitized get.php/xmltv.php
  is completed from the Keychain at fetch time), and Add
  source with sign-in BEFORE validation, since a bare
  Xtream server cannot become get.php and an
  authenticated playlist answers 401 until credentials
  exist. Secret only in the Keychain, row kind +
  username, no message carries a typed value. Unproven
  until the TV build: secure field, remote keyboard,
  picker focus.

  **M11f assets, and why the milestone does not bump
  yet.** There was no icon at all: an empty iOS AppIcon
  set, an empty AccentColor, no TV app-icon name. One
  mark, shapes only (`tools/generate-app-assets.py`):
  glass TV screen, system-blue play button, faint guide
  rows on deep navy; tvOS layered home icon 400×240 /
  800×480 and store icon 1280×768 (opaque back, screen,
  play button), Top Shelf 1920×720 / 3840×1440 and wide
  2320×720 / 4640×1440 in the TV target's own catalog
  (it also includes the iptv-ios group), iOS 1024
  master. **The PNGs are not in the repo**: the GitHub
  connector is UTF-8 text only and refused them, and
  Contents.json referencing missing images would be a
  red build, so the generator (which also names the
  brand assets in the TV build settings) is what landed.
  One local run — `python3 -m pip install pillow`, then
  `python3 tools/generate-app-assets.py` — or the
  delivered zip, then commit the PNGs from that checkout.
  `RebuildInfo` stays M10 until the assets are in a build
  Eric has seen on the TV home screen; bumping on
  generated-but-unbuilt artwork would be the label lying
  about the build, which is the one thing it exists not
  to do.

  **M11's recorded cuts, for a later slice to pick up
  deliberately:** TMDB rails on TV and imported
  YouTube/Vimeo on TV (M11c, unchanged); the LAN config
  listener (a new authenticated surface, M11d - dropped Dec 11,
  2026 at Eric's call, so no longer a cut to pick up); iCloud
  Keychain for secrets (shared access group + migration,
  needs two real devices — M11e's per-device entry is the
  honest path until then); and a dynamic Top Shelf
  extension (continue watching), which is a new target,
  an app group and provisioning, with no shared-container
  data path today — static Top Shelf now, extension when
  it can be built and proved on the device.

### Demo seed data *(recorded Dec 9, 2026, Eric's decision)*

For easier testing, a v2 store with no playlists and no On
Demand sources is seeded once, at the gate's first-launch
point (beside the v2 Default profile ensure), with two
sample sources: the Free-TV project's playlist (free-to-air
channels; verified at seeding time: HTTP 200, 2,190 entries,
broadcaster streams, no adult groups) as a live PlaylistV2,
and the Internet Archive `feature_films` collection
(public-domain feature films; verified via the IA API) as an
`archive_collection` OnDemandSourceV2 shaped like the config
file's `ia-feature` entry. The seeded rows are ordinary
rows — kind stamped, enabled, "Sample" in their names, no
special-case code paths downstream — and they delete
through the normal Settings paths. Seeding never runs over
a user's own setup (both tables must be empty). **Caveat,
known and accepted for now:** the app's original posture
was no bundled sources at all (the App Store 5.2.3 shape —
a generic player the user adds sources to); this seed is a
testing convenience and is revisited before any submission.

*Sample list + Pluto (Dec 10, 2026, Eric's decision):*
"can you add Pluto to the list of sample Playlists we can
load?" Samples are now a LIST (`SampleSourceV2` /
`loadSample`), not all-or-nothing: iPhone Settings carries
an always-present Sample sources section (Free-TV, Pluto
TV US, Internet Archive films — per-row Load/Loaded, per-
sample outcome), the TV empty state and Sources carry the
live rows, and the iPhone Guide empty state gains a Pluto
button. That shape matters beyond tidiness: the old button
lived only in empty states, so a sample added later was
unreachable on any install that already had sources. The
launch seed and the empty-state "Load sample sources"
button are unchanged (Free-TV + Archive); Pluto is opt-in
only. The playlist is Eric's own web-app source
(BuddyChewChew app-m3u-generator `plutotv_us`, regenerated
Dec 7, 2026; verified Dec 10: 458 jmp2.uk redirector
channels, 22 groups, no adult, its i.mjh.nz gzip XMLTV
guide live) as `sample-pluto`, an ordinary live row with
the guide preset and NO header overrides preset — the
playlist supplies none and the web proxy played these
addresses Dec 6 with no manual pair. On what Pluto
actually needed from us: CORS was only ever a browser
problem (the native proxy has none); session parameters
are minted by the jmp2 redirect at play time, not baked
into the playlist; and the real work was already in the
proxy — redirect base URL (35d7d119), the 414 query-strip
retry for stitcher variant URLs, CODECS sniffing, and
serving a muxed variant directly instead of a skewed
constructed master — plus, this pass, Referer/User-Agent
surviving redirect hops. Headers are the one part that was
NOT load-bearing for Pluto. Honest gap: jmp2.uk times out
to the build VM's datacenter network and 403s the web
crawler, so channels were not re-verified end-to-end on
Dec 10; the first on-device play is that check, and a
host that starts refusing the app's default identity is
exactly what the new per-playlist overrides are for. Same
caveat as the seed above, sharper for a commercial FAST
service: personal testing convenience, revisited before
any submission.

### HTTP streams *(recorded Dec 10, 2026, Eric's decision)*

HTTP sources are allowed, via ATS arbitrary loads
(`NSAppTransportSecurity` / `NSAllowsArbitraryLoads`) on both
app targets. Settled from evidence: TV sample playback worked
for good HTTPS channels, and Eric's screenshot of an HTTP
upstream showed the local proxy's URLSession fetch refused by
App Transport Security and surfaced as a proxy 502 — 374 of
the Free-TV sample's channels were plain http at probe time,
and the same wall stood in front of http-only Xtream panels
(the open B.9 question this closes). Because the proxy fetches
upstreams with URLSession, a media-only ATS exception would
not cover playback; arbitrary loads is the setting that lets
an http:// playlist or stream through. Mechanically: the ATS
dictionary cannot be expressed as an `INFOPLIST_KEY_` build
setting, so a shared partial `Info.plist` at the project root
(outside the filesystem-synchronised groups, so it is never
copied in as a resource — the TV target includes the iptv-ios
group too) is merged into each target's generated Info.plist
via `INFOPLIST_FILE`, Debug and Release, iOS and tvOS.
**Caveat, known and accepted for now:** this is a personal
player for user-supplied sources; App Review justification for
arbitrary loads would be revisited before any submission,
same caveat family as the sample sources above.

### YouTube live channels *(recorded Dec 10, 2026, Eric's decision)*

"Resolve YouTube live channels to real streams." A live origin
whose address is a YouTube page — `watch?v=…`, `youtu.be/…`,
`/live/<id>`, `/@handle/live`, `/c/…/live`, `/channel/…/live`,
`/user/…/live`, legacy `/<name>/live`, mobile variants, bare
channel addresses — is resolved **at play time, every play**
(`LivePageResolverV2`), never at ingest: a resolved
googlevideo manifest expires and is bound to the address that
asked for it, so it is stored on no channel row and cached
across no plays. The primary path is the live page itself
fetched with the iOS Safari header set, which is what makes
YouTube serve the mobile page carrying
`streamingData.hlsManifestUrl` (verified live Dec 10, 2026 on
the sample's real addresses, Eric's `user/canalabctv/live`
included; the desktop page carries no manifest, and the
player API answered UNPLAYABLE / LOGIN_REQUIRED for the same
videos from the probe network). A channel-live URL needs no
video id up front — the page's canonical link names the live
video, and a channel that is not live serves the channel page,
which is reported as exactly that. Only a page that says the
video is playable but carried no manifest falls back to the
imported-video player-API resolver, extended to take
`hlsManifestUrl` — one YouTube resolver, not two. The resolved
manifest plays through `LocalProxyServer` like any other
origin (the proxy already sends its YouTube header set to
googlevideo hosts, and segments being address-bound is why
resolution and relay both happen on the device); it carries no
playlist headers and no Authorization, and the proxy log cuts
googlevideo paths to their kind, since the session — device
address and signature — rides in the path. Failure is a plain
sentence naming the real problem (not live, private, sign-in
wall, YouTube's own reason), the channel's next origin is
tried, and there is **no embed fallback for live**: tvOS has no
WebKit, and the iPhone live players keep the same plain error
rather than growing a second surface — B.5's embed chain stays
imported-videos-only. Twitch / Dailymotion / Vimeo pages in a
live playlist are recognised and refused plainly as web pages,
not streams; no Twitch resolver was built.

### Per-playlist Referer/User-Agent overrides *(recorded Dec 10, 2026, Eric's decision)*

"Add per-playlist Referer/User-Agent overrides" — closing
the B.9 question about per-playlist fields. `PlaylistV2`
gains `refererOverride` / `userAgentOverride` (defaulted
stored strings; the schema is unversioned, so SwiftData's
inferred lightweight migration adds them to an existing
`iptv-v2` store in place and existing rows read empty).
THE precedence rule lives in one pure value,
`PlaylistHeaderOverrides` (SharedTypes.swift): a non-empty
manual override wins over the headers the playlist file
supplied per channel / film source (`#EXTVLCOPT`, EXTINF
attributes, pipe suffixes), each field independently;
empty or whitespace-only leaves the stored headers — or a
fetch's default User-Agent — untouched; values are
trimmed. Resolution is at play / fetch time only, never
written onto catalog rows, so clearing an override needs
no re-ingest: `PlaybackService` applies a channel's
playlist overrides to its origins and each film source's
OWN playlist overrides to that source (an Archive / API
slug names no playlist and is untouched), the playlist
fetch stamps them over the request builder's Xtream /
default User-Agent, and the guide fetch carries them too.
The proxy already sent the origin's pair on playlist,
variant, audio, segment, key, and init fetches; what was
missing was redirects — `AuthRedirectDelegate` now
re-applies the original request's Referer / User-Agent on
every hop (FAST listing-host → stitcher / DAI chains are
the case: URLSession's proposed redirect request is not
guaranteed to carry the headers the request was built
with), while Authorization is still restored same-host
only and now stripped explicitly cross-host. Headers are
not credentials: Authorization stays Keychain-only, and
the overrides travel whole in config export/import
(omitted when empty; legacy configs decode with none) and
in the iCloud key-value map by slug (empty-string
tombstones, unknown slugs preserved — a missing slug is a
playlist only the other device knows, never "cleared").
Editing is the iPhone playlist-detail "Request headers"
section; the TV has no playlist-detail surface until M11,
but its playback honors overrides already in its store
(shared slugs arrive via iCloud). A YouTube page origin
resolved at play time drops the overrides with the rest of
the origin's headers — the resolved manifest keeps the
proxy's YouTube header set, per the YouTube decision
above. What this does NOT do: generate or refresh provider
session parameters, or get past an IP allowlist / region
lock — a host refusing the network itself still refuses.

### Interrupted loads continue *(recorded Dec 10, 2026 — Eric quit mid-load and loading never came back)*

Load state was memory only and no iPhone load ever started by
itself, so a quit load simply stopped: a first load sat partial
behind an unpressed "Not loaded" offer, a refresh sat partial
under its old stamp reading "Loaded". The contract now:
every playlist load checkpoints on disk (`IngestCheckpointV2`) —
a marker before the download (phase, entries done of total, byte
offset, fetch time, a hash of the fetch identity, never the
address), the payload when it fits a 768 MB cap (sandbox only,
hashed filename, iOS file protection, deleted on completion /
cancel / clear / remove, never synced, exported or logged; it
carries panel stream addresses exactly as the catalog rows do),
and the seen keys appended per committed chunk, because the
diff's deletion pass and duplicate handling are only correct
with the committed chunks' keys in hand. Order per chunk: rows
commit, keys append, marker moves. At launch a load the user
already asked for continues automatically — iPhone post-entry
BEFORE dedupe (dedupe re-keys films; seen keys must meet the
catalog the interrupted load left), TV in its launch sequence —
from the kept payload at the committed chunk, or by honest
re-download when the payload is stale (over a day), missing,
corrupt or over the cap, with the load screen saying which for
the whole load. A never-asked-for load still waits for its tap;
entry is never blocked on a resume. Explicit Cancel, failure and
empty-parse clear the checkpoint; only a death leaves it. Guide
loads carry a marker and re-run whole (EPG stays all-or-nothing).
The first launch of the checkpoint build examines the
pre-checkpoint store once and continues what it can prove was
interrupted (never stamped yet rows stored with no recorded
failure; channel rows written well after the success stamp) —
once only, so a later Cancel is never resurrected, and never
guessed at where no evidence exists (a stamped film-only
playlist; a refresh whose committed chunks were unchanged).
Archive/API source loads are NOT checkpointed: they resolve in
memory and apply at the end, so a quit loses that run whole and
the previous catalog stands — named, not hidden.

### Favourites first, and the sidebar that froze *(recorded Dec 10, 2026 — three reports in one evening)*

A playlist and a guide are each one file in panel order, so nothing
downloads earlier; prioritisation starts when the payload lands
(`FavoritesFirstV2`). Favourites are channels and global (films cannot
be starred; profiles differ in visibility, the star table is one), so a
playlist's favourites are every star keyed to its slug. The stars are
found by needle in the payload's bytes with Foundation's optimised
search — the exact `tvg-id` attribute text the parser requires, or a
name-only star's cleaned name plus its longest word — never a second
parse pass; no stars, no scan. Candidates are verified by the parser's
own merge key, extracted whole in file order, and committed through the
ordinary session before the first chunk. THE SAFETY RULE: the general
chunks still apply every entry, favourites included, so a listing the
scan missed lands exactly as it always did and the catalog is the plain
load's catalog — equivalence is a test, not a hope. With the checkpoint
the pass runs in the checkpoint's order (rows, seen keys, marker; an
optional `favoritesFirstDone`, so older markers decode and their resume
runs the pass over the kept payload), offset unmoved. The guide commits
the stars' programmes first and only then deletes the rest's old rows;
every flow loads favourites-bearing sources first. Named remainders: a
starred source's guide still waits for the other sources' playlist
phase, and the preload's scan already holds the whole channel table.

The same evening's sidebar: mid-load visibility was one bare
100,000-entry mark from zero, so a resume's starting count consumed the
boundary before a new chunk landed and categories froze for twenty more
chunks (`LoadVisibilityGateV2` now: baseline, first commit ticks, the
Guide on a 20,000-entry/10-second cadence with a floor above its rebuild
debounce, On Demand keeping 100,000 so its film paging never restarts
for a sidebar). And the scan paged 20,000 UNSORTED rows at a time, which
silently misses channels when an ingest shifts the store's scan order
between pages; the channel table is one light fetch now, Settings' live
count too. The sidebar counts every live category before filters and
says how many the filters leave empty, because Settings lists every
category unfiltered, On Demand included, and a shorter list must explain
itself. Guide chrome, same screenshot: search below the bar and the bars
declared visible (iPad's tab bar shares its row with the navigation
bar), categories as a column at regular width instead of a drawer over
the names, and the empty-row label riding the visible time offset
instead of clipping behind the channel column.

## B.8 Decisions reversed from v1

1. `sourcesJSON` / `originsJSON` as the only representation of
   sources → **first-class `FilmSourceV2` / `ChannelOriginV2`
   records** with indexed keys.
2. Credential material copied into catalog rows (`authorization`
   on every source/origin) → **resolved at play time** from
   PlaylistV2 + Keychain; catalog rows carry none.
3. `@Query` over catalog tables in views → **service actors
   returning values**; `@Query` confined to user-scale tables.
4. `nonisolated` async store functions → **actors or
   `@concurrent`**, probe-tested from `@MainActor` callers.
5. Body getters computing over collections → **`@State` value
   caches** refreshed at load boundaries.
6. Per-entry fetches in dedupe → **bulk chunked reads** from
   the start (v1 learned this in its last week; v2 starts
   there).
7. Derived values recomputed at read (`mediaKind` string
   matching per access, genre decodes, view-side counts) →
   **stored scalars computed once at ingest**.
8. String-contains queries over serialised JSON
   (`hasSource(fromSlug:)`) → **indexed record fields**.
9. Resume display blob (`itemJSON`) → **scalar display
   fields** on ResumePositionV2.
10. TMDB cache key without a kind namespace → **`"<kind>|<key>"`
    from day one**.
11. Kind classification with an unstamped `""` state and a
    read-time legacy fallback → **always stamped at ingest**;
    no fallback path exists.
12. Entry wait as a task group with a cosmetic cap →
    **continuation race** with a real cap.
13. A separate Settings counts pass over films →
    **counts as scan byproducts** and indexed group-bys in the
    catalog services.

## B.9 What this document does not settle

These remain **Eric's open decisions**, unchanged by the
rebuild, and no milestone improvises them: the bridge B2/B3
(attempt the undocumented `:sout=` route, or drop it — B1's
probe ships either way; its SCHEDULING was settled Dec 9,
2026: deferred, to be tested last, after the milestones —
the attempt-or-drop question itself stays open); the YouTube embed endgame (remove the
embed fallback / remove YouTube import / keep and fix the copy);
lazy per-category EPG ingest (v2 keeps v1's all-or-nothing ingest
per playlist; the trade-off — programme search would cover only
loaded categories — is Eric's to accept or reject); Chromecast
via VLCKit's renderer discovery (mentioned, never requested).

---

*Written Dec 8, 2026, at the start of the `rebuild` branch.
Amend it in the same commit as any design change it governs —
a design that drifts from its document is how v1 happened.*

---

## Dec 10, 2026 evening: resume loop, category delay, search

Eric's four reports and the contracts now pinned. (1) A
checkpoint write that fails its bounded retries stops the
load plainly at the last whole chunk — never a silent
uncheckpointed run under a frozen marker; inconsistent or
attempt-capped (three) checkpoints are discarded out loud;
a takeover cancels and waits; progress within a load never
goes backward and each chunk is reported once. (2) The
Guide's light channel rows are held in the catalog actor,
invalidated only by store-changed signals; only a load tick
under the same filter debounces, iPhone and TV. (3) Guide
search matches every query word against name, categories
and guide id, plus programme titles, whole enabled catalog,
narrowing filters paused and said; On Demand search is a
kind-plus-anchor store predicate with every word checked
against title, year and group — never a catalog walk, never
the TMDB index. (4) Search is an overlay: cancel restores
category/mode/filters and scroll. Tests:
SearchAndResumeLoopTests, written not run on the build
machine.

## Dec 10, 2026 evening, later: global search, Favorites, TV layout, adult

Eric, 18:59–19:04, four asks. (1) ONE global search
(`GlobalSearchModelV2`) from iPhone Guide, iPhone On Demand
and the TV Search tab: Live (held-row scan, programme titles
joining after rows are up), Movies and TV Shows (kind-plus-
anchor predicate, one service instance per kind so nothing
queues behind a catalog rebuild), concurrently, each section
publishing as it lands with its own count. Order: searched-
from section first, then Live/Movies/TV remainder fixed per
origin (Live→Live,Movies,TV; Movies→Movies,TV,Live;
TV→TV,Movies,Live); inside Live the selected category's or
the favourites' matches lead. TV's origin is the tab Search
was entered from plus the Guide category. Bounded (Live pages
50, film kinds fetch 300 and say first-300), debounced,
filters: hidden/adult/playable/source hold, narrowing paused
and said. Search is an overlay browse state never touches —
cancel drops it, no restore. Channel opens channel detail
(TV: plays), title opens film detail, from anywhere.
(2) Favorites is a pinned Guide category (iOS panel, TV
menu), count from every scan predicting the tap, visible at
zero with a teaching empty state, name order. One state: the
stored `favoritesOnly` flag is the selection; toggles removed.
Hidden-category favourites show; adult/country/Only-guide/
playable/source toggles hold (a switched-off source's star
waits, untouched). (3) TV Guide overlap was arithmetic: 132pt
reserved for >200pt of tvOS text styles, frame unclipped.
Explicit point sizes, reserved clipped regions (strip 168pt),
460pt channel column, 76pt rows, now-line under translucent
blocks, focus ring without scale; poster cards reserved.
(4) Adult: exact-"Adult" rule plus a misnamed Settings toggle
became `AdultCategoryV2` (strong markers or the word adult,
Adult Swim excepted, stored name kept), per profile default
off, "Show adult categories" in the panel/menu where the
category would be. No PIN in the design; an option.
Tests: GlobalSearchFavoritesTests, written not run.

## Dec 10, 2026 evening, latest: TMDB rails, scroll, history, categories, adult accounting, build stamp

Eric, 19:16–19:28, six reports. (1) **TMDB rails never
existed on screen**: On Demand filled them only from the
cache-only enrichment warm, and `trending`/`curatedList`
had no callers anywhere — the cache was never populated —
and the warm sat at the end of a whole-catalog rebuild.
Featured/Trending/curated now load in their own task
(`TmdbServiceV2.railLists`, five cache-first reads, 24h
TTL, stale fallback), render at the top with honest
no-key/loading/unavailable states, and match the library
by one indexed title fetch. For you/Highest rated stay
library rails, merged in place after a rebuild. TV TMDB
rails remain the recorded M11 cut. (2) **The jump to All
titles**: `.task(id:)` on filter+ticks cancelled paging,
invalidated rails and republished 1,200 rows over a held
catalog per tick. One rebuild at a time
(`OnDemandRebuildCoordinatorV2`), same-filter ticks
coalesce into one follow-up, a re-read publishes only once
caught up, rails dropped only for a different filter, the
Movies/TV swap the one deliberate reset to top. (3)
**Delete watch history**: channels already had it; films
(resume rows only) get a Settings list and clear-all on
both platforms, removing a title removes its place,
resume tombstones already sync the deletion. Records
carry no profile — history is shared by profiles, said in
the copy; per-profile playback writes are their own design
change. (4) **Slow Settings categories**: a fresh actor
per open meant the in-memory cache never survived a reopen
and 1.17M rows re-scanned every time. Stored bookkeeping
beside the checkpoints, stamp-validated, recounted in the
background after each finished load, backfill once with
live first, Recount as repair. Not chunk-incremental,
deliberately: merged films, dedupe re-grouping, stale
deletion and favorites-first double-apply make an
incremental counter quietly wrong forever; a boundary
recount is the scan's own definition. Guide sidebar keeps
its filtered counts. (5) **XXX Adult missing was the
country filter** (Eric's diagnosis). The scan now accounts
for every missing category by exact clause, adult ones by
name in the panel, reasons with counts in the footer,
one-tap clears; a country filter excludes no-country
channels and says so. Samples renamed Adult → XXX Adult
(playlist's own adult name wins over ingest
normalisation; user playlists untouched; existing sample
rows and hidden entries heal at next load). (6) **Build
stamp**: `RebuildInfo.buildStamp` is a timestamp
YYYY.MM.DD.HH.MM.SS, America/New_York, bumped in EVERY
commit that changes app code (tests/docs-only do not move
it); milestone M11 (TV icon pending). A build-phase script
stamping build time or git SHA is the recorded upgrade for
when someone can build it once — project-file script
phases across differently-sandboxed targets, unprovable
without Xcode, can break the build they label. Tests:
TmdbRailsScrollHistoryTests, written not run — run it
first, with OnDemandTmdbRailTests, TmdbServiceV2Tests,
PlaylistCategoriesV2Tests, SetupSyncV2Tests,
GuideCatalogServiceTests, ColdLaunchOnDemandTests.

## Series grouping (Eric, Dec 10, 2026: "Can movies group together, so that each episode is in the same card?")

Design settled, slice one shipped, the rest its own
milestone — TV mode must not half-land. **Identity
(shipped, `ShowIdentityV2` + tests):** first SxxExx marker
(spaced or contiguous — Eric's catalog writes spaced, which
the merge key's marker never read) splits the title; show =
cleaned prefix, (YYYY) lifted, trailing quality dropped;
key = normalised title + year. No marker = its own card,
never guessed. Yearless same-title collisions are the
documented limit; a matched TMDB id later outranks the
title key. 1x04 and bare "Episode 4" join only with a real
fixture. **Storage (slice two):** stamp `showKey/season/
episode` on FilmV2 at ingest (lightweight schema addition,
indexed showKey) plus ShowV2 bookkeeping records (poster,
year, season/episode counts, source slugs) recounted at
load boundaries like category bookkeeping, for the same
anti-drift reasons — never read-time grouping over 1.17M
rows, never chunk increments. Backfill existing stores in
a background actor, paged by kind, honest progress, TV
mode stays episode cards until the stamp pass completes,
then flips whole. **UI (slice three, iOS+TV):** TV grid and
rails page ShowV2 (bounded slices, first paint unchanged);
detail = seasons, episode list by indexed showKey, resume
per episode; Continue Watching keeps episode resume rows
and names show + SxxExx, next-episode when one finishes;
search returns shows plus episode hits that open the show
at that episode; TMDB rails match at show level.
Favourites/history/deletion compose: resume stays
episode-keyed, so delete-recently-watched and tombstones
need no change. **Movies (slice four, cheap once identity
exists):** quality variants are separate cards today
(titles keep 4K/HD words); dedupe identity reads
`droppingQuality`, sources become the card's choices.
Counts: not estimable honestly from fixtures — the
backfill's first pass is the number (1.17M films+episodes;
at a typical 30–60 episodes a show, TV mode likely drops
from hundreds of thousands of cards to tens of thousands,
to be replaced by the real count when counted).

**What changed (Dec 10, 2026, Eric's ask):** Settings →
About carries `WhatsNewV2` under the timestamp version,
both platforms. Every run that ships a user-visible change
adds its lines there in the same run, dated, in Eric's
language — what he will see, no commit-speak, no SHAs;
pure plumbing adds nothing. EPG, same evening: an Xtream
guide address is derived (xmltv.php beside get.php,
credentials only as the playlist already carries them),
stale/never-loaded guides fetch on launch, owed rows say
Loading…, and a matched-N-of-M verdict sits above the grid
— a never-fetched EPG must never hide in Unknown rows
again.

**The centred overlay (Dec 10, 2026, evening — the red line
at 11:30 PM):** `.offset` does not count toward a view's
size, so an overlay ZStack of offset rectangles is as wide
as its widest child (2pt), and `.frame(width:)` centres by
default. The Guide's now line started at the middle of the
screen and then took its full correct offset — half a screen
of error, worse the wider the device, with every number in
the math right. A report earlier that day claimed the math
"cannot draw that by construction"; it couldn't, and the
layout did. Rule: any stack positioned by offsets pins
`alignment: .topLeading` on every frame around it, and a
screenshot that contradicts the arithmetic is evidence about
LAYOUT, not a misreading. Same pass: content drawn at
`-offset` means the scroll offset moves opposite the finger.
EPG matching is three conservative stages now (exact,
unambiguous id variant with country kept, unambiguous
display name) and the verdict reports what the guides list
and how many channels carry no id — a low match rate on a
panel is usually the panel's ceiling, and the screen must
say which. A Settings toggle applies to every surface that
shows the thing it names, TMDB rails included; "wired into
the grid filter" is not "works".

**Kids profiles, slice one (Dec 10, 2026):** a profile has a
kind (Standard / Kids, in the settings JSON so it syncs whole;
adult is a setting, not a kind). Kids enforces adult categories
off at the shared filter clause — Guide, On Demand, search and
rails, toggle locked, category names not even accounted for.
Not yet, by design and said on screen: no PIN, no ratings cap
(the catalog has no reliable certification), history and
Continue Watching still shared across profiles. **PIN slice:**
a 4-digit PIN per device in the Keychain (never UserDefaults,
never the KVS payload, never logged; a salted hash is enough —
the app only ever compares), asked when leaving a kids profile,
when editing a kids profile's categories/sources, and when
deleting it; set/change from a standard profile in Settings;
forgotten PIN means deleting the kids profile from a standard
one after device authentication (LocalAuthentication) rather
than a back door in the app. History per profile is its own
slice (resume/recent rows gain a profile id, shared rows stay
visible to standard profiles only).

**Kids, slice two (same evening, Eric's design):** approved-only
is the default and the enforcement: `KidsRestrictionV2` is
captured by `GuideFilterV2`/`FilmLoadFilterV2` at construction,
so Guide, On Demand, search, rails' match, related and preloads
cannot miss it; cache keys carry it; Continue Watching filters
to approved, history and imported videos hide, TMDB rails are
approved-only whatever the toggle says. Approvals are film and
channel keys in the kids profile's settings JSON (sync whole,
last-writer-wins, no tombstones needed), approved from detail
cards in a standard profile. Live is approved channels only —
parent-enabled categories are the designed widening, not shipped,
because a category is a promise about thousands of channels a
parent has not seen. Parent PIN: per device, salted hash in the
Keychain, gates leaving a kids profile on iPhone/iPad; kids
settings controls lock. Designed, not shipped: TV PIN entry and
TV approve actions, the approved-list management screen (counts
show in Settings today; un-approve from the title's card),
category approvals, show-level approval when series grouping
lands (film keys are title identity today, so an episode is
approved as itself), PIN on approve/delete, device-auth PIN
reset, per-profile history. Sequence: series grouping next (it
changes what a title is), then kids slice three on top of it.

## Onto Eric's own devices: direct install, then internal TestFlight (Dec 10, 2026)

Eric, Dec 10 evening: *"I want to get this on test flight, so I
can try it on my apple tv"*, then *"I have a paid developer
account, but right now I just want to test on my own devices."*
The full runbook is **`docs/TESTFLIGHT.md`**; this is the record
of what the audit found and decided, so a future session does
not re-derive it.

Internal only is the easy case — no beta review, screenshots,
age rating or privacy questionnaire — and for one TV a direct
Xcode install (pair in Devices and Simulators, same Wi-Fi,
Developer Mode if the TV asks) is minutes against TestFlight's
record + archive + processing. Direct first also registers the
Apple TV with the team, which automatic signing may demand
before making tvOS profiles for an archive. TestFlight is the
repeatable path (all devices, crash reports, no Mac at install
time) at the price of builds expiring after 90 days, against a
year for a development profile.

Audit of `eac73d1a`: automatic signing with the team already in
the project, `1.0 (1)`, 26.0 both platforms, shared KVS
entitlements, no app group or extensions (static Top Shelf is
fine), no usage-string APIs beyond the network. Fixed from here,
**without touching `project.pbxproj`** — Eric's checkout carries
the generated icons and the TV app-icon lines the repo still
lacks, and a project edit from Atlas would collide with exactly
that: `iptv-ios/PrivacyInfo.xcprivacy` (one manifest, both
targets via the synchronised group; UserDefaults `CA92.1` and
file-metadata `C617.1` for the store-size line, the only
required-reason categories our code touches — VLCKit may yet
draw its own ITMS-91053, read the mail rather than pre-declare)
and `NSLocalNetworkUsageDescription` in the shared plist (the
loopback proxy never triggers it; LAN config import and LAN
sources do). Deliberately not added: background-audio mode (no
`AVAudioSession` exists to keep that promise) and
`ITSAppUsesNonExemptEncryption` (ours is HTTPS + SHA-256, but
VLCKit bundles its own TLS/crypto — the compliance answer is
Eric's in App Store Connect, and the first build will wait as
Missing Compliance until he gives it).

Open, and Eric's: **one bundle ID or two** (`codercooke.iptv-ios`
/ `codercooke.iptv-tv` today = two App Store Connect records,
unmergeable later; unifying is cheapest now, before the TV has
device data, and is one field in Xcode — not a repo edit from
here, same collision reason); committing the icon PNGs and TV
brand assets from the Mac, until which the repo cannot build
what the Mac builds and "checkout the project file and pull" is
unsafe; making the iCloud key-value capability real on the App
ID(s), watching that Xcode's capability UI does not rewrite the
TV entitlements to the TV's own bundle ID and silently split
the shared store; build numbers by leaving Xcode's Manage
Version and Build Number on, so the repo stays at `(1)` and the
`RebuildInfo` stamp remains the answer to "which build is
this?". Samples including Adult and ATS arbitrary loads are
unchanged — his devices, his Dec 10 calls. What external
TestFlight or the App Store would force (samples out, 5.2.3
generic-player shape, ATS justification, TMDB attribution,
reviewer-with-no-sources) is listed at the end of
`docs/TESTFLIGHT.md` and is a separate decision for a separate
day.

## Dec 10, 2026 evening — real Apple TV, parity, Programming, EPG tiers, sync truth, playback resilience

**Proven on real tvOS hardware** (Eric, direct Xcode install,
his words only): installs, launches, "looks great, works
decently, takes even longer to load the playlists";
settings/favourites arrived from his Mac simulator while the
banner said iCloud sync not available; live Riverman HLS
started, then CoreMedia -12312 about 30s in — **playback on
hardware is NOT proven yet**. Unproven: codec/VLC specifics,
focus feel, IA at scale on TV, kids PIN on TV, TestFlight
archive, icon/Top Shelf (icons still not in repo at run start;
question for Eric, not a claim).

**Load speed:** shared engine proven — same 5,000 chunks,
visibility gates (20k/10s/3s floor guide, 100k catalog),
favourites-first; only tvOS difference is checkpoints in
Caches. First suspect is Debug (Swift parse-heavy Debug is
routinely 5–20× slower; TV silicon older than iPad). Ask:
Riverman ~1,215,000 entries Debug vs Release, time to
favourites usable, EPG time. Suspected costs: whole-text
parse, SwiftData saves per 5,000, checkpoint seen-keys,
dedupe ~1.17M light rows, XMLTV download + two parse passes.
No optimization milestone until Release numbers.

**Sample parity:** the 51-row catalogue/service was already
shared; gaps were launch seed (TV had none), Guide/On Demand
empty states (no Load-sample-sources pair), Sources inline
button, catalogue single-flight. All fixed; no tvOS exception
for IA's 30,758 (background/checkpointed, paged). Kids
approved-only wins; samples sync as ordinary definitions,
catalogs never do. Deleting every source can re-seed the pair
at launch (pre-existing, honest).

**Programming search:** Channels = name/category/guide-id;
Programming = stored EPG title+description, all tokens,
anchored store fetches (1,000/side), 100 rows, on-now first
then soonest, guide-through named, no-guide vs no-matches
distinct. Window is what ingest holds: 1h before to 12h after
last guide load. Visibility by the one catalog filter (kids
approved-only by construction). iPhone tap = channel detail;
TV Select = play.

**EPG wanted + tiers:** wanted = favourite, OR kids-approved,
OR any standard profile has source on, hides none of its
categories, adult visible if adult. Channels filtered
pre-match (ambiguity over wanted set). Source wanted by
nobody gets no fetch. XMLTV download unchanged (one file);
savings are match/store/prune. Tiers: 1 favourites visible to
current profile (favourites are global — data-model truth),
2 current visible, 3 other favourites/kids-approved, 4 other
visible, disabled skipped. Fetch order current-profile
sources first; writes committed per tier (whole-file parse
memory shape unchanged, no sort copy); cancel keeps committed
tiers + yesterday's rest. Re-show/approve stamps refetch-owed,
Loading… until landed; verdict denominator unchanged plus
"N in categories no profile shows, guide skipped". Adult-toggle
has no immediate owed trigger (next stale/forced). Playlist
channel loads not reordered (resumes must all resume; named).

**Sync — the banner lied:** availability tested
`ubiquityIdentityToken` (container identity we don't use; both
entitlements carry only the shared KVS identifier) and
push/pull never gated on it. Simulator KVS riding the Mac's
iCloud account + shared identifier moved settings to the real
TV. Status now derived from KVS facts (data/external change =
Working; synchronize result; usage ~X KB of 1 MB; last
received/synced; refusal surfaced), re-evaluated on launch/
foreground/identity/external change. Sync now never disabled.

| Setting | Saved | Sync |
|---|---|---|
| Profile kind, kids approvals, source enablement, hidden categories, adult, Only guide, favourites-only, hide unplayable/WEBM, local only, TMDB/where/trending/suggestions, mode, default country/category | ProfileSettings JSON on profile row; toggles UserDefaults immediately, snapshotted before push/switch; hidden/approvals/source map direct row saves | `profiles`; external-change cloud wins whole JSON, launch keeps local; tolerant decoder |
| Rail switches/hidden rails | UserDefaults | `settings.toggles` — global, NOT per-profile (limitation) |
| Profiles create/rename, active profile | SwiftData/UserDefaults | syncs; deletions NOW tombstoned 180d (was broken: union resurrected) |
| Playlist/On Demand definitions (sanitized), header overrides, VPN flag, provider prefs, sample loads | SwiftData immediate | `setup.v2` + legacy maps; per-item newest, tombstones 180d, first sync union |
| Favourites (500), resume (200) | SwiftData immediate | `setup.v2`, tombstones; stream URLs never travel |
| Passwords, TMDB key, parent PIN | Keychain per device | never, by design |
| Catalog, EPG, TMDB cache, checkpoints, recently watched, imported videos, last tab, search/scroll/current category | local | device-local (recently watched/imported named, not fixed) |
| Buffer sizes, VPN status | constants / runtime | not settings; nothing leaves device |

Triggers: launch, foreground, UserDefaults debounce, profiles
changed, KVS external, identity change, 90s periodic, Sync
now. Concurrent profile edits are whole-JSON last-writer;
an older build re-saving a profile can drop kind/approvals.

**KVS 1 MB:** 7 keys. Measured DTO shapes: playlist ~566B
(650 worst), favourite ~171B (200), resume ~303B (360),
approval key ~38B, hidden category ~28B. Eric today ≈28 KB
(range 15–50 KB; runtime line now shows actual). Worst
realistic (60 playlists, 500 favourites, 200 resumes, 1,000
tombstones, 5 profiles ×300 hidden, 6,000 approvals) ≈566 KB,
~458 KB headroom. First to break: uncapped kids approvals —
deliberately uncapped (silent truncation is a safety bug),
guarded by usage line, >700 KB warning, synchronize refusal
surfaced.

**-12312 + buffering + VPN:** no-audio master inlined the
media playlist at the master's URL, so every live refresh
re-asked the panel and landed on a different rotating edge
(sequence/identity jumps, all 200s). Sessions pin to the
first media playlist; playlists never cached upstream or
downstream; log carries sequence+segments. TV: one fresh
AVPlayer retry → TVVLCKit → error (Details behind a button);
audio-only hands to VLC too. Buffering (stalls, NOT sequence
rejection): AVPlayer 20s live/30s VOD, VLC network-caching
5s/8s, proxy prefetches newest segment one-at-a-time per
session (full-URL key, 4 kept, 24 MB cap), one 5xx segment
retry, never 403/429/509; VOD streamed relay untouched.
VPN on tvOS was an empty stub; real getifaddrs detection now
(tunnel IPv4 = active, tunnel without = cannot tell), status
screen with Check again. Detection only, no evasion.

**Compile fix:** TVGuideView body type-checker timeout
(20:43) — owed key/rebuild/window/content/grid extracted
typed, no behavior change; iOS Guide swept same class.

## Dec 10, 2026 night — series grouping, per-profile history, profiles that exist on TV

Eric, 21:06–21:23, in order. **Series grouping shipped
whole**: episodes stay FilmV2 rows (resume, history,
sources, approvals, tombstones keep their keys), one
episode per show is the card, ShowV2 is bookkeeping
(counts, poster, slugs, distinct episode codes so quality
variants count once). The backfill predicates on
`seriesStamped == false` and always reads the first page
of what remains — a kill or a concurrent load resumes by
construction, no offset to trust — saves and checkpoints
per 8,000, a save failure stops with the reason on screen,
and TV ignores card stamps until the first pass completes,
then flips whole through the filter signature. Browse,
rails and genre grids predicate on the card stamp
(kind+card+title+key index); detail on both platforms is
seasons, episodes, quality variants inside their episode,
resume on the row; search keeps the first matching episode
per show, so an episode title finds the show and opens at
that season; TMDB matching and detail are at show level;
related is cards, never the same show, and now enforces
kids (it did not). Continue Watching is one entry per
show, and a finished episode queues the next as Up next.
Limits, stated: identity is title+year (yearless collisions;
`ShowV2.tmdbId` is stored but nothing stamps it yet, so
TMDB does not outrank the title key in this build); the
card is the first episode in title order, so a show whose
card episode's only source is off can hide from browse
while search/detail still resolve it; movie quality dedupe
did NOT ship (queue below). First launch pays the schema
migration and two FilmV2 index builds on 1.17M rows, then
the backfill in the background — Debug will be slow,
Release is the honest measure, and the count line is the
backfill's own number, never an estimate.

**No show-level kids approval** (Eric vetoed it, 21:14):
approval is per title, a showKey approves nothing, kids
sees one card per show among approved episodes and the
episode list is exactly those episodes.

**History is per profile** ("shared history is definitely
a problem"): resume, Continue Watching and recently
watched carry `hist|<profile>|<content>` keys, so sync ids
and tombstones are per-profile by construction. Legacy
shared history goes to the oldest STANDARD profile, never
copied, never to kids; a legacy synced resume lands
unassigned for the same migration. Caps 50 resumes a
profile, 250 total. Deleting a profile deletes its
history. Favourites stay SHARED in this slice, deliberately
— favourites-first and EPG tiers assume one set; splitting
them is its own pass. Channel history stays local (its
sync is queued).

**Kids profiles did not exist on the TV** (Eric, build
20.54.07, "not seeing any flow for creating a kids
profile" — he was right): tonight's TV gate shipped cards
and a PIN pad with no Add card, TV Settings added name-only
standard profiles, and no TV surface could approve
anything. Now both gates add Standard or Kids with an
optional 4-digit profile PIN, first kids profile offers
the parent PIN, TV Settings carries kind, approval counts
and PIN management, and TV approves from episode detail
and channel long-press. **Per-profile PINs**: salted hash
in the synced settings JSON (locked on the phone = locked
on the TV), parent PIN per device in the Keychain as the
master — leaving kids needs it and it unlocks the target;
a locked profile takes its PIN or the parent PIN;
change/remove asks current or parent; cold launch and
switches ask, warm resume keeps the session (a timeout is
a later call); three wrong tries pause 30 seconds.
Settings switching cannot bypass a lock. Small leftovers
NOT folded in this run: PIN-gated profile delete, the
adult-toggle EPG owed trigger, iOS preload budget reuse
(queued below with prefetch).

**The approved queue** (Eric, 21:21: "Keep building that
looks fine"), after series/history/profiles: TV TMDB rails;
approved-list management + category approvals; playlist-load
ordering by current profile + entries/sec ETA; poster/logo
prefetch + iOS preload budget; rail switches per-profile +
the active-profile device-local decision; recently-watched
and imported sync + imported on TV; movie quality dedupe;
LAN listener (dropped Dec 11, 2026 at Eric's call - out of
the queue), iCloud Keychain, dynamic Top Shelf; health
checks skipped unless reopened; remux B2/B3 last, only
with Eric's explicit go.

**Kids approval you can find; one parent per kid** (Dec 10,
2026 21:32–21:37, Eric: "I can't figure out how to approve
content for kids profile"; "I can't long press a channel from
a kids profile because, there's no content"; "each kid gets
their own approval list"; "we can have 'Approve for all kids'
too"; "when you create a kids profile you should select the
parent profile first"; "a single parent per kid, the pin on
the parent profile should be optional but suggested"). Audit
first, honestly: the model was already per kid (approved keys
in each profile's synced settings JSON; no shared list ever
existed) and the surfaces hid it — TV channels hold-Select
only, TV films below the TMDB cast, shows with no hint,
invisible inside kids and without a kids profile, empty
states about filters, Settings counts only, Guide cache keys
ignoring approvals. Shipped (KidsApprovalV2.swift, shared):
one kid's Approved content screen (counts, list with remove,
browse/search channels/movies/TV episodes over the bounded
actor services with an explicitly empty restriction, the
kid's sources/hidden categories/toggles, adult never
approvable, episodes individual, copy another kid's list as
a union, missing keys named and removable); the PIN-gated
parent door on empty Guide/On Demand/Search/Settings inside
a kids session (sets the parent-control PIN first if none;
unlock only in view state, re-locks on close/background, kids
surfaces underneath never loosened; active-kid approvals
rewrite the filter defaults and every cache key carries
them); visible named approval under Play, Guide strip menu on
TV, card long-press on iPhone, show hint; new kid goes
straight to approving. **Parent**: `parentProfileId` in the
kid's synced settings; parent picked first in all four
creation flows; kid starts from the parent's sources/filters;
the named parent manages day to day (buttons and direct
Settings rows in the parent's profile; "Approve for all your
kids" = that parent's kids, each list written on its own);
the parent-control PIN is another adult's override; legacy
kids resolve to the oldest standard profile, named as an
automatic assignment with confirm/change; a parent with kids
cannot be deleted until reassigned (UI + deleteProfile
backstop). Single parent confirmed — no multi-parent UI; a
widening would be a second id and rights union, not a model
change. Two PINs distinct: profile PIN locks entry and syncs,
parent-control PIN guards kids settings per device; suggested
parent profile PIN skippable at creation, nudged in settings.
Unification proposed, not shipped: one household PIN could do
both jobs, but it would either sync a kids-settings secret to
every device or stop profile locks syncing — Eric's call.
**Category approvals deliberately NOT shipped**: per
title/channel is the contract Eric picked when he vetoed
show-level approval, and a category grant silently approves
whatever a playlist adds to it tomorrow. Reopen only on his
explicit word. Approved-list management, pulled from the
queue, is done above.

**Queue, updated Dec 10 late night.** Next: **Recently viewed
channels** (Eric, 21:40: "a 'recently viewed' for channels,
though like recently viewed for content we want to make sure
the user can delete it from that list") — first-class, not
rushed in behind an uncompiled kids run. Design to build: a
Recently viewed category pinned beside Favorites in both
Guides (the Favorites category is the coherent precedent:
one state, shown at zero, empty state teaches it), most
recent first — which means the Guide scan needs a recency
order path, not the name sort — deduped by channel (history
rows already are, per profile), EPG now/next from the same
window fetch, cap 30. Viewed = actual playback start (the
existing RecentlyWatchedV2 write in PlaybackService), never a
detail open; no minimum watch time in v1 of it, named as a
tuning call. Remove from the list itself (long-press/hold
Select + Clear all), Settings deletion stays; per profile;
kids see only approved channels by construction (the filter
restriction applies, so an un-approved channel disappears).
Hidden-category/source-off: follow Favorites (favourites are
exempt from hidden categories; decide the same for recents and
say so on screen). Sync: local per profile first, like
recently-watched today; syncing needs per-profile KVS caps and
delete tombstones, queued with the existing
recently-watched/imported sync item rather than invented
twice. Tests: dedupe/order/cap, delete/clear, kids un-approve
disappearance, viewed rule. Then the rest of the approved
queue in order: playlist-load ordering by current profile +
entries/sec ETA; poster/logo prefetch + iOS preload budget
reuse; PIN-gated profile delete; adult-toggle EPG owed
trigger; rail switches per-profile; recently-watched and
imported sync + imported on TV; movie quality dedupe; LAN
listener (dropped Dec 11, 2026 at Eric's call - out of the
queue), iCloud Keychain, dynamic Top Shelf; remux B2/B3
last, only with Eric's explicit go. None of those shipped in
the kids run — the approval fix was the run.

**American spelling in all user-visible copy** (Eric, Dec 10,
2026 21:47: "you spelled favorites wrong"). Favorites, catalog,
programs, centered, labeled — loading lines, empty states,
Settings, What changed, everything on screen, both platforms,
with correct singular/plural ("1 favorite ready"). Existing
identifiers and file names (SampleCatalogueV2, ProgrammeV2, the
XMLTV `<programme>` element itself) stay — renaming them is
churn and the element name is the format's, not ours — but new
code and all new copy use American spelling.

**Performance floor device and budget (Dec 10, 2026, 22:00–22:09,
Eric's TV log + "performance and stability is a huge priority").**
The floor is **AppleTV5,3 — Apple TV HD, A8, 2 active CPUs,
1.97 GB RAM**, tvOS 26.6.1. Baseline log
(`iptv-tv.cpu_resource-2026-12-10-220006.ips`, first grouping
launch, 21:57:36–21:59:50 EST): CPU resource event, 90s CPU over
135s (67%, limit 50%/180s), footprint **1,193 → 1,379 MB** in the
23s sampled (+186 MB, still climbing), 211 pageins, 3 threads
sampled — two Swift Concurrency threads deep in SwiftData/CoreData
(one in malloc under object materialization, one in libsqlite3
kernel reads) at **User Initiated QoS**, main thread in the SwiftUI
update cycle. No symbols in the log; no exception. The crashes
Eric saw are consistent with jetsam after this climb (the report
itself took no action). **Budget: steady-state footprint under
~350 MB on TV, bulk work may add ~100 MB transiently, never
approach 700 MB; background bulk CPU at most half the store's time
(duty cycle), utility QoS or lower, one bulk job at a time.**
Settings → Data → Series grouping shows resident memory, the
running bulk job, Debug vs Release, and measured rows/sec — measure
there and in Xcode's memory gauge before believing any future
performance claim, including ours. Debug on A8 is several times
slower than Release for SwiftData-heavy work; judge feel in
Release, judge correctness in either.

What was real in code (shipped this run): grouping started before
preload/guide, quadratic stamped-prefix re-walk per 8,000-row page
(`seriesStamped` in no index), back-to-back pages with only
`Task.yield`, every show accumulator held whole-pass, thrown fetch
read as "done" (would flip ready half-stamped), identity offset
not bounds-guarded, no crash recovery, no off switch; dedupe
single-flight per instance with several instances and a
whole-catalog identity array + group dictionary (group key computed
3×/row); enrichment whole-catalog arrays ×2 plus lifetime claim
sets; poster cache 300 full-size decoded images, no cost limit.
Fixes: cursor sweep on the existing kind+title+key index (no new
index, no second migration), 1,000-row TV pages, rest ≥ page cost,
25s TV defer past first paint, page-scoped shows, crash marker
(1 unclean stop halves pages, 2 pauses until Resume), kill switch
honored in `isReady()`, `BulkWorkGateV2` (dedupe/enrichment whole
pass, grouping per page and yielding to load flows), poster
thumbnails + decoded-byte budgets. Grouping at ingest verified:
identity is stamped in `makeFilm`/reclassification, bookkeeping is
the boundary reconcile, so the backfill is one-time per catalog.
Ruled out: empty-by-construction (`isCatalogCard` defaults true,
browse ignores it until ready, movies never card-filtered),
duplicate ShowV2 inserts (one actor, stored rows fetched by key
first), force unwraps in grouping, save-notification load restarts.

**Ranked deferred performance list (impact × effort, honest
costs).** 1) Dedupe/enrichment without whole-catalog arrays —
bookkeeping-driven candidate sets (only groups that changed since
last pass) or on-disk identity table; the biggest remaining memory
job, a real slice, not a tweak. 2) Full work scheduler: EPG/ingest
under the gate with priorities, pause bulk work during playback
(needs one playback-active signal from four player models),
enrichment claim sets bounded/persisted. 3) Cursor paging for
`rawPage`/rail scans (offset pages over 1.17M rows; 20,000-row
light pages) and TV-smaller scan pages; verify sort/predicate
collation agreement on device first — the grouping cursor carries
the same assumption, with a second sweep + honest error if rows
are skipped. 4) iPhone On Demand eventually holds the selected
mode's keys/rows — known, bounded by mode, revisit with cursor
paging. 5) EPG and playlist fetch hold whole `Data`/`String` before
parse (big XMLTV = hundreds of MB transient on TV); streaming
parse is a slice. 6) Store-error hygiene: many `try? … ?? []` read
paths still read errors as empty (grouping fixed; audit the rest
by screen). 7) Migration wall: container opens synchronously on
main in both App structs, so a future schema index over 1.17M rows
is a launch watchdog risk — any new index needs a measured,
announced first launch, and ideally container open off the main
thread behind a loading screen. 8) Search substring scans and
category recounts: light projections exist, but no bookkeeping
counts for search; measure before building FTS. Already good and
verified: timeouts on network fetches, bounded segment cache,
light projections in catalog/guide scans, executor probes in
actors, minute-tick guide clock, no @Query over catalog tables.

**Launch blocker, same night (Eric 22:12-22:17 EST: iOS "just a
bouncing icon", then opening again and "back to normal" once the
migration completed).** Deferred item 7 above arrived within the
hour: both App structs created the container in a stored-property
initializer (main thread, App init, `fatalError` on throw), and that
call was the inferred lightweight migration for the 21:13 series
schema (11 FilmV2 columns, showKey + kind/isCatalogCard/title/key
indexes, ShowV2) and 21:23 history columns over 1.17M rows in Debug.
A device that had not launched since sat in init until the launch
watchdog killed it, still owing the migration; TV had paid it
earlier, so TV was slow where iPhone was dead. No deterministic code
crash found: profile decoder tolerant, grouping deferral real
(UserDefaults status only), everything else already behind first
paint. Secondary: dedupe/enrichment registered the whole catalog in
one never-reset context every launch; history migration could
swallow a unique-constraint failure and retry forever. Fixes:
`LaunchSafetyV2` — marker flushed in App init before any store,
store-free first frame, container in a detached task (ModelContainer
Sendable, no context crosses; `RebuildSchema` nonisolated) with
"Updating library" + elapsed, recovery screen (one store file, so
move-aside-whole with backup, never a fake clear-catalog), safe mode
after an early death or mid-bulk death (banner, Resume runs the held
launch stretches in order, passes check the pause themselves),
dedupe/enrichment 45s after entry loads, fresh context per scan page,
TV scan pages 10k with 0.5s rests. Eric's stores have now paid this
migration, so his retest proves the fast path; the long path needs a
schema bump or a seeded simulator store. Deferred item 1 (whole-
catalog value arrays) and 5 (streaming parse) remain the TV memory
risks; item 7 is done.

**Sustained-load baselines and the finite-jobs fix (same night,
22:19 EST).** Eric's Xcode navigator on iOS: **202% CPU, 1.84 GB,
47.4 MB/s disk, zero network, sustained**; TV baseline **1.38 GB of
2 GB, 67% CPU over 135s**. Judge every performance build against
those two. Loop audit of current head: no infinite loop - grouping
cursor sweep is finite and paced, catalog keys do not include
grouping status, EPG owed/stale fetches are flag-gated and would show
network, gate waiters sleep 2s, sync periodic is 90s user-scale
(though grouping's per-page defaults save can debounce-trigger a
user-scale push every few seconds - noted, small). The sustained
load is finite passes restarted forever: dedupe and enrichment
walked 1.17M films every launch and after every load finish,
unconditionally, whole-catalog arrays, beside grouping (in the build
Eric was likely running, still unpaced). Fixes: `BulkJobBookkeepingV2`
completion stamps (film count + source load stamps, + TMDB cache
count for enrichment; post-pass fingerprint; failed dedupe save never
stamps), half-speed duty cycle on both scans, Settings -> Data names
the running job and last completions beside memory and grouping rate.
**Budget not met and not claimed:** a pass that does run still holds
whole-catalog value arrays (identities + group keys + dictionary;
films + genreless + claim sets), On Demand holds its mode, and EPG/
playlist parses hold whole files. Deferred #1 - dedupe/enrichment
without whole-catalog arrays, bookkeeping-driven candidate sets - is
the explicit next run, with #5 streaming parse after it. Expected
after tonight: idle relaunch with grouping done = no bulk job at all;
first pass after a load = one half-speed job at a time, footprint
still array-bound during it.

**iOS -12971 and the two-channel log (same night, 22:21 EST).**
Contamination was cosmetic in serving, real in diagnostics: sessions,
edge pins (`pinnedMedia[sessionId][requestedURL]`) and segment caches
are all per-session, segment URLs carry the session id, and a retired
session answers only its own requests for a 15s grace - but
`ProxyLog` is process-wide and diagnostics took every line since the
attempt started, so the previous channel's grace traffic read as
cross-serving. Real secondary: retired sessions could still start
prefetches beside the new channel (panel connection-limit risk), and
prefetch could duplicate a segment the player was already fetching.
-12971 best explanation: CoreMedia rejecting the media itself
(undeclared CODECS, 2.8-6.9 MB segments, same sequence re-served;
HEVC/AC3 or malformed TS AVPlayer will not decode), not the other
channel - the player only ever got its own session's URLs. Fixes:
session tag on every proxy log line via a task-local, live diagnostics
filtered to the opening's sessions, no prefetch for retired sessions,
relay in-flight dedupe, and iOS terminal fallback parity with TV (one
fresh-session AVPlayer retry, then VLC, then the plain error;
`LiveFallbackV2`, previously only TVPlayerView listened). Film/VLC
diagnostics still take the global log since start - same tagging is
available when they need it.

**Import guard (Dec 10, 2026, third bite).** `LaunchSafetyV2` used
`@Published`/`ObservableObject` without `import Combine` - the same
error as PlaybackCenter and SeriesGroupingV2 (`92f7e0e0`), each found
by Eric's build. `tools/check-imports.py` now greps the whole tree for
Combine/SwiftData/SwiftUI markers without their import (comments and
strings stripped) and exits nonzero with file:line. **Run it before
every push.** First run found exactly the one violation Eric hit.

**Safe mode a remote can use, crash-loop holds, and deferred #1 done
(Dec 10, 2026, 22:27-22:47 EST, Eric on the actual AppleTV5,3).**
22:27: "your safe load showed up, but it was quite ugly and hard to get
to the buttons." Root cause from code: the banner was a `safeAreaInset`
above the tvOS `TabView`, outside the tab bar's focus world, no focus
section or default focus, iPhone type. TV safe mode is now a calm full
screen before the tabs exist (the Who is watching shape): three big
buttons, focus starting on Resume with the gate's re-landing loop and
card style, Menu = Not now, leaving mounts Who is watching with its own
default focus. iPhone keeps a material card; Not now hides the notice
for the launch and changes no safety state, Settings -> Data keeps the
Resume button.

22:28, about a minute after Resume: "welp we crashed again." Which job
is honestly unpinned from that build: on TV, Resume starts grouping
(1,000-row checkpointed pages, yields to loads - the innocent),
interrupted-load resume and stale-guide refresh (whole files, outside
the bulk gate), and dedupe only when a load flow finishes with On Demand
observing; enrichment never runs on TV. The launch marker now names the
job and build (`dedupe` / `enrichment` / `loads`; grouping keeps its own
marker), so the next death is a diagnosis. Crash-loop rules: two stops
in one job on the SAME build holds that job through Resume (Resume is
the other work); retrying the suspect is an explicit Settings -> Data
action, session-only; finishing clears the count; a death on an older
build never holds a newer one, because the newer build may be the fix;
force-quit counts like a crash and the wording never accuses; held loads
skip only automatic launch loads, manual Refresh untouched.

A small-memory guard shipped first (under 3 GB physical memory - memory,
not platform, so a 4 GB Apple TV 4K is not punished for the A8 - dedupe
and enrichment deferred, unstamped, said plainly in Settings -> Data),
then both passes were bounded the same run and left the deferred list;
the guard's page scaling stays (10k under 3 GB, 50k above).
**First real-device verdict, 22:47, guard+screen build `162d2f49`: "it
seems to be alive so far, still waiting on the playlist to load"** -
alive where the previous build died about a minute after Resume; one
observation, load still in flight, not proof the whole load completes
within memory.

Deferred #1, done. Enrichment: each light page finished and dropped
(cache genres, provider priming), counts plus two 30-capped claim lists
cross pages, no lifetime cache claim set; TMDB cache batch reads are
chunked IN fetches, not whole-kind. Dedupe: the rule untouched
(`canonicalEntries`, survivor/source-union/resume/series stamps); scan
one keeps one 64-bit FNV group hash per film (~9 MB at 1.17M, sorted in
place), scan two keeps only candidates (multi-member groups plus lone
re-keys, keys de-duplicated), apply in 250-entry batches with fresh
contexts in final-key order so kind twins resolve as before. Collision
can only add a candidate, so equivalence is by construction and tested
with page-straddling groups (written, not run). No raw SQLite - light
projections plus hashes suffice. Settings -> Data shows the last pass's
candidate count. Estimates: enrichment pass single-digit MB on TV;
dedupe ~9 MB of hashes, then candidates at a few hundred bytes each plus
one apply batch - tens of MB unless the catalog is mostly duplicates,
which the candidate count settles on device - against 1.84 GB iOS /
1.38 GB TV baselines where either pass held hundreds of MB of arrays.
Cost: dedupe scans twice at half speed, so a running pass is slower;
unchanged catalogs still skip. Idle is unchanged by this run (no bulk
job at all after stamps). Nothing compiled here; focus is device-only.

**Next blocker candidate, named plainly: ingest itself (deferred #5,
now first).** A TV playlist load holds simultaneously: the whole payload
as one `String` for the load's life (fetch makes Data + String;
`entryCount` and checkpoint `writePayload` each make another whole
`Data(text.utf8)` copy transiently; checkpoint cap 768 MB), the film
session's `seen` set (~1.17M keys), and on a refresh `slugFilmKeys`
(another ~1.17M keys, read as one light fetch in one context) - plus
bounded 5,000-entry chunks, which are fine. Plausibly 500-800 MB on a
2 GB box in Debug, comparable to the dedupe arrays just removed, and
the 22:47 load Eric is waiting on is this code. EPG is the same shape
smaller: whole XMLTV `Data`, gunzip copy, `XMLParser(data:)` with all
programmes accumulated in the delegate. Not touched tonight beyond
naming it: Eric has a load in flight and ingest is the wrong thing to
destabilize at 22:47.

Streaming-parse plan (the next slice, in order). 1) Download to the
checkpoint payload file directly (`URLSession` download / bytes to
file), never Data+String; the checkpoint already has the file, offsets
and seen-keys sidecar, so resume stops re-reading the payload whole.
2) Chunked byte reader over the file: the chunker already cuts 5,000-
entry chunks in bytes - feed it windows from a `FileHandle` at the
checkpoint offset, decode one chunk at a time, favorites-first becomes
a byte scan of the file or a first window pass. 3) Seen and stored keys
without two million Strings: 64-bit key hashes like dedupe (seen as a
sorted hash array / hash set, ~9-20 MB; stale detection then needs the
stored keys walked once against seen hashes at finish, with exact-key
verification for the stale candidates only - collisions must never
delete a row, so finish verifies by key before deleting). The seen
sidecar already persists keys on disk; restore can hash as it reads.
4) `prepare()` paged like every other scan, no one-context million-row
fetch. 5) EPG: `XMLParser(stream:)` over the downloaded file (gzip
decompressed to a temp file in windows), delegate hands programmes out
in batches to the ingest instead of accumulating; channel index already
aborts at the first programme. 6) Chunk/entry sizes memory-scaled like
the bulk jobs (5,000 is already modest; the win is the payload and key
sets, not the chunk). What streaming will not fix: Debug Swift speed on
an A8 is a large share of "still waiting" - judge duration in Release,
memory in either. Baseline to collect first: Eric's load duration and
Settings -> Data memory at finish (or where it stalls), Debug noted.
Risks: favorites-first ordering, checkpoint byte-offset compatibility,
finish() stale deletion correctness under hashes, XMLTV gzip streaming,
and every parser test fixture must pass through the windowed reader at
several window sizes, entries straddling windows included.

**Jetsam during the load itself, and streaming ingest (Dec 10, 2026,
22:48 EST).** Five minutes into the Riverman load on the guard build,
Xcode: "killed by the operating system because it is using too much
memory" - jetsam confirmed, dedupe/enrichment held off, ingest was the
peak. Inventory at 1.215M entries (estimates): payload Data + String
(a few hundred MB each), whole-Data copies in `entryCount`, checkpoint
write and favourites scan, `PlaylistChunkerV2` holding `Data(text.utf8)`
for the load's life, film `seen` and `slugFilmKeys` a million Strings
each (~120 MB+ apiece), `prepare()` a million light models in one
context, resume rebuilding all of it from whole-file reads. Chunks were
fine; everything around them was whole-file.

Fixed same night: download task (same redirect session, overrides,
Cloudflare retry, errors) onto the checkpoint payload file; windowed
entry count; chunks cut from a bounded buffer by the existing chunker
(same boundaries, offsets, parser semantics; 24 MB cap); favourites
first as a streaming pass; 64-bit key hashes for seen/stored (~20-30 MB
a set, finish deletes only exact re-read keys); paged prepare; seen
file read in windows; chunks 2,500 under 3 GB / 5,000 above; pressure
rest over 600 MB resident on small devices, no half-speed duty cycle on
a load Eric is waiting on. Expected ingest peak now (estimate): buffer
+ chunk + models + two hash sets + channel keys, roughly 80-150 MB over
baseline on TV against plausibly 700 MB-1.1 GB before. Duration
honesty: Debug SwiftData on an A8 dominates; a full load may still take
a long while, Release several times faster; entries/sec ETA remains
queued (progress counts exist, rate display not added tonight).

Relaunch trace: the build that jetsammed had the named marker, so a
relaunch showed safe mode naming loads (stop 1), Resume re-ran the
interrupted load from its checkpoint offset - into the same whole-file
peak, and a second death on that build would hold automatic loads. On
the streaming build the old death does not count (different stamp),
safe mode names loads once, Resume resumes the same checkpoint file at
its byte offset, bounded. Checkpoint format unchanged.

**Next jetsam candidate: EPG/XMLTV.** Whole `Data`, gunzip copy,
`XMLParser(data:)` accumulating every programme in the delegate before
ingest - a big guide is plausibly 100-300 MB of XML plus programme
values, on top of whatever the Guide holds. Queue: download to file,
gunzip in windows to a temp file, `XMLParser(stream:)`, delegate hands
programmes out in batches, channel index already aborts early. Do it
before judging TV memory done; a stale-guide refresh after a load is
the exact next kill shape.

**Playback queue, top (Dec 10, 2026, 22:52 EST, Eric iOS).** Fixed
tonight, the provable halves: VLC `.buffering` after `hasPlayed`
re-armed "Starting film" over playing video (both models; AVPlayer's
spinner cannot overlay video), and opening diagnostics dropped untagged
proxy lines (tag set after session lookup, so 410/listener lines
vanished) - now fail open. **Still open: the test stream never starts** -
session created 22:50:30, no proxy GETs, origins tried none, no error.
Verdict so far: log blindness was partly real, a true no-op is not
ruled out. Suspects in order: routing (the test stream was historically a
VLC-format test channel - VLC path never starting/logging, or AVPlayer
against a format it cannot take), player item/play() never called,
proxy listener not accepting, origin resolution stalling, a task never
scheduled. Tonight's pause/hold checks gate dedupe, enrichment,
grouping and automatic loads only - playback does not consult them, by
grep. One capture settles much of it: the test stream on the fail-open build,
full diagnostics plus Settings -> Proxy log. **The contract to build:**
bounded start with stage deadlines (session -> first playlist byte ->
first segment -> ready), watchdog names the stuck stage, fallback chain
(fresh retry -> other engine -> plain error) engages on timeout exactly
as on terminal failure, per opening, live and VOD, both engines and
platforms. A hang with no failure event currently engages none of the
M7 watchdog/fallback machinery. Also queued: a distinct mid-film
buffering indicator, never "starting" wording.

**Stability and performance first (Eric, Dec 10, 2026 23:05 EST: "Stability
and perofmranc are still the preference for now").** Features wait. The order
of work, and where the 23:02-23:16 run left it: (1) profile preload window -
DONE (below); (2) EPG streaming - DONE; (3) playback bounded-start watchdog -
DONE for AVPlayer live/VOD with stage naming, VLC's 30 s watchdog stage-named;
(4) entries/sec ETA - NOT done, still queued (progress counts exist; rate
plumbing crosses the load center and every surface, and rushing it beside the
rest was how tonight's bugs happened); mid-film buffering indicator - DONE as
its own pill, never the starting spinner; (5) test-suite readiness - inspection
pass: 77 test files, no missing types, no duplicate suites, no tvOS-only
symbols in the iOS tests, imports clean, and the intentionally-leaking
AppPreloadV2Tests hang fake FIXED (it busy-looped the test process once
cancelled, because try? ate the cancellation - it now honours the test's own
cancel while still never returning on its own). The suites are still
written-not-run; the first Xcode run is Eric's and failures there are expected
information, not a surprise. (6) Release readiness - inspected: the only
#if DEBUG in app code is honest configuration wording in memory/diagnostics
lines, no print() logging, no assert-dependent behaviour found, project
Release is wholemodule with dSYM. Remaining Release unknowns are real-device
ones: wholemodule type-checker timeouts can differ from Debug, and Debug
timings all run several times slower, so judge duration in Release.

**The profile window, used (Eric 23:02-23:04: "it lands almost immediately, we
don't even use it"; "make sure there is at least something usable").** TV
choose() called only fetchOwedGuides(), which returns in milliseconds when
nothing is owed - no holder existed. iOS had scan+page+film slice behind the
picker, never the programme window or artwork, 6 s cap, and a raw adult toggle
that could discard a kids scan. Now core first (favorites/categories/counts,
real rows plus favorites, their 12-hour guide data handed over once), extras
only inside a 7 s cutoff (logos, On Demand, shelves, TMDB rails center,
posters), 10 s window, 15 s only if the core is still owed, Start now, step
timings in Settings -> Data. TV holder owns the tabs' models.

**EPG streaming done:** download to file, windowed gunzip, batched XMLParser,
per-tier spill on disk; corrupt guide keeps yesterday's programmes. No
checkpoint, stated in code. **VLC controls (23:11, video played fine):**
iPhone transport bar (scrub, +-10, play/pause, clocks), live pause, buffering
pill; audio/subtitle track selection queued then as its own slice, since
made optional and undecided pending Eric (Dec 11, 2026; see the 01:04 note
at the end). Player-state
floods coalesce with playhead summaries. **Copy diagnostics at the top**
(23:09) on every diagnostics surface; tvOS first focus stop, no fake pasteboard.
**TMDB rails held** (23:16 pop-ins): TmdbRailsCenterV2 per profile+filter,
instant return, stale revalidate behind, preload warms the same center.

Still queued, in order: entries/sec ETA; libvlc audio/subtitle tracks (no
longer queued - optional and undecided pending Eric as of Dec 11, 2026);
recently-viewed and other features only when Eric lifts stability-first;
remux bridge B2/B3 and the open decisions already recorded above.

**Late run (Eric, Dec 10, 2026 23:24-23:29 EST: "great keep going"; dynamic
buffering, then "a smaller range like 20-40 seconds").** Landed, none compiled
here: (1) On Demand browse is a bounded window - iPhone first slice, scroll
appends 600 to a 6,000 ceiling, explicit Continue/Back replaces the window,
ticks re-read only the window, shelves/total from the bounded rail scan, the
million-row library index gone (TMDB rails center's indexed match is primary;
For you / Highest rated now score the shelf union, a named narrowing); TV
ceiling 3,000 with focusable Continue/Back. This was the last named
whole-catalog hold. (2) Entries/sec ETA: smoothed measured rate in the one load
center, ranges never fake minutes, guide rate-only (no real total). (3)
Adaptive buffer 20-40s: live 20/26/33/40, films 30/35/40, real playhead stalls
only (never VLC delegate noise), per host+kind, host only, 90 s cooldown, 15
clean minutes decays a step, AVPlayer mid-session, VLC next opening (said in
diagnostics), proxy prefetch byte budgets (48 MB TV), Settings -> Playback Auto
or fixed 20/26/33/40. (4) Memory pressure sheds posters, prefetch and held
rails except most recent; never user state or playback. (5) Test readiness
pass 2: 78 files, no missing V2 types, no duplicate suites, tonight's changed
signatures checked by reference search (new fields defaulted, labels unchanged
at nil rate); suites still written-not-run.

Deferred plainly: **libvlc audio/subtitle tracks** - called "next" that night,
since changed: optional and undecided pending Eric's call (Dec 11, 2026), not
committed queued work and not next. What it would do: choose audio/subtitle
tracks in VLC-routed playback, e.g. MKV films. The verification blocker, if he
picks it: the MobileVLCKit/TVVLCKit track API spelling cannot be verified on
this machine (no Pods, no Xcode), and guessing it risks breaking the build
Eric is stability-testing; land it only when a build can check it, or from a
header dump. Recently-viewed channels were behind it that night;
stability-first still stands.

**Sync reconciliation, audited (Eric, Dec 10, 2026 23:34-23:38 EST: rename
never reached the TV; "clicking sync now doesn't change any of the sync
data").** Sync is BOTH push and pull, every time: launch, foreground, KVS
external-change notification, a debounced push after local mutations, a
90-second periodic reconcile while running, and Sync Now. The bug was order
plus policy: Sync Now pulled cloud-wins first, erasing the local rename, then
pushed the old name; timestamps showed minutes only. Now one read-merge-write
reconcile. Per data type, after the fix: profiles (name, kind, PIN, kids
approvals inside the settings JSON) per profile, newest change wins whole
record, tombstones 180 days, edit newer than tombstone wins back; toggles and
defaults per key, newest wins; sources/playlists, On Demand sources, provider
prefs, favorites, resume (newest update, NOT furthest position) were already
per record with timestamps and tombstones in SetupSyncV2; VPN flags and header
overrides ride the playlist record there (the legacy whole-map keys are no
longer read); active profile is per device in practice; recently viewed is
local for now and can ride per-profile history keys later. What can still be
lost: concurrent edits to the SAME record keep only the later clock; two
devices writing one KVS key in the same instant can drop one merge until the
loser syncs again (its local rows restore it); a fast clock wins ties; KVS
delivery itself can take minutes, which the Sync screen now makes visible
(payload profile names and change times, last sent/checked/received with
seconds). Bigger options, not rushed: per-record KVS keys (1024-key limit,
favorites/history alone could exhaust it, migration plus garbage collection)
or CloudKit (containers, schema, provisioning, real conflict machinery; the
right move only if sync outgrows settings-scale data).

**Feature list run + ABC playback (Eric, Dec 10, 2026 23:42 EST - Dec 11
00:02).** Decisions, all Eric's: "we can keep 2 pins" (profile PIN and parent
PIN stay separate); dynamic Top Shelf PUNTED Dec 10, 2026 ("o we don't need
that right now lets punt on it") - no target, no app group; "yep" to favorites
per profile, bundle IDs unify, kids category approvals as snapshot, parent PIN
syncs as salted hash; "we don't have any users it doesn't matter, it's just me"
- simplest correct path, no preservation ceremony.

Landed: load ordering by current profile everywhere (current favorites-bearing,
current other, others' favorites, rest; stable, nothing dropped) + Recently
Viewed in preload core. PIN-gated profile delete (locked: own or parent; kids:
parent only, none offered without one; 3 wrong = 30s). Rail switches per
profile (all rails + hidden sets in ProfileSettings; missing fields seed from
the old device globals once; new kids TMDB rails off; global rail sync keys
removed). Parent PIN salted-hash sync (KVS parentPin.v2, first device wins
migration, deliberate change wins after). Recently Viewed + imported sync
(per-profile composite keys, re-watch timestamp in sameFields, 30/profile 150
total, imported 500, tombstones for clears). iCloud Keychain: playlist secrets
+ TMDB key synchronizable, parent PIN explicitly not; LIMIT - different bundle
IDs mean different default access groups, so iPhone/TV do not cross until the
IDs unify; no shared group guessed blind. Kids category snapshot (channels):
count before confirming, individual approvals, new arrivals excluded, refused
over 1,000 new / 2,000 list (KVS guard); movie categories not yet.

ABC on TV (plays on iOS, TV cycled origins to "couldn't use", then source 2
played with periodic freezes): prefetch was newest-segment, could duplicate a
served segment and run beside the player's fetch - now serial next-needed,
never served/cached, relay waits on an in-flight prefetch of the same segment.
Buffer target clamped to the published window (6x6s = 30s, not 40). Watchdogs
device-aware (under 3 GB: live 12/30/60, film 12/40/75, VLC 60). TS sniff now
sees HEVC 0x24 and MPEG-2; first prefetched segment logs codec/audio, HEVC
note names A8 hardware limits; no resolution/frame-rate probe, no codec routing
yet. Short freezes teach: 0.5s polling, >=1s minor, 3 minors/2 min = stall,
raise cooldown 90s -> 30s, stalls+target+window in diagnostics, republished.
TV diagnostics before: failure summary in a non-scrolling view and a copy button
that copied nothing. Now: full Details on TV error screens, Settings last
playback + proxy log, KVS lastDiagnostics.v2 (one attempt, 12k cap, redacted)
read on iPhone as Settings, Data, From Apple TV. Source choice: one-press
default (last-worked per device, URL hashes only, cap 300), Play from in TV
context menu / iOS channel detail, Try another source on errors with tried
results by host; TV picker paints immediately with focus re-landing (black box
was an iOS List presented after an actor fetch); alternate-source notice is a
4s toast. Gaps: VLC-routed live error has no picker, VLC success does not
remember last-worked, origin rows show host/format only.

Type-checker timeouts are a recurring class (TVGuideView:280 earlier,
GuideViewV2:495 Dec 11): giant string + chains and giant builder bodies. Typed
parts/lets, small subviews; anchor extractions to the owning struct, never the
first var body. Scripted edits: beware first-match anchors (SetupSync scope
error Dec 10 23:53 came from an identical tail in two functions).

Deferred with costs: favorites per profile - schema fields + composite key,
29 references, ingest/EPG tiers need current-first not current-only, sync
caps/tombstones, deleted-profile cleanup; a focused run, not a tail-end edit
on a huge store. Imported on TV - list syncs already; player is ~1,000
iOS-gated lines (WebKit embed, MobileVLCKit); clean slice extracts the model,
TVVLCKit, plain no-embed message. Movie quality dedupe - identity pass at
1.17M rows, hash-scan + kill switch, picker exists as its surface. LAN config
listener - new network/security surface, off by default + code gate; KVS
diagnostics removed its urgency. CLOSED Dec 11, 2026: dropped at Eric's call,
not deferred and no longer on this list - iCloud sync of setup/profiles plus
KVS diagnostics (the TV's last diagnostics readable on iPhone) cover what it
was for. See the 01:04 note at the end.

Bundle IDs unify - STEPS ONLY, deliberately: the local pbxproj may lag Eric's
own commits, and pushing it blind could clobber his project. In Xcode: iptv-tv
target, Build Settings, PRODUCT_BUNDLE_IDENTIFIER codercooke.iptv-tv ->
codercooke.iptv-ios (Debug and Release; pbxproj lines ~748/783 locally); let
automatic signing regenerate provisioning; KVS entitlement already names
codercooke.iptv-ios, and after unification Xcode rewriting it to
$(PRODUCT_BUNDLE_IDENTIFIER) is harmless - the trap dissolves. Keychain service
unchanged; same bundle ID = same default access group, so iCloud Keychain items
finally cross iPhone/TV. First TV launch: new sandbox, so the app starts empty,
iCloud sync returns profiles/sources/favorites/history, catalog re-downloads,
credentials arrive via iCloud Keychain if enabled (else re-enter), one App
Store Connect record instead of two. Delete the old TV app after.

LANDED Dec 19, 2026 (branch `fix/unify-bundle-id`, Eric's go the same day
the tvOS purge wiped the TV store - the fresh-container cost was already
paid): both TV configurations now set
`PRODUCT_BUNDLE_IDENTIFIER = codercooke.iptv-ios`. The target NAME stays
`iptv-tv` (target names are not identity), the entitlements file was
already identical to the phone's, and the Keychain service string was
already `com.codercooke.iptv-ios` with synchronizable items and no
explicit access group - so the default access group now matches the
phone's and iCloud Keychain items cross. Eric's remaining steps are
Xcode-side: automatic signing regenerates the TV provisioning profile
for the unified App ID; install; delete the old TV app tile after.

**Console noise, favorites per profile, and the 00:08-00:15 reports (Eric,
Dec 11, 2026, live-testing past midnight).** ABC New York on TV "seems ok"
with the adaptive buffer, next-needed prefetch and A8 budgets - first real
verdict on that stack, recorded as his, not ours.

Console, three lines, three answers. (1) `person.2.swap` was ours and was
not a symbol at all; both switch-profile labels use
`person.2.arrow.trianglehead.counterclockwise`, every symbol literal in the
app was swept (55 symbols, the only invention was that one), and
`tools/check-symbols.py` is an allowlist run before every push beside
check-imports, proven to fail on the old name. (2) CoreData WAL checkpoint
debug: NO flag exists in the repo - no shared schemes at all, nothing in
the project file, plist or code, no setenv, no launch arguments we set.
If Eric's local scheme carries one it is Product > Scheme > Edit Scheme >
Run > Arguments: uncheck `-com.apple.CoreData.SQLDebug`,
`-com.apple.CoreData.ConcurrencyDebug`, `-com.apple.CoreData.Logging.stderr`
and any `SQLITE_AUTO_TRACE` environment variable. If none is there, it is
SwiftData/CoreData's own checkpoint chatter in a Debug run - harmless (a
checkpoint is the store folding its write-ahead log in, which a million-row
store does often), not our logging, and not suppressible from app code
honestly; filter the console. The pbxproj was not touched. (3)
`<<< timebase >>> signalled err=-12753`: CoreMedia-internal, not a
documented CMTimebaseError, and nothing in our players provokes it by
inspection - no rate is ever set directly, periodic time observers are
removed on every stop and replacement, seeks are ordinary CMTime. Harmless
until a capture ties it to a visible stall; no code changed for it, on
purpose.

Favorites per profile LANDED, history's shape: composite unique key,
defaulted profile/content fields (lightweight migration, no rows rewritten
by the schema), shared stars copied to every standard profile and kids
none, idempotent at launch behind safe mode and again after a sync apply
so a legacy bare star splits immediately and tombstones next stamped sync.
Current first, never current only: ingest scans everyone's stars
de-duplicated, EPG tier one is the current profile's own with everyone
else's and kids-approved in tier three, load ordering puts the current
profile's favorites-bearing sources first. Sync 200 a profile / 500 house,
per-profile tombstones, deleted-profile cleanup. Cache keys carry the
stars, not the count. Films still cannot be starred anywhere - there was
no film half to split. Risks, unbuilt: the lightweight migration on Eric's
real store is the first-launch unknown (behind the loading screen and
recovery path, but unproven), and an un-updated second device will read
composite favorite ids as bare keys until it updates - update both, TV
first is fine, sync self-heals after.

The 00:08-00:15 reports, each its own commit. The Menu hint was an
else-branch, so a healthy stream showed it forever; one transient overlay
(four seconds, state-pinned only) now covers both TV live hints and the TV
VLC film transport, and the TV fallback note that never cleared on success
clears. iOS top bar and VLC transport stay pinned deliberately: they are
the only close and scrub controls there, and hiding them behind an
unproven tap-reveal over AVKit risks trapping someone in a player. A swipe
that only summons AVKit's chrome is not observable; the AV hint wakes on
play, pause and buffering. The iOS Guide star was 36pt at a clipped edge
under a drag gesture and overlay, with a toggle trusting a captured list
behind an EquatableView; one 48pt full-height button and one fresh-read
toggle now serve Guide, search, detail and TV context menus. The instant
VLC error (one origin, .ts, error in the same second, proxy log only
"session created"): URL and :network-caching=9000 largely exonerated (VLC
films played with the identical construction), but proxy early exits
(405/404/400) logged nothing, so silence proved nothing - every exit and
every /play arrival logs now, HEAD is served, VLC delegate states are
identity-guarded, construction is in the diagnostics, and a VLC-first
channel falls back bounded to the native player on both platforms. Cause
NOT proven until Eric replays that channel; the record will name it in one
line. Guide landing: Favorites at cold launch and profile switch when the
profile has any, decided in switchProfile before the preload so warmed
rows are landing rows; kids get their own stars or their approved list;
manual picks stick for the session.

Movie quality dedupe DEFERRED plainly, again and on purpose: six unbuilt
commits landed in ten minutes while Eric is live-testing, and an identity
pass at 1.17M rows is not the seventh. It stays next after these build:
hash-scan bounded pass in the dedupe style, Settings > Data kill switch,
Play from as the variant surface, identity rules written here first.

**00:18-00:39, and the dedupe decision (Eric, Dec 11, 2026).** "lets do
that, the default to favorites, the kids snapshots. we can do the dedupe
seperate since last time that was a major performance issues" - movie
quality dedupe is its OWN focused run by Eric's explicit call, not a
tail-end item: hash-scan bounded pass, Settings > Data kill switch, Play
from as variant surface, identity rules here first, performance history
(Dec 10 grouping/dedupe memory crashes) in front of whoever runs it.
Not started this run.

Landed after the note above: TV imported videos resume per profile with
bounded start and a one-minute stall watchdog, Continue Watching
included (kids never); kids category snapshots for movies and episodes,
bounded walk, counts on request, same KVS guards. Two blockers Eric hit
live: (1) TV stuck on Favorites - selection was @AppStorage on a synced
toggle key; now session @State read once per launch/switch, favoritesOnly
out of iCloud sync, preload offer consumed on any manual filter. Which
writer bit first unproven; if a pick still does not move, the tvOS Menu
itself is next. (2) VLC exit force-quit after a failed video - focusable
surface eating remote moves over the error buttons, plus synchronous
libvlc stop on main in onDisappear. Surfaces are focusable only while
playing/loading, exit is explicit and cancellable of fallback, and
VlcTeardownV2 detaches delegate/drawable on main and stops libvlc on a
background queue everywhere. Recently Viewed: count predicts rows,
watched bypasses narrowing, hold a row to remove it, hold the category
to clear all (TV Menu-plus-context-menu unproven), Edit menu gone. Adult
visibility is silent in the Guide by Eric's call twice - Settings toggle
only, verified by grep; the 00:31 sighting was a pre-00.28.04 stamp.

**00:40-00:42, the test stream and hardware decoding (Eric, Dec 11, 2026).**
Fine on iPhone, frozen-jumpy on the TV if you wait. Evidence: the B1
probe never routed anything (advisory, after playback starts); live
routing took the FIRST origin's extension and films the first source's
engine, and the bounded fallback hands AVPlayer failures to VLC. No
option ever touched hardware decoding, and VLC 3 (MobileVLCKit /
TVVLCKit 3.7) activates VideoToolbox by default - the videotoolbox
module is "video decoder" capability 800, above avcodec. So the iPhone
almost certainly hardware-decodes it. The AppleTV5,3's A8 has no HEVC
hardware decoder at any resolution: IF the test stream is HEVC (codec not yet
proven - the sniff only ran on prefetches), libvlc software-decodes on
two 2015 cores beside our proxy in Debug, ten-second segments making
every stall long, and that load is the likely fuel for the earlier exit
wedge. Landed: native-first routing (live VLC only when every origin is
raw .ts; films prefer a native source unless Eric named one in Play
from; routing tests updated to match), codec sniff on the segment the
player actually requested, low-memory skip/drop-late-frames with
deinterlace off, and - Eric 00:42 "alright lets try it" - decoding
stated explicitly with a Settings > Playback switch, Auto / Hardware /
Software, device-local, from the next opening. Spelling verified from
libvlc source, not guessed: add_bool("videotoolbox") in the module,
VideoLAN's own "Use --no-videotoolbox to disable" - so :videotoolbox /
:no-videotoolbox media options, NOT --avcodec-hw (desktop) and not a
--codec list (steers audio too). :videotoolbox-hw-decoder-only is read
from the module descriptor, unproven in the 3.7 binary; libvlc ignores
an unknown option with a console warning, so worst case Hardware equals
Auto. Every VLC opening (live, film, imported) applies it and the Decode
diagnostics line names mode and exact options. Honest limit in the
Settings copy itself: no setting gives an A8 HEVC hardware; if the next
log says HEVC, the answer is a lower-bitrate or H.264 source and a plain
in-player notice is the follow-up; if H.264, the HEVC theory falls and
bitrate/profile/VideoToolbox fallback is the audit. A/B retest: Web
Young TV Auto then Software, ABC regression, an MKV film.

**00:47-00:54, category long-press and the stale Guide (Eric, Dec 11,
2026).** "Pressing and holding the recently viewed doesn't let me clear
it", then "pressing and holding a category should also let me hide or
share it to a kids profile", "we have an unhide path in settings
already", "I cleared my recently watched form the settings and the guide
didn't update". Platform limit, proven on the couch: a SwiftUI Menu
consumes the press and its items cannot carry context menus on tvOS or
iOS, so the TV Menu-plus-.contextMenu Clear all could never fire. TV
categories are a real screen of focusable rows now (TVGuideCategoryView;
iPhone already had List rows), and neither new action is a new system.
Hide writes ProfileSettings.hiddenCategories, the SAME per-profile synced
store Settings > playlist > Categories toggles - the scan now records
which slugs carry each merged category, hiding writes live|Name under
each, unhiding stays per playlist in Settings, favorites/recents exempt
as before, pinned rows not hideable, kids not offered it. Share is the
existing kids snapshot from the category: this parent's kids only (no
second PIN inside the parent's own profile, the approval buttons' rule),
exact new count, individual approvals, new arrivals excluded, 1,000/2,000
KVS guards, adult categories absent from the menu AND refused in logic,
adultVisible false in the scan so a compound channel never rides along.
Stale Guide: rebuild and scan keys already carried recents/favorites/
hidden/kids/slugs, but they are computed from @Query values an off-screen
TabView view may not refresh (playback and sync write in other contexts
entirely), and the iPhone load debounce keyed on a signature without
those mutations, so a mutation during a load could starve tick by tick.
One mechanism: CatalogInvalidationV2 epoch, bumped at the mutation seams
(WatchHistoryV2 - every recents delete now routes through it - favorites
toggle, playback recording, sync apply, and the profiles-changed note
that already covers hidden/approvals/sources); Guides key on it, re-read
user-scale inputs fresh from the store, and mutations never debounce. The
rescan is the held-light-rows scan in the actor, selection and focus
untouched. Already correct: source add/remove/load stamps, profile
switch, adult/country/only-guide-data, preload signature. On Demand is
deliberately not epoch-keyed - a recents clear must not rescan a million
films; its key already carries hidden and kids. Tests written, not run;
the hold itself and TV focus after a hide are device-only.

**00:57, the transparent menu (Eric, Dec 11, 2026).** "That works but
the menu looks terrible, it's way to transparent and covers the entire
screen." Presentation lesson, now a rule: a tvOS fullScreenCover that
paints no background is NOT opaque - the screen underneath shows
through, and the Categories cover painted none, so 8%-tint rows
stretched maxWidth .infinity sat directly on the still-visible Guide.
The row style was tuned to sit on a solid screen, not to be one. TV
menus get TVMenuPanelV2 and nothing else: the screen underneath dimmed
hard (black 78%), a solid dark card centered at a fixed width picked
for its content (Categories 1080, Play from... 1240 for host lines),
880 height ceiling so dimmed screen always shows around it, dark forced
so the TV's light appearance cannot wash it out, no material or blur
(A8, and translucency was the complaint). Play from... had painted its
own solid dark after the black-box sheet but was still a full-screen
wash, so it moved into the same panel. Audited and deliberately left:
sheets (Add source, playback Details, PIN doors - NavigationStack/Form
in a system sheet, none a background-less cover), alerts/confirmation dialogs (system),
players (full screen is the point), the hold-Select context menu
(UNCHANGED and unobserved on a device from here - "the menu" could have
meant it rather than the cover; the cover is the defect the code
proves, and if Eric meant the hold menu this commit does not fix that
surface and a custom focusable panel is the next step), and iPhone
categories (already a 280pt solid systemBackground panel). Behavior untouched: focus scopes,
landing, re-landing, holds, Menu/back all as shipped at 4e107d0d.
Device-only: how the panel actually reads on his TV, focus inside it,
and which surface he meant - retest asks him to open Categories and
then hold a category, and say which one still looks wrong.

**01:01, hold a channel to add it to a kid (Eric, Dec 11, 2026).**
"Pressing and holding a channel is supposed to also have the option of
adding it to a kids profile I thought?" Audit, plainly: present in
exactly one row menu and missing from the rest. The TV Guide grid row
and its detail strip had TVApproveForKidsMenuItems - TV-only, its own
@Query inside the context menu itself, no adult block at all; TV search
rows never had it, iPhone Guide rows never had it, iPhone search rows
had no long-press menu of any kind, and iPhone channel detail had
approval, also unguarded. Why Eric did not see the TV Guide items is
NOT proven from here (nobody saw his TV; the @Query-inside-the-menu is
a suspect, not a finding) - the fix removes the suspect anyway. One
builder, ChannelKidsMenuItemsV2: the screen decides this parent's kids
(KidsApprovalV2.menuKids; nobody inside a kids profile, another adult's
kids stay Settings-plus-PIN, no second PIN in the parent's profile) and
hands them to rows as values; play first, favorite/recents, then kids
behind a divider; state-aware in the existing words (Approve for Sam /
Approved for Sam - remove; all-kids only with several, adds only where
missing, flips to remove-from-all). Adult double block, per channel:
AdultCategoryV2 over the row's own categoryKeys, so compound-adult is
adult even held in a clean category; no Add item and toggleChannel /
setChannelForAllKids refuse in logic, while removal of an approval made
before the block stays reachable. iPhone channel detail routes through
the same guarded writes; films keep their existing detail approval,
unexpanded (film rows never shared this builder). Writes are the
existing toggle/setForAllKids: each kid's own synced list, guide owed,
profiles-changed note, so CatalogInvalidationV2 already bumps - that
seam was verified, not missed. The iPhone grid's Equatable gate carries
a kids signature (id, name, approved count) so a menu cannot offer
stale state. Tests written, not run; the hold menu itself, its height
with several kids, and focus in it are device-only.

**01:04, two queue decisions (Eric, Dec 11, 2026).** "I don't care about
the LanListner, the `VLC audio/subtitle tracks` I'm not sure will have any
impact?" Recorded here, and every earlier mention above updated in place so
nothing still presents either item as committed pending work; the reasoning
trail stays.

(1) **LAN config listener: dropped at Eric's call - not deferred.** The
history, honestly: considered beside config import (M11d), deferred as a new
authenticated surface rather than a reuse of the loopback proxy, carried in
M11's recorded cuts and the approved queue, then deferred again Dec 10 night
as a new network/security surface (off by default + code gate) whose urgency
KVS diagnostics removed. Dec 11 Eric closed it: he does not care about it.
iCloud sync of setup/profiles plus KVS diagnostics (the TV's last diagnostics
readable on iPhone) cover what it was for. It is out of the queue, the cuts,
and the deferred list; it is not pending work.

(2) **VLC audio/subtitle tracks: optional and undecided pending Eric.** He is
unsure it will have any impact; Atlas is explaining the impact in chat, and
no decision is recorded here beyond that. It is no longer committed queued
work and it is not "next." What it would do: choose audio/subtitle tracks in
VLC-routed playback, e.g. MKV films. The verification blocker stands if he
picks it: the MobileVLCKit/TVVLCKit track API spelling cannot be verified on
this machine (no Pods, no Xcode), so it would land only when a build can
check it, or from a header dump - never guessed.

Docs only: neither feature was built, no app code touched, no version stamp
bump (stamps are for app-code commits).

**01:05-01:31, settings/reliability run (Eric, Dec 11, 2026).** VLC tracks:
Eric decided "ahh ok, we do want that then" (01:05), superseding the 01:04
undecided note above; LAN listener stays closed. API verified from VideoLAN's
published VLCMediaPlayer.h (3.x), picker shipped both platforms, per-film
name memory. TV Settings reorganized by job (Sources/Profiles/Guide & On
Demand/Playback/Data/Diagnostics/About; history in Data at Eric's call; Add
profile its own flow). Instant VLC error: proxy listener was health-checked
only at first start and its port trusted forever - now every play checks and
restarts it, with connection counts in the record. Buffer 25-45s (live
25/31/38/45, films 35/40/45; VLC cache capped 15s/16s). Mid-stream recovery:
frozen playhead 12s live/15s film -> fresh session same origin -> next origin
-> bounded fallback; films at playhead-3s. Variant selection was highest
BANDWIDTH (4K HEVC to an A8); now device-aware quality (Auto/Best/Balanced/
Data saver, local). Live tail-trim dropped whole segment tag blocks and fixes
discontinuity sequence (stale discontinuities piled up before; ABC's 6-segment
window was never trimmed, so that was not its no-audio cause - hard-stall
rebuild + audio-track check + manual Restart stream are the ABC answers).
Display/frame-rate matching deferred: judder, not reliability, API-sensitive
blind. Release build remains the biggest single lever on the A8.

**01:46-01:52, ABC freezing into "Reconnecting" - in Release (Eric, Dec 11,
2026).** "Still running into connection issues, it freezes and says
'reconnecting' now at least." Then "I thought I turned off debug," and a
scheme screenshot at 01:48 EST: **iptv-tv Run is Release** (the debugger was
still attached in that screenshot - Debug executable checked - a minor caveat
at most, and his Xcode side to uncheck). **Recorded so future runs stop
assuming Debug: TV testing as of Dec 11, 2026 01:48 EST is Release.** Every
playback record, the KVS "From Apple TV" record and the version label now
state Debug/Release from the compilation itself, so the question is settled
by the log. The recovery thresholds were re-examined for Release and stay
(12s live is longer than any segment, shorter than patience; it was never a
Debug allowance in effect).

What the code proved, no log needed. (1) Serial discipline ran ONE way:
prefetch refused to start beside a relay, but a relay started beside a
prefetch of a different segment - two multi-MB downloads splitting one VPN
pipe and a second stream on a 1-2 connection panel, exactly while the player
starved; a same-segment prefetch was duplicated after a 10s wait; prefetch
retried every non-2xx (403/429 included, against its own comments) and marked
refusals dead for the skip. (2) No runway existed: the window was served whole
and the player starts about three segments from the edge, so a 25-45s target
on ABC's 36s window was unreachable by construction, and the ring could only
hold what was published ahead of the player. (3) Reconnect discarded the ring
and started from zero at the edge - recovery looping by design. (4) Recovery
ignored whether bytes were still arriving, so a slow segment was thrown away
and downloaded again. (5) VLC never told the proxy its learned target. (6) No
background file checked playback at all.

Shipped: the player's segment preempts (cancels) any prefetch, same-segment
waits never duplicate, retries are 5xx/network only, refusals are not dead;
EXT-X-START on the first serve of a playlist per session, the buffer target
behind the edge clamped to the window minus one segment (ABC: 25s behind, 30s
ceiling), delay logged plainly; ring and numbers adopted by the same-origin
recovery session (full-URL keys - a changed edge never hits); one 10s deferral
when bytes arrived inside 3s; Auto-only throughput step-down on reconnect when
a master offers variants and the pipe measured under the last one;
background work stands down during playback on small hardware, witnessed by
the proxy's session count (automatic loads/guides wait between items and
resume themselves, grouping waits between pages holding nothing, dedupe and
enrichment stop unstamped at their next page rather than hold catalog arrays
through a film, rails serve held, artwork stops, a hand-pressed load runs
duty-cycled; phone unchanged, safe mode semantics untouched).

What only Eric's next log can settle, now instrumented in one line every four
segments and at every recovery: average fetch against segment duration
(worst), measured Mbps against the stream's own, variants offered or "no
master playlist, one quality", head milliseconds (redirect hops, DNS, TLS,
panel think-time - our fetch path's overhead, separable from body speed),
redirected count, ring hits/misses, seconds held now and best, preemptions,
reconnects. Connection reuse: one shared URLSession pool already existed and
relative segment URLs resolve against the pinned edge, but absolute panel
segment URLs may still redirect per segment - counted now, and rewriting
segment hosts to a learned edge is held until a log shows redirects are real
and path-preserving, because tokenized Xtream URLs can break under a guessed
rewrite. ABC as logged so far is one quality (~5.28 MB per 6s, about 7 Mbps),
so if fetch time exceeds segment duration in Release there is no variant to
drop to and no buffer that fixes it: the record says so, and the levers are
another source, the VPN route, or the panel. Caveat on the numbers: a relayed
segment's fetch time can include the player reading slowly; a prefetched one
cannot, and head time is clean either way. EXT-X-START honoring by AVPlayer
and VLC, first-frame time with runway, and whether the ring now holds seconds
in practice are device-only. Tests written, not run; nothing compiled here.

## Dec 11, 2026 morning — one detail per title

Eric on the phone, 07:20–07:23 EST: a TV card showed
only "the regular play button", "mostly a card per show,
but there doesn't seem way to see the series", "we also
lost the 'you may also like section on the card' and
still don't follow why there is a separate library
card". All three were the same split. Seasons/episodes
HAD shipped Dec 10 in the library detail on both
platforms, but the phone's TMDB rails (the top of TV)
opened `TmdbTitleSheetV2`, written before grouping: its
header explicitly deferred episodes ("no honest
next-episode identity yet"), Play started whatever
library row the match resolved, recommendations were
never wired, and "Open in your library" was the second
card. The library detail compounded it: shows gated on
the whole backfill being ready, episodes under the TMDB
cast, seasons regrouped in body, the episode fetch
unbounded, and "Related" loaded last after ten catalog
searches plus an unbounded walk over every card row
(same group or within a decade) — at a million rows a
section that effectively never arrives, with adult
hard-coded visible on the TMDB half.

Now one detail. In-library, from grid, rails, TMDB
rails, search, Continue Watching or a recommendation:
the film/show detail itself (the TMDB sheet dispatches
there too, so no route resurrects the second card).
Order: header; show hint or Play/Resume + kids
approval; episodes (Specials, search/resume/first-real
season, Play or Resume direct per version, info/Sources
for that episode's Play from and approval) or Play from
inline; TMDB details; Where to watch; You may also
like. Local first and whole, TMDB behind, never blocking
Play. `opensAsShow` needs only a stamp and the switch
on — browse still waits for the pass, and a pending or
truncated (4,000-row cap) episode list says so.
`YouMayAlsoLikeV2`: cached recommendations (7d, stale
fallback, service throttling), one indexed
`libraryRows` lookup, in-library on the card, kids
approved-in-library only, adult/hidden by profile.
Not in library: plainly said, providers and
recommendations, no fake Play. No TMDB match/key:
complete local detail, no empty shell. Imported videos
still open their player — they have no TMDB identity or
sources to merge. Settings → Data counts ungrouped TV
titles (one fetchCount). Identity unchanged on purpose:
`1x01`, `Season 1 Episode 1`, bare `Episode N` and
group-title guessing need a versioned re-stamp of
markerless rows, or they would help only new ingests;
that pass is queued with the ungrouped count as its
evidence. RelatedFilmsService's walk remains in the
tree, uncalled by detail, pending deletion with its
tests. Not compiled here; TV focus (episode row +
Sources, recommendations re-landing) needs the remote.

## Dec 11, 2026 morning — episode details, manual regroup

Eric, 07:36 EST: "we also want the episode details to
show up?" and "I can run the regroup manually".

Identity version 2 (`ShowIdentityV2.version`): the word
forms (Season 1 Episode 4, Season 01, Ep. 4, Season 1
E04, S1 Ep 4, S01EP04), S01.E04/S01_E04, 1x04 by
arithmetic (one/two season digits so 1920x1080 cannot,
two/three episode digits so 16x9/4x4/24x7 cannot, season
at most 60, nothing glued to either side), and bare
Episode N only behind a separator, into Season 1 — the
one season ever assumed, said in the header, because
space-only is "Star Wars Episode 4". Still out: the
group label (genre and country live there), bare E04,
absolute numbers, dates, Part/Vol, Season N alone. The
SxxExx caps are untouched so grouped rows never move;
strongest shape wins regardless of position. Rules were
simulated in a faithful Python port over 46 titles
before push, and the fixtures are tests.

The regroup is a button (Settings → Data → Series
grouping, both platforms, confirmation first), never a
launch pass. Ungrouped TV rows only: a full re-stamp
could move rows between shows under rules not in force
when their card and Continue Watching were built, and
version 2 can only newly help rows version 1 left
showless. The backfill's machinery: persisted
(title, key) cursor, standard pace (1,000-row TV pages,
2,000 phone, rest at least the page's cost), bulk gate
per page, playback waited out, fresh context, one
page's shows, the same bookkeeping (an existing show
keeps its card and gains counts in the same save; a new
show is created once across pages). Cancel keeps the
checkpoint; an older-rules checkpoint is not resumable.
Refused plainly until grouping is ready, while it runs,
with grouping off, and in safe mode. Counts
before/checked/grouped/new shows/joined existing, and
remaining as a fresh count at the end.

Episode details: no season endpoint existed.
`/tv/<id>/season/<n>` carries a season whole, so one
call per season opened, 30-day cache, stale fallback,
shared throttle, no negative-caching a missing season.
The id is the header's own match and
`TmdbDetailsV2.isTVDetails` refuses a movie-fallback
match (a film's id at a TV endpoint is another show).
Matching keeps only shown episode numbers — the kids
rule by construction — and drops another season's rows.
Rows get the w300 still through the bounded poster
cache, TMDB's title (except its "Episode 4"
placeholder), air date, runtime, rating, overview
(full on phone and on the episode's own screen, four
lines in the TV list). The heading is not a control, so
TV focus gains no stops. Local first; no key, no match,
missing specials, switch off = the panel title exactly
as before.

## The workflow rule — main is always good

Eric, Dec 11, 2026 07:59 EST: "we want main to be always
been good, everything is a feature branch and PR off
that". From the rebuild merge on:

- `main` is stable. **No direct pushes to `main`, ever**
  — not for features, not for fixes, not for docs-only
  "quick ones".
- Every feature and every fix gets its own branch off
  `main` and a pull request back to `main`.
- A PR merges only when CI is green **and** Eric has
  compiled and tested it (device-only behavior is still
  device-only; CI does not have a remote or a panel).
- Small, compile-complete commits inside the branch, as
  before; the PR is the gate, not an excuse for one giant
  commit.
- Tests are never weakened to go green. A red test is
  either a real bug or a wrong fixture, and the PR says
  which.

Mechanics, verified Dec 11, 2026: `main` was still
`4624f202`, the commit `rebuild` branched from, so the
rebuild PR (#1, draft) is clean with nothing to
reconcile. `v1-frozen` is a branch at that SHA, created
before any merge, because the connected GitHub app can
create branches, PRs and merges but has no tag creation
(and `create_branch` takes a source branch, not a SHA —
hence freezing first). Merge with a merge commit, not
squash or rebase: the SHAs Eric tested stay the SHAs in
history. Branch protection on `main` (require PR +
passing CI) is a repo-settings step for Eric; the
connector cannot set it, and the rule above holds
whether or not GitHub is enforcing it yet.

CI: `iptv-ios-ci` is a shared scheme of its own (only
`iptv-tv` was shared, and inventing a shared `iptv-ios`
could shadow Eric's scheme, launch configuration
included). The workflow — Linux static checks, then
macos-26, pods cached, unit suite on a discovered iPhone
simulator, tvOS build, signing off in CI only, no
secrets — is staged at `docs/ci-workflow.yml` because
the connected GitHub app was refused writing
`.github/workflows/` (403, "Resource not accessible by
integration": the app has no workflows permission). It
becomes CI by moving it to `.github/workflows/ci.yml`
from a Mac or the GitHub UI, or by granting the app that
permission. Triggers as staged include `rebuild` pushes
so the workflow can be proven before the merge; after
the merge that line goes, per the header in the file.
Private repo, macOS minutes at a large multiple: static
job first, concurrency cancels the run in flight, pods
cached.

## Next feature branch — delta loads (design, not built)

Eric, Dec 11, 2026 07:39 EST: "if we can figure out a
way to do the loads as a delta that would be ideal";
07:42, agreed it comes **after** the merge, as the first
feature branch. Nothing here is built; this is the audit
and the shape, so the branch starts from facts.

What already diffs, audited in `IngestService.swift`:
the payload downloads to disk and parses in chunks; the
sessions insert new entries, update changed ones in
place, delete only stale rows in `finish()`, with
added/updated/removed counts, checkpoints, and hash
sets for seen/slug keys. Unchanged rows are not
rewritten. So "delta" is not the write side — that
landed in M2. The remaining costs of a refresh are:
the whole download (no validators are stored or sent),
the whole parse, a full-model fetch of every existing
film and its sources per chunk, a field compare plus
`recomputeRollUps` for every existing film whether it
changed or not, a save per chunk, and downstream passes
whose completion stamps a load can invalidate whole.
There is also **no delete-collapse guard today**: a
truncated or half-empty panel response that still looks
like a playlist would have its missing rows deleted in
`finish()`. That guard is worth having even if nothing
else ships.

Slices, in order, each its own commit on the branch:

1. **Validators and the delete guard.** Conditional GET
   (If-None-Match / If-Modified-Since where the panel
   sent them; HEAD is refused by too many panels to lead
   with), 304 = nothing to do, validators + byte count +
   last-success stored per playlist. URLSession already
   negotiates gzip unless a header override says
   otherwise — verify, don't re-add. Delete guard: if
   the parsed count collapses against the last
   successful load (starting point: under 60%, or a
   Content-Length mismatch), refuse the deletes, keep
   the adds/updates, and say why in plain language;
   a manual load can override explicitly, an automatic
   one never can. Panels do legitimately drop
   categories, so the threshold is a collapse detector,
   not a change limiter.
2. **Entry content hashes.** A stored 64-bit hash per
   source/origin record, over exactly the normalized
   fields ingest would write (after the existing auth
   stripping, so credential rotation does not churn the
   catalog, and no URL is ever logged). `prepare()`
   already pages keys light; it extends to key+hash into
   a sorted flat array of hash pairs (a Swift dictionary
   of 1.17M entries is tens of megabytes of overhead on
   a 2 GB box; pairs are ~19 MB and binary-searched —
   measure on device). A chunk entry whose hash matches
   is skipped before any model fetch; an all-unchanged
   chunk does not save. Identity stays what it is (film:
   title+year merge key; channel: slug+tvg-id/name) —
   the hash decides "changed?", never "which row?", so a
   collision can at worst skip one update until the next
   full compare, and the design should keep a periodic
   or manual full-compare door for exactly that.
   Cross-chunk duplicates and multi-playlist films are
   the sharp edges: the hash is per playlist source, and
   a film another playlist also carries must still merge
   when this playlist's part changes.
3. **Downstream owed work, not whole passes.** The load
   reports changed/new/removed keys (bounded, or owed
   markers where the set is large): grouping already
   reconciles unstamped + affected shows only; dedupe
   and enrichment should take candidates instead of
   losing a completion stamp whole; EPG re-match only
   when channels changed.
4. **Policy and the payoff UI.** Manual delta refresh
   first. Proposed automatic policy, for Eric to veto:
   on by default, a launch check when the last
   successful load is over 24 hours old, background,
   standing down during playback like every bulk pass,
   never deleting on a collapse. Progress and result in
   the counts that already exist — "312 new, 40 changed,
   18 gone" — plus diagnostics: last delta duration,
   bytes, whether validators hit, against the last full
   load. Checkpoint/resume semantics carry over; an
   interrupted delta is safe to re-run by construction,
   same as the diff sessions today.

Risks to design against on the branch: volatile URL
parts (tokens in query strings would make every entry
"changed" — the hash input needs the same normalization
audit the stored URL got), hash collisions (above),
delete safety (slice 1, first), and SwiftData paged
updates on the A8, which is why the hash index is flat
and the chunk sizes stay the memory-scaled ones.

## CI reports itself *(Eric, Dec 11, 2026 08:49 EST: "maybe we can have CI put the files in an Issue where you can see them?")*

The first CI run failed in the Apple job and Atlas could not
see why: the connected GitHub app has code, PR, and issue
access, but no workflows or Actions permission — it can
neither edit `.github/workflows/` nor read runs and logs.
Eric's fix is the durable one: CI writes its own results
somewhere Atlas can already read.

`tools/ci-report.sh` (Atlas-editable, so reporting iterates
without Eric touching the workflow again) posts one comment
per run to one rolling **"CI status"** issue (label
`ci-status`, reopened if closed, body always showing the
latest run). Errors first: run URL, SHA, branch or PR, step
outcomes, compile/tool errors mined from the logs
(file:line error lines, linker, CocoaPods, signing), test
counts and failures from the xcresult summary, then
failed-step log tails, budgeted under GitHub's 65,536-char
comment cap with cuts stated plainly. Log text is scrubbed
(token shapes, credentialed URLs, key-shaped hex) even
though no secrets belong on a runner. Success reports too —
"green, N tests" is what makes a branch provably good;
cancelled runs stay silent; the static job reports only on
failure, since then the Apple job never starts. The script
never fails the job: the build is the gate, not the
messenger.

The workflow half is deliberately tiny and staged at
`docs/ci-workflow.yml` for Eric to copy over
`.github/workflows/ci.yml` once: `issues: write`, every
step teeing to `ci-logs/` with an id, a final report step
passing outcomes, and tvOS building even when iOS failed so
one paid run answers both questions. This gives Atlas CI
visibility on every future branch and PR, not just rebuild.
Limits, honest: a checkout or runner death before the script
exists reports nothing; full logs stay in the run artifact;
the issue will notify watchers per run.

## Three Apple TV bugs *(Eric, Dec 11, 2026 09:20 EST, on fix/profile-sync-first-launch after a merge-update from rebuild)*

1. **Freeze adding a source.** `M3UValidator.validate` was the one fetch
   that never learned Dec 10's jetsam lesson: whole playlist into Data,
   whole String beside it, `components(separatedBy:)` into every line,
   all on the main actor (neither file nor forms' `Task` opted out of
   the MainActor default), in front of the duty-cycled ingest. Now
   `@concurrent`, download-to-file (Cloudflare one-retry kept, head-only
   error reads), 256 KB chunks through `PlaylistValidationScanV2`, a pure
   byte state machine pinned at every chunk size. Forms hold the task:
   Cancel the check on TV, leaving either form cancels. Samples, config
   import, counts and ingest were already actors/runner - audited, not
   the freeze.
2. **Zombie presentation.** Both presenters awaited `PlaybackService`
   (new context, indexed fetches, Keychain - slow beside an ingest on
   the A8) before presenting anything; TV's generation dropped only a
   superseded play, the iPhone had none. `PlayRequestGateV2` is the
   shared token (supersede/cancel/walk-away retire it), each platform
   presents an opening shell in the tap's beat (row's own name, spinner,
   focusable Cancel, Menu escape on TV), and a resolution presents only
   if its token is current AND its shell still stands. TV shell and
   player share one cover identity. Tab change and profile switch cancel
   pending plays.
3. **EPG always Loading.** Proven from code, several doors to the same
   room: every guide flow required `lastFetchedAt`, so a channel load
   cut off mid-file (channels committed, no stamp) could never fetch a
   guide; the launch refresh read the row's `isEnabled` while Guides
   read profile switches; a cancelled or no-profile-wants-it ingest
   stamped nothing; and owed-and-not-failed meant Loading forever.
   `EpgFetchEligibilityV2`: stored channels suffice, a guide predating
   the channel stamp is owed again (throttle included), any-profile
   enablement at launch, and the runner's ended-without-data ledger
   stops Loading this session. TV source detail carries the EPG
   diagnostics line and the Refresh guide button it never had. Which
   door Eric's TV came through is device-only - the diagnostics line
   now names it.
