// WhatsNewV2.swift
//
// Settings → About → What changed (Eric, Dec 10, 2026:
// "in the about Under the Version can we also add a
// 'What changed'"). Plain language, newest first, in
// Eric's terms — what he will see, not how it was built.
//
// CONVENTION (docs/REBUILD.md): every run that ships a
// user-visible change adds its lines here, in the same
// run, dated; a run of pure plumbing adds nothing. The
// build stamp in RebuildInfo says which build is on the
// device; this says what is in it. No commit-speak, no
// SHAs, no internal talk — if a line would not mean
// anything on the couch, it does not go in.

import Foundation
import SwiftUI

nonisolated struct WhatsNewEntryV2: Equatable, Sendable, Identifiable {
    var date: String
    var lines: [String]
    var id: String { date }
}

nonisolated enum WhatsNewV2 {
    nonisolated static let entries: [WhatsNewEntryV2] = [
        WhatsNewEntryV2(date: "December 11, 2026 — morning", lines: [
            "A fresh install knows who you are now. Sync used to start only after you picked a profile on the iPhone, so the first launch could only offer Default while your playlists and profiles synced in behind it. The profile screen checks iCloud first, waits a few seconds for your profiles on a brand-new device, and if they take longer it says so and they appear right there when they arrive - no entering Default to make them show up. The untouched Default a fresh install starts with quietly retires once your real profiles are here; one you actually used is kept whole. Settings, iCloud sync shows exactly what the profile screen saw, so a slow first sync is provable instead of a mystery.",
        ]),
        WhatsNewEntryV2(date: "December 11, 2026 — past midnight", lines: [
            "Episodes have their details now: the still, the real episode title instead of panel decoration, when it aired, how long it runs, its rating, and what happens in it - on the phone and the Apple TV, with the whole overview on the episode's own screen. One TMDB call for the season you are looking at, cached for a month, and only for seasons you actually open; episodes play instantly either way and the details fill in behind. A season TMDB does not have, a show it matched to a film, or no TMDB key leaves the panel title exactly as it was - wrong-episode details are worse than none. Kids see details only for episodes already approved for them.",
            "Grouping learned the other ways panels number episodes - Season 1 Episode 4, 1x04, and Episode 5 after a dash - carefully enough that 1920x1080, 16x9, 24/7 rows and Star Wars Episode 4 can never be mistaken for one. New loads use the new rules already. For the catalog already here there is a button, because a pass over a million titles should start when you say so: Settings, Data, Series grouping, Regroup ungrouped titles. It re-reads only the titles with no show yet, runs at half speed in the background and stands down while something plays, shows how many grouped into new shows and how many joined shows you had, and can be cancelled and picked up where it stopped. Shows you already have, favorites, resume places and kids approvals are not touched.",
            "One card per title on the phone, and shows are shows in it. A TV card from anywhere - Trending, the grid, search - opens its seasons and episodes, with Play or Resume right on each episode and its sources one tap away. The separate library card is gone: Play from, where to watch, and You may also like are all on the one screen. You may also like was never on the TMDB card at all, and on the library card it waited behind a walk over your whole catalog, so it effectively never arrived - now it is TMDB's picks with in-your-library said on each card, and tapping one opens that title. A title you do not have says so plainly and still shows where it streams and what is like it; a title with no TMDB match is complete without it. Specials are called Specials, and a show opens at the season you left off in.",
            "On the Apple TV, background work now stands down while something is playing. Guide loads, grouping, duplicate cleanup, artwork and TMDB rails used to compete with the stream for the same two cores and the same connection - nothing checked whether you were watching. Automatic work waits and picks back up by itself when playback ends; a load you press yourself still runs, just breathing between pieces so the picture keeps priority. The phone, with cores to spare, is unchanged.",
            "Why ABC kept freezing, at least in part: the buffer ring and the player could download two big segments at the same time, splitting your VPN pipe and using a second connection on the panel exactly when the picture was starving. The segment you are watching now always wins and the background download is dropped. Live also starts deliberately behind the edge - about 25 seconds on a channel like ABC - so there is real runway to buffer into, a reconnect keeps the segments it already had instead of starting from zero, and a freeze with data still arriving waits once for the slow segment instead of downloading it again. Every playback record now carries the numbers - how long segments take to arrive against how long they play, measured speed against the stream's own, what the ring held - and says Debug or Release, so we stop guessing. If segments arrive slower than they play, the record says that plainly: no buffer can fix that pipe, only a lower quality or another source.",
            "Fixed the build errors in the new track picker: the live player's track methods had landed in the film player, and the TV track panel was referenced but never actually defined - it is a real solid panel now, in the VLC film player where it belonged instead of the native one.",
            "Your skip idea is in: if the proxy proves a live segment dead after a retry and already holds the next one, it omits the dead segment with a proper discontinuity marker, so you jump one segment instead of stalling. Sequence numbers stay consistent as the window slides, caps stop it becoming a slideshow, and films never skip content.",
            "The proxy is the buffer now: it downloads ahead serially toward your buffer target (never a second stream beside the player), a panel hiccup on a playlist poll serves the last good playlist instead of an error, and a corrupt prefetched segment is rejected before the player sees it. The record names every hiccup absorbed.",
            "Channels now give this device a quality it can actually decode - an older Apple TV gets up to 1080p and H.264 first instead of the biggest stream offered, with a Stream quality choice in Settings, Playback. If a stream comes back with no audio, a stall now triggers a reconnect instead of trusting the broken item, and swipe up on the TV (Restart on iPhone) restarts the stream in one press.",
            "A stream that freezes mid-play now heals itself: if the picture is frozen 12 seconds live or 15 for a film, the app reconnects to the same source with a fresh session - films at the exact place you were, minus three seconds - and if it freezes again it moves to the next source and then the other player, all without leaving the player. Every step is in the playback record.",
            "Audio and subtitle tracks in the VLC player: a Tracks button on iPhone, swipe down on the Apple TV, with playback running behind the panel and Menu closing just the panel. Names are exactly what the stream calls them, subtitles include Off, the current choice is checked, and a film remembers your tracks by name for next time. A stream with nothing to choose says so.",
            "Buffering is 25 to 45 seconds now: live starts at 25 and steps 31, 38, 45 for hosts that freeze; films 35, 40, 45. What auto already learned carries over at the same step, so a host that earned the old ceiling keeps the new one. A short live window still caps what is possible, and the record now says the target and what the window allows. VLC caches up to 15 seconds live on purpose, so channel changes stay quick.",
            "Fixed a build error in the new TV Settings: one section header used a form SwiftUI does not accept with a footer. Swept every settings file for the same shape - it was the only one.",
            "A channel that died the instant it opened, with the proxy log showing nothing, was likely being handed a proxy address nothing was listening on anymore: the local proxy proved itself once at first start and then trusted that port forever, even after iOS tore the listener down in the background. Every play now health-checks the proxy first and restarts it if it died, the failure record counts exactly how many connections the proxy accepted and how many requests it parsed, and a retry or a hand-off to the other player now says so in the record instead of the log only ever showing the last attempt.",
            "Apple TV Settings is organized by job now: Sources, Profiles, Guide & On Demand, Playback, Data, Diagnostics, About - each row showing its current value. Add profile is its own screen instead of a form smashed among PINs, this profile and Kids & parent PIN each have their own, delete sits apart at the bottom, the Guide and On Demand filters left the Profile scroll, Recently Watched and Continue Watching moved to Data, diagnostics got their own screen, and Add sources is at the top of Sources instead of under every row. Nothing a setting does changed, and every PIN gate is exactly where it was.",
            "Hold a channel to add it to a kids profile, everywhere a channel row lives: the TV Guide and search, the iPhone Guide and search. Each of your kids is named, a channel a kid already has offers to remove it instead, and Approve for all your kids only adds where it is missing. Adult channels can never be added - even one that also sits in a clean category - and nothing appears inside a kids profile. It was only ever in the TV Guide row before, and unguarded there; now it is one menu with one rule.",
            "The TV Categories menu is a proper menu now: a solid panel in the middle of the screen with the Guide dimmed behind it, instead of a see-through wash covering everything. Play from got the same panel. Nothing about how either works changed - same focus, same hold Select for hide, share and clear, Menu still goes back without changing anything.",
            "Hold any Guide category now - hold Select on the TV, long-press on iPhone - to hide it or share it to a kids profile. Hiding writes the same per-profile list Settings already has, so Settings, the playlist, Categories switches it back on; favorite channels in a hidden category still show. Sharing shows the exact number of new channels first, approves them one by one, never includes channels that arrive later, and adult categories can never be shared. And a change made in Settings - clearing Recently Watched above all - reaches the Guide at once now, instead of the Guide remembering what it last saw.",
            "Favorites belong to the profile now. Your existing stars were copied to every standard profile and none to the kids, whose approved lists stay their own thing. From here each person stars, un-stars and syncs their own list, loads and guide data put the person watching first without dropping anyone else's, and deleting a profile takes its favorites with it.",
            "The Guide lands on Favorites when you have any, on launch and when you switch profiles, with those channels and their guide data loaded during the profile window so nothing flashes first. Pick another category and it stays picked for the session. The star on an iPhone guide row is a real, full-height button now, and search rows have one too.",
            "Press Menu to stop and go back stops living at the bottom of the TV picture: it shows when a stream starts and when you press something, then fades. The VLC film controls do the same, and a channel that fails in one player now tries the other instead of dead-ending, with diagnostics that say exactly what the player was handed and whether it ever asked for the stream.",
            "Imported videos resume on the TV now, in the same place the phone left them, and a stalled or failed stream says so with a retry instead of a black screen. Kids category snapshots cover movies and episodes too: counts first, individual approvals, new arrivals never included.",
            "Recently Viewed loads under any filters, hold a row to remove it, and the TV categories are a real screen now - hold Select on Recently Viewed there to clear the list (the old menu could never take the hold); on iPhone, long-press Recently Viewed in the categories panel, and leaving a failed VLC video can no longer trap the remote or the app.",
            "A channel or film with any source the native player can handle now opens there first, with hardware decoding, instead of VLC getting it because of whichever source ranked first. Settings, Playback also has a VLC decoding switch - Auto, Hardware, Software - so a jumpy stream can be tried both ways on the spot. One honest limit: this Apple TV's chip has no HEVC hardware decoder, so HEVC will be jumpy in VLC under every setting; the playback record now names the codec and the exact decoding options so we can tell.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — the feature list, worked through", lines: [
            "Loads start with the person watching: your sources and favorites first, everyone else's behind them, for playlist loads, refreshes, interrupted loads picking back up, and the guide alike. Nothing is skipped, it just goes in your order. Recently Viewed is part of the profile loading screen now too, so its channels and guide data are ready when you land.",
            "Deleting a profile asks for the right PIN now: a locked profile asks its own PIN (the parent PIN works too), and a kids profile asks the parent PIN - never the kid's. With no parent PIN set, a kids profile cannot be deleted at all. Two PINs stay two PINs.",
            "On Demand rails belong to the profile now: Featured, Trending, curated lists, genre and decade rails, and which individual rails you hid. Turning Trending off no longer turns it off for everyone, and your choices follow you between iPhone and TV. New kids profiles start with the TMDB rails off, since those can name titles nobody approved.",
            "One parent PIN everywhere: it syncs between iPhone and TV as a salted hash, never the PIN itself. The first device to sync wins if they ever differed, and changing it anywhere changes it everywhere. Profile PINs are still their own thing.",
            "Recently Viewed and imported videos sync now. Watch a channel on the TV and it leads Recently Viewed on the phone, per profile; clear the list anywhere and it clears everywhere. YouTube and Vimeo imports you add on one device show up on the other.",
            "The Apple TV has real diagnostics now. A stream error has Details with the full record - every source and player tried, the proxy log, and what the segment itself is - scrollable with the remote. And the last attempt travels through iCloud to your iPhone under Settings, Data, From Apple TV, ready to copy. Slow TV starts also get honest time before the watchdog gives up, prefetch grabs the segment you need next instead of the newest one, and the buffer never asks for more future than a channel publishes.",
            "You can pick the source yourself. Play still starts with the one that last worked on that device, but long-press a channel for Play from, and a stream error has Try another source with what was already tried. A pick that plays is remembered on that device - the TV and the phone can want different sources, so they each remember their own.",
            "Short freezes count now. A channel that plays, freezes a second, and plays again used to slip under the stall threshold forever; three of those inside two minutes grow the buffer, and raises come every 30 seconds instead of 90. The diagnostics record every stall and the new target, so you can see whether it is adapting.",
            "Kids categories are a snapshot: approve everything in a category right now, with the count shown first, as individual channels you can remove one by one. Channels that arrive later are not included. A category too big for the sync store is refused plainly instead of half-written.",
            "Playlist passwords and the TMDB key live in iCloud Keychain now, so a reinstall or a second device with the same app stops asking. iPhone and TV still have different bundle IDs, so they do not share yet - that arrives with the one-bundle-ID change.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — the loading window, used", lines: [
            "Films in the VLC player have real controls now: scrub, back and forward 10 seconds, play and pause, and the time, right on the picture. A channel that never starts no longer hangs forever either - it times out, says exactly where it got stuck, and tries the next source or the other player. Diagnostics copy buttons are at the top everywhere, the guide file streams from disk like the playlist does, and TMDB rails stay put when you swap around On Demand instead of reloading.",
            "Picking a profile actually uses the loading time now. On the Apple TV it was landing almost immediately and the Guide then owed everything; now the screen loads your favorites, categories, real guide rows and their guide data first, then On Demand and artwork with whatever time is left, naming each step as it goes. Ten seconds, a little longer only if the essentials are still loading, Start now whenever you want, and no waiting at all when it finishes early. Settings, Data shows exactly how long each step took.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — late, TV stability", lines: [
            "The paused-background-work screen on the Apple TV is a proper screen now, built for the remote: focus starts on Resume, Not now - just watch is one press away, and Menu never throws you out of the app. The old banner sat where the remote could barely reach it.",
            "Resume can no longer walk you back into the same crash. The app remembers which background job was running when it stopped; if the same job stops twice on the same build it stays on hold while everything else resumes, and Settings, Data names it and offers a deliberate retry. A new build always gets a clean chance.",
            "Duplicate cleanup and TMDB enrichment no longer hold your whole catalog in memory. Cleanup finds the duplicates first and only holds those; enrichment works a page at a time. On the Apple TV that is the difference between hundreds of megabytes and tens. Settings, Data shows what is running, what is on hold, and how much the last cleanup actually held.",
            "And then the load itself ran the TV out of memory, so it stopped being next: a playlist now downloads straight to a file and is read in small pieces from disk, never held whole, and the million title keys it tracks are compact hashes. A load that was interrupted picks up from the same checkpoint, in the new bounded way. The guide (EPG) file is the next one to get this treatment.",
            "The starting-film spinner no longer sits over a playing movie, and playback diagnostics no longer hide log lines that lack a session tag - which is part of why a channel that never started showed an empty log. A proper start watchdog that names where a channel got stuck is next in the playback queue.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — launch fix", lines: [
            "The bouncing icon is fixed at the root. The app used to update its whole library before showing anything, so the first launch after a big update could be killed by the system for taking too long - every time, since the update was still owed. Now the app opens instantly to a loading screen, updates the library behind it with a plain explanation and a timer if it takes a while, and can never be killed for it.",
            "If the library ever fails to open, you get a recovery screen instead of a crash: try again, the exact error, and an option to move the library aside as a backup and start fresh. Nothing is ever deleted for you.",
            "If a launch ever dies early or in the middle of background work, the next one says so and keeps background work paused - browsing and playing work normally, and one Resume button starts everything again. No more crash loops.",
            "Background cleanup no longer starts the moment the app opens, uses far less memory while it runs, and on the Apple TV works in smaller pieces with rests between them, so the guide keeps the library.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — performance fix", lines: [
            "The grouping slowdown and crashes are fixed at the root: grouping now waits for the guide and catalog to load first, works in small pages resting between each one so the screen always wins, uses a fraction of the memory, and pauses itself if the app ever stops twice while it runs. Your TV log showed the app at 1.4 GB of its 2 GB - that is what this build is built to never do again.",
            "Series grouping has a switch: Settings, Data. Off shows episodes again and keeps everything already grouped. The same screen shows grouping progress, how fast it is going on this device, and how much memory the app is using right now.",
            "Only one background job touches the library at a time now - grouping, duplicate cleanup and artwork enrichment used to be able to run all at once. Posters are stored at screen size instead of full size, which is a lot of memory back on the TV.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — late night", lines: [
            "Kids approval is findable now. An empty kids profile says whose list is empty and offers Parent: approve content right there - enter the parent PIN, then search channels, movies and TV episodes and select what that kid can see, without leaving their profile. It locks again when you close it.",
            "Each kid has their own list and one parent, picked first when you add them. The parent approves day to day - buttons named for each kid under Play and in the Guide, Approve for all your kids when there are several, and a full Approved content screen in Settings to add or remove anything. Another adult can always use the parent-control PIN.",
            "A PIN on the parent's own profile is suggested when you add a kid, never required. Kids added before parents existed were assigned to your oldest profile, and their Approved content screen says so and lets you change it. A parent profile cannot be deleted while kids still point at it.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — night", lines: [
            "TV Shows are shows now: one card per series with its seasons and episodes inside, quality versions together, your place kept per episode, and Continue Watching offers the next episode. The first launch groups your catalog in the background and says how far it has got - TV stays as episodes until it finishes, then flips all at once.",
            "History belongs to the profile: Continue Watching, resume places and recently watched are separate for everyone. Your existing history went to your main profile, never to a kids one.",
            "Kids profiles exist on the Apple TV now - they genuinely did not before. Add profile is on Who is watching on both, Standard or Kids, and you can approve titles and channels from the TV itself.",
            "Any profile can have its own 4-digit PIN, locked on every device. The parent PIN is separate and can always unlock it.",
            "TMDB rails are on the Apple TV now: Featured, Trending and the curated lists at the top of On Demand. Titles in your library open straight to Play; the rest say where they stream.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026 — evening", lines: [
            "The Apple TV asks who is watching now: big profile cards at launch, kids named, a parent PIN pad for leaving a kids profile, and the loading moment after you pick is spent on your favorites and their guide first.",
            "VPN detection works on the Apple TV now - it was an empty stub. Settings, Playback, VPN shows the tunnel it sees, Check again, and VPN-only sources unlock when your TV VPN app is connected.",
            "More buffering everywhere: live holds about 20 seconds ahead, films 30, the other player caches more too, and the next live segment is fetched before the player asks. Live runs a little further behind the edge in exchange for riding out stalls.",
            "A live channel that starts then dies on the TV no longer dead-ends: the stream stays pinned to the server it started on instead of being re-assigned every refresh, one fresh retry happens by itself, and then the other player takes over. The error screen keeps its log behind Details.",
            "Apple TV samples work like the iPhone now: a fresh TV starts with Free-TV and the Internet Archive films already in Sources, the empty Guide and On Demand screens offer the same Load sample sources button, and the full 51-source sample list is in Settings → Sources → Sample sources on both.",
            "Search has a Programming section now: programs from the guide matching by title or description, on now first, with the channel and times. Channels are just channels - a program match no longer shows up as an unexplained channel.",
            "The guide no longer syncs categories no profile shows - faster guide loads and a smaller store, and the line above the guide says how many were skipped. Show a category again and its guide loads right away, favorites and your profile first.",
            "Kids profiles are approved-only now: approve movies and channels from their cards in your own profile, and a kids profile sees nothing else - not in search, not in history. A parent PIN can lock the way out.",
            "Your profile shows in the corner now, with Switch profile to log out back to Who is watching. New kids profiles: adult categories are locked off everywhere - guide, On Demand and search.",
            "The first loading screen is one calm status area now, no overlapping or repeated text, and the version line has its own space at the bottom. Profile pictures are big and centered on the Who is watching screen.",
            "Hide titles with no playable source works on the TMDB rails now: Featured, Trending and the curated lists show only what is in your library, say how many they hid, and say so when a list has nothing of yours. Turn it off and everything shows, marked in or not in your library.",
            "Play right from a TMDB title: in-library titles get Play and Resume on the card itself, Continue Watching resumes on tap, and long-pressing a poster offers Play.",
            "The guide matches more channels: ones whose guide id is spelled differently, and ones with no id at all when the name matches exactly one guide channel. The line above the guide now says why the count is what it is.",
            "The red now line in the guide is at the current time now. It was being drawn half a screen too far right, and dragging the guide sideways went the wrong way; both fixed.",
            "TMDB rails are at the top of On Demand: Featured, Trending, Popular and the rest. They were never being fetched before.",
            "On Demand keeps your place while new titles load in the background, instead of jumping to All titles.",
            "The guide (EPG) actually fetches now: an Xtream playlist's guide address is worked out from its playlist address, guides refresh on launch when stale, rows say Loading… while guide data is on its way, and a line above the guide says how many channels matched.",
            "Delete watch history: Continue Watching has a list in Settings → Profile → Recently Watched, one title at a time or all of them, on iPhone and TV.",
            "Settings categories open instantly after the first count, instead of re-counting a million titles every time.",
            "A category missing from the guide now says why — country filter, Only guide data, adult off — with the fix right there. The sample playlists' adult category is XXX Adult now, same as Riverman.",
            "The version in About carries a timestamp, so you can tell exactly which build you are on. This list is new too.",
            "Series grouping has started: episodes are recognized as shows. The grouped TV cards are the next milestone, not in this build yet.",
        ]),
        WhatsNewEntryV2(date: "December 10, 2026", lines: [
            "Apple TV app: guide with a time grid, On Demand, search, Settings and profiles, built for the remote.",
            "Riverman-scale playlists load: 1.2 million entries, with the line-ending bug that ate whole playlists fixed.",
            "Interrupted loads pick up where they stopped instead of starting over, and your favorites load first — channels and guide.",
            "One search across Live, Movies and TV Shows, from wherever you are; cancelling lands exactly where you were.",
            "Favorites is a category in the guide. Categories can be shown and hidden per playlist, per profile, adult categories included with their own switch.",
            "Settings redesigned around Sources, Profile, Playback, Data and About. Sources, profiles, favorites and resume sync between iPhone and Apple TV through iCloud; passwords never do.",
            "51 sample sources to try, each opt-in. MP4 and full-screen playback fixes, and passwords are kept out of logs and diagnostics.",
        ]),
        WhatsNewEntryV2(date: "December 8–10, 2026 — the rebuild", lines: [
            "The app was rebuilt underneath: a faster catalog that pages instead of loading everything, background loading that never freezes the screen, the guide, On Demand, playback, TMDB details and where-to-watch, imported videos, and your setup carried over.",
        ]),
        WhatsNewEntryV2(date: "Before that", lines: [
            "The first version: playlists, guide, On Demand, profiles and playback on iPhone — and everything it taught us about million-title panels.",
        ]),
    ]
}

/// The What changed list, shared by both About screens:
/// recent entries whole, older ones below them — the
/// history is short enough that a second screen would
/// be ceremony.
struct WhatsNewSectionsV2: View {
    var body: some View {
        ForEach(WhatsNewV2.entries) { entry in
            Section(entry.date) {
                ForEach(entry.lines, id: \.self) { line in
                    Text(line)
                        .font(.subheadline)
                }
            }
        }
    }
}
