// TVSourceDetailViews.swift
//
// One source's detail screen on the Apple TV — M11d of
// the rebuild (docs/REBUILD.md B.7). Before this, a TV
// source was a row and a Remove button: no enable /
// disable, no address, no guide state, no header
// overrides, no way to refresh one source or see why
// it failed beyond a red line. The iPhone detail
// (PlaylistDetailViewV2) is the surface mirrored, in
// the same order — what the source is, on/off, load,
// sign-in, request headers, VPN, delete at the bottom
// with a confirmation — shaped for a remote rather
// than dragged in.
//
// M11e filled the one deliberate gap: sign-in ENTRY
// is in the section M11d built as its home. The rules
// are not spelled here — PlaylistSignInLogicV2 is the
// one decision both platforms' forms run (blank keeps
// a same-kind saved secret only, a synced definition
// with kind + username and no secret needs the
// password typed, "No sign-in" deletes the Keychain
// secret, the row carries kind + username only), and
// saving refreshes through the shared runner so the
// row's stamp says whether the sign-in works. The
// tvOS keyboard is the honest cost: a password typed
// with the remote, or dictated / typed from the
// iPhone keyboard tvOS offers; the secure field never
// shows it back.
//
// Switches write through ProfileStoreV2 (the active
// profile's map), header overrides and the VPN flag
// write the row itself exactly as on iPhone, counts
// arrive as held values from the Sources screen's
// service pass, and deletes run the SourceAdminService
// cascade. Nothing catalog-scale runs in a body.
//
// Not compiled here (no Xcode); Swift verified by
// inspection only.

#if os(tvOS)
import Combine
import SwiftUI
import SwiftData

struct TVPlaylistDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var runner: GuideLoadRunner
    @EnvironmentObject private var center: GuideLoadCenter
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]

    let playlist: PlaylistV2
    let container: ModelContainer
    var channelCount: Int? = nil
    var titleCount: Int? = nil

    @State private var editReferer: String
    @State private var editUserAgent: String
    @State private var headersMessage: String?
    @State private var refreshMessage: String?
    @State private var isRefreshing = false
    @State private var isRefreshingGuide = false
    @State private var showingDeleteConfirm = false
    @State private var showingClearConfirm = false
    @State private var storedChannels: Int?
    @State private var editAuthKind: PlaylistAuthKind
    @State private var editAuthUsername: String
    @State private var editAuthSecret: String = ""
    @State private var authMessage: String?
    @State private var authIsError: Bool = false

    init(playlist: PlaylistV2, container: ModelContainer,
         channelCount: Int? = nil, titleCount: Int? = nil) {
        self.playlist = playlist
        self.container = container
        self.channelCount = channelCount
        self.titleCount = titleCount
        _editReferer = State(initialValue: playlist.refererOverride)
        _editUserAgent = State(initialValue: playlist.userAgentOverride)
        _storedChannels = State(initialValue: channelCount)
        _editAuthKind = State(initialValue: playlist.authKind)
        _editAuthUsername = State(initialValue: playlist.authUsername)
    }

    private var epgDiagnostics: String {
        EpgFetchEligibilityV2.diagnosticsLine(
            hasGuide: !playlist.epgURL.isEmpty
                || XtreamURL.derivedGuideURL(
                    playlistURL: playlist.url,
                    authUsername: playlist.authUsername) != nil,
            downloading: center.progress(for: playlist.slug)?.stage == .loadingGuide,
            lastFetchText: playlist.epgLastFetchedAt.map {
                $0.formatted(date: .abbreviated, time: .shortened)
            },
            error: playlist.epgLastFetchError,
            refetchOwed: playlist.epgRefetchOwed,
            endedWithoutData: runner.epgEndedWithoutDataSlugs.contains(playlist.slug),
            channelsLoadedAt: playlist.lastFetchedAt,
            storedChannels: storedChannels ?? 0,
            guideChannelCount: playlist.epgGuideChannelCount,
            matchedByVariant: playlist.epgMatchedByVariantCount,
            matchedByName: playlist.epgMatchedByNameCount,
            skippedChannels: playlist.epgSkippedChannelCount)
    }

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    private var headersDirty: Bool {
        PlaylistHeaderOverrides(referer: editReferer, userAgent: editUserAgent)
            != playlist.headerOverrides
    }

    var body: some View {
        List {
            Section("Source") {
                TVSettingsFactRow(label: "Type", value: playlist.kind.label)
                TVSettingsFactRow(
                    label: "Address",
                    value: SettingsStatusLogicV2.displayURL(playlist.url),
                    monospaced: true)
                if !playlist.epgURL.isEmpty {
                    TVSettingsFactRow(
                        label: playlist.epgLabel.isEmpty
                            ? "Guide (EPG)" : "Guide (EPG) · \(playlist.epgLabel)",
                        value: SettingsStatusLogicV2.displayURL(playlist.epgURL),
                        monospaced: true)
                }
                if playlist.kind.isLive {
                    // The whole EPG story, always (Dec 11,
                    // 2026 always-Loading: this screen said
                    // nothing at all for a guide that had
                    // never fetched, or had no address yet,
                    // which is exactly the state that needed
                    // explaining).
                    Text(epgDiagnostics)
                        .foregroundStyle(playlist.epgLastFetchError == nil
                                         ? Color.secondary : Color.red)
                    // The last attempt, stage by stage with
                    // timestamps (Dec 11, 2026, stuck at
                    // channels covered): download size,
                    // parse counts, tiers, or the exact
                    // refusal - readable from the couch.
                    ForEach(
                        Array(EpgAttemptLogV2.lines(
                            slug: playlist.slug).enumerated()),
                        id: \.offset
                    ) { _, line in
                        Text(line)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                if let counts = SettingsStatusLogicV2.countsText(
                    isLive: playlist.kind.isLive, isVod: playlist.kind.isVod,
                    channels: storedChannels, titles: titleCount) {
                    TVSettingsFactRow(label: "Stored", value: counts)
                }
            }
            Section {
                Toggle("Enabled for \(activeProfile?.name ?? "this profile")", isOn: Binding(
                    get: { ProfileStoreV2.isPlaylistEnabled(playlist, profile: activeProfile) },
                    set: { newValue in
                        if let profile = activeProfile {
                            ProfileStoreV2.setPlaylistEnabled(
                                newValue, for: playlist, profile: profile,
                                context: modelContext)
                        } else {
                            playlist.isEnabled = newValue
                            try? modelContext.save()
                        }
                    }
                ))
                if center.progress(for: playlist.slug) != nil {
                    HStack(spacing: 16) {
                        ProgressView()
                        Text("Loading…").foregroundStyle(.secondary)
                    }
                } else if let state = SettingsStatusLogicV2.loadStateText(
                    lastFetchedAt: playlist.lastFetchedAt,
                    lastFetchError: playlist.lastFetchError) {
                    Text(state)
                        .foregroundStyle(playlist.lastFetchError == nil
                                         ? Color.secondary : Color.red)
                } else if let fetched = playlist.lastFetchedAt {
                    Text("Last loaded \(fetched, style: .relative) ago")
                        .foregroundStyle(.secondary)
                }
                Button(isRefreshing ? "Refreshing…"
                       : playlist.lastFetchedAt == nil ? "Load now" : "Refresh now") {
                    refreshNow()
                }
                .disabled(isRefreshing)
                if playlist.kind.isLive {
                    // The iPhone detail's Refresh guide, which
                    // the TV never had (Dec 11, 2026): a guide
                    // that never fetched could not be asked
                    // for from the couch at all. Forced, and
                    // derivation first, through the runner.
                    Button(isRefreshingGuide ? "Refreshing guide…" : "Refresh guide (EPG)") {
                        guard !isRefreshingGuide else { return }
                        isRefreshingGuide = true
                        Task {
                            await runner.refreshGuide(playlist)
                            isRefreshingGuide = false
                        }
                    }
                    .disabled(isRefreshingGuide)
                }
                if let refreshMessage {
                    Text(refreshMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                NavigationLink("Categories") {
                    PlaylistCategoriesViewV2(playlist: playlist, profile: activeProfile)
                }
            }
            Section("Sign-in") {
                signInState
            }
            Section {
                TextField("Referer — e.g. https://example.com/", text: $editReferer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("User-Agent — e.g. Mozilla/5.0 …", text: $editUserAgent)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save headers") { saveHeaders() }
                    .disabled(!headersDirty)
                if !playlist.headerOverrides.isEmpty {
                    Button("Clear headers", role: .destructive) {
                        editReferer = ""
                        editUserAgent = ""
                        saveHeaders()
                    }
                }
                if let headersMessage {
                    Text(headersMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Request headers")
            } footer: {
                Text("For hosts that only serve certain players. A value here wins over any Referer or User-Agent the playlist file itself supplies — channels, films, refresh and guide, each field on its own. Leave a field blank to keep the playlist's own. Typing a User-Agent with the remote is miserable — set it on the iPhone instead and it syncs here with the source.")
            }
            Section {
                Toggle("Only when VPN is connected", isOn: Binding(
                    get: { playlist.vpnOnly },
                    set: {
                        playlist.vpnOnly = $0
                        try? modelContext.save()
                        ICloudSettingsSync.shared.pushSoon()
                    }
                ))
            } header: {
                Text("VPN")
            } footer: {
                Text("Detection looks for a VPN tunnel interface on this Apple TV (Settings → Diagnostics → VPN shows what it sees). The flag syncs with the source through iCloud.")
            }
            Section {
                Button("Clear downloaded catalog", role: .destructive) {
                    showingClearConfirm = true
                }
                Button("Remove playlist", role: .destructive) {
                    showingDeleteConfirm = true
                }
            } header: {
                Text("Remove")
            } footer: {
                Text("Clearing keeps the playlist and its sign-in and deletes only what was downloaded — the known-state reset after a run of builds left a load half done. It does not sync; other devices keep their own catalogs.")
            }
        }
        .navigationTitle(playlist.name)
        .confirmationDialog("Remove “\(playlist.name)”?",
                            isPresented: $showingDeleteConfirm) {
            Button("Remove playlist", role: .destructive) { deletePlaylist() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(removePlaylistMessage)
        }
        .confirmationDialog("Clear “\(playlist.name)”'s downloaded catalog?",
                            isPresented: $showingClearConfirm) {
            Button("Clear downloaded catalog", role: .destructive) { clearCatalog() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Its channels, titles and guide data on this device go; the playlist, its sign-in and your settings stay. The next load is a true first load. A large catalog clears in the background.")
        }
    }

    /// The saved sign-in as the shared rules read it.
    private var savedAuth: PlaylistSignInLogicV2.Saved {
        PlaylistSignInLogicV2.savedState(of: playlist)
    }

    private var authDirty: Bool {
        PlaylistSignInLogicV2.isDirty(
            saved: savedAuth, kind: editAuthKind,
            username: editAuthUsername, typedSecret: editAuthSecret)
    }

    /// Sign-in state and entry (M11e). The state first,
    /// honestly — bare Xtream server, saved kind and
    /// username, whether the secret is really on this
    /// TV — then the form the iPhone has, shaped for a
    /// remote: a picker, the fields that kind needs,
    /// one Save. Focus: the picker is a focus stop in
    /// every state (Save disables when nothing changed,
    /// the section never does), and the screen around
    /// it is full of stops, so Menu always pops.
    @ViewBuilder
    private var signInState: some View {
        if let bareURL = URL(string: playlist.url), XtreamURL.isBareServer(bareURL) {
            Text(playlist.authKind == .basic
                 ? "This is an Xtream server address — the app fetches get.php from this server with the sign-in below. No get.php needed in the address."
                 : "This is an Xtream server address, not a playlist — it needs a username and password before it can be fetched. Pick Username + password below.")
                .foregroundStyle(playlist.authKind == .basic ? Color.secondary : Color.red)
        }
        if playlist.authKind == .none {
            TVSettingsFactRow(label: "Sign-in", value: "None saved")
        } else {
            TVSettingsFactRow(
                label: "Sign-in saved",
                value: playlist.authKind.label
                    + (playlist.authUsername.isEmpty ? "" : " as \(playlist.authUsername)"))
            if !savedAuth.hasSecret {
                Text("The secret for this sign-in is missing on this TV — the playlist arrived without it, because secrets never sync. Type it below and Save; the address and username are already here.")
                    .foregroundStyle(.red)
            }
        }
        Picker("Sign-in", selection: $editAuthKind) {
            ForEach(PlaylistAuthKind.allCases, id: \.self) { kind in
                Text(kind.label).tag(kind)
            }
        }
        if editAuthKind == .basic {
            TextField("Username", text: $editAuthUsername)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField(PlaylistSignInLogicV2.secretFieldLabel(
                            saved: savedAuth, kind: editAuthKind),
                        text: $editAuthSecret)
                .textContentType(.password)
        } else if editAuthKind == .bearer {
            SecureField(PlaylistSignInLogicV2.secretFieldLabel(
                            saved: savedAuth, kind: editAuthKind),
                        text: $editAuthSecret)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        Button("Save sign-in") { saveAuth() }
            .disabled(!authDirty || isRefreshing)
        if let authMessage {
            Text(authMessage)
                .font(.callout)
                .foregroundStyle(authIsError ? Color.red : Color.secondary)
        }
        Text("The password or token goes in the Keychain on this Apple TV — it is never shown, never stored with the playlist, and never synced, which is why each device asks once. Saving “No sign-in” removes the saved secret. Tip: when the keyboard is up, your iPhone can type for this TV.")
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    /// Save through the shared rules, then refresh this
    /// one playlist through the runner and report the
    /// row's stamp — a synced sanitized get.php /
    /// xmltv.php address is completed from the Keychain
    /// secret at fetch time, so this refresh is the
    /// moment a synced Xtream panel starts working here.
    /// A refusal (a kind with no secret typed and none
    /// saved) changes nothing and says what is missing.
    private func saveAuth() {
        switch PlaylistSignInLogicV2.editOutcome(
            saved: savedAuth, kind: editAuthKind,
            username: editAuthUsername, typedSecret: editAuthSecret) {
        case .refuse(let message):
            authIsError = true
            authMessage = message
        case .save(let decision):
            PlaylistSignInLogicV2.apply(decision, to: playlist)
            editAuthUsername = decision.username
            editAuthSecret = ""
            try? modelContext.save()
            authIsError = false
            authMessage = decision.kind == .none
                ? "Sign-in removed — refreshing playlist…"
                : "Sign-in saved — refreshing playlist…"
            guard !isRefreshing else { return }
            isRefreshing = true
            let runner = runner
            let playlist = playlist
            let container = container
            Task {
                runner.refreshAll(targets: [playlist])
                await runner.waitForCurrentJob()
                isRefreshing = false
                if let error = playlist.lastFetchError {
                    authIsError = true
                    authMessage = "Sign-in saved, but the playlist could not be refreshed: \(error)"
                } else {
                    authIsError = false
                    authMessage = "Sign-in saved — playlist refreshed."
                }
                if playlist.kind.isLive {
                    storedChannels = await SourceAdminService(container: container)
                        .channelCounts(slugs: [playlist.slug])
                        .countsBySlug[playlist.slug]
                }
            }
        }
    }

    private func refreshNow() {
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshMessage = nil
        let runner = runner
        let playlist = playlist
        let container = container
        Task {
            runner.refreshAll(targets: [playlist])
            await runner.waitForCurrentJob()
            isRefreshing = false
            refreshMessage = playlist.lastFetchError.map {
                "Could not refresh: \($0)"
            } ?? "Refreshed."
            if playlist.kind.isLive {
                storedChannels = await SourceAdminService(container: container)
                    .channelCounts(slugs: [playlist.slug])
                    .countsBySlug[playlist.slug]
            }
        }
    }

    /// The iPhone editor's save, rule for rule: trimmed
    /// values on the row, no refresh (overrides resolve
    /// at play / fetch time), sync push behind it.
    private func saveHeaders() {
        let overrides = PlaylistHeaderOverrides(
            referer: editReferer, userAgent: editUserAgent)
        playlist.refererOverride = overrides.referer
        playlist.userAgentOverride = overrides.userAgent
        editReferer = overrides.referer
        editUserAgent = overrides.userAgent
        try? modelContext.save()
        ICloudSettingsSync.shared.pushSoon()
        headersMessage = overrides.isEmpty
            ? "Headers cleared — this playlist's own headers apply again."
            : "Headers saved — they apply the next time a channel or film from this playlist plays."
    }

    private var removePlaylistMessage: String {
        let counts = SettingsStatusLogicV2.countsText(
            isLive: playlist.kind.isLive, isVod: playlist.kind.isVod,
            channels: storedChannels, titles: titleCount)
        let head = counts.map { "Its \($0), guide data and saved sign-in go with it." }
            ?? "Its channels, titles, guide data and saved sign-in go with it."
        return head + " The removal syncs to your other devices. Favorites and resume positions stay, but will point at a source that is gone. A large playlist clears in the background — the source itself goes at once."
    }

    private func clearCatalog() {
        let slug = playlist.slug
        let container = container
        playlist.lastFetchedAt = nil
        playlist.lastFetchError = nil
        playlist.epgLastFetchedAt = nil
        playlist.epgLastFetchError = nil
        try? modelContext.save()
        storedChannels = 0
        refreshMessage = "Catalog cleared — load this playlist again for a clean first load."
        Task {
            _ = await SourceAdminService(container: container)
                .purgePlaylist(slug: slug)
        }
    }

    private func deletePlaylist() {
        let slug = playlist.slug
        let container = container
        KeychainHelper.deletePlaylistSecret(forSlug: slug)
        modelContext.delete(playlist)
        try? modelContext.save()
        Task {
            _ = await SourceAdminService(container: container)
                .purgePlaylist(slug: slug)
        }
        ICloudSettingsSync.shared.pushSoon()
        dismiss()
    }
}

/// One On Demand (Archive / API) source on TV — the
/// iPhone detail's twin: what it is, the profile
/// switch, load state, load just this source, delete
/// with a confirmation. M11c's rows were read-only.
struct TVOnDemandSourceDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var center: GuideLoadCenter
    @Query(sort: \ViewingProfileV2.createdAt) private var profiles: [ViewingProfileV2]

    let source: OnDemandSourceV2
    let container: ModelContainer
    var titleCount: Int? = nil

    @State private var loadMessage: String?
    @State private var isLoading = false
    @State private var showingDeleteConfirm = false

    private var activeProfile: ViewingProfileV2? {
        ProfileStoreV2.activeProfile(profiles: profiles)
    }

    var body: some View {
        List {
            Section("Source") {
                TVSettingsFactRow(label: "Type", value: source.kindLabel)
                if let collection = source.collection, !collection.isEmpty {
                    TVSettingsFactRow(label: "Collection", value: collection)
                }
                if let api = source.apiBaseUrl, !api.isEmpty {
                    TVSettingsFactRow(
                        label: "Address",
                        value: SettingsStatusLogicV2.displayURL(api),
                        monospaced: true)
                }
                TVSettingsFactRow(label: "Titles",
                                  value: source.mediaType == "tv" ? "Shows" : "Movies")
                if let titleCount {
                    TVSettingsFactRow(label: "Stored",
                                      value: SettingsViewLogicV2.titlesText(titleCount))
                }
                if !source.notes.isEmpty {
                    Text(source.notes).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Enabled for \(activeProfile?.name ?? "this profile")", isOn: Binding(
                    get: { ProfileStoreV2.isSourceEnabled(source, profile: activeProfile) },
                    set: { newValue in
                        if let profile = activeProfile {
                            ProfileStoreV2.setSourceEnabled(
                                newValue, id: source.id, profile: profile,
                                context: modelContext)
                        } else {
                            source.isEnabled = newValue
                            try? modelContext.save()
                        }
                    }
                ))
                if center.progress(for: source.id) != nil {
                    HStack(spacing: 16) {
                        ProgressView()
                        Text("Loading…").foregroundStyle(.secondary)
                    }
                } else if let state = SettingsStatusLogicV2.loadStateText(
                    lastFetchedAt: source.lastFetchedAt,
                    lastFetchError: source.lastFetchError) {
                    Text(state)
                        .foregroundStyle(source.lastFetchError == nil
                                         ? Color.secondary : Color.red)
                } else if let fetched = source.lastFetchedAt {
                    Text("Last loaded \(fetched, style: .relative) ago")
                        .foregroundStyle(.secondary)
                }
                Button(isLoading ? "Loading…"
                       : source.lastFetchedAt == nil ? "Load titles" : "Refresh titles") {
                    loadNow()
                }
                .disabled(isLoading)
                if let loadMessage {
                    Text(loadMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Remove") {
                Button("Remove source", role: .destructive) {
                    showingDeleteConfirm = true
                }
            }
        }
        .navigationTitle(source.name)
        .confirmationDialog("Remove “\(source.name)”?",
                            isPresented: $showingDeleteConfirm) {
            Button("Remove source", role: .destructive) { deleteSource() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Its titles go with it, unless another source has the same title. The removal syncs to your other devices. It can be added again from Not imported yet, Sample sources, or a config import.")
        }
    }

    private func loadNow() {
        guard !isLoading else { return }
        isLoading = true
        loadMessage = nil
        let container = container
        let spec = ArchiveSourceSpecV2(source)
        center.report(slug: source.id,
                      progress: SourceLoadProgressV2(stage: .loadingChannels))
        Task {
            do {
                let result = try await ArchiveSourceService(container: container)
                    .refresh(spec: spec)
                center.finish(slug: source.id)
                if result.resolvedCount > 0 {
                    let dedupe = await DedupeService(container: container).run()
                    FilmDedupeCompletionV2.shared.record(outcome: dedupe)
                }
                loadMessage = result.resolvedCount == 0
                    ? "Loaded — nothing new."
                    : "Loaded \(result.resolvedCount) new title\(result.resolvedCount == 1 ? "" : "s")."
            } catch {
                center.finish(slug: source.id)
                loadMessage = "Could not load: \(error.localizedDescription)"
            }
            isLoading = false
        }
    }

    private func deleteSource() {
        let id = source.id
        let container = container
        modelContext.delete(source)
        try? modelContext.save()
        Task {
            _ = await SourceAdminService(container: container)
                .purgeFilmSources(slug: id)
        }
        ICloudSettingsSync.shared.pushSoon()
        dismiss()
    }
}

#endif // os(tvOS)
