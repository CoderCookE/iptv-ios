// DesignSystem.swift
//
// Shared visual polish + performance helpers (UI polish checkpoint).
//
// Why this file exists: every screen was building its own posters,
// chips, and badges with AsyncImage and ad-hoc padding, so posters
// re-fetched and flickered on every scroll, and the same idea looked
// different in each tab. The pieces here are the one place those
// things live now:
// - CachedPosterImage: posters/logos with a real in-memory cache
//   (NSCache) on top of the shared URLCache, so scrolling a rail or
//   the grid back and forth never re-downloads an image, and a
//   placeholder shows while the first load is in flight instead of
//   a blank hole. Replaces the bare AsyncImage calls.
// - SharedFormatters: DateFormatters are expensive to create and
//   the Guide was creating a fresh one for every hour label on
//   every render (including every drag frame). One cached formatter.
// - RailHeader: one rail-header style (title, count, View all) so
//   every On Demand rail looks the same.
// - badgePill: one small-pill badge style for the WEBM /
//   no-playable-source warnings, instead of shouting all-caps text.

import SwiftUI
import UIKit

/// One in-memory poster cache for the whole app. The shared
/// URLSession cache is disk-backed and small; this keeps decoded
/// images in memory so scrolling never re-decodes or re-fetches.
final class PosterImageCache {
    static let shared = PosterImageCache()

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 300
        // Give the shared URL session a real cache too, so a poster
        // survives an app relaunch without re-downloading.
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 256 * 1024 * 1024
        )
    }

    func image(for urlString: String) -> UIImage? {
        cache.object(forKey: urlString as NSString)
    }

    func store(_ image: UIImage, for urlString: String) {
        cache.setObject(image, forKey: urlString as NSString)
    }
}

/// A poster/logo image with a memory cache and a quiet placeholder.
/// Loads once per URL; scrolling away and back reuses the cached
/// image instead of flashing the placeholder again.
struct CachedPosterImage: View {
    let urlString: String
    /// Fixed size when given; otherwise the image fills its parent.
    var width: CGFloat? = nil
    var height: CGFloat? = nil
    var cornerRadius: CGFloat = 8
    /// System image shown while loading / when there is no URL.
    var placeholderSystemImage: String = "film"

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: placeholderSystemImage)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .task(id: urlString) {
            await load()
        }
    }

    private func load() async {
        guard !urlString.isEmpty, let url = URL(string: urlString) else { return }
        if let cached = PosterImageCache.shared.image(for: urlString) {
            image = cached
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let uiImage = UIImage(data: data) else { return }
            PosterImageCache.shared.store(uiImage, for: urlString)
            image = uiImage
        } catch {
            // Posters are decoration: a failed load stays a placeholder.
        }
    }
}

/// DateFormatters are expensive to create; never build one per
/// label per render. The Guide's hour labels use this one.
enum SharedFormatters {
    static let hour: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h a"
        return formatter
    }()
}

/// One rail header: title, optional count, and a View all button —
/// the same on every On Demand rail.
struct RailHeader: View {
    let title: String
    var count: Int? = nil
    var onViewAll: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.headline)
            if let count {
                Text("(\(count))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let onViewAll {
                Button("View all", action: onViewAll)
                    .font(.subheadline)
            }
        }
        .padding(.horizontal)
    }
}

/// A small tinted pill for warnings (WEBM-only, no playable source)
/// — quieter than the old all-caps shouting text, same meaning.
struct BadgePill: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        content
            .font(.caption2)
            .bold()
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(tint.opacity(0.15))
            .foregroundStyle(tint)
            .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

extension View {
    func badgePill(_ tint: Color) -> some View {
        modifier(BadgePill(tint: tint))
    }
}
