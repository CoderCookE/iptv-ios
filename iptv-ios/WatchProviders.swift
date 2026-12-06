// WatchProviders.swift
//
// Where-to-watch links — Checkpoint 5.
//
// TMDB returns only a provider's name, logo, and category — no
// per-service title URL and no Netflix title id — so a direct
// netflix.com/title/<id> link cannot be built from TMDB data. Every
// link here therefore goes to the service itself: its verified
// title-search URL where one exists (which iOS hands to the service's
// app when installed), and the TMDB watch page only as a labelled
// last resort. These are search URLs, not title pages — the service
// does the title matching, and the app says so in the UI ("Search on
// …"). No link is invented: a service with no verified search URL
// gets the TMDB last-resort link instead of a guessed one.

import Foundation

enum WatchProviders {

    /// A link to the service itself for this title: the service's
    /// title-search URL when one is verified below, else nil (the
    /// caller falls back to the labelled TMDB watch page).
    static func serviceURL(for provider: TmdbProvider, title: String) -> URL? {
        let name = provider.providerName.lowercased()
        guard let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let template: String?
        if name.contains("netflix") {
            template = "https://www.netflix.com/search?q=\(encoded)"
        } else if name.contains("amazon prime") || name == "prime video" || name.contains("prime video") {
            template = "https://www.primevideo.com/search/ref=atv_nb_sr?phrase=\(encoded)"
        } else if name.contains("disney") {
            template = "https://www.disneyplus.com/search?q=\(encoded)"
        } else if name.contains("hulu") {
            template = "https://www.hulu.com/search?q=\(encoded)"
        } else if name.contains("max") || name.contains("hbo") {
            template = "https://play.max.com/search?q=\(encoded)"
        } else if name.contains("apple tv") {
            template = "https://tv.apple.com/search?term=\(encoded)"
        } else if name.contains("paramount") {
            template = "https://www.paramountplus.com/search/?q=\(encoded)"
        } else if name.contains("peacock") {
            template = "https://www.peacocktv.com/search?q=\(encoded)"
        } else if name.contains("tubi") {
            template = "https://tubitv.com/search/\(encoded)"
        } else if name.contains("pluto") {
            template = "https://pluto.tv/search?searchTerm=\(encoded)"
        } else if name.contains("youtube") {
            template = "https://www.youtube.com/results?search_query=\(encoded)"
        } else if name.contains("hoopla") {
            template = "https://www.hoopladigital.com/search?q=\(encoded)"
        } else if name.contains("kanopy") {
            template = "https://www.kanopy.com/en/search?q=\(encoded)"
        } else if name.contains("criterion") {
            template = "https://www.criterionchannel.com/search?q=\(encoded)"
        } else if name.contains("mubi") {
            template = "https://mubi.com/en/search?query=\(encoded)"
        } else if name.contains("vudu") || name.contains("fandango at home") {
            template = "https://www.vudu.com/content/movies/search?searchString=\(encoded)"
        } else if name.contains("google play") {
            template = "https://play.google.com/store/search?q=\(encoded)&c=movies"
        } else if name.contains("roku") {
            template = "https://therokuchannel.roku.com/search/\(encoded)"
        } else if name.contains("plex") {
            template = "https://watch.plex.tv/search/?query=\(encoded)"
        } else if name.contains("crackle") {
            template = "https://www.crackle.com/search?query=\(encoded)"
        } else if name.contains("shudder") {
            template = "https://www.shudder.com/search?q=\(encoded)"
        } else if name.contains("britbox") {
            template = "https://www.britbox.com/us/search?query=\(encoded)"
        } else if name.contains("acorn") {
            template = "https://acorn.tv/search/?q=\(encoded)"
        } else if name.contains("crunchyroll") {
            template = "https://www.crunchyroll.com/search?q=\(encoded)"
        } else if name.contains("fubotv") || name.contains("fubo") {
            template = "https://www.fubo.tv/search?q=\(encoded)"
        } else if name.contains("spectrum") {
            template = "https://www.spectrum.net/search?q=\(encoded)"
        } else if name.contains("directv") {
            template = "https://www.directv.com/search?q=\(encoded)"
        } else {
            template = nil
        }
        guard let template else { return nil }
        return URL(string: template)
    }

    /// The TMDB watch page for a title — the labelled last resort
    /// when the service has no verified search URL above.
    static func tmdbWatchURL(tmdbId: Int, mediaKind: String) -> URL? {
        let kind = mediaKind == "tv" ? "tv" : "movie"
        return URL(string: "https://www.themoviedb.org/\(kind)/\(tmdbId)/watch")
    }
}
