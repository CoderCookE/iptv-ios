# Getting this onto Eric's own devices

Written Dec 10, 2026, from an audit of `rebuild` at
`eac73d1a` (project file, both entitlements, the shared
`Info.plist`, `Podfile`, both asset catalogs as they exist
in the repo). Eric has a paid Apple Developer account and
wants this on his own devices only — his Apple TV first.
That is **internal** TestFlight, and internal is the easy
case: no beta review, no screenshots, no app description,
no age rating, no privacy questionnaire. Nothing in this
document changes the sample sources or the ATS decision;
the external/App Store list is quarantined at the bottom.

Nothing here was compiled on the machine that wrote it (no
Xcode there). The repo facts below were read from GitHub;
the Xcode and App Store Connect steps are the standard
path, and the first archive is the real check.

## The short version

Two ways onto the TV, and for one TV tonight the first is
faster:

| | Direct from Xcode | Internal TestFlight |
|---|---|---|
| Time to first build on the TV | Minutes, if signing behaves | An App Store Connect record, an archive, an upload, then Apple's processing (often 5–30 minutes, sometimes longer) |
| Setup | Pair the TV with Xcode once | Bundle ID decision, app record, internal group — once |
| Each new build | Mac and TV on the same Wi-Fi, hit Run | Archive + upload + processing, then update on the TV; no Mac needed at install time |
| Devices | One at a time, each paired/plugged in | iPhone, iPad and Apple TV from the same place |
| Expiry | The development provisioning profile (a year on a paid account) | **Each build expires after 90 days** — the app stops launching until a newer build is installed |
| Crash reports | Only if the device is connected and you go looking | Collected for you in App Store Connect / Xcode Organizer |
| Review | None | None for internal testers |

Recommendation: **pair the TV and run it directly first.**
It proves signing, provisioning, the icon and the app on
real hardware in one step — and it registers the Apple TV
with the team, which automatic signing may want anyway
before it will make a tvOS profile for an archive (see
Common errors). Set TestFlight up after that, for the
repeatable path and the other devices.

## Repo facts the steps rely on

Read from the repo Dec 10, 2026 — if one of these has
changed, trust the project, not this list.

- **Targets / schemes:** `iptv-ios` (iPhone + iPad,
  `TARGETED_DEVICE_FAMILY 1,2`) and `iptv-tv` (Apple TV,
  family 3). Deployment target **iOS/tvOS 26.0** on both,
  so the TV must actually be on tvOS 26 or later
  (Settings → General → About). If it cannot run tvOS 26,
  stop and talk about it: the code uses current APIs, so
  lowering the target is a project, not a setting.
- **Always open `iptv-ios.xcworkspace`** (CocoaPods:
  MobileVLCKit on iOS, TVVLCKit on tvOS, `~> 3.7`), never
  the `.xcodeproj`. `Pods/` and `Podfile.lock` are not in
  the repo; `pod install` rebuilds them.
- **Signing:** automatic on both targets, and
  `DEVELOPMENT_TEAM` is already set in the project file.
  The one thing to confirm in Xcode is that the team shown
  under Signing & Capabilities is the **paid** team, not a
  personal team — a personal team cannot do TestFlight,
  iCloud, or year-long profiles.
- **Bundle IDs unified Dec 19, 2026:** both targets are
  `codercooke.iptv-ios` (branch `fix/unify-bundle-id`). The
  two-IDs discussion in the next section is the history of
  that decision; where later sections still say
  `codercooke.iptv-tv`, read the unified ID.
- **Version:** `1.0`, build `1`
  (`CURRENT_PROJECT_VERSION = 1` on every target). The
  first upload of each app can be exactly that. The
  display-only build stamp in `RebuildInfo` is a different
  thing and App Store Connect never sees it.
- **Entitlements:** one shared iCloud key-value store,
  `$(TeamIdentifierPrefix)codercooke.iptv-ios`, named
  identically in `iptv-ios/iptv-ios.entitlements` and
  `iptv-tv/iptv-tv.entitlements`. No app group, no CloudKit
  container, no extensions at all — the Top Shelf is a
  static image, which is fine; a Top Shelf *extension* is
  a recorded later slice, not a TestFlight requirement.
- **Info.plist:** generated, plus the shared partial
  `Info.plist` at the root (ATS arbitrary loads, and as of
  Dec 10 the local-network usage string). No camera,
  location, contacts, photos, notifications or tracking
  API anywhere in either target, so no other usage strings
  are owed. No `UIBackgroundModes`: there is no
  `AVAudioSession` in the app yet, so background audio
  would be a claim the code does not keep. Playback
  stopping when the app leaves the foreground is the
  current, honest behaviour — not a TestFlight blocker.
- **Privacy manifest:** `iptv-ios/PrivacyInfo.xcprivacy`
  (Dec 10), one file covering both apps because the TV
  target includes the synchronised `iptv-ios/` group.
  UserDefaults `CA92.1` and file-metadata `C617.1`, the
  only two required-reason categories our code touches.
  **Verify in the first archive** that it actually landed
  inside the `.app` (right-click the archive in Organizer
  → Show in Finder → Show Package Contents →
  `Products/Applications/…`); a synchronised group should
  copy it as a resource, but nobody has built it yet.
- **Icons are NOT in the repo.** This is the biggest
  practical gotcha. The GitHub connector Atlas pushes
  through is text-only, so `tools/generate-app-assets.py`
  landed instead of the PNGs. As of Dec 10 the repo has
  `iptv-ios/Assets.xcassets/AppIcon.appiconset/Contents.json`
  referencing an `AppIcon1024.png` that is not there, no
  `iptv-tv/TVAssets.xcassets` at all, and no
  `ASSETCATALOG_COMPILER_APPICON_NAME` on the TV target.
  Eric's checkout has all of it (the delivered zip /
  generator run). **His checkout is ahead of the repo
  here, on purpose, and the fix is a commit from the Mac**
  — see below. A tvOS build with no layered brand assets
  will run in the simulator and fail App Store Connect
  validation, so do not archive from a fresh clone.
- **No shared schemes in the repo.** Xcode creates
  `iptv-ios` and `iptv-tv` locally; that is fine, and
  sharing them (Product → Scheme → Manage Schemes →
  Shared) is a nicety if the icons commit is happening
  anyway.

## Decide first: one bundle ID or two?

App Store Connect ties a record to one bundle ID, and that
choice cannot be undone or merged later. Today the TV is
`codercooke.iptv-tv` and the phone is
`codercooke.iptv-ios`, so as-is they are **two separate
app records**, two TestFlight setups, two internal groups.

- **Keep them separate** — zero changes, fastest tonight,
  and if only the TV goes on TestFlight for now it is one
  record either way. Cost: the split is permanent for
  those records. Unifying later means a new TV app
  identity: fresh TestFlight history, and the TV treats it
  as a different app, so its local store starts over (the
  iCloud settings sync would bring setup back; the catalog
  would re-ingest).
- **Unify on `codercooke.iptv-ios`** — Apple's normal
  multiplatform shape: one record with iOS and tvOS
  builds, one internal group, one place to look. The
  shared iCloud store was already designed around that
  identifier, no code names the TV bundle ID (the Keychain
  service is its own constant, and the one
  `Bundle.main.bundleIdentifier` read is a user-agent
  string), and the TV has no real device data to lose yet
  — now is the cheapest this change will ever be. Cost:
  one field changed in Xcode, a fresh simulator store, and
  automatic signing re-provisioning the TV target against
  the existing App ID.

Our pick: **unify, if both apps are going on TestFlight;
don't bother if this is TV-only for the foreseeable
future.** Either way it is Eric's call and it is **not**
made in the repo from Atlas's side: it is a
`project.pbxproj` edit in the same TV build-settings
blocks that carry his uncommitted icon lines, so pushing
it from here would collide with exactly the work only his
checkout has. If unifying: in Xcode, `iptv-tv` target →
General → Bundle Identifier → `codercooke.iptv-ios`, then
build once for the simulator or the TV and let automatic
signing settle, before creating the record. Do it before
investing real setup in the TV app, whichever install path
comes first — changing identity afterwards is what costs
the local store.

## Path 1: direct install to the Apple TV

1. TV and Mac on the **same Wi-Fi network** (the TV on
   Ethernet to the same router is fine). TV updated to
   tvOS 26 or later.
2. On the TV: **Settings → Remotes and Devices → Remote
   App and Devices**, and leave it on that screen.
3. On the Mac, in Xcode (workspace open): **Window →
   Devices and Simulators**. The Apple TV should appear
   under Discovered; click **Pair** and type the code the
   TV shows.
4. If the TV asks about **Developer Mode** — it appears
   under Settings → Privacy and Security once a TV has met
   Xcode — turn it on and let it restart, then re-select
   the TV in Xcode. (Same idea as the iPhone's Developer
   Mode; if nothing asks, nothing is owed.)
5. `iptv-tv` target → Signing & Capabilities: automatic
   signing, the paid team, no red errors. The iCloud
   key-value storage capability has to be real here, not
   just an entitlements file — see the capability warning
   in Path 2, step 2; it applies identically.
6. Scheme `iptv-tv`, destination **the Apple TV by name**,
   Run. First run registers the device with the team and
   mints the profile, so it is the slow one; accept any
   keychain/signing prompts on the Mac.
7. The app installs on the TV home screen and launches
   under the debugger. Afterwards it launches on its own,
   Mac or no Mac, until the profile expires (a year) or a
   newer build replaces it.

What direct install does not prove: App Store Connect
validation (icons, privacy manifest scan, build numbers).
It proves the thing Eric actually asked for — the app, on
his TV, with his sources.

## Path 2: internal TestFlight

### 0. Commit the icons from the Mac first

In `~/p/iptv/iptv-ios`, `git status` should show the
generated PNGs, `iptv-tv/TVAssets.xcassets/…`, and the
`project.pbxproj` icon lines. Commit those (and only
those, plus shared schemes if wanted) and push to
`rebuild` before archiving — not because the archive needs
the commit, but because until then the repo cannot build
what the Mac builds, and every future pull is a small
hazard. **The usual "checkout the project file, pull, pod
install" recovery is NOT safe while those icon changes are
uncommitted** — it would throw away the TV app-icon
setting. The Dec 10 TestFlight commits deliberately touch
no project file, so they pull cleanly over the top; that
stops being guaranteed the longer the icons stay local.

Icon inventory the generator makes, for checking the
commit is complete: iOS `AppIcon1024.png` (1024×1024,
opaque — no alpha, which App Store Connect insists on);
tvOS `App Icon & Top Shelf Image.brandassets` with the
layered home icon (400×240 @1x, 800×480 @2x;
Back/Middle/Front), the layered store icon (1280×768),
Top Shelf (1920×720, 3840×1440) and Top Shelf wide
(2320×720, 4640×1440); and
`ASSETCATALOG_COMPILER_APPICON_NAME = "App Icon & Top
Shelf Image"` on both TV configurations. tvOS validation
wants the brand-assets structure — tv slots in an
iOS-style appiconset are not enough — which is what the
generator builds.

### 1. Confirm the team, skip the signup

Paid membership exists, so there is no enrolment step.
Xcode → Settings → Accounts: Eric's Apple ID signed in,
and the paid team listed. Both targets' Signing &
Capabilities showing that team. That is all.

### 2. Make the iCloud capability real on both App IDs

The entitlements files name the shared key-value store,
but a plist is a request, not a grant: the App ID(s) need
the iCloud capability and the provisioning profiles need
regenerating. With automatic signing Xcode usually does
this when the capability is added in its UI:

- Each target → Signing & Capabilities → **+ Capability →
  iCloud**, tick **Key-value storage** only (no CloudKit,
  no containers — the app has neither).
- **Then re-read both entitlements files.** Xcode's
  capability UI likes to write
  `$(TeamIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)`.
  For the phone that happens to be the same store; for a
  TV target still called `codercooke.iptv-tv` it silently
  moves the TV to a **different, empty store** and sync
  "just doesn't work". Both files must end up naming
  `$(TeamIdentifierPrefix)codercooke.iptv-ios` — if Xcode
  rewrote one, put it back by hand and rebuild. (If the
  bundle IDs were unified, this trap mostly disarms
  itself, which is a small extra argument for unifying.)
- Build each target once and confirm Signing &
  Capabilities is error-free. If automatic signing
  complains the profile does not include the capability,
  the Developer portal (Certificates, Identifiers &
  Profiles → Identifiers → the App ID → iCloud → key-value
  storage) is the manual version of the same switch; then
  let Xcode regenerate profiles (Settings → Accounts →
  Download Manual Profiles, or just build again).

Note the order of proof: capability present in Xcode, a
clean build, and then settings actually arriving on the
second device. Only the last one proves sync.

### 3. Create the App Store Connect record(s)

appstoreconnect.apple.com → Apps → **+ → New App**:

- **Platforms:** tvOS (and iOS too, in the same record,
  only if the bundle IDs were unified; separate IDs mean
  a second record when the phone's turn comes).
- **Name:** must be unique across the whole App Store, so
  a bare "iptv" or "iptv-tv" will very likely be refused.
  This is the store/TestFlight display name, not the name
  under the icon (that is still the target name — there is
  no `CFBundleDisplayName` in the project, worth setting
  someday, not a blocker). Pick something unmistakably
  Eric's; it can be changed later while the app has never
  been released.
- **Primary language:** English. **Bundle ID:** pick
  `codercooke.iptv-tv` (or the unified
  `codercooke.iptv-ios`) from the dropdown. If it is not in
  the dropdown, the App ID does not exist yet: build the
  target once with automatic signing, or register it in
  the Developer portal under Identifiers — with the iCloud
  key-value capability ticked — and come back.
- **SKU:** any private string Eric will recognise, e.g.
  the bundle ID. **User access:** full access is fine.
- That is the whole record. Everything else App Store
  Connect shows (screenshots, description, pricing, age
  rating, privacy labels) is for release, not internal
  testing. Ignore it.

### 4. Archive and upload

Per app, from the workspace:

1. Scheme `iptv-tv`, destination **Any tvOS Device
   (arm64)** — not a simulator, and not the named TV
   (Archive is greyed out or wrong for those). For the
   phone: scheme `iptv-ios`, **Any iOS Device (arm64)**.
2. **Product → Archive.** This is a Release build, so it
   is also the first time Release-only problems (optimiser,
   `VALIDATE_PRODUCT`, the Pods embed/strip scripts) get a
   chance to speak. A Debug run on the TV does not cover
   it.
3. Organizer opens on the archive. **Validate App** first
   if offered — it catches icon and plist problems in a
   minute instead of by email — then **Distribute App →
   TestFlight & App Store** (wording varies by Xcode
   version; the App Store Connect upload is the one
   wanted, not Ad Hoc or Development) → **Upload**.
4. Leave **upload symbols** on, and leave **Manage Version
   and Build Number** on (next section). Automatic signing
   for distribution; Xcode mints the distribution
   certificate/profile if the team has none yet, which on
   a paid account it may do without asking.
5. Warnings about **missing dSYMs for VLCKit** are
   expected — the pod is a prebuilt framework and may not
   ship symbols for every slice. That costs readable crash
   frames inside VLC, nothing else; it is a warning, not a
   rejection. Our own code's dSYM is what matters and
   Release is already `dwarf-with-dsym`.

### 5. Build numbers, every upload

App Store Connect refuses a build number it has already
seen for that app, platform and version. The project sits
at `1.0 (1)`, so the first upload is fine and the second
one at `(1)` is not.

Convention, chosen to keep the repo out of it: **leave
"Manage Version and Build Number" checked in the
distribution sheet** and let Xcode bump the uploaded build
number past whatever App Store Connect already has. The
project file stays at 1, no commit noise, no collision
with Eric's local project changes, and no script phase
stamping the clock into the build (the same unbuilt-script
risk `RebuildInfo` already records for the build stamp).

Know the trade: the number on the device is then Xcode's,
not the repo's, so "which build is this?" is answered by
the `RebuildInfo` stamp on the profile gate and About
screens — which is exactly what it exists for. If an
upload is still refused as a duplicate (the checkbox was
off, or Xcode and Connect disagree), bump **Build** in the
target's General tab by hand, re-archive, and either
commit that project change or expect it in every future
`git status`. Marketing version stays `1.0` until there is
a reason; TestFlight does not care.

### 6. Export compliance — the one question Apple will ask

`ITSAppUsesNonExemptEncryption` is deliberately **not**
set in the Info.plist, so the first build will sit in
TestFlight as **Missing Compliance** until Eric answers.
That is by design, not an oversight: our own cryptography
is HTTPS through URLSession plus SHA-256 hashing (the kids
PIN, ingest checkpoints) — the exempt end of Apple's
scale — but **VLCKit bundles its own TLS/crypto stack**
for the streams it plays, and asserting a constant in the
repo would be Atlas signing a declaration about a
third-party binary nobody here has audited.

In App Store Connect → the app → TestFlight → the build →
**Provide Export Compliance Information**: the app does
use encryption (do not answer "no" — HTTPS alone makes
that wrong); the honest follow-up answers are that it is
limited to standard/exempt uses — connecting to servers
the user specifies over TLS, and hashing — with no
proprietary cryptography, no VPN, no encrypted
communication between users, nothing sold. Eric should
read Apple's actual wording on the day and answer for
himself; if the answers land where expected, no
documentation upload is asked for. Once he is satisfied
the answer is stable, `ITSAppUsesNonExemptEncryption`
can go in the plist in a later commit and the question
stops recurring — his word, not a default.

### 7. Internal group, and the TV

1. App Store Connect → the app → **TestFlight → Internal
   Testing → +** : a group (any name), add Eric. Internal
   testers must be users on the App Store Connect team;
   as account holder he already is one, so there is no
   invitation dance for himself. Turn on automatic
   distribution for the group if offered, so new builds
   arrive without a manual add each time.
2. Wait for processing to finish and compliance to be
   answered; the build then shows as ready to test. No
   beta review exists on this path — internal builds are
   available as soon as Apple finishes processing them.
3. On the Apple TV: install **TestFlight** from the TV App
   Store, signed in with the same Apple ID as the
   developer account. The app appears there; install it.
   iPhone and iPad are the same with their TestFlight app.
4. Remember the **90-day expiry** per build. For an app
   in active development that is nothing; for a TV that
   sits working for a season it is the difference between
   TestFlight and the direct install, whose profile lasts
   a year.

First-launch checks worth doing on the TV, since none of
this has run on hardware: the layered icon and Top Shelf
on the home screen (that is also what finally retires "TV
icon pending" in `RebuildInfo`), iCloud setup arriving
from the phone, a LAN address prompting the new
local-network permission rather than failing silently,
VLC playing a `.ts` channel, and the build stamp on the
About screen matching the commit that was archived.

## Common errors, in the order they are likely

- **"Your team has no devices from which to generate a
  provisioning profile"** (tvOS archive). Automatic
  signing can want a registered Apple TV before it makes
  tvOS profiles, even for a store build. Fix: Path 1 —
  pair the TV and run once. This is half the reason direct
  install goes first.
- **Provisioning profile doesn't include the iCloud /
  ubiquity-kvstore entitlement.** The capability is in the
  entitlements file but not on the App ID, or the profile
  predates it. Fix: Path 2 step 2, then rebuild; if Xcode
  clings to a stale profile, delete the cached profiles
  (`~/Library/MobileDevice/Provisioning Profiles`) and let
  automatic signing remake them.
- **Sync silently empty on the TV.** Xcode rewrote the TV
  entitlements to the TV's own bundle ID. Fix: both files
  name `$(TeamIdentifierPrefix)codercooke.iptv-ios`
  (step 2). Check this before debugging any sync code.
- **Missing app icon / `CFBundleIcons` / brand assets at
  validation (the 90513 family).** Archived from a checkout
  without the generated assets, or the TV target's
  app-icon name is missing. Fix: step 0; re-run
  `python3 tools/generate-app-assets.py` if in doubt — it
  is idempotent and names the brand assets itself.
- **1024 icon has an alpha channel.** The generator's iOS
  master is opaque; if this fires, something replaced it.
  Regenerate rather than flatten by hand.
- **Duplicate build number / "bundle version must be
  higher".** Step 5: Manage Version and Build Number on,
  or bump Build and re-archive.
- **Missing Compliance.** Step 6. The build is fine; it is
  waiting on a person.
- **ITMS-91053, missing required-reason API declaration**
  (arrives by email after upload, build marked invalid).
  Our two categories are declared, so read which category
  and which binary it names: if it is inside
  MobileVLCKit/TVVLCKit, the pod shipped no manifest of
  its own, and the practical fixes are a pod update if one
  exists or declaring the named category with the reason
  that matches what VLC does with it. Send Atlas the mail
  text; do not guess categories in advance.
- **Missing dSYM warnings for VLCKit.** Expected, harmless
  (step 4). Not the same as an error.
- **Archive greyed out.** Destination is a simulator.
  Any tvOS/iOS Device.
- **Pods sandbox not in sync / no such module
  MobileVLCKit.** The `.xcodeproj` was opened, or `Pods/`
  is stale: close Xcode, `pod install`, open the
  **workspace**.
- **App name already in use** at record creation. Expected
  for anything generic; pick a more personal name. It does
  not have to match the icon name.
- **Bundle ID missing from the dropdown.** App ID not
  registered yet — build once with automatic signing, or
  register it in the Developer portal with iCloud
  key-value storage.
- **TV not discovered for pairing.** Different networks
  (guest Wi-Fi, a VPN on the Mac, the TV on another SSID),
  or the TV left the Remote App and Devices screen. Same
  network, screen open, then look again.
- **Build stuck processing for hours.** Occasionally just
  Apple. If it passes a day, uploading a new build number
  is faster than waiting on support.

## What only Eric can do

Everything with his Apple ID or his hardware in it: pair
the TV and enable Developer Mode; confirm the paid team in
Xcode; the bundle-ID decision and, if unifying, the one
field in Xcode; add the iCloud capability and check the
entitlements afterwards; commit and push the generated
icons from the Mac (the connector here cannot carry PNGs);
create the App Store Connect record(s) and pick the name;
archive, validate and upload; answer export compliance;
make the internal group; install TestFlight on the TV.
Atlas can prepare code, config and documents, and read any
error mail or validation output Eric pastes back — it has
no Xcode, no signing identity, and no business holding
either.

## Not now: external TestFlight and the App Store

Recorded so the internal path is not mistaken for
readiness, and deliberately not acted on. Internal testing
on Eric's own devices has no beta review, and the sample
sources (including the opt-in Adult sample) and ATS
arbitrary loads stay exactly as Eric decided on Dec 10 —
personal use and testing.

**External** TestFlight (anyone beyond the team, even one
friend by email) adds Beta App Review, and the App Store
adds the full thing. Before either, at minimum: the sample
sources come out entirely, Adult first (Eric's own stated
condition), returning the app to the generic-player shape
Guideline 5.2.3 expects — a player the user adds their own
sources to, with nothing bundled or pointed at; ATS
arbitrary loads needs its justification written and may
need narrowing; TMDB use needs the attribution TMDB's
terms ask for (today the app credits the key signup, not
the data); a real display name, screenshots, description,
age rating, privacy labels and a support/privacy URL; the
export-compliance answer settled properly, VLCKit's crypto
included; and a hard look at how a reviewer with no
sources of their own is meant to see the app work, which
is the usual graveyard for players like this. That is a
separate decision for a separate day.
