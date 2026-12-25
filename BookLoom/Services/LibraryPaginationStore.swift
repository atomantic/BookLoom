import Foundation
import SwiftData
import SwiftUI

/// Paginated loader for the iOS shelf. Lifts the raw `context.fetch` paging that
/// previously lived as private methods on `LibraryTabView` (and was therefore
/// untestable) into a standalone `@Observable` store.
///
/// The fetches are injected as closures so the paging logic can be exercised in
/// unit tests without a live `ModelContext`.
@Observable
@MainActor
final class LibraryPaginationStore {
    /// Loads one page of books matching `query`. `offset` is the number already
    /// loaded; `limit` is the page size. Throwing surfaces as a halted load (no
    /// more paging).
    typealias PageLoader = (_ query: LibraryShelfQuery, _ offset: Int, _ limit: Int) throws -> [LibraryBook]
    typealias CountLoader = () throws -> LibraryShelfCounts
    typealias MatchCounter = (_ query: LibraryShelfQuery) throws -> Int?

    private(set) var books: [LibraryBook] = []
    private(set) var counts = LibraryShelfCounts()
    /// Books matching `query` across the whole store; `nil` if unknown.
    private(set) var matchingCount: Int?
    private(set) var query = LibraryShelfQuery()
    private(set) var canLoadMore = true
    private(set) var hasLoadedOnce = false
    private(set) var isLoading = false

    let pageSize: Int
    private let loadPage: PageLoader
    private let loadCounts: CountLoader
    private let countMatches: MatchCounter

    init(
        pageSize: Int = 80,
        loadCounts: @escaping CountLoader = { LibraryShelfCounts() },
        countMatches: @escaping MatchCounter = { _ in nil },
        loadPage: @escaping PageLoader
    ) {
        self.pageSize = pageSize
        self.loadCounts = loadCounts
        self.countMatches = countMatches
        self.loadPage = loadPage
    }

    /// Convenience initializer that pages a `LibraryBook` query out of a
    /// SwiftData context, sorted by most-recently-updated.
    convenience init(context: ModelContext, pageSize: Int = 80) {
        self.init(
            pageSize: pageSize,
            loadCounts: { try LibraryShelfCounts(context: context) },
            countMatches: { try context.fetchCount(FetchDescriptor<LibraryBook>(predicate: $0.predicate)) },
            loadPage: { query, offset, limit in
                var descriptor = FetchDescriptor<LibraryBook>(
                    predicate: query.predicate,
                    // `libraryID` breaks timestamp ties so offset paging
                    // neither skips nor repeats books.
                    sortBy: [SortDescriptor(\.updatedAt, order: .reverse), SortDescriptor(\.libraryID)]
                )
                descriptor.fetchLimit = limit
                descriptor.fetchOffset = offset
                return try context.fetch(descriptor)
            }
        )
    }

    /// Switches to a new filter or search, starting over from the first page.
    func apply(_ newQuery: LibraryShelfQuery) {
        guard newQuery != query else { return }
        query = newQuery
        books = []
        reloadBooks()
    }

    /// Re-fetches the counts and every page loaded so far, after books may have
    /// been added, edited, or deleted. Keeping the loaded depth preserves the
    /// reader's scroll position and keeps the next page's offset correct.
    func refresh() {
        reloadBooks()
        do {
            counts = try loadCounts()
        } catch {
            assertionFailure("Failed to count library books: \(error.localizedDescription)")
        }
    }

    private func reloadBooks() {
        let pageCount = max(1, (books.count + pageSize - 1) / pageSize)
        books = []
        canLoadMore = true
        load(limit: pageCount * pageSize)
        do {
            matchingCount = try countMatches(query)
        } catch {
            matchingCount = nil
            assertionFailure("Failed to count matching library books: \(error.localizedDescription)")
        }
    }

    /// Loads the next page if there is one and a load is not already running.
    func loadMore() {
        load(limit: pageSize)
    }

    private func load(limit: Int) {
        guard canLoadMore, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        hasLoadedOnce = true
        do {
            let nextPage = try loadPage(query, books.count, limit)
            books.append(contentsOf: nextPage)
            canLoadMore = nextPage.count == limit
        } catch {
            canLoadMore = false
            assertionFailure("Failed to load library books: \(error.localizedDescription)")
        }
    }
}
