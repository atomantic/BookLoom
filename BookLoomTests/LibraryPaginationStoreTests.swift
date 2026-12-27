import Foundation
import SwiftData
import XCTest
@testable import BookLoom

/// `LibraryPaginationStore` lifts the iOS shelf's raw `context.fetch` paging out
/// of the view so the paging arithmetic, the "can load more" terminal state, and
/// the delete-backfill signal can be exercised without a live SwiftUI view.
///
/// The store takes an injectable `PageLoader`, so these tests page a fixed
/// in-memory array of real `LibraryBook` models (inserted into an in-memory
/// container so each has a stable `persistentModelID`).
@MainActor
final class LibraryPaginationStoreTests: XCTestCase {
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: LibraryBook.self, configurations: config)
    }

    override func tearDown() async throws {
        container = nil
        try await super.tearDown()
    }

    private func makeBooks(_ count: Int) -> [LibraryBook] {
        (0..<count).map { index in
            let book = LibraryBook(title: "Book \(index)")
            container.mainContext.insert(book)
            return book
        }
    }

    private func makeStore(books: [LibraryBook], pageSize: Int) -> LibraryPaginationStore {
        LibraryPaginationStore(pageSize: pageSize) { _, offset, limit in
            guard offset < books.count else { return [] }
            return Array(books[offset..<min(offset + limit, books.count)])
        }
    }

    func test_loadMore_loadsOnePageAtATime() {
        let books = makeBooks(5)
        let store = makeStore(books: books, pageSize: 2)

        XCTAssertTrue(store.canLoadMore)
        XCTAssertFalse(store.hasLoadedOnce)

        store.loadMore()
        XCTAssertEqual(store.books.count, 2)
        XCTAssertTrue(store.hasLoadedOnce)
        XCTAssertTrue(store.canLoadMore)

        store.loadMore()
        XCTAssertEqual(store.books.count, 4)
        XCTAssertTrue(store.canLoadMore)

        store.loadMore()
        XCTAssertEqual(store.books.count, 5)
        // Final partial page (< pageSize) means no more pages.
        XCTAssertFalse(store.canLoadMore)
    }

    func test_loadMore_stopsWhenLastPageExactlyFills() {
        let books = makeBooks(4)
        let store = makeStore(books: books, pageSize: 2)

        store.loadMore()
        store.loadMore()
        XCTAssertEqual(store.books.count, 4)
        // A full final page still reports canLoadMore; the next fetch returns
        // empty and terminates paging.
        XCTAssertTrue(store.canLoadMore)

        store.loadMore()
        XCTAssertEqual(store.books.count, 4)
        XCTAssertFalse(store.canLoadMore)
    }

    func test_loadMore_noopsAfterTerminated() {
        let books = makeBooks(1)
        let store = makeStore(books: books, pageSize: 10)

        store.loadMore()
        XCTAssertEqual(store.books.count, 1)
        XCTAssertFalse(store.canLoadMore)

        store.loadMore()
        XCTAssertEqual(store.books.count, 1)
    }

    func test_apply_reloadsFirstPageOnlyWhenQueryChanges() {
        let books = makeBooks(5)
        let store = makeStore(books: books, pageSize: 2)

        store.loadMore()
        store.loadMore()
        XCTAssertEqual(store.books.count, 4)

        store.apply(LibraryShelfQuery(searchText: "  "))
        XCTAssertEqual(store.books.count, 4)

        store.apply(LibraryShelfQuery(searchText: "Book"))
        XCTAssertEqual(store.books.count, 2)
        XCTAssertTrue(store.canLoadMore)
    }

    // MARK: - SwiftData queries

    private var context: ModelContext { container.mainContext }

    /// Inserts `count` plain books that are newer than anything `insertOld` adds,
    /// so the old ones sort past the first page.
    private func insertNewer(_ count: Int) {
        for index in 0..<count {
            context.insert(LibraryBook(title: "Filler \(index)", addedAt: Date(timeIntervalSince1970: 10_000)))
        }
    }

    @discardableResult
    private func insertOld(_ title: String, configure: (LibraryBook) -> Void = { _ in }) -> LibraryBook {
        let book = LibraryBook(title: title, addedAt: Date(timeIntervalSince1970: 1_000))
        configure(book)
        context.insert(book)
        return book
    }

    private func loadedStore(pageSize: Int = 3) -> LibraryPaginationStore {
        let store = LibraryPaginationStore(context: context, pageSize: pageSize)
        store.refresh()
        return store
    }

    private func titles(_ store: LibraryPaginationStore) -> Set<String> {
        Set(store.books.map(\.title))
    }

    func test_search_findsEveryFieldBeyondTheFirstPage() throws {
        insertNewer(5)
        insertOld("Néedle title")
        insertOld("B") { $0.author = "a needle" }
        insertOld("C") { $0.isbn = "NEEDLE" }
        insertOld("D") { $0.shelfLocation = "needle room" }
        insertOld("E") { $0.loanedTo = "Needle" }
        insertOld("F") { $0.intendedRecipient = "Néedle" }
        insertOld("G") { $0.privateNotes = "needle" }
        try context.save()
        let store = loadedStore()

        let query = LibraryShelfQuery(searchText: " needle ")
        let directMatches = try context.fetch(query.fetchDescriptor)
        XCTAssertEqual(Set(directMatches.map(\.title)), ["Néedle title", "B", "C", "D", "E", "F"])

        store.apply(query)
        XCTAssertEqual(store.matchingCount, 6)
        while store.canLoadMore { store.loadMore() }
        XCTAssertEqual(titles(store), ["Néedle title", "B", "C", "D", "E", "F"])
    }

    func test_search_untitledFindsBooksWithoutATitle() throws {
        insertNewer(5)
        insertOld("")
        try context.save()
        let store = loadedStore()

        store.apply(LibraryShelfQuery(searchText: "untitled"))
        XCTAssertEqual(store.books.map(\.title), [""])
    }

    func test_filtersAndCounts_coverTheWholeStore() throws {
        insertNewer(5)
        insertOld("Wish") { $0.setWishlist(true); $0.updatedAt = .distantPast }
        insertOld("Loan") {
            $0.isOnLoan = true
            $0.isSigned = true
            $0.intendedRecipient = "  "
        }
        insertOld("Heard") {
            $0.didListenToAudiobook = true
            $0.isOwned = false
        }
        insertOld("Read") {
            $0.didRead = true
            $0.didListenToAudiobook = true
            $0.intendedRecipient = "  José  "
        }
        try context.save()
        let store = loadedStore()

        XCTAssertEqual(store.books.count, 3)
        XCTAssertEqual(store.matchingCount, 9)
        let allBooks = try context.fetch(LibraryShelfQuery().fetchDescriptor)
        let counts = LibraryShelfCounts(books: allBooks)
        XCTAssertEqual(counts.total, 9)
        XCTAssertEqual(store.counts.owned, counts.owned)
        XCTAssertEqual(counts.owned, 7)
        XCTAssertEqual(store.counts.read, counts.read)
        XCTAssertEqual(counts.read, 2)
        XCTAssertEqual(store.counts.wishlist, counts.wishlist)
        XCTAssertEqual(counts.wishlist, 1)
        XCTAssertEqual(counts.signed, 1)
        XCTAssertEqual(store.counts.loaned, counts.loaned)
        XCTAssertEqual(counts.loaned, 1)
        XCTAssertEqual(counts.gifts, 1)

        store.apply(LibraryShelfQuery(filter: .wishlist))
        XCTAssertEqual(store.books.map(\.title), ["Wish"])
        XCTAssertEqual(store.matchingCount, 1)

        store.apply(LibraryShelfQuery(filter: .loaned))
        XCTAssertEqual(store.books.map(\.title), ["Loan"])

        store.apply(LibraryShelfQuery(filter: .owned))
        XCTAssertEqual(store.matchingCount, 7)
        while store.canLoadMore { store.loadMore() }
        XCTAssertEqual(store.books.count, 7)
        XCTAssertFalse(titles(store).contains("Wish"))
        XCTAssertFalse(titles(store).contains("Heard"))

        // Filter and search apply together.
        for (filter, title) in [(LibraryBookFilter.owned, "Loan"), (.loaned, "Loan"), (.wishlist, "Wish")] {
            store.apply(LibraryShelfQuery(filter: filter, searchText: title))
            XCTAssertEqual(store.books.map(\.title), [title])
        }
        store.apply(LibraryShelfQuery(filter: .wishlist, searchText: "Loan"))
        XCTAssertTrue(store.books.isEmpty)
        XCTAssertEqual(store.matchingCount, 0)
    }

    func test_paging_neitherSkipsNorRepeatsTiedTimestamps() throws {
        let tiedIDs = (0..<10).map { "00000000-0000-0000-0000-00000000000\($0)" }
        let tiedDate = Date(timeIntervalSince1970: 10_000)
        for id in tiedIDs.reversed() {
            let book = LibraryBook(title: "Tied", addedAt: tiedDate)
            book.libraryID = id
            context.insert(book)
        }
        let olderBook = insertOld("Older")
        try context.save()
        let ids = try context.fetch(LibraryShelfQuery().fetchDescriptor).map(\.libraryID)
        XCTAssertEqual(ids, tiedIDs + [olderBook.libraryID])

        let store = loadedStore()
        while store.canLoadMore { store.loadMore() }
        XCTAssertEqual(store.books.map(\.libraryID), ids)
    }

    func test_refresh_updatesCountsAndKeepsLoadedDepthAfterDeleteAndAdd() throws {
        insertNewer(10)
        try context.save()
        let store = loadedStore()
        store.loadMore()
        XCTAssertEqual(store.books.count, 6)

        context.delete(store.books[0])
        try context.save()
        store.refresh()
        XCTAssertEqual(store.books.count, 6)
        XCTAssertEqual(store.matchingCount, 9)
        while store.canLoadMore { store.loadMore() }
        XCTAssertEqual(titles(store).count, 9)
        XCTAssertEqual(store.books.count, 9)

        insertOld("Added") { $0.isOnLoan = true }
        try context.save()
        store.refresh()
        XCTAssertEqual(store.matchingCount, 10)
        XCTAssertEqual(store.counts.loaned, 1)
    }

    // MARK: - Pending import deduplication

    private func pendingImport(
        _ url: String = "https://www.goodreads.com/book/show/1",
        provider: String? = nil,
        externalID: String? = nil
    ) throws -> SharedImportInbox.PendingImport {
        SharedImportInbox.PendingImport(
            url: try XCTUnwrap(URL(string: url)),
            enqueuedAt: .now,
            externalProvider: provider,
            externalID: externalID
        )
    }

    func test_existingBook_matchesUnloadedBooksBySourceURLOrExternalID() throws {
        insertNewer(5)
        insertOld("By URL") { $0.sourceURLString = "https://www.goodreads.com/book/show/1" }
        insertOld("By ID") {
            $0.externalProvider = "goodreads"
            $0.externalID = "2"
        }
        try context.save()
        XCTAssertFalse(titles(loadedStore()).contains("By URL"))

        let byURL = try pendingImport()
        XCTAssertEqual(try LibraryMutationService.existingBook(matching: byURL, context: context)?.title, "By URL")

        let byID = try pendingImport("https://example.com/other", provider: " goodreads ", externalID: "2")
        XCTAssertEqual(try LibraryMutationService.existingBook(matching: byID, context: context)?.title, "By ID")
    }

    func test_existingBook_neverMatchesOnEmptyValues() throws {
        insertNewer(5)
        try context.save()

        for item in [
            try pendingImport(provider: "", externalID: ""),
            try pendingImport(provider: "  ", externalID: "  "),
            try pendingImport()
        ] {
            XCTAssertNil(try LibraryMutationService.existingBook(matching: item, context: context))
        }
    }
}
