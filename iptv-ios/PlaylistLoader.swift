// PlaylistLoader.swift
//
// Fetches a user's playlist, parses it with M3UParser, and stores the
// channels locally — Checkpoint 2.
//
// Channels are stored in SwiftData, so the Guide loads without
// re-downloading on every launch. A playlist is re-fetched when the user
// pulls to refresh in the Guide, re-enables the playlist, or the Guide
// finds it has no stored channels yet. A failed fetch never wipes the
// channels already stored: the old rows stay and the error is recorded
// on the playlist, so the Guide keeps working offline.

import Foundation
import SwiftData

enum PlaylistLoader {

    /// Fetch one playlist's channels and replace its stored rows.
    /// Returns the number of channels stored. Throws on a network or
    /// parse failure, leaving the previously stored channels untouched.
    @MainActor
    static func refresh(_ playlist: UserPlaylist, context: ModelContext) async throws -> Int {
        let text = try await fetchText(urlString: playlist.url)
        let parsed = M3UParser.parse(text: text, playlist: playlist)
        guard !parsed.isEmpty else {
            throw PlaylistValidationError.emptyPlaylist
        }
        deleteChannels(for: playlist.slug, context: context)
        for entry in parsed {
            context.insert(GuideChannel(
                key: entry.key,
                playlistSlug: playlist.slug,
                name: entry.name,
                rawName: entry.rawName,
                tvgId: entry.tvgId,
                logoURL: entry.logoURL,
                categories: entry.categories,
                country: entry.country,
                quality: entry.quality,
                streamURL: entry.streamURL,
                referer: entry.referer,
                userAgent: entry.userAgent,
                origins: entry.origins
            ))
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        return parsed.count
    }

    /// Re-fetch every enabled live playlist. One playlist failing does
    /// not stop the others; failures are recorded on each playlist.
    @MainActor
    static func refreshAll(_ playlists: [UserPlaylist], context: ModelContext) async {
        for playlist in playlists where playlist.isEnabled && playlist.kind == .live {
            do {
                _ = try await refresh(playlist, context: context)
            } catch {
                playlist.lastFetchError = error.localizedDescription
                try? context.save()
            }
        }
    }

    /// Delete every stored channel belonging to one playlist.
    @MainActor
    static func deleteChannels(for slug: String, context: ModelContext) {
        let slug = slug
        guard let stored = try? context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug }
        )) else { return }
        for channel in stored {
            context.delete(channel)
        }
    }

    /// Download a playlist and check it is a real #EXTM3U file, using
    /// the same rule as Add Playlist validation (HTTP 200 + #EXTM3U).
    static func fetchText(urlString: String) async throws -> String {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else {
            throw PlaylistValidationError.invalidURL
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw PlaylistValidationError.requestFailed(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlaylistValidationError.requestFailed(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            throw PlaylistValidationError.badStatus(http.statusCode)
        }
        guard let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U")
        else {
            throw PlaylistValidationError.notAPlaylist
        }
        return text
    }
}
