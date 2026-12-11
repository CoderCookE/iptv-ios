// ImportedVideoServiceV2Tests.swift
//
// Milestone 9 (M9e) of the rebuild (docs/REBUILD.md
// B.7): the imported-video rules that need no network —
//
//   - B.5's routing: AVPlayer takes HLS and MP4 with
//     AVPlayer codecs (or none declared); a resolved
//     stream with VP9/AV1/opus goes to VLC; unknown
//     types try AVPlayer first.
//   - URL classification (v1's rules): watch / shorts /
//     youtu.be / playlist / channel / Vimeo forms, and
//     the unsupported remainder.
//   - The import service's insert: new videos land,
//     re-imports skip (never duplicate), playlist
//     identity is carried, deletes remove one video
//     or a whole playlist.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct ImportedVideoServiceV2Tests {

    @Test func routingSendsAvPlayerWhatItCanDecode() {
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "video/mp4; codecs=\"avc1.640028, mp4a.40.2\"") == .avPlayer)
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "video/mp4; codecs=\"hvc1.1.6.L123, mp4a.40.2\"") == .avPlayer)
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "video/mp4") == .avPlayer)
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "application/x-mpegURL") == .avPlayer)
        #expect(ImportedPlaybackRoutingV2.engine(forMimeType: "") == .avPlayer)
    }

    @Test func routingSendsVlcWhatAvPlayerCannotDecode() {
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "video/mp4; codecs=\"vp09.00.50.08, opus\"") == .vlc)
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "video/mp4; codecs=\"av01.0.08M.08, mp4a.40.2\"") == .vlc)
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "video/mp4; codecs=\"avc1.640028, opus\"") == .vlc)
        #expect(ImportedPlaybackRoutingV2.engine(
            forMimeType: "video/webm; codecs=\"vp9, opus\"") == .vlc)
    }

    @Test func classifyRecognisesTheImportableForms() {
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://www.youtube.com/watch?v=abc123_-XYZ")
            == .youtubeVideo(id: "abc123_-XYZ"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://youtu.be/abc123_-XYZ")
            == .youtubeVideo(id: "abc123_-XYZ"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://www.youtube.com/shorts/abc123_-XYZ")
            == .youtubeVideo(id: "abc123_-XYZ"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://www.youtube.com/playlist?list=PLxyz")
            == .youtubePlaylist(listId: "PLxyz"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://www.youtube.com/watch?list=PLxyz")
            == .youtubePlaylist(listId: "PLxyz"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://www.youtube.com/@SomeChannel")
            == .youtubeChannel(urlString: "https://www.youtube.com/@SomeChannel"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://vimeo.com/123456789")
            == .vimeoVideo(id: "123456789"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://player.vimeo.com/video/123456789")
            == .vimeoVideo(id: "123456789"))
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "https://example.com/watch?v=abc") == .unsupported)
        #expect(ImportedVideoMetadataV2.classify(
            urlString: "not a url") == .unsupported)
    }

    @Test func insertSkipsDuplicatesAndCarriesPlaylistIdentity() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = ImportedVideoImportService(container: container)
        let drafts = [
            ImportedVideoDraftV2(
                platform: .youtube, videoId: "aaa", title: "First",
                posterURL: "", durationSec: 60,
                watchURL: "https://www.youtube.com/watch?v=aaa"),
            ImportedVideoDraftV2(
                platform: .youtube, videoId: "bbb", title: "Second",
                posterURL: "", durationSec: 70,
                watchURL: "https://www.youtube.com/watch?v=bbb"),
        ]
        let first = await service.insert(
            drafts: drafts, playlistKey: "ytpl|PL1", playlistTitle: "My List")
        #expect(first.added == 2)
        #expect(first.found == 2)
        #expect(first.playlistTitle == "My List")

        // Re-importing the same drafts adds nothing.
        let second = await service.insert(
            drafts: drafts, playlistKey: "ytpl|PL1", playlistTitle: "My List")
        #expect(second.added == 0)
        #expect(second.found == 2)

        let all = await service.all()
        #expect(Set(all.map(\.key)) == ["yt|aaa", "yt|bbb"])
        #expect(all.first?.playlistKey == "ytpl|PL1")
        #expect(all.first?.groupTitle == "My List")

        // One delete, then the whole-playlist delete.
        await service.delete(key: "yt|aaa")
        let afterOne = await service.all()
        #expect(afterOne.map(\.key) == ["yt|bbb"])
        await service.deletePlaylist(playlistKey: "ytpl|PL1")
        let afterPlaylist = await service.all()
        #expect(afterPlaylist.isEmpty)
    }

    @Test func importURLRejectsUnsupportedWithoutNetwork() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = ImportedVideoImportService(container: container)
        await #expect(throws: ImportedVideoErrorV2.unsupportedURL) {
            _ = try await service.importURL("https://example.com/nope")
        }
    }
}

@Suite(.serialized)
@MainActor
struct ImportedVideoProbeTests {

    @Test func importServiceRunsOffMain() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = ImportedVideoImportService(container: container)
        _ = await service.all()
        #expect(await service.probe.lastRunOnMainThread == false)
        _ = await service.insert(drafts: [], playlistKey: "", playlistTitle: "")
        #expect(await service.probe.lastRunOnMainThread == false)
    }
}
