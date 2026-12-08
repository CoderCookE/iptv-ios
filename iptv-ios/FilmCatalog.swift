// FilmCatalog.swift
//
// Paged fetching for On Demand's film catalog — the counterpart
// of GuideCatalog.swift. OnDemandView used to hold every stored
// film in an @Query (tens of thousands of @Model objects on the
// main context, faulted in when the tab's body first evaluated).
// Now the catalog loads in pages (fetchLimit/fetchOffset over
// the same title sort the @Query used) into the view's @State,
// yielding between pages, so the tab renders its first page
// immediately and the rest of the catalog arrives behind it.
// The view's derived-catalog rebuild (last round's @State
// cache) is unchanged; it just reads this array instead of the
// query's.

import Foundation
import SwiftData

enum FilmCatalog {

    /// Rows per page. Larger than the Guide's page: On Demand's
    /// rails are built from the whole loaded catalog, so pages
    /// are sized to fill the catalog in a handful of fetches,
    /// each one bounded and separated by a yield.
    static let pageSize = 2000

    @MainActor
    static func fetchPage(offset: Int, limit: Int = pageSize, in context: ModelContext) -> [VodFilm] {
        var descriptor = FetchDescriptor<VodFilm>(
            sortBy: [SortDescriptor(\.title)]
        )
        descriptor.fetchLimit = limit
        descriptor.fetchOffset = offset
        return (try? context.fetch(descriptor)) ?? []
    }

    @MainActor
    static func count(in context: ModelContext) -> Int {
        (try? context.fetchCount(FetchDescriptor<VodFilm>())) ?? 0
    }
}
